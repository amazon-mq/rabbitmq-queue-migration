%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

-module(rqm_checks).

-export([
    check_no_rollback_pending/0,
    check_no_rollback_pending/1,
    check_system_migration_readiness/2,
    check_system_migration_readiness/3,
    check_system_migration_readiness/5,
    queue_check_results/3,
    cluster_check_results/0,
    orphans_detectable/1,
    check_plugin_ready_on_all_nodes/0,
    local_plugin_status/0
]).

%% Exported for testing
-ifdef(TEST).
-export([
    check_queue_count_result/4,
    check_queue_synchronization_result/1,
    skipped_queues/3,
    check_migration_not_running_result/0
]).
-endif.

-include("rqm.hrl").
-include("rqm_checks.hrl").

-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").
-include_lib("rabbit/include/amqqueue.hrl").

%% @doc Refuse a migration while an earlier one is rollback_pending. Restoring
%% the cluster from that migration's snapshots would undo anything a later
%% migration did, in every vhost, so each such migration must first be marked
%% rollback_completed (restored) or rollback_skipped (kept as it is). The error
%% lists every one, most recent first, as {Id, VHost, HasSnapshots}, where
%% HasSnapshots says whether the migration recorded snapshots to restore from.
%%
%% A migration left in_progress while no migration runs lost its coordinator,
%% for example to a node crash, and is refused the same way: its snapshots can
%% still be restored (#246). The caller passes whether it holds the migration
%% lock. If it does, no migration can be running, so every in_progress record
%% is left over; if not, in_progress records are left over only while no
%% migration holds the lock. These are reported, as
%% {orphaned_in_progress, Migrations}, only when no migration is
%% rollback_pending.
%%
%% Once those are marked, a lost coordinator's work can still be going on:
%% tasks on the other nodes, and its node's migration shovels, restarted on
%% another node. A later migration could reuse their names and queues (#293),
%% so while an orphan is detectable a start is also refused while any node
%% has migration work queued or running, or a migration shovel parameter is
%% left in any vhost, as {earlier_migration_work, #{nodes, shovels}}.
%%
%% It reads the plugin's tables, which may not exist or be loaded while the
%% plugin on this node is not ready, so it reports that first, as
%% check_plugin_ready_on_all_nodes/0 does, rather than raising (#387).
-type unresolved_migration() :: {term(), rabbit_types:vhost(), boolean()}.
-type earlier_migration_work() :: #{
    nodes := [node()], shovels := [{rabbit_types:vhost(), binary()}]
}.
-spec check_no_rollback_pending(boolean()) ->
    ok
    | {error, {rollback_pending | orphaned_in_progress, [unresolved_migration()]}}
    | {error, {earlier_migration_work, earlier_migration_work()}}
    | {error, {plugin_not_ready_on_nodes, [{node(), atom()}]}}.
check_no_rollback_pending(LockHeld) ->
    case ?MODULE:local_plugin_status() of
        ready ->
            check_no_unresolved_migration(LockHeld);
        Status ->
            {error, {plugin_not_ready_on_nodes, [{node(), Status}]}}
    end.

check_no_unresolved_migration(LockHeld) ->
    case rqm_db:get_rollback_pending_migrations() of
        [] ->
            check_no_orphaned_in_progress(LockHeld);
        Migrations ->
            {error, {rollback_pending, unresolved_migrations(Migrations)}}
    end.

%% For callers that do not hold the migration lock, such as /check.
-spec check_no_rollback_pending() ->
    ok
    | {error, {rollback_pending | orphaned_in_progress, [unresolved_migration()]}}
    | {error, {earlier_migration_work, earlier_migration_work()}}
    | {error, {plugin_not_ready_on_nodes, [{node(), atom()}]}}.
check_no_rollback_pending() ->
    check_no_rollback_pending(false).

check_no_orphaned_in_progress(LockHeld) ->
    case rqm_db:get_in_progress_migrations() of
        [] ->
            check_no_earlier_migration_work(LockHeld);
        Migrations ->
            case orphans_detectable(LockHeld) of
                true -> {error, {orphaned_in_progress, unresolved_migrations(Migrations)}};
                false -> ok
            end
    end.

check_no_earlier_migration_work(LockHeld) ->
    case {nodes_with_migration_work(), migration_shovels()} of
        {[], []} ->
            ok;
        {Nodes, Shovels} ->
            case orphans_detectable(LockHeld) of
                true -> {error, {earlier_migration_work, #{nodes => Nodes, shovels => Shovels}}};
                false -> ok
            end
    end.

%% A node that does not answer may have work, so it is listed too.
nodes_with_migration_work() ->
    Nodes = rabbit_nodes:list_running(),
    Results = erpc:multicall(Nodes, rqm_listener_guard, has_work, [], ?CHECK_CALL_TIMEOUT_MS),
    [Node || {Node, Result} <- lists:zip(Nodes, Results), Result =/= {ok, false}].

%% Shovel parameters with a migration shovel's name and definition, and
%% dynamic shovels with a migration shovel's name still running after their
%% parameter was deleted (#214). A shovel of the user's own named like one
%% does not count, as it moves no messages through a temporary queue.
migration_shovels() ->
    Stored = [
        {{VHost, Name}, Value}
     || Param <- rabbit_runtime_parameters:list_component(<<"shovel">>),
        {vhost, VHost} <- [lists:keyfind(vhost, 1, Param)],
        {name, Name} <- [lists:keyfind(name, 1, Param)],
        {value, Value} <- [lists:keyfind(value, 1, Param)]
    ],
    FromParameters = [Key || {{_, Name} = Key, Value} <- Stored, is_migration_shovel(Name, Value)],
    Running =
        case rqm_shovel:running_dynamic_shovels() of
            {ok, Shovels} -> Shovels;
            %% check_shovel_plugin/0 refuses the start.
            unknown -> []
        end,
    WithoutParameter = [
        Key
     || {_, Name} = Key <- Running,
        not lists:keymember(Key, 1, Stored),
        migration_shovel_queue(Name) =/= error
    ],
    lists:usort(FromParameters ++ WithoutParameter).

%% As rqm:create_migration_shovel_name/2 names it, and moving from the queue
%% to its temporary queue (phase one) or back (phase two), as
%% rqm_shovel:build_definition/4 defines it.
is_migration_shovel(Name, Value) ->
    case migration_shovel_queue(Name) of
        {ok, Queue, phase_one} ->
            definition(<<"src-queue">>, Value) =:= Queue andalso
                is_temp_name(definition(<<"dest-queue">>, Value), Queue);
        {ok, Queue, phase_two} ->
            is_temp_name(definition(<<"src-queue">>, Value), Queue) andalso
                definition(<<"dest-queue">>, Value) =:= Queue;
        error ->
            false
    end.

migration_shovel_queue(<<"migration_", Rest/binary>>) when byte_size(Rest) > 3 ->
    Size = byte_size(Rest) - 3,
    case Rest of
        <<Queue:Size/binary, "_p1">> -> {ok, Queue, phase_one};
        <<Queue:Size/binary, "_p2">> -> {ok, Queue, phase_two};
        _ -> error
    end;
migration_shovel_queue(_) ->
    error.

definition(Key, Value) when is_map(Value) ->
    maps:get(Key, Value, undefined);
definition(Key, Value) when is_list(Value) ->
    proplists:get_value(Key, Value);
definition(_Key, _Value) ->
    undefined.

%% As rqm_queue_naming:add_temp_prefix/2 names it: tmp_<timestamp>_<queue>.
is_temp_name(<<"tmp_", Rest/binary>>, Queue) ->
    case binary:split(Rest, <<"_">>) of
        [Timestamp, Queue] when Timestamp =/= <<>> ->
            lists:all(fun(C) -> C >= $0 andalso C =< $9 end, binary_to_list(Timestamp));
        _ ->
            false
    end;
is_temp_name(_, _Queue) ->
    false.

%% A migration is only known to have lost its coordinator when nothing runs
%% and every cluster node is up and connected: across a partition, or while a
%% node is down, the coordinator may be alive on the far side, holding a lock
%% this side cannot see. A start is refused then anyway, by
%% check_cluster_partitions/0.
-spec orphans_detectable(boolean()) -> boolean().
orphans_detectable(LockHeld) ->
    (LockHeld orelse rqm_lock:status() =:= {ok, not_running}) andalso
        element(1, rqm_checks_cluster:check_cluster_partitions()) =:= ok.

unresolved_migrations(Migrations) ->
    [
        {Id, VHost, rqm_prep_snapshots:has_restorable_snapshots(Snapshots)}
     || #queue_migration{id = Id, vhost = VHost, snapshots = Snapshots} <- Migrations
    ].

%% @doc Check that the rabbitmq_queue_migration plugin is `ready` on every
%% running cluster node.
%%
%% Local node: call rqm_init_state:status/0 directly.
%% Remote nodes: erpc:call with a 5-second timeout. Any non-`ready` outcome -
%% including erpc errors such as `{erpc, timeout}` or `{erpc, noconnection}` -
%% is reported here so that a migration is never started while we cannot
%% confirm a peer's plugin readiness.
-spec check_plugin_ready_on_all_nodes() ->
    ok
    | {error, {plugin_not_ready_on_nodes, [{node(), atom() | {rpc_error, term()}}]}}.
check_plugin_ready_on_all_nodes() ->
    Nodes = rabbit_nodes:list_running(),
    Results = [{N, plugin_status_on(N)} || N <- Nodes],
    BadNodes = [{N, S} || {N, S} <- Results, S =/= ready],
    case BadNodes of
        [] -> ok;
        _ -> {error, {plugin_not_ready_on_nodes, BadNodes}}
    end.

plugin_status_on(Node) when Node =:= node() ->
    local_plugin_status();
plugin_status_on(Node) ->
    try
        erpc:call(Node, rqm_init_state, status, [], 5000)
    catch
        error:{erpc, Reason} -> {rpc_error, Reason};
        Class:Reason -> {rpc_error, {Class, Reason}}
    end.

%% @doc The plugin's state on this node, without raising. The local
%% init-state server may not be running, before the plugin has started it or
%% after it stops, or, when the plugin failed to start at broker boot, until
%% the plugin is disabled and enabled (#341). Report that as
%% rqm_mgmt:service_available/2 does: `failed' after a failed start,
%% `unavailable' otherwise.
-spec local_plugin_status() -> initializing | ready | failed | unavailable.
local_plugin_status() ->
    try
        rqm_init_state:status()
    catch
        exit:{Reason, _} when
            Reason =:= noproc; Reason =:= timeout; Reason =:= shutdown; Reason =:= normal
        ->
            case rqm_init_state:start_failure_detail() of
                undefined -> unavailable;
                _ -> failed
            end
    end.

%% @doc Run all system-level migration readiness checks
%% Returns list of all check results (both passed and failed)
-spec check_system_migration_readiness(rabbit_types:vhost(), map()) -> [map()].
check_system_migration_readiness(VHost, Opts) ->
    check_system_migration_readiness(VHost, Opts, cluster_check_results()).

%% @doc The results of the checks that do not depend on the vhost, keyed by
%% check type. Some call every node, or EC2, so a check of every vhost runs
%% them once.
-spec cluster_check_results() -> #{atom() => map()}.
cluster_check_results() ->
    #{
        migration_not_running => check_migration_not_running_result(),
        shovel_plugin => validation_result(
            shovel_plugin,
            rqm_checks_cluster:check_shovel_plugin(),
            <<"rabbitmq_shovel plugin is enabled, and its shovel supervisor is running on every node">>
        ),
        khepri_disabled => validation_result(
            khepri_disabled, rqm_checks_cluster:check_khepri_disabled(), <<"Khepri is disabled">>
        ),
        no_rollback_pending => validation_result(
            no_rollback_pending,
            check_no_rollback_pending(),
            <<"No earlier migration is waiting for a rollback">>
        ),
        relaxed_checks_setting => check_relaxed_checks_result(),
        active_alarms => check_active_alarms_result(),
        memory_usage => check_memory_usage_result(),
        snapshot_not_in_progress => check_snapshot_not_in_progress_result(),
        plugin_ready_on_all_nodes => validation_result(
            plugin_ready_on_all_nodes,
            check_plugin_ready_on_all_nodes(),
            <<"The queue migration plugin is ready on every node">>
        ),
        snapshot_permitted => validation_result(
            snapshot_permitted,
            rqm_checks_cluster:check_snapshot_permitted_on_all_nodes(),
            <<"Snapshots are permitted on every node">>
        ),
        cluster_partitions => validation_result(
            cluster_partitions,
            rqm_checks_cluster:check_cluster_partitions(),
            <<"All cluster nodes are running, with no partitions">>
        )
    }.

%% @doc Every check a start runs, in the same order, as /check results.
%% ClusterResults comes from cluster_check_results/0.
-spec check_system_migration_readiness(rabbit_types:vhost(), map(), #{atom() => map()}) ->
    [map()].
check_system_migration_readiness(VHost, Opts, ClusterResults) ->
    VHostQueues = rqm_checks_queue_set:vhost_queues(VHost),
    check_system_migration_readiness(
        VHost, Opts, ClusterResults, queue_check_results(VHost, Opts, VHostQueues), VHostQueues
    ).

%% @doc The synchronization and suitability checks' results over VHostQueues,
%% from rqm_checks_queue_set:vhost_queues/1, which /check computes once and
%% passes to check_system_migration_readiness/5 and its per-queue results.
%% The third element is the queues the suitability check found not answering,
%% for the disk check (rqm_checks_suitability:queue_suitability/3).
-spec queue_check_results(rabbit_types:vhost(), map(), [amqqueue:amqqueue()]) ->
    {
        ok | {error, {unsynchronized_queues, [#unsuitable_queue{}]}},
        ok | {error, {unsuitable_queues, map()}},
        [rabbit_types:r(queue)]
    }.
queue_check_results(VHost, Opts, VHostQueues) ->
    QueueNames = maps:get(queue_names, Opts, undefined),
    Synchronization = rqm_checks_suitability:queue_synchronization(QueueNames, VHostQueues),
    {Suitability, TimedOut} = rqm_checks_suitability:queue_suitability(VHost, Opts, VHostQueues),
    {Synchronization, Suitability, TimedOut}.

%% As check_system_migration_readiness/3, with the queue checks' results from
%% queue_check_results/3 over the same VHostQueues. Computed once: the disk
%% and queue count checks need both to leave out skipped queues, and the
%% synchronization check logs every unsynchronized queue.
-spec check_system_migration_readiness(
    rabbit_types:vhost(),
    map(),
    #{atom() => map()},
    {term(), term(), [rabbit_types:r(queue)]},
    [amqqueue:amqqueue()]
) -> [map()].
check_system_migration_readiness(
    VHost, Opts, ClusterResults, {Synchronization, Suitability, TimedOut}, VHostQueues
) ->
    QueueNames = maps:get(queue_names, Opts, undefined),
    Skipped = skipped_queues(Opts, Synchronization, Suitability),
    #{
        migration_not_running := MigrationNotRunning,
        shovel_plugin := ShovelPlugin,
        khepri_disabled := KhepriDisabled,
        no_rollback_pending := NoRollbackPending,
        relaxed_checks_setting := RelaxedChecks,
        active_alarms := ActiveAlarms,
        memory_usage := MemoryUsage,
        snapshot_not_in_progress := SnapshotNotInProgress,
        plugin_ready_on_all_nodes := PluginReady,
        snapshot_permitted := SnapshotPermitted,
        cluster_partitions := ClusterPartitions
    } = ClusterResults,
    [
        MigrationNotRunning,
        ShovelPlugin,
        KhepriDisabled,
        NoRollbackPending,
        RelaxedChecks,
        check_leader_balance_result(QueueNames, VHostQueues),
        check_queue_synchronization_result(Synchronization),
        check_queue_suitability_result(Suitability),
        check_disk_space_result(VHost, QueueNames, Skipped, VHostQueues, TimedOut),
        ActiveAlarms,
        MemoryUsage,
        PluginReady,
        ClusterPartitions,
        check_queue_count_result(VHost, Opts, Skipped, VHostQueues),
        SnapshotNotInProgress,
        SnapshotPermitted
    ].

%% A start is refused while a migration runs or another start is being
%% checked, before any other check runs.
check_migration_not_running_result() ->
    case rqm_lock:migration_running() of
        false ->
            #{
                check_type => migration_not_running,
                status => passed,
                message => <<"No migration is running">>
            };
        true ->
            #{
                check_type => migration_not_running,
                status => failed,
                message => rqm_checks_format:format_validation_error({error, in_progress})
            }
    end.

%% A check result for a check whose failures
%% rqm_checks_format:format_validation_error/1 covers
validation_result(CheckType, Result, PassedMessage) when
    Result =:= ok; element(1, Result) =:= ok
->
    #{check_type => CheckType, status => passed, message => PassedMessage};
validation_result(CheckType, Error, _PassedMessage) ->
    #{
        check_type => CheckType,
        status => failed,
        message => rqm_checks_format:format_validation_error(Error)
    }.

%% Helper functions to convert check results to standardized format
check_relaxed_checks_result() ->
    Result =
        case rqm_checks_cluster:check_relaxed_checks_setting() of
            {ok, enabled} = Enabled -> Enabled;
            {error, disabled} -> {error, relaxed_checks_disabled}
        end,
    validation_result(relaxed_checks_setting, Result, <<"Relaxed checks setting is enabled">>).

check_leader_balance_result(QueueNames, VHostQueues) ->
    case
        rqm_checks_queue_set:leader_balance(
            QueueNames, rqm_config:max_imbalance_ratio(), VHostQueues
        )
    of
        {ok, balanced} ->
            #{
                check_type => leader_balance,
                status => passed,
                message => <<"Queue leaders are balanced across cluster nodes">>
            };
        {error, {imbalanced, ImbalanceDetails}} ->
            #{
                check_type => leader_balance,
                status => failed,
                message => rqm_checks_format:format_validation_error(
                    {error, {queue_leaders_imbalanced, ImbalanceDetails}}
                )
            }
    end.

check_queue_synchronization_result(Synchronization) ->
    case Synchronization of
        ok ->
            #{
                check_type => queue_synchronization,
                status => passed,
                message => <<"All mirrored classic queues are fully synchronized">>
            };
        {error, {unsynchronized_queues, UnsuitableRecords}} ->
            QueueNamesStr = lists:join(<<", ">>, [
                rabbit_misc:rs(R#unsuitable_queue.resource)
             || R <- UnsuitableRecords
            ]),
            %% rabbit_misc:rs/1 returns code points, not bytes.
            Message = unicode:characters_to_binary([
                <<"Unsynchronized queues: ">>,
                QueueNamesStr,
                <<
                    ". Wait for all mirrors to synchronize before migration, "
                    "or synchronize them with 'rabbitmqctl sync_queue'."
                >>
            ]),
            #{
                check_type => queue_synchronization,
                status => failed,
                message => Message
            }
    end.

check_queue_suitability_result(Suitability) ->
    validation_result(queue_suitability, Suitability, <<"All queues are suitable for migration">>).

%% The outcome of rqm_checks_queue_set:check_eligible_queue_count/2 over
%% VHostQueues; a start runs this check, through check_eligible_queue_count/1,
%% last before the EBS snapshot checks: at least one queue to migrate, and no
%% more than max_queues_for_migration.
check_queue_count_result(VHost, Opts, Skipped, VHostQueues) ->
    MigrationOpts = #migration_opts{
        vhost = VHost,
        mode = validation_only,
        skip_unsuitable_queues = maps:get(skip_unsuitable_queues, Opts, false),
        unsuitable_queues = Skipped,
        queue_names = maps:get(queue_names, Opts, undefined),
        batch_size = maps:get(batch_size, Opts, all)
    },
    case rqm_checks_queue_set:check_eligible_queue_count(MigrationOpts, VHostQueues) of
        {ok, _} ->
            #{
                check_type => queue_count,
                status => passed,
                message => <<"There are queues to migrate, within the limit for one migration">>
            };
        {error, _} = Error ->
            #{
                check_type => queue_count,
                status => failed,
                message => rqm_checks_format:format_validation_error(Error)
            }
    end.

%% The queues a start with these options would skip: with
%% skip_unsuitable_queues, the unsuitable and unsynchronized ones.
skipped_queues(Opts, Synchronization, Suitability) ->
    case maps:get(skip_unsuitable_queues, Opts, false) of
        true -> skipped_queue_records(Synchronization, Suitability);
        false -> []
    end.

skipped_queue_records(Synchronization, Suitability) ->
    Unsuitable =
        case Suitability of
            ok -> [];
            {error, {unsuitable_queues, #{problematic_queues := P}}} -> P
        end,
    Unsynchronized =
        case Synchronization of
            ok -> [];
            {error, {unsynchronized_queues, U}} -> U
        end,
    Unsuitable ++ Unsynchronized.

check_disk_space_result(VHost, QueueNames, Skipped, VHostQueues, TimedOut) ->
    case rqm_checks_resources:check_disk_space(VHost, QueueNames, Skipped, VHostQueues, TimedOut) of
        {ok, sufficient} ->
            #{
                check_type => disk_space,
                status => passed,
                message => <<"Sufficient disk space available for migration">>
            };
        {error, {insufficient_disk_space, #{reason := Reason}}} = Error when
            Reason =:= disk_space_unknown; Reason =:= queue_size_unknown
        ->
            #{
                check_type => disk_space,
                status => failed,
                message => rqm_checks_format:format_validation_error(Error)
            };
        {error, {insufficient_disk_space, Details}} = Error ->
            #{
                check_type => disk_space,
                status => failed,
                message => rqm_checks_format:format_validation_error(Error),
                required_free_mb => maps:get(required_free_mb, Details, 0),
                available_for_migration_mb => maps:get(available_for_migration_mb, Details, 0)
            }
    end.

check_snapshot_not_in_progress_result() ->
    validation_result(
        snapshot_not_in_progress,
        rqm_checks_cluster:check_snapshot_not_in_progress(),
        <<"No EBS snapshots in progress">>
    ).

check_active_alarms_result() ->
    validation_result(
        active_alarms, rqm_checks_resources:check_active_alarms(), <<"No active alarms">>
    ).

check_memory_usage_result() ->
    validation_result(
        memory_usage,
        rqm_checks_resources:check_memory_usage(),
        <<"Memory usage is within acceptable limits">>
    ).
