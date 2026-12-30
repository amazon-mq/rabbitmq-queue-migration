%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

-module(rqm_checks).

-export([
    check_system_migration_readiness/2,
    check_system_migration_readiness/3,
    check_system_migration_readiness/5,
    queue_check_results/3,
    cluster_check_results/0,
    cluster_check_results/1,
    check_ok/1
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

-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").
-include_lib("rabbit/include/amqqueue.hrl").

%% @doc Run all system-level migration readiness checks
%% Returns list of all check results (both passed and failed)
-spec check_system_migration_readiness(rabbit_types:vhost(), map()) -> [map()].
check_system_migration_readiness(VHost, Opts) ->
    check_system_migration_readiness(VHost, Opts, cluster_check_results(Opts)).

%% @doc Whether a check result lets a start go on: it passed, or does not
%% apply to the start's mode.
-spec check_ok(map()) -> boolean().
check_ok(#{status := Status}) ->
    Status =:= passed orelse Status =:= not_applicable.

%% @doc The results of the checks that do not depend on the vhost, keyed by
%% check type. Some call every node, or EC2, so a check of every vhost runs
%% them once.
-spec cluster_check_results() -> #{atom() => map()}.
cluster_check_results() ->
    cluster_check_results(#{}).

%% An unsafe migration takes no snapshots, so the snapshot checks do not
%% apply to it, and are not run (#561).
-spec cluster_check_results(map()) -> #{atom() => map()}.
cluster_check_results(Opts) ->
    maps:merge(common_cluster_check_results(), snapshot_check_results(maps:get(mode, Opts, safe))).

snapshot_check_results(safe) ->
    #{
        snapshot_not_in_progress => check_snapshot_not_in_progress_result(),
        snapshot_permitted => validation_result(
            snapshot_permitted,
            rqm_checks_cluster:check_snapshot_permitted_on_all_nodes(),
            <<"Snapshots are permitted on every node">>
        )
    };
snapshot_check_results(unsafe) ->
    #{
        snapshot_not_in_progress => not_applicable(snapshot_not_in_progress),
        snapshot_permitted => not_applicable(snapshot_permitted)
    }.

not_applicable(CheckType) ->
    #{
        check_type => CheckType,
        status => not_applicable,
        message => <<"Not applicable: an unsafe migration takes no snapshots">>
    }.

common_cluster_check_results() ->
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
            rqm_checks_unresolved:check_no_rollback_pending(),
            <<"No earlier migration is waiting for a rollback">>
        ),
        relaxed_checks_setting => check_relaxed_checks_result(),
        active_alarms => check_active_alarms_result(),
        memory_usage => check_memory_usage_result(),
        plugin_ready_on_all_nodes => validation_result(
            plugin_ready_on_all_nodes,
            rqm_checks_plugin:check_plugin_ready_on_all_nodes(),
            <<"The queue migration plugin is ready on every node">>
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
            QueueNames = rqm_util:capped_queue_list([
                R#unsuitable_queue.resource
             || R <- UnsuitableRecords
            ]),
            Message = rqm_util:unicode_format(
                "Unsynchronized queues: ~ts. Wait for all mirrors to synchronize before "
                "migration, or synchronize them with 'rabbitmqctl sync_queue'.",
                [QueueNames]
            ),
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
