%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

-module(rqm_checks).

-export([
    check_shovel_plugin/0,
    shovel_supervisor_status/0,
    check_khepri_disabled/0,
    check_no_rollback_pending/0,
    check_no_rollback_pending/1,
    check_relaxed_checks_setting/0,
    check_leader_balance/2,
    check_leader_balance/3,
    check_queue_synchronization/2,
    unsynchronized_queues/1,
    check_queue_suitability/2,
    check_queue_suitability/3,
    queue_suitability/3,
    check_eligible_queue_count/1,
    check_disk_space/3,
    check_disk_space/5,
    check_system_migration_readiness/2,
    check_system_migration_readiness/3,
    check_system_migration_readiness/5,
    queue_check_results/3,
    cluster_check_results/0,
    check_snapshot_not_in_progress/0,
    check_cluster_partitions/0,
    orphans_detectable/1,
    check_plugin_ready_on_all_nodes/0,
    local_plugin_status/0,
    check_snapshot_permitted_on_all_nodes/0,
    format_snapshot_not_permitted_error/1,
    format_data_volume_not_found_error/1,
    format_no_aws_credentials_error/1,
    format_too_many_queues_error/1,
    format_validation_error/1,
    check_active_alarms/0,
    check_memory_usage/0,
    vhost_queues/1,
    migration_queues/2,
    select_migration_queues/2,
    select_migration_queues/3,
    exclude_skipped/2,
    over_quorum_length_limit_issues/1,
    format_over_quorum_length_limit_error/2,
    batch_limit/2,
    unsuitable_queue_count/1,
    leaders_balanced/1
]).

%% Exported for testing
-ifdef(TEST).
-export([
    queue_info/3,
    estimate_queues_disk_usage/2,
    check_balance/3,
    determine_insufficient_space_reason/4,
    check_queue_count_result/4,
    check_queue_synchronization_result/1,
    skipped_queues/3,
    check_migration_not_running_result/0,
    unmatched_queue_names/2
]).
-endif.

-include("rqm.hrl").

-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").
-include_lib("rabbit/include/amqqueue.hrl").

%% How long a check waits for one node or queue to answer. A healthy node or
%% queue answers these calls in milliseconds; this only bounds a hung one.
%% QUEUE_ASK_MARGIN_MS is how much longer than one call the disk check waits
%% for all of its queues to report (#254).
-ifdef(TEST).
-define(CHECK_CALL_TIMEOUT_MS, 500).
-define(QUEUE_ASK_MARGIN_MS, 500).
-else.
-define(CHECK_CALL_TIMEOUT_MS, ?THIRTY_SECONDS_MS).
-define(QUEUE_ASK_MARGIN_MS, 5000).
-endif.

%% How many queue names a refusal lists before it counts the rest.
-define(MAX_LISTED_QUEUES, 20).

%%----------------------------------------------------------------------------
%% API
%%----------------------------------------------------------------------------

%% @doc Check if rabbitmq_shovel plugin is enabled, and that its dynamic
%% shovel supervisor is running on every running node.
%% This plugin is required for queue migration to work properly. On RabbitMQ
%% 3.13, a mirrored_supervisor crash (rabbitmq/rabbitmq-server#15229) can shut
%% the dynamic shovel supervisor down on a node for good; every shovel that
%% node then starts fails, so every non-empty queue it leads would fail to
%% migrate (#136). A node that does not answer is reported too, as the plugin
%% readiness check does. A node where the shovel plugin is not running is not
%% reported: as before, only the local node's plugins are checked.
-spec check_shovel_plugin() ->
    ok
    | {error,
        shovel_plugin_not_enabled
        | {shovel_supervisor_not_running, [{node(), stopped | {rpc_error, term()}}]}}.
check_shovel_plugin() ->
    ActivePlugins = rabbit_plugins:active(),
    case lists:member(rabbitmq_shovel, ActivePlugins) of
        true ->
            Nodes = rabbit_nodes:list_running(),
            Results = erpc:multicall(Nodes, ?MODULE, shovel_supervisor_status, [], 5000),
            case
                [
                    {N, S}
                 || {N, R} <- lists:zip(Nodes, Results),
                    S <- [shovel_supervisor_answer(R)],
                    S =/= running,
                    S =/= not_enabled
                ]
            of
                [] -> ok;
                BadNodes -> {error, {shovel_supervisor_not_running, BadNodes}}
            end;
        false ->
            {error, shovel_plugin_not_enabled}
    end.

shovel_supervisor_answer({ok, Status}) -> Status;
shovel_supervisor_answer({error, {erpc, Reason}}) -> {rpc_error, Reason};
shovel_supervisor_answer({Class, Reason}) -> {rpc_error, {Class, Reason}}.

%% @doc On this node: whether the shovel plugin runs, and if so whether its
%% dynamic shovel supervisor is running, with both of the mirrored
%% supervisor's processes that a shovel start uses. A supervisor that is
%% shutting down does not answer in time, and counts as stopped.
-spec shovel_supervisor_status() -> running | stopped | not_enabled.
shovel_supervisor_status() ->
    case whereis(rabbit_shovel_sup) of
        undefined ->
            not_enabled;
        _ ->
            case whereis(rabbit_shovel_dyn_worker_sup_sup) of
                undefined -> stopped;
                Sup -> shovel_supervisor_children(Sup)
            end
    end.

shovel_supervisor_children(Sup) ->
    try gen_server:call(Sup, which_children, 3000) of
        Children ->
            Live = [Id || {Id, Pid, _, _} <- Children, is_pid(Pid)],
            case lists:member(delegate, Live) andalso lists:member(mirroring, Live) of
                true -> running;
                false -> stopped
            end
    catch
        exit:_ -> stopped
    end.

%% @doc Check if khepri_db is disabled.
%% Khepri must be disabled for queue migration to work properly.
-spec check_khepri_disabled() -> ok | {error, khepri_enabled}.
check_khepri_disabled() ->
    case rabbit_khepri:is_enabled() of
        false -> ok;
        true -> {error, khepri_enabled}
    end.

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
-type unanswered_cause() :: timeout | unreachable.
-type unanswered_queue() :: {rabbit_types:r(queue), unanswered_cause()}.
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
    (LockHeld orelse rqm:status() =:= {ok, not_running}) andalso
        element(1, ?MODULE:check_cluster_partitions()) =:= ok.

unresolved_migrations(Migrations) ->
    [
        {Id, VHost, rqm_util:has_restorable_snapshots(Snapshots)}
     || #queue_migration{id = Id, vhost = VHost, snapshots = Snapshots} <- Migrations
    ].

%% @doc Check if quorum_relaxed_checks_on_redeclaration is enabled.
%% This setting is required for queue migration to work properly as it allows
%% applications to continue declaring queues as classic after migration to quorum.
-spec check_relaxed_checks_setting() -> {ok, enabled} | {error, disabled}.
check_relaxed_checks_setting() ->
    case rabbit_misc:get_env(rabbit, quorum_relaxed_checks_on_redeclaration, false) of
        true -> {ok, enabled};
        false -> {error, disabled}
    end.

%% @doc Check if the leaders of the queues this migration would move are
%% relatively well balanced across cluster nodes.
%% Returns {ok, balanced} if leaders are well distributed,
%% {error, {imbalanced, Details}} if not balanced enough for migration.
-spec check_leader_balance(rabbit_types:vhost(), undefined | [binary()]) ->
    {ok, balanced} | {error, {imbalanced, map()}}.
check_leader_balance(VHost, QueueNames) ->
    check_leader_balance(VHost, QueueNames, rqm_config:max_imbalance_ratio()).

%% @doc Check leader balance with custom imbalance ratio threshold.
-spec check_leader_balance(rabbit_types:vhost(), undefined | [binary()], float()) ->
    {ok, balanced} | {error, {imbalanced, map()}}.
check_leader_balance(VHost, QueueNames, MaxImbalanceRatio) ->
    leader_balance(QueueNames, MaxImbalanceRatio, vhost_queues(VHost)).

%% As check_leader_balance/3, over VHostQueues from vhost_queues/1.
leader_balance(QueueNames, MaxImbalanceRatio, VHostQueues) ->
    ClassicQueues = select_migration_queues(VHostQueues, QueueNames),
    QueueCount = length(ClassicQueues),
    case QueueCount < rqm_config:min_queues_for_balance_check() of
        true ->
            ?LOG_DEBUG(
                "rqm: leader balance check: only ~tp queues found, "
                "skipping balance check",
                [QueueCount]
            ),
            {ok, balanced};
        false ->
            Distribution = analyze_leader_distribution(ClassicQueues),
            check_balance(Distribution, MaxImbalanceRatio, QueueCount)
    end.

%% @doc Check if all mirrored classic queues are fully synchronized
%% Returns ok if all queues have all mirrors synchronized,
%% {error, {unsynchronized_queues, Records}}, with an unsuitable_queue record for
%% each queue that is not fully synchronized.
-spec check_queue_synchronization(rabbit_types:vhost(), undefined | [binary()]) ->
    ok | {error, {unsynchronized_queues, [#unsuitable_queue{}]}}.
check_queue_synchronization(VHost, QueueNames) ->
    queue_synchronization(QueueNames, vhost_queues(VHost)).

%% As check_queue_synchronization/2, over VHostQueues from vhost_queues/1.
queue_synchronization(QueueNames, VHostQueues) ->
    MigratableQueues = select_migration_queues(VHostQueues, QueueNames),
    case unsynchronized_queues(MigratableQueues) of
        [] ->
            ?LOG_DEBUG(
                "rqm: synchronization check: all ~tp migrate-able queues are fully synchronized",
                [length(MigratableQueues)]
            ),
            ok;
        UnsuitableRecords ->
            QueueNameBinaries = [
                rabbit_misc:rs(R#unsuitable_queue.resource)
             || R <- UnsuitableRecords
            ],
            ?LOG_ERROR(
                "rqm: synchronization check: ~tp queues are not fully synchronized: ~tp",
                [length(UnsuitableRecords), QueueNameBinaries]
            ),
            {error, {unsynchronized_queues, UnsuitableRecords}}
    end.

%% @doc The queues, of those given, that the synchronization check fails, as
%% the records a start with skip_unsuitable_queues skips them with. Logs
%% nothing. /check lists the records of the synchronization check instead,
%% from queue_check_results/3.
-spec unsynchronized_queues([amqqueue:amqqueue()]) -> [#unsuitable_queue{}].
unsynchronized_queues(Queues) ->
    [
        #unsuitable_queue{
            resource = amqqueue:get_name(Q),
            reason = unsynchronized,
            details = #{}
        }
     || Q <- Queues, not rqm_util:has_all_mirrors_synchronized(Q)
    ].

%% @doc Check if mirrored classic queues have more messages than is allowed.
%% Returns ok if no queue has too many messages.
%% {error, Details} if one or more queues have too many messages.
%%----------------------------------------------------------------------------
%% Internal functions
%%----------------------------------------------------------------------------

%% @doc The queues a migration of this vhost would move, cluster-wide: see
%% rqm_util:migration_eligibility/1, limited to QueueNames when given. Every
%% pre-migration check uses this set, so queues the migration would not move
%% never block it or get skipped records.
-spec migration_queues(rabbit_types:vhost(), undefined | [binary()]) -> [amqqueue:amqqueue()].
migration_queues(VHost, QueueNames) ->
    select_migration_queues(vhost_queues(VHost), QueueNames).

%% @doc VHost's classic queues, read once. The checks that take this list,
%% as VHostQueues, select from it as migration_queues/2 selects from its own
%% read, so /check reads it once and every per-queue row and system check of
%% its response sees the same queues, however queues change meanwhile (#278).
-spec vhost_queues(rabbit_types:vhost()) -> [amqqueue:amqqueue()].
vhost_queues(VHost) ->
    rqm_db_queue:get_all_by_vhost_and_type(VHost, rabbit_classic_queue).

%% @doc The queues in VHostQueues, from vhost_queues/1, that a migration
%% would move, limited to QueueNames when given.
-spec select_migration_queues([amqqueue:amqqueue()], undefined | [binary()]) ->
    [amqqueue:amqqueue()].
select_migration_queues(VHostQueues, QueueNames) ->
    select_migration_queues(VHostQueues, QueueNames, fun(_Q, _Reason) -> ok end).

%% @doc The queues in Queues that a migration would move, limited to
%% QueueNames when given. OnIneligible is called with each queue that cannot
%% be migrated and the reason. The checks and the workers both select with
%% this, so the checks cover exactly the queues the workers move.
-spec select_migration_queues(
    [amqqueue:amqqueue()],
    undefined | [binary()],
    fun((amqqueue:amqqueue(), atom()) -> term())
) -> [amqqueue:amqqueue()].
select_migration_queues(Queues, QueueNames, OnIneligible) ->
    Eligible = lists:filter(
        fun(Q) ->
            case rqm_util:migration_eligibility(Q) of
                ok ->
                    true;
                {error, Reason} ->
                    _ = OnIneligible(Q, Reason),
                    false
            end
        end,
        Queues
    ),
    rqm_util:filter_by_queue_names(Eligible, QueueNames).

%% @doc Queues less those a run skips. A queue can have several
%% unsuitable_queue records, one per issue.
-spec exclude_skipped([amqqueue:amqqueue()], [#unsuitable_queue{}]) -> [amqqueue:amqqueue()].
exclude_skipped(Queues, []) ->
    Queues;
exclude_skipped(Queues, UnsuitableQueues) ->
    Skipped = sets:from_list(
        [R#unsuitable_queue.resource || R <- UnsuitableQueues], [{version, 2}]
    ),
    [Q || Q <- Queues, not sets:is_element(amqqueue:get_name(Q), Skipped)].

%% @doc The most queues a run, or a node's share of it, migrates:
%% queue_names overrides batch_size. A node's share can be 0.
-spec batch_limit(all | non_neg_integer(), undefined | [binary()]) -> all | non_neg_integer().
batch_limit(_BatchSize, QueueNames) when is_list(QueueNames) ->
    all;
batch_limit(BatchSize, undefined) ->
    BatchSize.

%% @doc Analyze the distribution of queue leaders across cluster nodes
-spec analyze_leader_distribution([amqqueue:amqqueue()]) -> #{node() => non_neg_integer()}.
analyze_leader_distribution(Queues) ->
    % Get all cluster nodes first to ensure we account for nodes with zero queues
    ClusterNodes = rabbit_nodes:list_running(),
    % Initialize distribution map with all nodes set to 0
    InitialDistribution = maps:from_list([{Node, 0} || Node <- ClusterNodes]),
    % Count queues per leader node
    Distribution = lists:foldl(
        fun(Queue, Acc) ->
            LeaderNode = amqqueue:qnode(Queue),
            case LeaderNode of
                undefined ->
                    % Skip queues without clear leader
                    Acc;
                Node ->
                    maps:update_with(Node, fun(Count) -> Count + 1 end, 1, Acc)
            end
        end,
        InitialDistribution,
        Queues
    ),
    % Log current distribution
    ?LOG_DEBUG("rqm: leader balance check: current distribution:"),
    maps:fold(
        fun(Node, Count, _) ->
            ?LOG_DEBUG("  ~tp: ~tp queues", [Node, Count])
        end,
        ok,
        Distribution
    ),
    Distribution.

%% @doc Check if the leader distribution is balanced enough for migration
-spec check_balance(#{node() => non_neg_integer()}, float(), non_neg_integer()) ->
    {ok, balanced} | {error, {imbalanced, map()}}.
check_balance(Distribution, MaxImbalanceRatio, TotalQueues) ->
    Counts = maps:values(Distribution),
    NonZeroCounts = [Count || Count <- Counts, Count > 0],
    case length(NonZeroCounts) < 2 of
        true ->
            % Single node with queues - considered balanced
            ?LOG_DEBUG(
                "rqm: leader balance check: single node cluster or "
                "all queues on one node"
            ),
            {ok, balanced};
        false ->
            MinCount = lists:min(NonZeroCounts),
            MaxCount = lists:max(NonZeroCounts),
            % Calculate imbalance ratio, avoiding division by zero
            ImbalanceRatio =
                case MinCount of
                    0 -> infinity;
                    _ -> MaxCount / MinCount
                end,
            Balanced = within_ratio(NonZeroCounts, MaxImbalanceRatio),
            Details = #{
                total_queues => TotalQueues,
                node_count => maps:size(Distribution),
                min_queues_per_node => MinCount,
                max_queues_per_node => MaxCount,
                imbalance_ratio => ImbalanceRatio,
                max_allowed_ratio => MaxImbalanceRatio,
                distribution => Distribution
            },
            ?LOG_DEBUG(
                "rqm: leader balance check: analysis: "
                "min=~tp, max=~tp, ratio=~.2f, threshold=~.2f, balanced=~tp",
                [MinCount, MaxCount, ImbalanceRatio, MaxImbalanceRatio, Balanced]
            ),
            case Balanced of
                true ->
                    {ok, balanced};
                false ->
                    ?LOG_WARNING(
                        "rqm: queue leaders are not well balanced for migration. "
                        "Consider rebalancing before starting migration. "
                        "Imbalance ratio: ~.2f (threshold: ~.2f)",
                        [ImbalanceRatio, MaxImbalanceRatio]
                    ),
                    {error, {imbalanced, Details}}
            end
    end.

%% @doc Whether a distribution of queue leaders, as check_leader_balance/2
%% counts them, would pass that check. Logs nothing.
-spec leaders_balanced(#{node() => non_neg_integer()}) -> boolean().
leaders_balanced(Distribution) ->
    NonZeroCounts = [Count || Count <- maps:values(Distribution), Count > 0],
    lists:sum(NonZeroCounts) < rqm_config:min_queues_for_balance_check() orelse
        length(NonZeroCounts) < 2 orelse
        within_ratio(NonZeroCounts, rqm_config:max_imbalance_ratio()).

within_ratio(NonZeroCounts, MaxImbalanceRatio) ->
    lists:max(NonZeroCounts) / lists:min(NonZeroCounts) =< MaxImbalanceRatio.

%%----------------------------------------------------------------------------
%% Disk Space Validation
%%----------------------------------------------------------------------------

%% @doc Check if there is sufficient free disk space for queue migration
%% for the default virtual host.
%% Returns {ok, sufficient} if there is enough disk space,
%% {error, {insufficient_disk_space, Details}} if not enough space available.
-spec check_disk_space(rabbit_types:vhost(), undefined | [binary()], list()) ->
    {ok, sufficient} | {error, {insufficient_disk_space, map()}}.
check_disk_space(VHost, QueueNames, UnsuitableQueues) ->
    check_disk_space(VHost, QueueNames, UnsuitableQueues, vhost_queues(VHost), []).

%% @doc As check_disk_space/3, over VHostQueues from vhost_queues/1. The
%% queues in TimedOut did not answer the suitability check in time, which
%% asked them moments ago (queue_suitability/3): they count as not reporting
%% their size, without being asked again, so that a queue that hangs costs a
%% start one timeout, not two.
-spec check_disk_space(
    rabbit_types:vhost(),
    undefined | [binary()],
    list(),
    [amqqueue:amqqueue()],
    [rabbit_types:r(queue)]
) ->
    {ok, sufficient} | {error, {insufficient_disk_space, map()}}.
check_disk_space(VHost, QueueNames, UnsuitableQueues, VHostQueues, TimedOut) ->
    RunningNodes = rabbit_nodes:list_running(),
    %% A start holds the migration lock while it is checked, so every call
    %% here has a finite timeout (#213). Both readings are asked for at
    %% once, so that a node that stalls costs one timeout, not two (#315).
    {FreeResults, LimitResults} = multicall_both(
        RunningNodes,
        {rabbit_disk_monitor, get_disk_free},
        {rabbit_disk_monitor, get_disk_free_limit}
    ),

    % Pair each node with its free/limit results
    NodeResults = lists:zip3(RunningNodes, FreeResults, LimitResults),

    % Find the node with the least available space (worst case)
    case find_most_constrained_node(NodeResults) of
        unknown ->
            ?LOG_WARNING("rqm: disk: unable to determine free disk space on one or more nodes"),
            {error,
                {insufficient_disk_space, #{
                    reason => disk_space_unknown,
                    message => "Unable to determine current free disk space"
                }}};
        none ->
            ?LOG_WARNING("rqm: disk: no running nodes found"),
            {error,
                {insufficient_disk_space, #{
                    reason => disk_space_unknown,
                    message => "Unable to determine current free disk space"
                }}};
        {CurrentFree, DiskFreeLimit} ->
            case
                estimate_migration_disk_usage(
                    VHost, QueueNames, UnsuitableQueues, VHostQueues, TimedOut
                )
            of
                {ok, EstimatedUsage} ->
                    RequiredFree = EstimatedUsage + rqm_config:min_disk_space_buffer(),
                    check_disk_space_sufficiency(
                        CurrentFree,
                        DiskFreeLimit,
                        RequiredFree,
                        EstimatedUsage,
                        VHost
                    );
                {error, {queue_size_unknown, Unanswered}} ->
                    %% Fail closed: a queue that does not answer now would
                    %% also stall the migration once clients are disconnected.
                    {error,
                        {insufficient_disk_space, #{
                            reason => queue_size_unknown,
                            queues => Unanswered,
                            timeout_ms => ?CHECK_CALL_TIMEOUT_MS
                        }}}
            end
    end.

%% Makes both erpc:multicall/5 calls at once, each with the check timeout,
%% and returns both results. Only RabbitMQ's own functions are called on the
%% other nodes, so a node where this plugin is not running gets its own
%% readiness refusal from a later check.
multicall_both(Nodes, {M1, F1}, {M2, F2}) ->
    Self = self(),
    Ref = make_ref(),
    {Pid, MRef} = spawn_monitor(fun() ->
        Self ! {Ref, erpc:multicall(Nodes, M2, F2, [], ?CHECK_CALL_TIMEOUT_MS)}
    end),
    First = erpc:multicall(Nodes, M1, F1, [], ?CHECK_CALL_TIMEOUT_MS),
    Second =
        receive
            {Ref, Results} ->
                erlang:demonitor(MRef, [flush]),
                Results;
            {'DOWN', MRef, process, Pid, Reason} ->
                [{error, {exception, Reason, []}} || _ <- Nodes]
        end,
    {First, Second}.

%% @doc Find the node with the least available disk space.
%% Returns {MinFree, CorrespondingLimit} or unknown if any node's data is unavailable.
-spec find_most_constrained_node([{node(), term(), term()}]) ->
    {non_neg_integer(), non_neg_integer()} | unknown | none.
find_most_constrained_node(NodeResults) ->
    lists:foldl(
        fun
            (_, unknown) ->
                unknown;
            ({Node, {ok, Free}, {ok, Limit}}, Acc) when is_integer(Free), is_integer(Limit) ->
                ?LOG_DEBUG(
                    "rqm: disk: node ~tp free=~tpMB limit=~tpMB",
                    [Node, Free div (1024 * 1024), Limit div (1024 * 1024)]
                ),
                Available = Free - Limit,
                case Acc of
                    none ->
                        {Free, Limit};
                    {AccFree, AccLimit} when Available < AccFree - AccLimit ->
                        {Free, Limit};
                    _ ->
                        Acc
                end;
            ({Node, FreeResult, LimitResult}, _Acc) ->
                ?LOG_WARNING(
                    "rqm: disk: unable to get disk space from node ~tp: free=~tp limit=~tp",
                    [Node, FreeResult, LimitResult]
                ),
                unknown
        end,
        none,
        NodeResults
    ).

%%----------------------------------------------------------------------------
%% Internal disk space functions
%%----------------------------------------------------------------------------

%% @doc Estimate the disk space required for migration
%% Refused if a queue does not report its size in time.
-spec estimate_migration_disk_usage(
    rabbit_types:vhost(),
    undefined | [binary()],
    list(),
    [amqqueue:amqqueue()],
    [rabbit_types:r(queue)]
) ->
    {ok, non_neg_integer()} | {error, {queue_size_unknown, [unanswered_queue()]}}.
estimate_migration_disk_usage(VHost, QueueNames, UnsuitableQueues, VHostQueues, TimedOut) ->
    MigratableQueues = exclude_skipped(
        select_migration_queues(VHostQueues, QueueNames), UnsuitableQueues
    ),

    QueueCount = length(MigratableQueues),

    case QueueCount of
        0 ->
            ?LOG_DEBUG("rqm: disk: no migratable queues found in vhost ~ts", [VHost]),
            {ok, 0};
        _ ->
            estimate_queues_disk_usage(MigratableQueues, TimedOut)
    end.

estimate_queues_disk_usage(Queues, TimedOut) ->
    Usages = queues_disk_usage(Queues, TimedOut),
    case [{Name, Cause} || {unanswered, Name, Cause} <- Usages] of
        [] ->
            {ok, estimate_peak_usage(length(Queues), lists:sum(Usages))};
        Unanswered ->
            {error, {queue_size_unknown, Unanswered}}
    end.

%% Ask every queue for its size at once, so that queues which do not answer
%% cost one call timeout in all rather than one each (#254). Each queue is
%% asked from its own process. A queue whose process has not answered by the
%% deadline counts as timed out, and one whose asker crashed as unreachable.
%% Answers are taken as they arrive, so a late queue does not make the
%% others wait behind it (#317); results keep the queues' order. A queue in
%% TimedOut is not asked, and counts as timed out.
-spec queues_disk_usage([amqqueue:amqqueue()], [rabbit_types:r(queue)]) ->
    [non_neg_integer() | {unanswered, rabbit_types:r(queue), unanswered_cause()}].
queues_disk_usage(Queues, TimedOut) ->
    Indexed = lists:enumerate(Queues),
    {NotAsked, ToAsk} = lists:partition(
        fun({_Index, Queue}) -> lists:member(amqqueue:get_name(Queue), TimedOut) end, Indexed
    ),
    _ = [
        ?LOG_WARNING(
            "rqm: disk: queue ~ts did not report its count to the suitability check in time, "
            "so it is not asked for its size",
            [rabbit_misc:rs(amqqueue:get_name(Queue))]
        )
     || {_, Queue} <- NotAsked
    ],
    Results0 = maps:from_list([
        {Index, {unanswered, amqqueue:get_name(Queue), timeout}}
     || {Index, Queue} <- NotAsked
    ]),
    Ref = make_ref(),
    Self = self(),
    %% A queue asked again after it could not be asked has only what is left
    %% of one call timeout, so that its answer still arrives before the
    %% deadline below.
    AskDeadline = erlang:monotonic_time(millisecond) + ?CHECK_CALL_TIMEOUT_MS,
    Askers = maps:from_list([
        begin
            {Pid, MRef} = spawn_monitor(fun() ->
                Self ! {Ref, self(), get_queue_disk_usage(Queue, AskDeadline)}
            end),
            {Pid, {Index, amqqueue:get_name(Queue), MRef}}
        end
     || {Index, Queue} <- ToAsk
    ]),
    %% Each call has its own timeout, so this deadline only bounds an asker
    %% that is stuck somewhere else.
    Deadline = erlang:monotonic_time(millisecond) + ?CHECK_CALL_TIMEOUT_MS + ?QUEUE_ASK_MARGIN_MS,
    Results = await_disk_usages(Ref, Askers, Deadline, Results0),
    [maps:get(Index, Results) || Index <- lists:seq(1, length(Queues))].

await_disk_usages(_Ref, Askers, _Deadline, Results) when map_size(Askers) =:= 0 ->
    Results;
await_disk_usages(Ref, Askers, Deadline, Results) ->
    Timeout = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Ref, Pid, Usage} when is_map_key(Pid, Askers) ->
            {Index, _Name, MRef} = maps:get(Pid, Askers),
            erlang:demonitor(MRef, [flush]),
            await_disk_usages(Ref, maps:remove(Pid, Askers), Deadline, Results#{Index => Usage});
        {'DOWN', _, process, Pid, Reason} when is_map_key(Pid, Askers) ->
            {Index, Name, _} = maps:get(Pid, Askers),
            ?LOG_WARNING(
                "rqm: disk: asking queue ~ts for its size failed: ~tp",
                [rabbit_misc:rs(Name), Reason]
            ),
            Results1 = Results#{Index => {unanswered, Name, unreachable}},
            await_disk_usages(Ref, maps:remove(Pid, Askers), Deadline, Results1)
    after Timeout ->
        maps:fold(
            fun(Pid, Asker, Acc) -> stop_disk_usage_asker(Ref, Pid, Asker, Acc) end, Results, Askers
        )
    end.

%% Stops an asker that has not answered by the deadline, and waits for it
%% to be gone, so that no answer it sent is left in the caller's mailbox. An
%% answer it sent just before it was stopped is still used.
stop_disk_usage_asker(Ref, Pid, {Index, Name, MRef}, Results) ->
    exit(Pid, kill),
    receive
        {'DOWN', MRef, process, Pid, _} -> ok
    end,
    receive
        {Ref, Pid, Usage} ->
            Results#{Index => Usage}
    after 0 ->
        ?LOG_WARNING("rqm: disk: queue ~ts did not report its size in time", [
            rabbit_misc:rs(Name)
        ]),
        Results#{Index => {unanswered, Name, timeout}}
    end.

estimate_peak_usage(QueueCount, TotalUsage) ->
    % Apply multiplier for peak usage during migration.
    % During migration, disk temporarily holds both classic queue data
    % AND quorum queue data before GC reclaims the classic segments.
    % Empirical testing shows peak disk usage reaches 1.5-1.8x baseline,
    % so 2x provides adequate safety margin.
    PeakMultiplier = rqm_config:disk_usage_peak_multiplier(),
    RequiredSpace = round(TotalUsage * PeakMultiplier),

    ?LOG_INFO(
        "rqm: disk: estimated peak usage for ~p queues: ~pMB "
        "(~pMB total × ~.1f multiplier)",
        [
            QueueCount,
            RequiredSpace div (1024 * 1024),
            TotalUsage div (1024 * 1024),
            PeakMultiplier
        ]
    ),

    RequiredSpace.

%% @doc Get disk usage for a single queue, or `{unanswered, QueueName, Cause}'
%% if it does not report it in time or cannot be asked. A queue that cannot
%% be asked is looked up again by name, since it may have been deleted or
%% moved since the queue list was read: a deleted queue counts as 0 bytes,
%% and a moved one is asked again (#317).
-spec get_queue_disk_usage(amqqueue:amqqueue(), integer()) ->
    non_neg_integer() | {unanswered, rabbit_types:r(queue), unanswered_cause()}.
get_queue_disk_usage(Queue, AskDeadline) ->
    case queue_disk_usage(Queue, ?CHECK_CALL_TIMEOUT_MS) of
        unreachable -> reread_queue_disk_usage(Queue, AskDeadline);
        Usage -> Usage
    end.

reread_queue_disk_usage(Queue, AskDeadline) ->
    QueueName = amqqueue:get_name(Queue),
    case rabbit_amqqueue:lookup(QueueName) of
        {error, not_found} ->
            ?LOG_DEBUG("rqm: disk: queue ~ts is gone, counting it as empty", [
                rabbit_misc:rs(QueueName)
            ]),
            0;
        {ok, Current} ->
            Left = AskDeadline - erlang:monotonic_time(millisecond),
            case amqqueue:get_pid(Current) =:= amqqueue:get_pid(Queue) orelse Left =< 0 of
                true -> {unanswered, QueueName, unreachable};
                false -> unanswered_cause(QueueName, queue_disk_usage(Current, Left))
            end
    end.

unanswered_cause(QueueName, unreachable) ->
    {unanswered, QueueName, unreachable};
unanswered_cause(_QueueName, Usage) ->
    Usage.

queue_disk_usage(Queue, Timeout) ->
    QueueName = amqqueue:get_name(Queue),
    % Get queue information including message count and message bytes usage
    case queue_info(Queue, [messages, message_bytes], Timeout) of
        timeout ->
            {unanswered, QueueName, timeout};
        unreachable ->
            unreachable;
        QueueInfo ->
            Messages = proplists:get_value(messages, QueueInfo, 0),
            MessageBytes = proplists:get_value(message_bytes, QueueInfo, 0),
            ?LOG_DEBUG(
                "rqm: disk: queue ~tp usage ~tp bytes (~tp messages)",
                [QueueName, MessageBytes, Messages]
            ),
            MessageBytes
    end.

%% As rabbit_amqqueue:info/2, which waits for a classic queue's answer with
%% no timeout, but returns `timeout' if it does not answer in time (#213), and
%% `unreachable' if the call exits otherwise, for example because the queue's
%% process or node is gone (#254).
-spec queue_info(amqqueue:amqqueue(), [atom()], timeout()) ->
    [{atom(), term()}] | timeout | unreachable.
queue_info(Queue, Items, Timeout) when ?amqqueue_is_classic(Queue) ->
    QPid = amqqueue:get_pid(Queue),
    try delegate:invoke(QPid, {gen_server2, call, [{info, Items}, Timeout]}) of
        {ok, Result} -> Result;
        {error, _} -> [];
        Result when is_list(Result) -> Result
    catch
        exit:{timeout, _} ->
            ?LOG_WARNING(
                "rqm: disk: queue ~ts did not report its size within ~b ms",
                [rabbit_misc:rs(amqqueue:get_name(Queue)), Timeout]
            ),
            timeout;
        exit:Reason ->
            ?LOG_WARNING(
                "rqm: disk: queue ~ts could not be asked for its size: ~tp",
                [rabbit_misc:rs(amqqueue:get_name(Queue)), Reason]
            ),
            unreachable
    end;
queue_info(Queue, Items, _Timeout) ->
    rabbit_amqqueue:info(Queue, Items).

%% @doc Check if current disk space is sufficient for migration
-spec check_disk_space_sufficiency(
    non_neg_integer(),
    non_neg_integer(),
    non_neg_integer(),
    non_neg_integer(),
    rabbit_types:vhost()
) ->
    {ok, sufficient} | {error, {insufficient_disk_space, map()}}.
check_disk_space_sufficiency(
    CurrentFree,
    DiskFreeLimit,
    RequiredFree,
    EstimatedUsage,
    VHost
) ->
    % Check against both current free space and disk free limit
    AvailableForMigration = CurrentFree - DiskFreeLimit,
    SpaceAfterMigration = CurrentFree - RequiredFree,

    Details = #{
        vhost => VHost,
        current_free_bytes => CurrentFree,
        disk_free_limit_bytes => DiskFreeLimit,
        available_for_migration_bytes => max(0, AvailableForMigration),
        estimated_migration_usage_bytes => EstimatedUsage,
        required_free_bytes => RequiredFree,
        space_after_migration_bytes => SpaceAfterMigration,
        buffer_bytes => rqm_config:min_disk_space_buffer(),

        % Human-readable sizes
        current_free_mb => CurrentFree div (1024 * 1024),
        disk_free_limit_mb => DiskFreeLimit div (1024 * 1024),
        available_for_migration_mb => max(0, AvailableForMigration) div (1024 * 1024),
        estimated_migration_usage_mb => EstimatedUsage div (1024 * 1024),
        required_free_mb => RequiredFree div (1024 * 1024)
    },

    ?LOG_INFO(
        "rqm: disk: current=~tpMB, limit=~tpMB, available=~tpMB, "
        "required=~tpMB, after_migration=~tpMB",
        [
            maps:get(current_free_mb, Details),
            maps:get(disk_free_limit_mb, Details),
            maps:get(available_for_migration_mb, Details),
            maps:get(required_free_mb, Details),
            SpaceAfterMigration div (1024 * 1024)
        ]
    ),

    % Check multiple conditions for sufficient space
    Sufficient =
        (AvailableForMigration >= RequiredFree) andalso
            (SpaceAfterMigration >= DiskFreeLimit),

    case Sufficient of
        true ->
            ?LOG_DEBUG("rqm: disk: sufficient space available for migration"),
            {ok, sufficient};
        false ->
            Reason = determine_insufficient_space_reason(
                CurrentFree,
                DiskFreeLimit,
                RequiredFree,
                AvailableForMigration
            ),
            ReasonMessage =
                case Reason of
                    already_below_limit ->
                        "Current free space is already below disk free limit";
                    insufficient_available_space ->
                        "Not enough space available for migration";
                    would_exceed_limit_after_migration ->
                        "Migration would push free space below disk free limit";
                    _ ->
                        "Unknown reason for insufficient disk space"
                end,
            ?LOG_WARNING(
                "rqm: disk: insufficient space for migration. ~s",
                [ReasonMessage]
            ),
            {error, {insufficient_disk_space, Details#{reason => Reason}}}
    end.

%% @doc Check, on every running node, that no EBS snapshot of the node's data
%% volume is in progress, since preparation snapshots every node's volume
%% (#227). Reports the first node found with one, adding `node' to its
%% details. A remote node that cannot be checked within 30 seconds is logged
%% and passes, as a node passes when EC2 does not answer it. This node is
%% checked in the calling process with no deadline, as before, so a slow
%% answer for its own volume is still waited for.
-spec check_snapshot_not_in_progress() -> ok | {error, {snapshot_in_progress, map()}}.
check_snapshot_not_in_progress() ->
    Deadline = erlang:monotonic_time(millisecond) + ?THIRTY_SECONDS_MS,
    Remote = rabbit_nodes:list_running() -- [node()],
    Requests = [
        {Node, erpc:send_request(Node, rqm_snapshot, check_no_snapshots_in_progress, [])}
     || Node <- Remote
    ],
    Local = rqm_snapshot:check_no_snapshots_in_progress(),
    first_snapshot_in_progress([
        {node(), {ok, Local}}
        | [{Node, remote_result(Request, Deadline)} || {Node, Request} <- Requests]
    ]).

remote_result(Request, Deadline) ->
    try
        {ok, erpc:receive_response(Request, {abs, Deadline})}
    catch
        Class:Reason -> {Class, Reason}
    end.

first_snapshot_in_progress([]) ->
    ok;
first_snapshot_in_progress([{_Node, {ok, ok}} | Rest]) ->
    first_snapshot_in_progress(Rest);
first_snapshot_in_progress([{Node, {ok, {error, {snapshot_in_progress, Details}}}} | _]) ->
    {error, {snapshot_in_progress, Details#{node => Node}}};
first_snapshot_in_progress([{Node, Result} | Rest]) ->
    ?LOG_WARNING("rqm: snapshots in progress not checked on node ~tp: ~tp", [Node, Result]),
    first_snapshot_in_progress(Rest).

%% @doc Check if cluster has any partitions and all nodes are up.
%% Returns ok if no partitions detected, {error, nodes_down| or {error, partitions_detected} otherwise
-spec check_cluster_partitions() ->
    {ok, [node()]} | {error, nodes_down} | {error, partitions_detected} | {error, nodes_not_booted}.
check_cluster_partitions() ->
    M = sets:from_list(rabbit_nodes:list_members(), [{version, 2}]),
    R = sets:from_list(rabbit_nodes:list_running(), [{version, 2}]),
    NodesHealthy = sets:is_subset(M, R) andalso sets:is_subset(R, M),
    case {NodesHealthy, rabbit_node_monitor:partitions()} of
        {true, []} ->
            % All nodes running and no partitions, now check if all are fully booted
            RunningNodes = sets:to_list(R),
            %% Bounded, like every other call the start makes while it
            %% holds the migration lock; a failed answer counts as not booted
            %% (#316).
            AllBooted = lists:all(
                fun(Result) -> Result =:= {ok, true} end,
                erpc:multicall(RunningNodes, rabbit, is_booted, [], ?CHECK_CALL_TIMEOUT_MS)
            ),
            case AllBooted of
                true ->
                    {ok, RunningNodes};
                false ->
                    {error, nodes_not_booted}
            end;
        {false, _} ->
            {error, nodes_down};
        {_, _Partitions} ->
            {error, partitions_detected}
    end.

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

%% @doc Check, on every running node, that EC2 does not refuse the node's
%% migration snapshot, using a DryRun of the real request, that the node has
%% AWS credentials, and that its data volume can be found. Catching any of
%% these here avoids disconnecting every client first, which migration
%% preparation does before it takes the snapshots. A refusal is reported
%% first, then missing credentials, then a missing volume; the others found
%% are logged. A node that cannot be checked is logged and passes, like a dry
%% run that did not complete.
-spec check_snapshot_permitted_on_all_nodes() ->
    ok
    | {error, {snapshot_not_permitted_on_nodes, [node()]}}
    | {error, {no_aws_credentials_on_nodes, [node()]}}
    | {error, {data_volume_not_found_on_nodes, [{node(), rqm_snapshot:data_volume_not_found()}]}}.
check_snapshot_permitted_on_all_nodes() ->
    Nodes = rabbit_nodes:list_running(),
    Results = lists:zip(
        Nodes,
        erpc:multicall(Nodes, rqm_snapshot, check_snapshot_permitted, [], ?THIRTY_SECONDS_MS)
    ),
    Failures = lists:filtermap(fun failed_node/1, Results),
    Errors = [
        {error, {Kind, Items}}
     || {Kind, Items} <- [
            {snapshot_not_permitted_on_nodes, [N || {N, not_permitted} <- Failures]},
            {no_aws_credentials_on_nodes, [N || {N, no_aws_credentials} <- Failures]},
            {data_volume_not_found_on_nodes, [
                {N, Details}
             || {N, {data_volume_not_found, Details}} <- Failures
            ]}
        ],
        Items =/= []
    ],
    case Errors of
        [] ->
            ok;
        [First | Others] ->
            _ = [?LOG_ERROR("rqm: ~ts", [format_validation_error(E)]) || E <- Others],
            First
    end.

failed_node({_Node, {ok, ok}}) ->
    false;
failed_node({Node, {ok, {error, {snapshot_not_permitted, _}}}}) ->
    {true, {Node, not_permitted}};
failed_node({Node, {ok, {error, no_aws_credentials}}}) ->
    {true, {Node, no_aws_credentials}};
failed_node({Node, {ok, {error, {data_volume_not_found, Details}}}}) ->
    {true, {Node, {data_volume_not_found, Details}}};
failed_node({Node, Result}) ->
    ?LOG_WARNING("rqm: snapshot permissions not checked on node ~tp: ~tp", [Node, Result]),
    false.

-spec format_no_aws_credentials_error([node()]) -> binary().
format_no_aws_credentials_error(Nodes) ->
    rqm_util:unicode_format(
        "No AWS credentials could be loaded on ~b node(s): ~ts. In ebs snapshot mode the "
        "plugin needs credentials, normally from the EC2 instance role, that allow the "
        "permissions in "
        "https://github.com/amazon-mq/rabbitmq-queue-migration/blob/main/docs/EC2_SETUP.md",
        [length(Nodes), lists:join(", ", [atom_to_list(N) || N <- Nodes])]
    ).

-spec format_data_volume_not_found_error([{node(), rqm_snapshot:data_volume_not_found()}]) ->
    binary().
format_data_volume_not_found_error(NotFound) ->
    rqm_util:unicode_format(
        "The EBS data volume to snapshot was not found on ~b node(s): ~ts.",
        [
            length(NotFound),
            lists:join("; ", [
                rqm_util:unicode_format("~ts (~ts)", [atom_to_list(Node), volume_not_found(Details)])
             || {Node, Details} <- NotFound
            ])
        ]
    ).

volume_not_found(#{reason := no_rabbitmq_volumes_found, ebs_volume_device := Device}) ->
    rqm_util:unicode_format(
        "no attached EBS volume has device ~ts. Set queue_migration.ebs_volume_device to "
        "the device name EC2 reports for the RabbitMQ data volume's attachment, such as "
        "/dev/sdh, not the NVMe name the operating system shows, and restart the node",
        [Device]
    );
volume_not_found(#{
    reason := {multiple_rabbitmq_volumes_found, VolumeIds}, ebs_volume_device := Device
}) ->
    rqm_util:unicode_format(
        "~b attached EBS volumes have device ~ts: ~ts. The plugin snapshots exactly one "
        "volume; set queue_migration.ebs_volume_device to the RabbitMQ data volume's "
        "device and restart the node",
        [length(VolumeIds), Device, lists:join(", ", VolumeIds)]
    );
volume_not_found(#{reason := Reason}) ->
    rqm_util:unicode_format("~tp", [Reason]).

-spec format_snapshot_not_permitted_error([node()]) -> binary().
format_snapshot_not_permitted_error(RefusedNodes) ->
    rqm_util:unicode_format(
        "EC2 refused the EBS snapshot dry run (UnauthorizedOperation) on ~b node(s): ~ts. "
        "The AWS credentials the plugin uses (normally the EC2 instance role) must allow "
        "ec2:DescribeVolumes, ec2:CreateSnapshot and ec2:CreateTags; "
        ?MISSING_CREATE_TAGS_HINT,
        [length(RefusedNodes), lists:join(", ", [atom_to_list(N) || N <- RefusedNodes])]
    ).

%% @doc Check if any RabbitMQ alarms are active
%% Returns ok if no alarms active, {error, alarms_active} otherwise
-spec check_active_alarms() -> ok | {error, alarms_active}.
check_active_alarms() ->
    case rabbit_alarm:get_alarms() of
        [] -> ok;
        _Alarms -> {error, alarms_active}
    end.

%% @doc Check memory usage across all cluster nodes
%% Returns {ok, sufficient} if all nodes are under the memory threshold,
%% {error, {memory_usage_too_high, Details}} if any is over it, and
%% {error, {memory_usage_unknown, Details}} if a node's usage could not be read
-spec check_memory_usage() ->
    {ok, sufficient}
    | {error, {memory_usage_too_high, map()}}
    | {error, {memory_usage_unknown, map()}}.
check_memory_usage() ->
    MaxPercent = rqm_config:max_memory_usage_percent(),
    RunningNodes = rabbit_nodes:list_running(),

    %% Both readings are asked for at once, so that a node that stalls costs
    %% one timeout, not two (#315).
    {RssResults, TotalResults} = multicall_both(
        RunningNodes,
        {vm_memory_monitor, get_rss_memory},
        {vm_memory_monitor, get_total_memory}
    ),

    Results = lists:zipwith3(
        fun
            (Node, {ok, Rss}, {ok, Total}) when is_integer(Rss), is_integer(Total), Total > 0 ->
                UsagePercent = round((Rss / Total) * 100),
                {Node, {ok, UsagePercent, Rss, Total}};
            (Node, RssResult, TotalResult) ->
                {Node, {error, {rss_result, RssResult, total_result, TotalResult}}}
        end,
        RunningNodes,
        RssResults,
        TotalResults
    ),

    TooHigh = [
        R
     || {_Node, {ok, UsagePercent, _Rss, _Total}} = R <- Results, UsagePercent > MaxPercent
    ],
    %% A node whose reading failed is not reported as over the limit: its
    %% usage is unknown, and the start is refused for that instead (#315).
    Unknown = [R || {_Node, {error, _}} = R <- Results],
    case {TooHigh, Unknown} of
        {[], []} ->
            {ok, sufficient};
        {[_ | _], _} ->
            Details = #{
                max_allowed_percent => MaxPercent,
                problematic_nodes => TooHigh,
                all_results => Results
            },
            {error, {memory_usage_too_high, Details}};
        {[], [_ | _]} ->
            {error, {memory_usage_unknown, #{nodes => Unknown, all_results => Results}}}
    end.

%% @doc Determine the specific reason for insufficient disk space
-spec determine_insufficient_space_reason(
    non_neg_integer(),
    non_neg_integer(),
    non_neg_integer(),
    integer()
) -> atom().
determine_insufficient_space_reason(
    CurrentFree, DiskFreeLimit, RequiredFree, AvailableForMigration
) ->
    if
        CurrentFree < DiskFreeLimit ->
            already_below_limit;
        AvailableForMigration < RequiredFree ->
            insufficient_available_space;
        (CurrentFree - RequiredFree) < DiskFreeLimit ->
            would_exceed_limit_after_migration;
        true ->
            unknown_reason
    end.

%% @doc Check if queues are suitable for migration based on count, message count, and size
%% Returns ok if all queues are suitable for migration.
%% {error, Details} if one or more queues are not suitable.
-spec check_eligible_queue_count(#migration_opts{}) ->
    {ok, #migration_opts{}}
    | {error, {
        no_eligible_queues | no_matching_queues | unsuitable_named_queues | too_many_queues, map()
    }}.
check_eligible_queue_count(#migration_opts{vhost = VHost} = Opts) ->
    check_eligible_queue_count(Opts, vhost_queues(VHost)).

%% As check_eligible_queue_count/1, over VHostQueues from vhost_queues/1.
check_eligible_queue_count(
    #migration_opts{
        mode = Mode,
        unsuitable_queues = UnsuitableQueues,
        skip_unsuitable_queues = Skipped,
        queue_names = QueueNames,
        batch_size = BatchSize
    } = Opts,
    VHostQueues
) ->
    AllQueues = select_migration_queues(VHostQueues, undefined),
    FilteredQueues =
        case QueueNames of
            undefined ->
                AllQueues;
            _ ->
                rqm_util:filter_by_queue_names(AllQueues, QueueNames)
        end,
    Eligible = exclude_skipped(FilteredQueues, UnsuitableQueues),
    %% Used only when no queue is eligible, so every filtered queue is unsuitable.
    Unsuitable = FilteredQueues,
    case Eligible of
        [_ | _] ->
            case check_queue_count(length(Eligible), BatchSize, QueueNames) of
                ok ->
                    %% This check runs on the coordinator over the cluster-wide
                    %% queue set, so a specified name that matches nothing here
                    %% is not found anywhere in the cluster and is worth a single
                    %% warning. Warn only for a start that passed every check
                    %% before the EBS snapshot checks, not for /check or a start
                    %% refused earlier.
                    warn_unmatched_queue_names(Mode, FilteredQueues, QueueNames),
                    {ok, Opts};
                {error, _} = Error ->
                    Error
            end;
        [] when QueueNames =/= undefined, Unsuitable =:= [] ->
            {error,
                {no_matching_queues, #{
                    specified => QueueNames
                }}};
        [] when QueueNames =/= undefined ->
            Found = [(amqqueue:get_name(Q))#resource.name || Q <- Unsuitable],
            {error,
                {unsuitable_named_queues, #{
                    specified => QueueNames,
                    unsuitable => length(Unsuitable),
                    %% Each missing name once, however often it is given (#279).
                    not_found => unmatched_queue_names(Found, QueueNames)
                }}};
        [] ->
            {error,
                {no_eligible_queues, #{
                    total => length(AllQueues),
                    unsuitable => length(Unsuitable),
                    skipped => Skipped
                }}}
    end.

%% @doc Check that the number of queues this run will migrate is within
%% max_queues_for_migration. EligibleCount excludes skipped queues. A run
%% migrates at most batch_size queues, unless queue_names is given, which
%% overrides batch_size. This is an upper bound: the coordinator gives a
%% node's unused share of batch_size to the nodes that lead more queues, so a
%% run migrates the smaller of batch_size and the eligible count, but queues
%% that go away after the check, such as auto-delete queues, are not migrated.
%% The limit applies to the run, so skipping queues cannot get past it;
%% batch_size or queue_names can.
-spec check_queue_count(non_neg_integer(), all | pos_integer(), undefined | [binary()]) ->
    ok | {error, {too_many_queues, map()}}.
check_queue_count(EligibleCount, BatchSize, QueueNames) ->
    QueueCount =
        case batch_limit(BatchSize, QueueNames) of
            all -> EligibleCount;
            N -> min(EligibleCount, N)
        end,
    MaxQueues = rqm_config:max_queues_for_migration(),
    case QueueCount > MaxQueues of
        true ->
            {error, {too_many_queues, #{queue_count => QueueCount, max_queues => MaxQueues}}};
        false ->
            ok
    end.

%% @doc Warn about specified queue names that match no queue in the cluster-wide
%% set. Only call this from a coordinator context that sees all queues; a
%% per-node caller cannot distinguish "not found anywhere" from "hosted
%% elsewhere". Warn only in migration mode, not for /check, and only for a
%% start that passed the check.
-spec warn_unmatched_queue_names(
    validation_only | migration, [amqqueue:amqqueue()], undefined | [binary()]
) -> ok.
warn_unmatched_queue_names(validation_only, _FilteredQueues, _QueueNames) ->
    ok;
warn_unmatched_queue_names(migration, _FilteredQueues, undefined) ->
    ok;
warn_unmatched_queue_names(migration, FilteredQueues, QueueNames) ->
    FoundNames = [
        begin
            #resource{name = QName} = amqqueue:get_name(Q),
            QName
        end
     || Q <- FilteredQueues
    ],
    _ = [
        ?LOG_WARNING("rqm: specified queue '~ts' not found or not eligible for migration", [QName])
     || QName <- unmatched_queue_names(FoundNames, QueueNames)
    ],
    ok.

%% Each name in QueueNames that is not in FoundNames, once, however often it
%% is listed.
unmatched_queue_names(FoundNames, QueueNames) ->
    lists:usort(QueueNames) -- FoundNames.

-spec check_queue_suitability(rabbit_types:vhost(), map()) ->
    ok | {error, {unsuitable_queues, map()}}.
check_queue_suitability(VHost, Opts) ->
    check_queue_suitability(VHost, Opts, vhost_queues(VHost)).

%% @doc As check_queue_suitability/2, over VHostQueues from vhost_queues/1.
-spec check_queue_suitability(rabbit_types:vhost(), map(), [amqqueue:amqqueue()]) ->
    ok | {error, {unsuitable_queues, map()}}.
check_queue_suitability(VHost, Opts, VHostQueues) ->
    {Result, _TimedOut} = queue_suitability(VHost, Opts, VHostQueues),
    Result.

%% @doc As check_queue_suitability/3, with the queues that did not answer the
%% check of their count in time (over_quorum_length_limit_issues/1), for the
%% disk check to take as not reporting their size (check_disk_space/5).
-spec queue_suitability(rabbit_types:vhost(), map(), [amqqueue:amqqueue()]) ->
    {ok | {error, {unsuitable_queues, map()}}, [rabbit_types:r(queue)]}.
queue_suitability(VHost, Opts, VHostQueues) ->
    Queues = select_migration_queues(VHostQueues, maps:get(queue_names, Opts, undefined)),
    QueueCount = length(Queues),

    % Handle empty cluster case
    case QueueCount of
        0 ->
            ?LOG_DEBUG(
                "rqm: no queues to migrate in vhost ~ts, all queues suitable for migration", [
                    VHost
                ]
            ),
            {ok, []};
        _ ->
            % Collect ALL issues instead of stopping at the first one
            {AllIssues, Unanswered} = collect_all_suitability_issues(Queues, Opts),
            TimedOut = [Name || {Name, timeout} <- Unanswered],
            case AllIssues of
                [] -> {ok, TimedOut};
                _ -> {{error, {unsuitable_queues, #{problematic_queues => AllIssues}}}, TimedOut}
            end
    end.

%% @doc Collect all suitability issues from all queues, and the queues that
%% did not answer the check of their count
-spec collect_all_suitability_issues([amqqueue:amqqueue()], map()) ->
    {list(), [{rabbit_types:r(queue), timeout | unreachable}]}.
collect_all_suitability_issues(Queues, Opts) ->
    % Check for reject-publish-dlx issues
    RejectPublishDlxIssues = collect_reject_publish_dlx_issues(Queues),

    % Check for queue expiry issues
    QueueExpiresIssues = collect_queue_expires_issues(Queues),

    % Check for message TTL issues, unless the caller opted in to migrating
    % queues with a queue-level message TTL.
    MessageTtlIssues =
        case maps:get(allow_message_ttl, Opts, false) of
            true -> [];
            false -> collect_message_ttl_issues(Queues)
        end,

    % Check for a length limit that only the quorum queue would get (#427)
    QuorumLengthLimitIssues = collect_quorum_length_limit_issues(Queues),

    % Check for more messages than the quorum queue's length limit (#436)
    {OverQuorumLengthLimitIssues, Unanswered} = over_quorum_length_limit_issues(Queues),

    NameLengthIssues = collect_name_length_issues(Queues),

    % Combine all issues. The queue count limit applies to the run, not to
    % each queue: see check_queue_count/3.
    Issues =
        RejectPublishDlxIssues ++ QueueExpiresIssues ++ MessageTtlIssues ++
            QuorumLengthLimitIssues ++ OverQuorumLengthLimitIssues ++ NameLengthIssues,
    {Issues, Unanswered}.

%% @doc Collect reject-publish-dlx issues from queues
-spec collect_reject_publish_dlx_issues([amqqueue:amqqueue()]) -> list().
collect_reject_publish_dlx_issues(Queues) ->
    lists:filtermap(
        fun(Queue) ->
            Args = amqqueue:get_arguments(Queue),
            case rabbit_misc:table_lookup(Args, <<"x-overflow">>) of
                {_, <<"reject-publish-dlx">>} ->
                    {true, #unsuitable_queue{
                        resource = amqqueue:get_name(Queue),
                        reason = unsuitable_overflow,
                        details = #{overflow => <<"reject-publish-dlx">>}
                    }};
                _ ->
                    false
            end
        end,
        Queues
    ).

%% @doc Collect queue expires issues from queues
%% Queues with x-expires argument or expires policy are unsuitable because
%% the queue could expire and be deleted during the migration process
-spec collect_queue_expires_issues([amqqueue:amqqueue()]) -> list().
collect_queue_expires_issues(Queues) ->
    lists:filtermap(
        fun(Queue) ->
            Args = amqqueue:get_arguments(Queue),
            HasExpiresArg = rabbit_misc:table_lookup(Args, <<"x-expires">>) =/= undefined,
            HasExpiresPolicy = has_expires_policy(Queue),
            case HasExpiresArg orelse HasExpiresPolicy of
                true ->
                    {true, #unsuitable_queue{
                        resource = amqqueue:get_name(Queue),
                        reason = queue_expires,
                        details = #{
                            has_expires_arg => HasExpiresArg,
                            has_expires_policy => HasExpiresPolicy
                        }
                    }};
                false ->
                    false
            end
        end,
        Queues
    ).

%% @doc Check if queue has expires policy
-spec has_expires_policy(amqqueue:amqqueue()) -> boolean().
has_expires_policy(Queue) ->
    case rabbit_policy:effective_definition(Queue) of
        Policies when is_list(Policies) ->
            proplists:lookup(<<"expires">>, Policies) =/= none;
        _ ->
            false
    end.

%% @doc Collect message TTL issues from queues
%% Queues with x-message-ttl argument or message-ttl policy are unsuitable because
%% messages could expire during the migration process, causing count mismatches
-spec collect_message_ttl_issues([amqqueue:amqqueue()]) -> list().
collect_message_ttl_issues(Queues) ->
    lists:filtermap(
        fun(Queue) ->
            Args = amqqueue:get_arguments(Queue),
            HasTtlArg = rabbit_misc:table_lookup(Args, <<"x-message-ttl">>) =/= undefined,
            HasTtlPolicy = has_message_ttl_policy(Queue),
            case HasTtlArg orelse HasTtlPolicy of
                true ->
                    {true, #unsuitable_queue{
                        resource = amqqueue:get_name(Queue),
                        reason = message_ttl,
                        details = #{
                            has_ttl_arg => HasTtlArg,
                            has_ttl_policy => HasTtlPolicy
                        }
                    }};
                false ->
                    false
            end
        end,
        Queues
    ).

%% @doc Collect name length issues from queues
%% A queue whose temporary name is too long for a shovel cannot be migrated:
%% its shovel would be refused after the temporary queue was declared (#309).
%% An empty queue needs no shovel, but it is refused too: messages can reach it
%% before preparation closes client connections.
-spec collect_name_length_issues([amqqueue:amqqueue()]) -> list().
collect_name_length_issues(Queues) ->
    Max = rqm_queue_naming:max_migratable_name_bytes(),
    lists:filtermap(
        fun(Queue) ->
            #resource{name = Name} = Resource = amqqueue:get_name(Queue),
            case byte_size(Name) > Max of
                true ->
                    {true, #unsuitable_queue{
                        resource = Resource,
                        reason = name_too_long,
                        details = #{name_bytes => byte_size(Name), max_name_bytes => Max}
                    }};
                false ->
                    false
            end
        end,
        Queues
    ).

%% @doc Check if queue has message-ttl policy
-spec has_message_ttl_policy(amqqueue:amqqueue()) -> boolean().
has_message_ttl_policy(Queue) ->
    case rabbit_policy:effective_definition(Queue) of
        Policies when is_list(Policies) ->
            proplists:lookup(<<"message-ttl">>, Policies) =/= none;
        _ ->
            false
    end.

%% @doc Collect queues whose quorum queue would get a length limit that the
%% classic queue does not have, at the same or a lower value (#427). A policy
%% that applies only to quorum queues, or one that replaces the classic
%% queue's policy because that one does not apply to quorum queues (as an
%% ha-mode policy does not), would make the quorum queue drop or refuse the
%% messages beyond the limit. Both the quorum queue with the queue's own name
%% and the temporary one (tmp_<timestamp>_<name>) are checked, each with the
%% policy and operator policy RabbitMQ would give it.
-spec collect_quorum_length_limit_issues([amqqueue:amqqueue()]) -> list().
collect_quorum_length_limit_issues(Queues) ->
    %% The migration's own timestamp is not known yet; a policy pattern is
    %% not expected to depend on it.
    TmpId = {erlang:system_time(millisecond), node()},
    lists:filtermap(
        fun(Queue) ->
            #resource{name = Name} = Resource = amqqueue:get_name(Queue),
            TmpResource = Resource#resource{name = rqm_queue_naming:add_temp_prefix(Name, TmpId)},
            Limits = lists:usort(
                quorum_length_limits(Queue, Resource) ++ quorum_length_limits(Queue, TmpResource)
            ),
            case Limits of
                [] ->
                    false;
                _ ->
                    {true, #unsuitable_queue{
                        resource = Resource,
                        reason = quorum_length_limit,
                        details = #{limits => Limits}
                    }}
            end
        end,
        Queues
    ).

%% The length limits a quorum queue named Resource, declared as the migration
%% declares it from Queue, would get beyond those Queue already has.
quorum_length_limits(Queue, Resource) ->
    QQ = would_be_quorum_queue(Queue, Resource),
    [
        #{limit => Key, value => QuorumLimit}
     || Key <- [<<"max-length">>, <<"max-length-bytes">>],
        QuorumLimit <- [effective_length_limit(Key, QQ)],
        is_integer(QuorumLimit),
        not within_limit(effective_length_limit(Key, Queue), QuorumLimit)
    ].

%% A quorum queue named Resource, declared as the migration declares it from
%% Queue, with the policy and operator policy RabbitMQ would give it.
would_be_quorum_queue(Queue, Resource) ->
    %% The migration keeps the length limit arguments (rqm:convert_args/1),
    %% and no other argument changes which policy applies.
    Args = [
        {<<"x-queue-type">>, longstr, <<"quorum">>}
        | [
            A
         || {K, _, _} = A <- amqqueue:get_arguments(Queue),
            K =:= <<"x-max-length">> orelse K =:= <<"x-max-length-bytes">>
        ]
    ],
    QQ0 = amqqueue:new(
        Resource,
        none,
        true,
        false,
        none,
        Args,
        Resource#resource.virtual_host,
        #{},
        rabbit_quorum_queue
    ),
    rabbit_policy:set(QQ0).

%% @doc The queues that hold more messages, or more message bytes, than their
%% quorum queue's length limit (#436). Whatever its overflow, the quorum queue
%% drops or refuses the messages beyond its limit. A classic queue with
%% x-overflow=reject-publish can hold more than its own limit, since it drops
%% none of the messages that are requeued, or that a lower limit leaves beyond
%% it. Unacknowledged messages count too: closing their connections returns
%% them to the queue. The limit is the lower of the final and the temporary
%% quorum queue's. The queues with a limit that did not answer are returned
%% apart, as {Name, timeout | unreachable}: a start's disk check refuses
%% them, and after preparation they fail the migration.
-spec over_quorum_length_limit_issues([amqqueue:amqqueue()]) ->
    {[#unsuitable_queue{}], [{rabbit_types:r(queue), timeout | unreachable}]}.
over_quorum_length_limit_issues(Queues) ->
    %% As in collect_quorum_length_limit_issues/1.
    TmpId = {erlang:system_time(millisecond), node()},
    Limited = [
        {Queue, Limits}
     || Queue <- Queues,
        Limits <- [quorum_queue_limits(Queue, TmpId)],
        Limits =/= []
    ],
    Infos = queues_info([Queue || {Queue, _} <- Limited], [messages, message_bytes]),
    Results = [
        over_quorum_length_limit_result(Queue, Limits, Info)
     || {{Queue, Limits}, Info} <- lists:zip(Limited, Infos)
    ],
    {[Issue || {over, Issue} <- Results], [U || {unanswered, U} <- Results]}.

%% Each length limit the quorum queues for Queue would get, as {Key, Limit},
%% the lower one if both the final and the temporary quorum queue get one.
quorum_queue_limits(Queue, TmpId) ->
    #resource{name = Name} = Resource = amqqueue:get_name(Queue),
    TmpResource = Resource#resource{name = rqm_queue_naming:add_temp_prefix(Name, TmpId)},
    QQs = [would_be_quorum_queue(Queue, R) || R <- [Resource, TmpResource]],
    [
        {Key, lists:min(Limits)}
     || Key <- [<<"max-length">>, <<"max-length-bytes">>],
        Limits <- [[L || QQ <- QQs, L <- [effective_length_limit(Key, QQ)], is_integer(L)]],
        Limits =/= []
    ].

over_quorum_length_limit_result(Queue, Limits, Info) when is_list(Info) ->
    Current = #{
        <<"max-length">> => proplists:get_value(messages, Info, 0),
        <<"max-length-bytes">> => proplists:get_value(message_bytes, Info, 0)
    },
    Over = [
        #{limit => Key, value => Limit, current => maps:get(Key, Current)}
     || {Key, Limit} <- Limits,
        maps:get(Key, Current) > Limit
    ],
    case Over of
        [] ->
            within;
        _ ->
            {over, #unsuitable_queue{
                resource = amqqueue:get_name(Queue),
                reason = over_quorum_length_limit,
                details = #{limits => Over}
            }}
    end;
over_quorum_length_limit_result(Queue, _Limits, Cause) ->
    {unanswered, {amqqueue:get_name(Queue), Cause}}.

%% Asks each queue for Items, as queue_info/3 does, each from a process of its
%% own and with one deadline, so that a queue that does not answer holds up
%% the others by one call timeout at most. Results keep the queues' order: a
%% queue's info, or `timeout' or `unreachable'.
queues_info(Queues, Items) ->
    Ref = make_ref(),
    Self = self(),
    Askers = [
        spawn_monitor(fun() ->
            Self ! {Ref, self(), queue_info(Queue, Items, ?CHECK_CALL_TIMEOUT_MS)}
        end)
     || Queue <- Queues
    ],
    Deadline = erlang:monotonic_time(millisecond) + ?CHECK_CALL_TIMEOUT_MS + ?QUEUE_ASK_MARGIN_MS,
    [await_queue_info(Ref, Pid, MRef, Deadline) || {Pid, MRef} <- Askers].

await_queue_info(Ref, Pid, MRef, Deadline) ->
    Timeout = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Ref, Pid, Info} ->
            erlang:demonitor(MRef, [flush]),
            Info;
        {'DOWN', MRef, process, Pid, _} ->
            unreachable
    after Timeout ->
        exit(Pid, kill),
        receive
            {'DOWN', MRef, process, Pid, _} -> ok
        end,
        receive
            {Ref, Pid, Info} -> Info
        after 0 -> timeout
        end
    end.

%% @doc The migration status error for queues that, once preparation had
%% closed client connections, were over their quorum queue's length limit, or
%% did not report their count.
-spec format_over_quorum_length_limit_error([rabbit_types:r(queue)], [rabbit_types:r(queue)]) ->
    binary().
format_over_quorum_length_limit_error(Over, Unknown) ->
    Parts =
        [
            rqm_util:unicode_format(
                "~b queue(s) hold more messages than their quorum queue's length limit: ~ts",
                [length(Over), format_capped_queue_list(Over)]
            )
         || Over =/= []
        ] ++
            [
                rqm_util:unicode_format(
                    "~b queue(s) with a quorum queue length limit did not report their "
                    "message count: ~ts",
                    [length(Unknown), format_capped_queue_list(Unknown)]
                )
             || Unknown =/= []
            ],
    rqm_util:unicode_format(
        "Once client connections were closed, ~ts. No queue was migrated. Run the "
        "compatibility check, then start the migration again.",
        [lists:join("; ", Parts)]
    ).

%% A queue's limit is the lower of its argument and its policy's, as both
%% classic and quorum queues apply them.
effective_length_limit(Key, Queue) ->
    Arg =
        case rabbit_misc:table_lookup(amqqueue:get_arguments(Queue), <<"x-", Key/binary>>) of
            {_, V} when is_integer(V) -> V;
            _ -> undefined
        end,
    Policy =
        case rabbit_policy:get(Key, Queue) of
            P when is_integer(P) -> P;
            _ -> undefined
        end,
    case {Arg, Policy} of
        {undefined, _} -> Policy;
        {_, undefined} -> Arg;
        _ -> min(Arg, Policy)
    end.

%% Whether the classic queue's limit is already the quorum queue's, or lower.
within_limit(undefined, _QuorumLimit) -> false;
within_limit(ClassicLimit, QuorumLimit) -> ClassicLimit =< QuorumLimit.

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
            check_shovel_plugin(),
            <<"rabbitmq_shovel plugin is enabled, and its shovel supervisor is running on every node">>
        ),
        khepri_disabled => validation_result(
            khepri_disabled, check_khepri_disabled(), <<"Khepri is disabled">>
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
            check_snapshot_permitted_on_all_nodes(),
            <<"Snapshots are permitted on every node">>
        ),
        cluster_partitions => validation_result(
            cluster_partitions,
            check_cluster_partitions(),
            <<"All cluster nodes are running, with no partitions">>
        )
    }.

%% @doc Every check a start runs, in the same order, as /check results.
%% ClusterResults comes from cluster_check_results/0.
-spec check_system_migration_readiness(rabbit_types:vhost(), map(), #{atom() => map()}) ->
    [map()].
check_system_migration_readiness(VHost, Opts, ClusterResults) ->
    VHostQueues = vhost_queues(VHost),
    check_system_migration_readiness(
        VHost, Opts, ClusterResults, queue_check_results(VHost, Opts, VHostQueues), VHostQueues
    ).

%% @doc The synchronization and suitability checks' results over VHostQueues,
%% from vhost_queues/1, which /check computes once and passes to
%% check_system_migration_readiness/5 and its per-queue results.
%% The third element is the queues the suitability check found not answering,
%% for the disk check (queue_suitability/3).
-spec queue_check_results(rabbit_types:vhost(), map(), [amqqueue:amqqueue()]) ->
    {
        ok | {error, {unsynchronized_queues, [#unsuitable_queue{}]}},
        ok | {error, {unsuitable_queues, map()}},
        [rabbit_types:r(queue)]
    }.
queue_check_results(VHost, Opts, VHostQueues) ->
    QueueNames = maps:get(queue_names, Opts, undefined),
    Synchronization = queue_synchronization(QueueNames, VHostQueues),
    {Suitability, TimedOut} = queue_suitability(VHost, Opts, VHostQueues),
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
    case rqm:migration_running() of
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
                message => format_validation_error({error, in_progress})
            }
    end.

%% A check result for a check whose failures format_validation_error/1 covers
validation_result(CheckType, Result, PassedMessage) when
    Result =:= ok; element(1, Result) =:= ok
->
    #{check_type => CheckType, status => passed, message => PassedMessage};
validation_result(CheckType, Error, _PassedMessage) ->
    #{check_type => CheckType, status => failed, message => format_validation_error(Error)}.

format_shovel_supervisor_node({Node, stopped}) ->
    rqm_util:unicode_format("~ts (stopped)", [atom_to_list(Node)]);
format_shovel_supervisor_node({Node, {rpc_error, _}}) ->
    rqm_util:unicode_format("~ts (no answer)", [atom_to_list(Node)]).

%% @doc A readable reason for a validation failure, shared by the start
%% endpoint's 400 and /check.
-spec format_validation_error({error, term()}) -> binary().
format_validation_error({error, shovel_plugin_not_enabled}) ->
    <<
        "rabbitmq_shovel plugin must be enabled for migration. "
        "Enable the plugin with: rabbitmq-plugins enable rabbitmq_shovel"
    >>;
format_validation_error({error, {shovel_supervisor_not_running, BadNodes}}) ->
    rqm_util:unicode_format(
        "The rabbitmq_shovel plugin's dynamic shovel supervisor is not running, or did not "
        "answer, on ~b node(s): ~ts. No shovel can start on a node where it is stopped, so "
        "every non-empty queue that node leads would fail to migrate. A known RabbitMQ 3.13 "
        "shovel supervisor crash leaves it stopped. On each node listed, restart the shovel "
        "plugin ('rabbitmq-plugins disable rabbitmq_shovel' followed by "
        "'rabbitmq-plugins enable rabbitmq_shovel', and enable rabbitmq_shovel_management "
        "again if it was enabled), or restart RabbitMQ on that node.",
        [length(BadNodes), lists:join(", ", [format_shovel_supervisor_node(B) || B <- BadNodes])]
    );
format_validation_error({error, khepri_enabled}) ->
    <<
        "khepri_db must be disabled for migration. "
        "Khepri is not compatible with classic queue migration."
    >>;
format_validation_error({error, {rollback_pending, Migrations}}) ->
    format_rollback_pending_error(Migrations);
format_validation_error({error, {orphaned_in_progress, Migrations}}) ->
    format_orphaned_in_progress_error(Migrations);
format_validation_error({error, {earlier_migration_work, Work}}) ->
    format_earlier_migration_work_error(Work);
format_validation_error({error, nodes_down}) ->
    <<"Some cluster nodes are down. Ensure all cluster nodes are running before migration.">>;
format_validation_error({error, nodes_not_booted}) ->
    <<"Some cluster nodes are not fully booted. Wait for all nodes to complete startup before migration.">>;
format_validation_error({error, partitions_detected}) ->
    <<"Cluster partitions detected. Resolve network partitions before migration.">>;
format_validation_error({error, {snapshot_not_permitted_on_nodes, Nodes}}) ->
    format_snapshot_not_permitted_error(Nodes);
format_validation_error({error, {data_volume_not_found_on_nodes, NotFound}}) ->
    format_data_volume_not_found_error(NotFound);
format_validation_error({error, {no_aws_credentials_on_nodes, Nodes}}) ->
    format_no_aws_credentials_error(Nodes);
format_validation_error({error, {plugin_not_ready_on_nodes, BadNodes}}) ->
    rqm_util:unicode_format(
        "The queue migration plugin cannot confirm it is ready on ~b node(s): ~ts. "
        "On each affected node, run 'rabbitmq-plugins disable rabbitmq_queue_migration' "
        "followed by 'rabbitmq-plugins enable rabbitmq_queue_migration'.",
        [length(BadNodes), lists:join(", ", [atom_to_list(N) || {N, _} <- BadNodes])]
    );
format_validation_error({error, {no_eligible_queues, #{total := 0}}}) ->
    <<"No mirrored classic queues found in this vhost. Only durable, non-exclusive classic queues with an HA policy can be migrated.">>;
format_validation_error({error, {no_eligible_queues, _}}) ->
    <<"All mirrored classic queues in this vhost are unsuitable for migration.">>;
format_validation_error({error, {no_matching_queues, _}}) ->
    <<"No queue in queue_names is a mirrored classic queue in this vhost.">>;
format_validation_error({error, {unsuitable_named_queues, #{not_found := []}}}) ->
    <<"Every queue in queue_names is unsuitable for migration.">>;
format_validation_error({error, {unsuitable_named_queues, _}}) ->
    <<
        "No queue in queue_names can be migrated: each is unsuitable "
        "or is not a mirrored classic queue in this vhost."
    >>;
format_validation_error({error, {too_many_queues, Details}}) ->
    format_too_many_queues_error(Details);
format_validation_error({error, relaxed_checks_disabled}) ->
    <<
        "quorum_queue.property_equivalence.relaxed_checks_on_redeclaration must be set to true. "
        "It lets applications keep declaring queues as classic after they become quorum queues."
    >>;
format_validation_error({error, alarms_active}) ->
    <<"Active alarms detected. Resolve memory or disk alarms before migration.">>;
format_validation_error({error, {memory_usage_too_high, Details}}) ->
    Nodes = maps:get(problematic_nodes, Details, []),
    rqm_util:unicode_format(
        "Memory usage exceeds ~p% on ~b node(s): ~ts. Reduce memory usage before migration.",
        [
            maps:get(max_allowed_percent, Details, 0),
            length(Nodes),
            lists:join(", ", [atom_to_list(N) || {N, _} <- Nodes])
        ]
    );
format_validation_error({error, {memory_usage_unknown, Details}}) ->
    Nodes = maps:get(nodes, Details, []),
    rqm_util:unicode_format(
        "Memory usage could not be read on ~b node(s): ~ts. Check that these nodes are responsive "
        "before migration.",
        [length(Nodes), lists:join(", ", [atom_to_list(N) || {N, _} <- Nodes])]
    );
format_validation_error({error, {insufficient_disk_space, #{reason := disk_space_unknown}}}) ->
    <<"Unable to determine free disk space on one or more cluster nodes.">>;
format_validation_error({error, {snapshot_in_progress, Details}}) ->
    rqm_util:unicode_format(
        "EBS snapshot ~ts is in progress for volume ~ts~ts (state: ~ts). "
        "Wait for it to complete before starting a migration.",
        [
            maps:get(snapshot_id, Details, "unknown"),
            maps:get(volume_id, Details, "unknown"),
            case Details of
                #{node := Node} -> [" on node ", atom_to_list(Node)];
                #{} -> ""
            end,
            maps:get(state, Details, "unknown")
        ]
    );
format_validation_error({error, {unsuitable_queues, Details}}) ->
    rqm_util:unicode_format(
        "Found ~b unsuitable queue(s). Run the compatibility check to see each queue's "
        "reasons, or start with skip_unsuitable_queues to skip them.",
        [unsuitable_queue_count(maps:get(problematic_queues, Details, []))]
    );
%% A start refused because a migration or another start holds the lock, in the start's 400 and
%% in /check (#280).
format_validation_error({error, in_progress}) ->
    <<
        "A migration is running, or another start is being checked. "
        "Wait for GET /api/queue-migration/status to report not_running "
        "before starting a migration."
    >>;
format_validation_error(
    {error, {insufficient_disk_space, #{reason := queue_size_unknown, queues := Queues} = Details}}
) ->
    TimeoutMs = maps:get(timeout_ms, Details, ?CHECK_CALL_TIMEOUT_MS),
    TimedOut = [Name || {Name, timeout} <- Queues],
    Unreachable = [Name || {Name, unreachable} <- Queues],
    Parts =
        [
            rqm_util:unicode_format(
                "~b queue(s) did not report their size within ~b seconds: ~ts",
                [length(TimedOut), TimeoutMs div 1000, format_capped_queue_list(TimedOut)]
            )
         || TimedOut =/= []
        ] ++
            [
                rqm_util:unicode_format(
                    "~b queue(s) could not be asked for their size, because their process "
                    "or node is gone: ~ts",
                    [length(Unreachable), format_capped_queue_list(Unreachable)]
                )
             || Unreachable =/= []
            ],
    rqm_util:unicode_format(
        "The disk space needed cannot be estimated. ~ts. Check that these queues are "
        "responsive before migration.",
        [lists:join("; ", Parts)]
    );
format_validation_error({error, {insufficient_disk_space, Details}}) ->
    format_disk_space_error({insufficient_disk_space, Details});
format_validation_error({error, {queue_leaders_imbalanced, Details}}) ->
    format_leader_balance_error({imbalanced, Details});
%% The start's form, which names the queues in its own field.
format_validation_error({error, {unsynchronized_queues, QueueNames}}) ->
    rqm_util:unicode_format(
        "~b queue(s) have mirrors that are not synchronized. Wait for them to "
        "synchronize, synchronize them with 'rabbitmqctl sync_queue', "
        "or start with skip_unsuitable_queues to skip them.",
        [length(QueueNames)]
    );
format_validation_error({error, {migration_exists, _}}) ->
    <<"Another migration already has this start's migration ID. Start the migration again.">>;
format_validation_error({error, {not_started, _}}) ->
    <<"The migration failed before it started. See the broker logs, then start the migration again.">>;
%% Errors without a clause above keep this text.
format_validation_error({error, Other}) ->
    rqm_util:unicode_format("Migration validation failed: ~p", [Other]).

%% Names each rollback_pending migration by vhost, start time and id, so a
%% record left from before an upgrade can be told from a fresh failure. A
%% restore is suggested only for a migration that recorded snapshots, whatever
%% the snapshot mode is now.
format_rollback_pending_error(Migrations) ->
    Names = migration_names(Migrations),
    AnySnapshots = lists:any(fun({_, _, HasSnapshots}) -> HasSnapshots end, Migrations),
    rqm_util:unicode_format(
        "~b earlier migration(s) are rollback_pending: ~ts. Before starting another migration, "
        "mark each one rollback_skipped to keep the cluster as it is~ts.",
        [length(Migrations), Names, rollback_pending_restore_advice(AnySnapshots)]
    ).

%% A migration left unfinished whose coordinator is gone, for example after
%% a node crash (#246). The other nodes may still be migrating the queues
%% they were given, so the message does not say that nothing runs.
format_orphaned_in_progress_error(Migrations) ->
    AnySnapshots = lists:any(fun({_, _, HasSnapshots}) -> HasSnapshots end, Migrations),
    rqm_util:unicode_format(
        "~b earlier migration(s) did not finish, because their coordinator stopped: ~ts. "
        "Other nodes may still be migrating the queues they were given. Before starting "
        "another migration, mark each one rollback_skipped to keep the cluster as it is~ts. "
        "A cluster just restored from a migration's snapshots comes back with that "
        "migration's record unfinished: mark it rollback_completed. "
        "See Coordinator Stopped in the plugin's troubleshooting guide for what to check "
        "after marking it.",
        [
            length(Migrations),
            migration_names(Migrations),
            orphaned_restore_advice(AnySnapshots)
        ]
    ).

%% Work a lost coordinator left, after its migration was marked (#293).
format_earlier_migration_work_error(#{nodes := Nodes, shovels := Shovels}) ->
    Parts =
        [
            rqm_util:unicode_format(
                "migration tasks are still running, or did not answer, on ~ts", [
                    lists:join(", ", [atom_to_list(N) || N <- Nodes])
                ]
            )
         || Nodes =/= []
        ] ++
            [
                rqm_util:unicode_format("migration shovels are left: ~ts", [
                    lists:join(", ", [
                        io_lib:format("~ts in vhost ~ts", [Name, VHost])
                     || {VHost, Name} <- Shovels
                    ])
                ])
             || Shovels =/= []
            ],
    rqm_util:unicode_format(
        "Work from an earlier migration whose coordinator stopped is still going on: ~ts. "
        "Before starting another migration, wait for its queues' statuses to stop changing, "
        "and delete the migration shovels left for its queues. See Coordinator Stopped in "
        "the plugin's troubleshooting guide.",
        [lists:join("; ", Parts)]
    ).

migration_names(Migrations) ->
    lists:join(
        "; ",
        [
            [
                rqm_util:format_display_id(Id, VHost),
                " (id ",
                rqm_util:format_migration_id(Id),
                snapshots_note(HasSnapshots),
                ")"
            ]
         || {Id, VHost, HasSnapshots} <- Migrations
        ]
    ).

snapshots_note(true) -> "";
snapshots_note(false) -> ", no snapshots".

rollback_pending_restore_advice(false) ->
    "";
rollback_pending_restore_advice(true) ->
    ", or, for one with snapshots and only if no migration has completed since it failed, "
    "restore the cluster from its snapshots and mark it rollback_completed. Restoring from a "
    "migration's snapshots undoes every later migration".

%% As rollback_pending_restore_advice/1, for a migration that stopped rather
%% than failed (#294).
orphaned_restore_advice(false) ->
    "";
orphaned_restore_advice(true) ->
    ", or, for one with snapshots and only if no migration has completed since it stopped, "
    "restore the cluster from its snapshots and mark it rollback_completed. Restoring from a "
    "migration's snapshots undoes every later migration".

%% Helper functions to convert check results to standardized format
check_relaxed_checks_result() ->
    Result =
        case check_relaxed_checks_setting() of
            {ok, enabled} = Enabled -> Enabled;
            {error, disabled} -> {error, relaxed_checks_disabled}
        end,
    validation_result(relaxed_checks_setting, Result, <<"Relaxed checks setting is enabled">>).

check_leader_balance_result(QueueNames, VHostQueues) ->
    case leader_balance(QueueNames, rqm_config:max_imbalance_ratio(), VHostQueues) of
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
                message => format_validation_error(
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

%% The outcome of check_eligible_queue_count/2 over VHostQueues; a start runs
%% this check, through check_eligible_queue_count/1, last before the EBS
%% snapshot checks: at least one queue to migrate, and no more than
%% max_queues_for_migration.
check_queue_count_result(VHost, Opts, Skipped, VHostQueues) ->
    MigrationOpts = #migration_opts{
        vhost = VHost,
        mode = validation_only,
        skip_unsuitable_queues = maps:get(skip_unsuitable_queues, Opts, false),
        unsuitable_queues = Skipped,
        queue_names = maps:get(queue_names, Opts, undefined),
        batch_size = maps:get(batch_size, Opts, all)
    },
    case check_eligible_queue_count(MigrationOpts, VHostQueues) of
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
                message => format_validation_error(Error)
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

%% @doc A readable reason for a too_many_queues error.
-spec format_too_many_queues_error(map()) -> binary().
format_too_many_queues_error(#{queue_count := QueueCount, max_queues := MaxQueues}) ->
    rqm_util:unicode_format(
        "This migration would move ~p queues, more than the limit of ~p "
        "(max_queues_for_migration). Use batch_size or queue_names to migrate "
        "fewer queues per run.",
        [QueueCount, MaxQueues]
    ).

check_disk_space_result(VHost, QueueNames, Skipped, VHostQueues, TimedOut) ->
    case check_disk_space(VHost, QueueNames, Skipped, VHostQueues, TimedOut) of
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
                message => format_validation_error(Error)
            };
        {error, {insufficient_disk_space, Details}} = Error ->
            #{
                check_type => disk_space,
                status => failed,
                message => format_validation_error(Error),
                required_free_mb => maps:get(required_free_mb, Details, 0),
                available_for_migration_mb => maps:get(available_for_migration_mb, Details, 0)
            }
    end.

check_snapshot_not_in_progress_result() ->
    validation_result(
        snapshot_not_in_progress,
        check_snapshot_not_in_progress(),
        <<"No EBS snapshots in progress">>
    ).

check_active_alarms_result() ->
    validation_result(active_alarms, check_active_alarms(), <<"No active alarms">>).

check_memory_usage_result() ->
    validation_result(
        memory_usage, check_memory_usage(), <<"Memory usage is within acceptable limits">>
    ).

%% User-friendly error message formatters with specific details
format_leader_balance_error({imbalanced, Details}) ->
    % Extract specific imbalance details
    case Details of
        #{
            min_queues_per_node := MinQueues,
            max_queues_per_node := MaxQueues,
            imbalance_ratio := ImbalanceRatio,
            max_allowed_ratio := MaxAllowedRatio,
            node_count := NodeCount
        } ->
            rqm_util:unicode_format(
                "Queue leaders are not balanced across ~tp cluster nodes (min: ~tp queues, max: ~tp queues per node, ratio: ~.2f, threshold: ~.2f). Rebalance queue leaders before migration to ensure optimal performance.",
                [NodeCount, MinQueues, MaxQueues, ImbalanceRatio, MaxAllowedRatio]
            );
        _ ->
            rqm_util:unicode_format(
                "Queue leaders are not balanced across cluster nodes. Rebalance queue leaders before migration to ensure optimal performance.",
                []
            )
    end.

format_queue_list(Resources) ->
    lists:join(", ", [rabbit_misc:rs(R) || R <- Resources]).

%% As format_queue_list/1, naming at most ?MAX_LISTED_QUEUES queues and
%% counting the rest, so that a refusal stays readable for many queues (#317).
format_capped_queue_list(Resources) when length(Resources) =< ?MAX_LISTED_QUEUES ->
    format_queue_list(Resources);
format_capped_queue_list(Resources) ->
    {Listed, Rest} = lists:split(?MAX_LISTED_QUEUES, Resources),
    [format_queue_list(Listed), rqm_util:unicode_format(" and ~b more", [length(Rest)])].

format_disk_space_error({insufficient_disk_space, Details}) ->
    % Extract specific disk space details from the error map
    RequiredMB = maps:get(required_free_mb, Details, 0),
    AvailableMB = maps:get(available_for_migration_mb, Details, 0),
    rqm_util:unicode_format(
        "Insufficient disk space for migration. Required: ~pMB, Available: ~pMB. "
        "Free up disk space before migration.",
        [RequiredMB, AvailableMB]
    ).

%% @doc Count the distinct queues in a list of unsuitable_queue records. A queue
%% has one record per issue.
-spec unsuitable_queue_count([#unsuitable_queue{}]) -> non_neg_integer().
unsuitable_queue_count(UnsuitableQueues) ->
    length(lists:usort([R#unsuitable_queue.resource || R <- UnsuitableQueues])).
