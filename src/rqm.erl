%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

-module(rqm).

-include("rqm.hrl").

-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit/include/amqqueue.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").

%% A status read takes the migration lock for a moment, so a start retries
%% briefly before deciding that a migration holds it; global backs off for up
%% to a quarter, half and one second.
-define(START_LOCK_RETRIES, 3).
%% The migration lock's requester id for status reads.
-define(STATUS_LOCK_ID, {?MODULE, status}).
%% Shovel completion stability check iterations
-define(SHOVEL_STABILITY_ITERATIONS, 15).
%% Long enough for rabbitmq_shovel to stop a shovel while other shovels hold
%% its global lock.
-ifdef(TEST).
-define(CLEAR_SHOVELS_TIMEOUT_MS, 1000).
-else.
-define(CLEAR_SHOVELS_TIMEOUT_MS, 600000).
-endif.
%% Long enough for rabbitmq_aws to make and retry a DeleteSnapshot request.
-define(PREPARATION_CLEANUP_TIMEOUT_MS, 60000).
%% How long, after a node fails preparation, to wait for the others to finish
%% theirs so that their snapshots can be cleaned up. A tar snapshot is slow.
-define(PREPARATION_CLEANUP_WAIT_MS, 600000).
%% How much longer than a late resume's own erpc timeout the cleanup waits for
%% it, so that the timeout, and the error it logs, come first.
-define(LATE_RESUME_MARGIN_MS, 5000).
%% After a run, how long to wait for every node to restore its listeners
%% (#234). A node that does not restore them in time has them
%% resumed by its listener guard.
-ifdef(TEST).
-define(RESTORE_WAIT_MS, 1000).
-else.
-define(RESTORE_WAIT_MS, 300000).
-endif.
%% How long a classic queue is given to answer before its work starts: its
%% message count before its child starts, and its size for batch ordering. A
%% queue that stops answering after the checks would otherwise block its
%% worker, or its node's dispatch, forever (#268). Once the child runs, its
%% reads are bounded by the worker's own timeout instead.
-ifdef(TEST).
-define(QUEUE_INFO_TIMEOUT_MS, 500).
-else.
-define(QUEUE_INFO_TIMEOUT_MS, ?THIRTY_SECONDS_MS).
-endif.
-ifdef(TEST).
-define(PREPARATION_DISPATCH_TIMEOUT_MS, 1000).
-else.
-define(PREPARATION_DISPATCH_TIMEOUT_MS, ?THIRTY_SECONDS_MS).
-endif.

-export([
    start/1,
    validate_migration/1,
    validate_and_start/1,
    status/0,
    get_rollback_pending_migration_json/0,
    migration_running/0,
    mark_rollback_completed/1,
    end_rollback/2,
    start_migration_preparation_on_node/3,
    start_post_migration_restore_on_node/3,
    start_migration_on_node/5,
    clean_up_preparation_snapshot/1,
    resume_preparation_listeners/1
]).

%% Exported for testing
-ifdef(TEST).
-export([
    declare_quorum_queue/2,
    start_post_migration_restore_on_each_node/5,
    message_ttl_opts/1,
    format_migration_error/2,
    start_with_lock/3,
    compute_node_allocations/2,
    collect_preparation_results/3,
    dispatch_migration_preparation/5,
    prepare_node_connections/2,
    clean_up_preparation_snapshots/1,
    do_migration/3,
    sort_and_limit_queues/3,
    wait_for_migration/4,
    stop_child/3,
    run_validated_migration/4,
    wait_for_shovel_completion/7,
    maybe_set_default_queue_type/3,
    get_queue_migrate_lock/1,
    start_node_watch/2,
    pre_migration_preparation/4,
    spawn_dispatch/3,
    stop_node_watch/1,
    collect_remaining_preparation/7,
    restore_connection_listeners/1,
    wait_for_total_queue_count/2,
    wait_for_per_queue_migration_results/2,
    mark_lost_node_queues/3,
    fail_lost_node/5,
    collect_restore_results/4,
    end_migration_on_nodes/2,
    kept_ebs_snapshot_ids/1,
    completed_after_budget/3,
    node_snapshot/1,
    extract_snapshots_from_preparation_state/1,
    handle_migration_result/3,
    copy_bindings/3,
    delete_source_queue/2
]).
-endif.

%% Public API

%% @doc Validate, then run the migration in the calling process. Like
%% validate_and_start/1, it takes the migration lock before its checks and
%% holds it until the migration ends, so that no other migration can run in
%% between and make the checks stale (#245).
start(OptsMap) when is_map(OptsMap) ->
    case get_queue_migrate_lock([node() | nodes()]) of
        false ->
            ?LOG_WARNING("rqm: already in progress."),
            {error, in_progress};
        {true, LockId} ->
            try
                validate_and_run(LockId, OptsMap)
            after
                global:del_lock(LockId)
            end
    end.

%% The migration takes the lock again under the same requester id, which
%% start/1 already holds.
validate_and_run(LockId, OptsMap) ->
    try
        %% start/1 holds the lock through the checks, as a validated start
        %% does, so a record left in_progress is not a running migration.
        Opts0 = build_migration_opts(migration, OptsMap),
        Opts1 = Opts0#migration_opts{lock_held = true},
        case pre_migration_validation(shovel_plugin, Opts1) of
            {ok, Nodes, ValidatedOpts} -> run_migration(LockId, Nodes, ValidatedOpts);
            {error, _} = Error -> Error
        end
    catch
        Class:Reason:Stack ->
            log_start_exception(Class, Reason, Stack),
            {error, {exception, Class, Reason}}
    end.

%% @doc Validate migration prerequisites without starting the migration
%% This function runs all validation checks synchronously and returns
%% ok if validation passes, or {error, Reason} if validation fails.
validate_migration(OptsMap) when is_map(OptsMap) ->
    Opts = build_migration_opts(validation_only, OptsMap),
    case pre_migration_validation(shovel_plugin, Opts) of
        {ok, _Nodes, _Opts} -> ok;
        {error, _} = Error -> Error
    end.

%% @doc Refuse a start while a migration is running, otherwise validate once
%% and start the migration in the background with the validated options. The
%% start holds the migration lock from before its checks until the migration
%% holds it, so no other migration can run in between and make the checks
%% stale. The returned id is the migration's, and its record exists by the
%% time it is returned: if the migration cannot take the lock after all, a
%% failed migration is recorded under it, so its status can be read.
-spec validate_and_start(map()) -> {ok, term()} | {error, term()}.
validate_and_start(OptsMap) when is_map(OptsMap) ->
    LockId = {?MODULE, make_ref()},
    case global:set_lock(LockId, [node() | nodes()], ?START_LOCK_RETRIES) of
        false ->
            ?LOG_WARNING("rqm: already in progress."),
            {error, in_progress};
        true ->
            try
                validate_and_hand_off(LockId, OptsMap)
            after
                global:del_lock(LockId)
            end
    end.

validate_and_hand_off(LockId, OptsMap) ->
    Opts0 = build_migration_opts(migration, OptsMap),
    Opts1 = Opts0#migration_opts{lock_held = true},
    case pre_migration_validation(shovel_plugin, Opts1) of
        {ok, Nodes, ValidatedOpts} ->
            MigrationId = rqm_util:generate_migration_id(),
            StartOpts = ValidatedOpts#migration_opts{migration_id = MigrationId},
            Self = self(),
            Ref = make_ref(),
            {Pid, MRef} = spawn_monitor(fun() ->
                run_validated_migration(LockId, Nodes, StartOpts, fun(Started) ->
                    Self ! {Ref, Started},
                    ok
                end)
            end),
            %% Keep this start's hold on the lock until the migration has its
            %% own, so that the lock is never free in between. A migration
            %% that ends without letting the start go failed before it had a
            %% record, so its id would never have a status (#242).
            Result =
                receive
                    {Ref, ok} ->
                        {ok, MigrationId};
                    {Ref, {error, _} = Error} ->
                        Error;
                    {'DOWN', MRef, process, Pid, _} ->
                        ?LOG_ERROR("rqm: migration ~s did not start", [
                            format_migration_id(MigrationId)
                        ]),
                        {error, {not_started, MigrationId}}
                end,
            erlang:demonitor(MRef, [flush]),
            Result;
        {error, _} = Error ->
            Error
    end.

%% Answers from migration_running/0, so that every caller that asks whether
%% a migration is running gets the same answer (#366).
status() ->
    case migration_running() of
        false ->
            {ok, not_running};
        true ->
            {ok, in_progress}
    end.

%% Whether a migration is running, or a start is being checked, as a start
%% would find it: the lock is tried with the start's retries, so that a
%% moment's hold by rqm:start/1 does not count. Every probe uses the same
%% requester id, so probes that overlap share the lock rather than seeing
%% each other as a migration. A start's or a migration's hold still makes
%% them fail.
-spec migration_running() -> boolean().
migration_running() ->
    Id = ?STATUS_LOCK_ID,
    try
        not global:set_lock(Id, [node() | nodes()], ?START_LOCK_RETRIES)
    after
        global:del_lock(Id)
    end.

%% Private API

build_migration_opts(Mode, OptsMap) ->
    VHost = maps:get(vhost, OptsMap, <<"/">>),
    SkipUnsuitableQueues = maps:get(skip_unsuitable_queues, OptsMap, false),
    BatchSize = maps:get(batch_size, OptsMap, all),
    BatchOrder = maps:get(batch_order, OptsMap, smallest_first),
    QueueNames = maps:get(queue_names, OptsMap, undefined),
    MigrationId = maps:get(migration_id, OptsMap, undefined),
    SetDefaultQueueType = maps:get(set_default_queue_type, OptsMap, undefined),
    {AllowMessageTtl, Tolerance} = message_ttl_opts(OptsMap),
    #migration_opts{
        vhost = VHost,
        mode = Mode,
        skip_unsuitable_queues = SkipUnsuitableQueues,
        batch_size = BatchSize,
        batch_order = BatchOrder,
        queue_names = QueueNames,
        migration_id = MigrationId,
        tolerance = Tolerance,
        allow_message_ttl = AllowMessageTtl,
        set_default_queue_type = SetDefaultQueueType
    }.

%% Resolve the coupled `allow_message_ttl` and `tolerance` options together,
%% since the former determines the latter.
%%
%% Opting in to migrating message-TTL queues means accepting that any or all
%% messages in those queues may expire during migration. In that case force the
%% tolerance to 100% (both directions) so verification never fails on the
%% resulting count difference, overriding any explicit tolerance the caller
%% passed. Note this is migration-wide: it relaxes count verification for every
%% queue in the run, not only the message-TTL queues.
%%
%% Otherwise use the caller-supplied tolerance, or undefined to fall back to the
%% configured defaults.
-spec message_ttl_opts(map()) -> {boolean(), float() | undefined}.
message_ttl_opts(OptsMap) ->
    message_ttl_opts(maps:get(allow_message_ttl, OptsMap, false), OptsMap).

message_ttl_opts(true, _OptsMap) ->
    {true, ?MAX_TOLERANCE_PERCENT};
message_ttl_opts(false, OptsMap) ->
    {false, maps:get(tolerance, OptsMap, undefined)}.

pre_migration_validation(shovel_plugin, Opts) ->
    handle_check_shovel_plugin(rqm_checks:check_shovel_plugin(), Opts);
pre_migration_validation(khepri_disabled, Opts) ->
    handle_check_khepri_disabled(rqm_checks:check_khepri_disabled(), Opts);
pre_migration_validation(no_rollback_pending, #migration_opts{lock_held = LockHeld} = Opts) ->
    handle_check_no_rollback_pending(rqm_checks:check_no_rollback_pending(LockHeld), Opts);
pre_migration_validation(relaxed_checks_setting, Opts) ->
    handle_check_relaxed_checks_setting(rqm_checks:check_relaxed_checks_setting(), Opts);
pre_migration_validation(
    balanced_queue_leaders, #migration_opts{vhost = VHost, queue_names = QueueNames} = Opts
) ->
    handle_check_leader_balance(rqm_checks:check_leader_balance(VHost, QueueNames), Opts);
pre_migration_validation(
    queue_synchronization, #migration_opts{vhost = VHost, queue_names = QueueNames} = Opts
) ->
    handle_check_queue_synchronization(
        rqm_checks:check_queue_synchronization(VHost, QueueNames), Opts
    );
pre_migration_validation(
    queue_suitability,
    #migration_opts{
        vhost = VHost, allow_message_ttl = AllowMessageTtl, queue_names = QueueNames
    } = Opts
) ->
    {Suitability, TimedOut} = rqm_checks:queue_suitability(
        VHost,
        #{allow_message_ttl => AllowMessageTtl, queue_names => QueueNames},
        rqm_checks:vhost_queues(VHost)
    ),
    handle_check_queue_suitability(Suitability, Opts#migration_opts{timed_out_queues = TimedOut});
pre_migration_validation(
    disk_space,
    #migration_opts{
        vhost = VHost,
        queue_names = QueueNames,
        unsuitable_queues = UnsuitableQueues,
        timed_out_queues = TimedOut
    } = Opts
) ->
    handle_check_disk_space(
        rqm_checks:check_disk_space(
            VHost, QueueNames, UnsuitableQueues, rqm_checks:vhost_queues(VHost), TimedOut
        ),
        Opts
    );
pre_migration_validation(active_alarms, Opts) ->
    handle_check_active_alarms(rqm_checks:check_active_alarms(), Opts);
pre_migration_validation(memory_usage, Opts) ->
    handle_check_memory_usage(rqm_checks:check_memory_usage(), Opts);
pre_migration_validation(plugin_ready_on_all_nodes, Opts) ->
    handle_check_plugin_ready_on_all_nodes(
        rqm_checks:check_plugin_ready_on_all_nodes(), Opts
    );
pre_migration_validation(cluster_partitions, Opts) ->
    handle_check_cluster_partitions(rqm_checks:check_cluster_partitions(), Opts).

handle_check_shovel_plugin(ok, Opts) ->
    pre_migration_validation(khepri_disabled, Opts);
handle_check_shovel_plugin({error, shovel_plugin_not_enabled}, _Opts) ->
    ?LOG_ERROR(
        "rqm: rabbitmq_shovel plugin must be enabled for migration. "
        "Enable the plugin with: rabbitmq-plugins enable rabbitmq_shovel"
    ),
    {error, shovel_plugin_not_enabled};
handle_check_shovel_plugin({error, {shovel_supervisor_not_running, _}} = Error, _Opts) ->
    ?LOG_ERROR("rqm: ~ts", [rqm_checks:format_validation_error(Error)]),
    Error.

handle_check_khepri_disabled(ok, Opts) ->
    pre_migration_validation(no_rollback_pending, Opts);
handle_check_khepri_disabled({error, khepri_enabled}, _Opts) ->
    ?LOG_ERROR(
        "rqm: khepri_db must be disabled for migration. "
        "Khepri is not compatible with classic queue migration."
    ),
    {error, khepri_enabled}.

handle_check_no_rollback_pending(ok, Opts) ->
    pre_migration_validation(relaxed_checks_setting, Opts);
handle_check_no_rollback_pending({error, {Unresolved, _}} = Error, _Opts) when
    Unresolved =:= rollback_pending;
    Unresolved =:= orphaned_in_progress;
    Unresolved =:= earlier_migration_work
->
    ?LOG_ERROR("rqm: ~ts", [rqm_checks:format_validation_error(Error)]),
    Error;
handle_check_no_rollback_pending({error, {plugin_not_ready_on_nodes, _}} = Error, Opts) ->
    handle_check_plugin_ready_on_all_nodes(Error, Opts).

handle_check_relaxed_checks_setting({ok, enabled}, Opts) ->
    pre_migration_validation(balanced_queue_leaders, Opts);
handle_check_relaxed_checks_setting({error, disabled}, _Opts) ->
    Error = {error, relaxed_checks_disabled},
    ?LOG_ERROR("rqm: ~ts", [rqm_checks:format_validation_error(Error)]),
    Error.

handle_check_leader_balance({ok, balanced}, Opts) ->
    pre_migration_validation(queue_synchronization, Opts);
handle_check_leader_balance({error, {imbalanced, Details}}, _Opts) ->
    Error = {error, {queue_leaders_imbalanced, Details}},
    ?LOG_ERROR("rqm: stopping migration: ~ts", [rqm_checks:format_validation_error(Error)]),
    Error.

handle_check_queue_synchronization(ok, Opts) ->
    pre_migration_validation(queue_suitability, Opts);
handle_check_queue_synchronization(
    {error, {unsynchronized_queues, UnsuitableQueues}},
    #migration_opts{skip_unsuitable_queues = true} = Opts
) ->
    ?LOG_INFO(
        "rqm: found ~p unsynchronized queue(s), will skip during migration",
        [length(UnsuitableQueues)]
    ),
    UpdatedOpts = opts_add_unsuitable_queues(UnsuitableQueues, Opts),
    pre_migration_validation(queue_suitability, UpdatedOpts);
handle_check_queue_synchronization({error, {unsynchronized_queues, UnsuitableQueues}}, _Opts) ->
    ?LOG_ERROR(
        "rqm: stopping migration due to unsynchronized queues: ~ts. "
        "Wait for all mirrors to synchronize before migration.",
        [lists:join(", ", [rabbit_misc:rs(R#unsuitable_queue.resource) || R <- UnsuitableQueues])]
    ),
    {error,
        {unsynchronized_queues, [
            (R#unsuitable_queue.resource)#resource.name
         || R <- UnsuitableQueues
        ]}}.

handle_check_queue_suitability(ok, Opts) ->
    pre_migration_validation(disk_space, Opts);
handle_check_queue_suitability(
    {error, {unsuitable_queues, Details}},
    #migration_opts{skip_unsuitable_queues = true} = Opts
) ->
    ProblematicQueues = maps:get(problematic_queues, Details, []),
    ?LOG_INFO(
        "rqm: found ~p unsuitable queue(s), will skip during migration",
        [rqm_checks:unsuitable_queue_count(ProblematicQueues)]
    ),
    UpdatedOpts = opts_add_unsuitable_queues(ProblematicQueues, Opts),
    pre_migration_validation(disk_space, UpdatedOpts);
handle_check_queue_suitability({error, {unsuitable_queues, _}} = Error, _Opts) ->
    ?LOG_ERROR(
        "rqm: stopping migration due to unsuitable queues. ~ts",
        [rqm_checks:format_validation_error(Error)]
    ),
    Error.

handle_check_disk_space({ok, sufficient}, Opts) ->
    pre_migration_validation(active_alarms, Opts);
handle_check_disk_space(
    {error, {insufficient_disk_space, #{reason := Reason}}} = Error, _Opts
) when Reason =:= disk_space_unknown; Reason =:= queue_size_unknown ->
    ?LOG_ERROR("rqm: stopping migration: ~ts", [rqm_checks:format_validation_error(Error)]),
    Error;
handle_check_disk_space({error, {insufficient_disk_space, _}} = Error, _Opts) ->
    ?LOG_ERROR("rqm: stopping migration: ~ts", [rqm_checks:format_validation_error(Error)]),
    Error.

handle_check_active_alarms(ok, Opts) ->
    pre_migration_validation(memory_usage, Opts);
handle_check_active_alarms({error, alarms_active}, _Opts) ->
    ?LOG_ERROR("rqm: active alarms detected. Clear all alarms before migration."),
    {error, alarms_active}.

handle_check_memory_usage({ok, sufficient}, Opts) ->
    pre_migration_validation(plugin_ready_on_all_nodes, Opts);
handle_check_memory_usage({error, {memory_usage_too_high, Details}}, _Opts) ->
    MaxPercent = maps:get(max_allowed_percent, Details),
    ProblematicNodes = maps:get(problematic_nodes, Details),
    NodeCount = length(ProblematicNodes),
    ?LOG_ERROR(
        "rqm: ~p nodes have memory usage above ~p% threshold. "
        "Reduce memory usage before migration.",
        [NodeCount, MaxPercent]
    ),
    {error, {memory_usage_too_high, Details}};
handle_check_memory_usage({error, {memory_usage_unknown, _}} = Error, _Opts) ->
    ?LOG_ERROR("rqm: stopping migration: ~ts", [rqm_checks:format_validation_error(Error)]),
    Error.

handle_check_plugin_ready_on_all_nodes(ok, Opts) ->
    pre_migration_validation(cluster_partitions, Opts);
handle_check_plugin_ready_on_all_nodes(
    {error, {plugin_not_ready_on_nodes, BadNodes}}, _Opts
) ->
    NodeCount = length(BadNodes),
    ?LOG_ERROR(
        "rqm: ~p node(s) cannot confirm queue-migration plugin readiness: ~tp. "
        "On each affected node, recover with: "
        "'rabbitmq-plugins disable rabbitmq_queue_migration' followed by "
        "'rabbitmq-plugins enable rabbitmq_queue_migration'.",
        [NodeCount, BadNodes]
    ),
    {error, {plugin_not_ready_on_nodes, BadNodes}}.

%% This check and the dry run after it send EC2 requests from every node,
%% which count against the account's request rates, so they run only for a
%% start that every other step accepts (#124, #235).
handle_check_snapshot_not_in_progress(ok, Nodes, Opts) ->
    handle_check_snapshot_permitted(
        rqm_checks:check_snapshot_permitted_on_all_nodes(), Nodes, Opts
    );
handle_check_snapshot_not_in_progress(
    {error, {snapshot_in_progress, Details}}, _Nodes, _Opts
) ->
    VolumeId = maps:get(volume_id, Details, "unknown"),
    SnapshotId = maps:get(snapshot_id, Details, "unknown"),
    ?LOG_ERROR(
        "rqm: snapshot ~s is already in progress for volume ~s on node ~tp. "
        "Wait for the snapshot to complete before starting a new migration.",
        [SnapshotId, VolumeId, maps:get(node, Details, unknown)]
    ),
    {error, {snapshot_in_progress, Details}}.

handle_check_snapshot_permitted(ok, _Nodes, Opts) ->
    handle_recheck_cluster_partitions(rqm_checks:check_cluster_partitions(), Opts);
handle_check_snapshot_permitted(
    {error, {snapshot_not_permitted_on_nodes, RefusedNodes}} = Error, _Nodes, _Opts
) ->
    ?LOG_ERROR("rqm: ~ts", [rqm_checks:format_snapshot_not_permitted_error(RefusedNodes)]),
    Error;
handle_check_snapshot_permitted(
    {error, {no_aws_credentials_on_nodes, CredentialsNodes}} = Error, _Nodes, _Opts
) ->
    ?LOG_ERROR("rqm: ~ts", [rqm_checks:format_no_aws_credentials_error(CredentialsNodes)]),
    Error;
handle_check_snapshot_permitted(
    {error, {data_volume_not_found_on_nodes, NotFound}} = Error, _Nodes, _Opts
) ->
    ?LOG_ERROR("rqm: ~ts", [rqm_checks:format_data_volume_not_found_error(NotFound)]),
    Error.

%% The snapshot checks can take up to 30 seconds each, and pass a node they
%% cannot reach, so check again that every node is still up: the migration
%% needs each node it is given.
handle_recheck_cluster_partitions({ok, Nodes}, Opts) ->
    handle_recheck_plugin_ready(rqm_checks:check_plugin_ready_on_all_nodes(), Nodes, Opts);
handle_recheck_cluster_partitions({error, _} = Error, Opts) ->
    handle_check_cluster_partitions(Error, Opts).

%% A node restarted during the snapshot checks can be running and connected
%% while its plugin is not ready, so check that again too, before
%% preparation disconnects any client (#386).
handle_recheck_plugin_ready(ok, Nodes, Opts) ->
    {ok, Nodes, Opts};
handle_recheck_plugin_ready({error, _} = Error, _Nodes, Opts) ->
    handle_check_plugin_ready_on_all_nodes(Error, Opts).

handle_check_cluster_partitions({ok, Nodes}, Opts) ->
    handle_check_eligible_queue_count(rqm_checks:check_eligible_queue_count(Opts), Nodes);
handle_check_cluster_partitions({error, nodes_down}, _Opts) ->
    ?LOG_ERROR("rqm: nodes are down. Ensure all cluster nodes are up before migration."),
    {error, nodes_down};
handle_check_cluster_partitions({error, nodes_not_booted}, _Opts) ->
    ?LOG_ERROR(
        "rqm: some cluster nodes are not fully booted. Wait for all nodes to complete startup before migration."
    ),
    {error, nodes_not_booted};
handle_check_cluster_partitions({error, partitions_detected}, _Opts) ->
    ?LOG_ERROR("rqm: cluster partitions detected. Resolve partitions before migration."),
    {error, partitions_detected}.

handle_check_eligible_queue_count({ok, Opts}, Nodes) ->
    handle_check_snapshot_not_in_progress(
        rqm_checks:check_snapshot_not_in_progress(), Nodes, Opts
    );
handle_check_eligible_queue_count({error, {too_many_queues, Details}} = Error, _Nodes) ->
    ?LOG_ERROR("rqm: ~ts", [rqm_checks:format_too_many_queues_error(Details)]),
    Error;
handle_check_eligible_queue_count({error, _} = Error, _Nodes) ->
    Error.

run_migration(LockId, Nodes, #migration_opts{vhost = VHost} = Opts) ->
    handle_migration_result(start_migration(LockId, Nodes, Opts), VHost).

%% The migration takes the lock under the same requester id as the start
%% that validated it, which still holds it, then tells the start it may let
%% go. It retries like the start, which matters only on a node that joined
%% after the start took the lock: the start's own hold never blocks it. If it
%% still cannot take the lock, it records a failed migration before letting
%% the start go, so that the id the start endpoint returns has a status.
%% If that id already has a record, the start is refused instead: its id
%% would name another migration (#314).
run_validated_migration(LockId, Nodes, #migration_opts{vhost = VHost} = Opts, LetStartGo) ->
    try
        case global:set_lock(LockId, Nodes, ?START_LOCK_RETRIES) of
            true ->
                %% Create the migration's record before letting the start
                %% go, so that a start is never answered with an id whose
                %% record belongs to another migration (#212).
                case create_migration_record(LockId, Opts) of
                    ok ->
                        LetStartGo(ok),
                        handle_migration_result(
                            run_created_migration(LockId, Nodes, Opts), VHost
                        );
                    {error, _} = Error ->
                        LetStartGo(Error),
                        handle_migration_result(Error, VHost)
                end;
            false ->
                not_started(record_not_started(Opts), LetStartGo)
        end
    catch
        Class:Reason:Stack ->
            log_start_exception(Class, Reason, Stack),
            {error, {exception, Class, Reason}}
    end.

record_not_started(
    #migration_opts{
        vhost = VHost,
        migration_id = MigrationId,
        skip_unsuitable_queues = SkipUnsuitableQueues,
        tolerance = Tolerance
    }
) ->
    ?LOG_ERROR("rqm: migration ~s not started: another migration is in progress", [
        format_migration_id(MigrationId)
    ]),
    case
        rqm_db:create_not_started_migration(
            MigrationId,
            VHost,
            SkipUnsuitableQueues,
            Tolerance,
            <<"Not started: another migration is in progress">>
        )
    of
        ok ->
            {error, in_progress};
        {error, exists} ->
            ?LOG_WARNING(
                "rqm: migration ~s already has a record; leaving it as it is",
                [format_migration_id(MigrationId)]
            ),
            {error, {migration_exists, MigrationId}}
    end.

not_started({error, in_progress} = Result, LetStartGo) ->
    LetStartGo(ok),
    Result;
not_started({error, {migration_exists, _}} = Result, LetStartGo) ->
    LetStartGo(Result),
    Result.

log_start_exception(Class, Reason, Stack) ->
    ?LOG_ERROR("rqm: exception in ~tp", [?MODULE]),
    ?LOG_ERROR(" - class ~tp", [Class]),
    ?LOG_ERROR(" - rsn ~tp", [Reason]),
    ?LOG_ERROR("~tp", [Stack]).

handle_migration_result(ok, VHost) ->
    ?LOG_INFO("rqm: completed successfully for vhost ~ts", [VHost]);
handle_migration_result({error, {migration_exists, _}} = Error, _VHost) ->
    %% Nothing ran, so there is nothing to roll back.
    Error;
handle_migration_result({error, MigrationError}, _VHost) ->
    ?LOG_ERROR("rqm: migration failed: ~p", [MigrationError]),
    % Do not attempt to restore normal operations as cluster state may be inconsistent
    {error, {migration_failed, MigrationError}}.

start_migration(LockId, Nodes, #migration_opts{migration_id = undefined} = Opts0) ->
    MigrationId = rqm_util:generate_migration_id(),
    Opts1 = Opts0#migration_opts{migration_id = MigrationId},
    start_migration(LockId, Nodes, Opts1);
start_migration(LockId, Nodes, Opts) ->
    %% Under start/1's requester id, which it already holds, so the lock is
    %% never free between the checks and the migration.
    maybe_start_with_lock(
        global:set_lock(LockId, Nodes, ?START_LOCK_RETRIES), LockId, Nodes, Opts
    ).

maybe_start_with_lock(true, GlobalLockId, Nodes, Opts) ->
    start_with_lock(GlobalLockId, Nodes, Opts);
maybe_start_with_lock(false, _GlobalLockId, _Nodes, _Opts) ->
    ?LOG_WARNING("rqm: already in progress."),
    {error, in_progress}.

start_with_lock(GlobalLockId, Nodes, Opts) ->
    case create_migration_record(GlobalLockId, Opts) of
        ok -> run_created_migration(GlobalLockId, Nodes, Opts);
        {error, _} = Error -> Error
    end.

%% Create the migration's record FIRST, so that failures are always tracked.
%% If it cannot be created, the migration does not run, so release its lock.
create_migration_record(
    GlobalLockId,
    #migration_opts{
        vhost = VHost,
        skip_unsuitable_queues = SkipUnsuitableQueues,
        unsuitable_queues = UnsuitableQueues,
        migration_id = MigrationId,
        tolerance = Tolerance
    }
) ->
    SkippedCount = rqm_checks:unsuitable_queue_count(UnsuitableQueues),
    try
        rqm_db:create_migration(
            MigrationId,
            VHost,
            os:timestamp(),
            SkipUnsuitableQueues,
            SkippedCount,
            Tolerance
        )
    of
        {ok, _} ->
            ok;
        {error, exists} ->
            %% Another migration has this id's record; leave it alone.
            global:del_lock(GlobalLockId),
            ?LOG_ERROR(
                "rqm: migration ~s not started: a migration with this id already exists",
                [format_migration_id(MigrationId)]
            ),
            {error, {migration_exists, MigrationId}}
    catch
        Class:Reason:Stack ->
            global:del_lock(GlobalLockId),
            erlang:raise(Class, Reason, Stack)
    end.

run_created_migration(
    GlobalLockId,
    Nodes,
    #migration_opts{
        vhost = VHost,
        skip_unsuitable_queues = SkipUnsuitableQueues,
        unsuitable_queues = UnsuitableQueues,
        batch_size = BatchSize,
        batch_order = BatchOrder,
        queue_names = QueueNames,
        migration_id = MigrationId,
        tolerance = Tolerance,
        allow_message_ttl = AllowMessageTtl,
        set_default_queue_type = SetDefaultQueueType
    } = Opts
) ->
    %% Log the resolved options so a completed migration can be audited
    %% retroactively for exactly which options were in effect.
    ?LOG_INFO(
        "rqm: starting migration ~s for vhost ~ts with options: "
        "skip_unsuitable_queues=~w, batch_size=~w, batch_order=~w, "
        "queue_names=~tp, tolerance=~w, allow_message_ttl=~w, "
        "set_default_queue_type=~tp",
        [
            format_migration_id(MigrationId),
            VHost,
            SkipUnsuitableQueues,
            BatchSize,
            BatchOrder,
            QueueNames,
            Tolerance,
            AllowMessageTtl,
            SetDefaultQueueType
        ]
    ),
    try
        %% Written now, not after preparation: the migration record already
        %% counts these queues as skipped.
        ok = create_skipped_queue_records(MigrationId, UnsuitableQueues),

        {ok, PreparationState} = pre_migration_preparation(
            GlobalLockId, Nodes, VHost, MigrationId
        ),

        ok = check_queues_within_quorum_length_limits(Opts),

        {ok, MigrationDuration, CompletionStatus} = migrate_queues(
            PreparationState, Nodes, Opts
        ),

        ok = post_migration_restore(Nodes, PreparationState, VHost, MigrationId),

        %% Optionally set the vhost default queue type, only once every queue
        %% is migrated: an interrupted migration leaves classic queues that a
        %% quorum default would make clients fail to redeclare (#253). This
        %% is best-effort: a failure here is logged but does not fail the
        %% migration, which has already restored normal operations.
        maybe_set_default_queue_type(VHost, CompletionStatus, SetDefaultQueueType),

        %% A completed migration's final status is written last, just before
        %% the lock is released, so a client that sees it can start again at
        %% once (#213). (An interrupted one was marked when the interrupt was
        %% requested.)
        ok = post_migration_stats(Nodes, MigrationId, MigrationDuration, CompletionStatus),
        ok
    catch
        Class:Reason:Stack ->
            ok = handle_migration_exception_on_nodes(Nodes, Class, Reason, MigrationId),
            ok = handle_migration_exception(Class, Reason, Stack, MigrationId),
            {error, {Class, Reason}}
    after
        global:del_lock(GlobalLockId)
    end.

%% Preparation has closed every client connection, which returned their
%% unacknowledged messages to the queues, so that the queues' counts no longer
%% change. A queue that now holds more than its quorum queue's length limit
%% would lose messages (#436), so the migration fails here, before any queue
%% work, as a failed preparation does: its preparation snapshots are deleted
%% and the listeners resumed. A queue with a limit that does not answer fails
%% it too, since its count is unknown and no later check asks it; one that
%% cannot be asked because it has been deleted is not migrated. It fails in
%% skip mode too: the migration record and the skipped records are already
%% written, and a new start skips the queue.
check_queues_within_quorum_length_limits(#migration_opts{
    vhost = VHost, queue_names = QueueNames, unsuitable_queues = UnsuitableQueues
}) ->
    Queues = rqm_checks:exclude_skipped(
        rqm_checks:migration_queues(VHost, QueueNames), UnsuitableQueues
    ),
    {Issues, Unanswered} = rqm_checks:over_quorum_length_limit_issues(Queues),
    Over = [R || #unsuitable_queue{resource = R} <- Issues],
    Unknown = [R || {R, Cause} <- Unanswered, not deleted_queue(R, Cause)],
    case {Over, Unknown} of
        {[], []} -> ok;
        _ -> erlang:error({queues_over_quorum_length_limit, Over, Unknown})
    end.

deleted_queue(Resource, unreachable) ->
    rabbit_amqqueue:lookup(Resource) =:= {error, not_found};
deleted_queue(_Resource, timeout) ->
    false.

%% The default queue type is set only for a completed migration, not an
%% interrupted one (#253).
maybe_set_default_queue_type(VHost, completed, QueueType) ->
    maybe_set_default_queue_type(VHost, QueueType);
maybe_set_default_queue_type(VHost, CompletionStatus, QueueType) when is_binary(QueueType) ->
    ?LOG_INFO(
        "rqm: not setting the default queue type of vhost ~ts: the migration is ~ts",
        [VHost, CompletionStatus]
    ),
    ok;
maybe_set_default_queue_type(_VHost, _CompletionStatus, undefined) ->
    ok.

%% Optionally set the virtual host's default queue type after a successful
%% migration. `undefined` (the default) leaves the vhost metadata untouched.
%% The value was validated to `<<"quorum">>` or `<<"classic">>` when the option
%% was parsed. Overwrites any existing default queue type.
%%
%% This is strictly best-effort and MUST never fail the migration, which has
%% already migrated its queues and restored normal operations by this point. Both the
%% `{error, _}` return and any raised exception (rabbit_vhost:update_metadata
%% throws if its Mnesia transaction fails) are caught and logged; this function
%% always returns ok.
maybe_set_default_queue_type(_VHost, undefined) ->
    ok;
maybe_set_default_queue_type(VHost, QueueType) when is_binary(QueueType) ->
    ?LOG_INFO(
        "rqm: setting default queue type of vhost ~ts to ~ts", [VHost, QueueType]
    ),
    try rabbit_vhost:update_metadata(VHost, #{default_queue_type => QueueType}, ?RQM_ACTING_USER) of
        ok ->
            ok;
        {error, Reason} ->
            ?LOG_ERROR(
                "rqm: failed to set default queue type of vhost ~ts to ~ts: ~tp. "
                "Migration succeeded; set the default queue type manually if needed.",
                [VHost, QueueType, Reason]
            ),
            ok
    catch
        Class:CatchReason:Stack ->
            ?LOG_ERROR(
                "rqm: error setting default queue type of vhost ~ts to ~ts: ~tp:~tp. "
                "Migration succeeded; set the default queue type manually if needed.~n~tp",
                [VHost, QueueType, Class, CatchReason, Stack]
            ),
            ok
    end.

%% The queue migration step of a start. A failure here leaves every snapshot
%% that preparation took, which a rollback can restore, so point at them.
migrate_queues(PreparationState, Nodes, #migration_opts{migration_id = MigrationId} = Opts) ->
    try
        mcq_qq_migration(PreparationState, Nodes, Opts)
    catch
        Class:Reason:Stack ->
            ok = log_rollback_hint(MigrationId),
            erlang:raise(Class, Reason, Stack)
    end.

%% Point at the EBS snapshots a failed migration kept. Called only for a
%% failure in the queue migration step: before it, preparation failed and its
%% snapshots are deleted, or none were taken; after it, the post-migration
%% restore may have deleted them. The snapshots are recorded at the start of
%% that step; tar and none snapshot modes record no EBS snapshot.
-spec log_rollback_hint(term()) -> ok.
log_rollback_hint(MigrationId) ->
    case kept_ebs_snapshot_ids(MigrationId) of
        [] ->
            ok;
        SnapshotIds ->
            ?LOG_WARNING(
                "rqm: EBS snapshot can be used for rollback if needed: ~ts",
                [lists:join(", ", SnapshotIds)]
            )
    end.

%% A tar archive is recorded with its path in place of a snapshot id, so tell
%% EBS snapshots apart by their id.
-spec kept_ebs_snapshot_ids(term()) -> [binary()].
kept_ebs_snapshot_ids(MigrationId) ->
    case rqm_db:get_migration(MigrationId) of
        {ok, #queue_migration{snapshots = Snapshots}} when is_list(Snapshots) ->
            [Id || {_Node, <<"snap-", _/binary>> = Id, _VolumeId, _InstanceId} <- Snapshots];
        _ ->
            []
    end.

%% Each node resumes the listeners it suspended for this migration once its
%% own work for it has ended, so that a node still preparing, or still
%% migrating queues, is not reopened to clients early, and refuses any later
%% suspension or dispatch for it (#234, #287).
-spec handle_migration_exception_on_nodes([node()], atom(), term(), term()) -> ok.
handle_migration_exception_on_nodes(Nodes, Class, Reason, MigrationId) ->
    ?LOG_DEBUG("rqm: restoring listeners on ~w nodes after exception ~tp:~tp", [
        length(Nodes), Class, Reason
    ]),
    ok = end_migration_on_nodes(Nodes, MigrationId).

%% Each node deletes the snapshot it took for the migration unless queue work
%% may have started (#298), which only this node's copy of the migration
%% record is sure to show.
end_migration_on_nodes(Nodes, MigrationId) ->
    Started = rqm_prep_snapshots:queue_work_may_have_started(MigrationId),
    {Results, BadNodes} = rpc:multicall(
        Nodes, rqm_listener_guard, coordinator_done, [{self(), MigrationId}, Started]
    ),
    BadNodes =/= [] andalso
        ?LOG_WARNING("rqm: failed to restore listeners on nodes: ~tp", [BadNodes]),
    _ = [
        ?LOG_WARNING("rqm: listener restoration returned error: ~tp", [Error])
     || {error, Error} <- Results
    ],
    ok.

handle_migration_exception(
    Class, {migration_failed_rollback_pending, {errors, Errors}} = Ex, Stack, MigrationId
) ->
    log_migration_exception(Class, Ex, Stack, MigrationId),
    {ErrorCount, AbortedCount} = count_errors_and_aborted(Errors),
    ?LOG_WARNING(
        "rqm: migration ~s failed, rollback is pending! ~p error(s), ~p aborted",
        [format_migration_id(MigrationId), ErrorCount, AbortedCount]
    ),
    case rqm_db:get_migration(MigrationId) of
        {ok, #queue_migration{status = rollback_pending}} ->
            ?LOG_INFO(
                "rqm: migration ~s status is rollback_pending, updating error message for HOTW rollback",
                [format_migration_id(MigrationId)]
            ),
            ErrorReason = format_migration_error(Class, Ex),
            {ok, _} = rqm_db:update_migration_error(MigrationId, ErrorReason),
            ok;
        _ ->
            update_migration_failed_safe(Class, Ex, MigrationId)
    end;
handle_migration_exception(Class, Ex, Stack, MigrationId) ->
    log_migration_exception(Class, Ex, Stack, MigrationId),
    case Ex of
        {badmatch, _} ->
            ?LOG_ERROR("rqm: badmatch error in migration ~s", [format_migration_id(MigrationId)]);
        {migration_failed_no_rollback, {errors, Errors}} ->
            {ErrorCount, AbortedCount} = count_errors_and_aborted(Errors),
            ?LOG_WARNING(
                "rqm: migration ~s failed but no rollback is needed! ~p error(s), ~p aborted",
                [format_migration_id(MigrationId), ErrorCount, AbortedCount]
            );
        _ ->
            ?LOG_ERROR("rqm: unexpected error in migration ~s: ~tp", [
                format_migration_id(MigrationId), Ex
            ])
    end,
    update_migration_failed_safe(Class, Ex, MigrationId).

log_migration_exception(Class, Ex, Stack, MigrationId) ->
    ?LOG_ERROR(
        "rqm: CRITICAL EXCEPTION in migration ~s: ~tp",
        [format_migration_id(MigrationId), Class]
    ),
    ?LOG_ERROR("~tp:~tp~n~tp", [Class, Ex, Stack]).

update_migration_failed_safe(Class, Ex, MigrationId) ->
    ErrorReason = format_migration_error(Class, Ex),
    case rqm_db:update_migration_failed(MigrationId, ErrorReason) of
        {ok, _} ->
            ok;
        {error, not_found} ->
            ?LOG_DEBUG("rqm: migration ~s not found in database (failed before creation)", [
                format_migration_id(MigrationId)
            ]),
            ok
    end.

post_migration_stats(Nodes, MigrationId, MigrationDuration, CompletionStatus) ->
    ?LOG_INFO("rqm: retrieving final statistics for migration ~s", [
        format_migration_id(MigrationId)
    ]),
    {ok, Migration} = rqm_db:get_migration(MigrationId),
    TotalQueues = Migration#queue_migration.total_queues,
    CompletedQueues = Migration#queue_migration.completed_queues,

    ?LOG_INFO(
        "rqm: marking migration ~s as ~tp (~w of ~w queues completed)",
        [format_migration_id(MigrationId), CompletionStatus, CompletedQueues, TotalQueues]
    ),
    {ok, _} = rqm_db:update_migration_completed(MigrationId, CompletionStatus),

    ?LOG_INFO("rqm: SUMMARY for migration ~s:", [format_migration_id(MigrationId)]),
    ?LOG_INFO("rqm:   Duration: ~w seconds", [MigrationDuration]),
    ?LOG_INFO("rqm:   Total queues processed: ~w", [TotalQueues]),
    ?LOG_INFO("rqm:   Nodes involved: ~w", [length(Nodes)]),
    ok.

pre_migration_preparation(LockId, Nodes, VHost, MigrationId) ->
    ?LOG_DEBUG(
        "rqm: starting pre-migration preparation for vhost ~tp on nodes ~tp",
        [VHost, Nodes]
    ),
    PrepStart = erlang:system_time(second),

    ?LOG_DEBUG("rqm: starting preparation rqm_gatherer"),
    {ok, PrepGatherer} = rqm_gatherer:start_link(),

    ?LOG_DEBUG("rqm: dispatching work to ~w nodes for migration preparation", [length(Nodes)]),
    Watch = start_node_watch(PrepGatherer, Nodes),
    {ok, PreparationState} =
        try
            ok = dispatch_migration_preparation(
                Nodes, PrepGatherer, VHost, MigrationId, {LockId, Nodes}
            ),
            ?LOG_DEBUG("rqm: waiting for all workers to complete for migration preparation"),
            collect_preparation_results(PrepGatherer, length(Nodes), {LockId, Nodes})
        after
            stop_node_watch(Watch)
        end,
    ?LOG_DEBUG("rqm: PreparationState ~tp", [PreparationState]),

    PrepEnd = erlang:system_time(second),
    PrepDuration = PrepEnd - PrepStart,
    ?LOG_DEBUG("rqm: migration preparation duration ~w seconds", [PrepDuration]),

    {ok, PreparationState}.

%% A dispatch that fails, for example because a node's round trip to the
%% gatherer times out, still runs the cleanup a failed preparation runs: the
%% nodes it reached can go on to prepare, suspending their listeners and taking
%% snapshots, after the migration has failed (#291).
dispatch_migration_preparation(Nodes, Gatherer, VHost, MigrationId, Lock) ->
    try
        start_migration_preparation_on_each_node(Nodes, Gatherer, VHost, MigrationId)
    catch
        Class:Reason:Stack ->
            ?LOG_ERROR("rqm: dispatching migration preparation failed: ~tp:~tp", [Class, Reason]),
            ok = start_preparation_cleanup(Gatherer, length(Nodes), #{}, [], Lock),
            erlang:raise(Class, Reason, Stack)
    end.

%% Collects each node's preparation result. When a node fails, the
%% snapshots the other nodes took are cleaned up. No migration work has started,
%% so nothing can be rolled back to them, and nothing else records them. The
%% failure is raised at once, as before, and the cleanup runs in the background:
%% it waits for the nodes still preparing, so it must not hold up the restore of
%% connection listeners. It holds the migration lock until it ends, so that it
%% can resume the listeners of a node whose preparation succeeds late without
%% resuming ones a later migration suspended (#258). Lock is the migration's
%% {LockId, Nodes}.
collect_preparation_results(Gatherer, Count, Lock) ->
    collect_preparation_results(Gatherer, Count, Lock, #{}).

collect_preparation_results(Gatherer, 0, _Lock, Acc) ->
    ok = rqm_gatherer:stop(Gatherer),
    ?LOG_DEBUG("rqm: all workers completed successfully for ~tp", [migration_preparation]),
    {ok, Acc};
collect_preparation_results(Gatherer, Count, Lock, Acc) ->
    case rqm_gatherer:out(Gatherer) of
        empty ->
            %% Every node's task ended, but not every node sent a result, so
            %% a node did not prepare (#234).
            ?LOG_ERROR("rqm: ~b node(s) ended migration preparation without a result", [Count]),
            ok = start_preparation_cleanup(Gatherer, 0, Acc, [], Lock),
            throw({error, {migration_preparation, {missing_results, Count}}});
        {value, {ok, Result}} when is_map(Result) ->
            collect_preparation_results(Gatherer, Count - 1, Lock, maps:merge(Acc, Result));
        {value, {error, Error}} ->
            %% A node that went down after it reported still fails the
            %% migration, but the cleanup must go on waiting for every node
            %% that has not reported yet.
            {Remaining, Down} =
                case Error of
                    {node_down, Node} when is_map_key(Node, Acc) -> {Count, []};
                    {node_down, Node} -> {Count - 1, [Node]};
                    _ -> {Count - 1, []}
                end,
            ok = start_preparation_cleanup(Gatherer, Remaining, Acc, Down, Lock),
            throw({error, {migration_preparation, Error}})
    end.

%% Returns once the cleanup has taken the migration lock, or failed to, or,
%% when it waits for no node, has decided not to: this process releases
%% its own hold when the failure reaches it.
start_preparation_cleanup(Gatherer, Count, Prepared, Down, Lock) ->
    %% The gatherer is linked to this process, which may not exit normally.
    true = unlink(Gatherer),
    Self = self(),
    Ref = make_ref(),
    _ = spawn(fun() ->
        %% The lock is held only so that a late node's listeners can be
        %% resumed; with no node left to wait for, there is none.
        Held = Count > 0 andalso take_cleanup_lock(Lock),
        Self ! {Ref, cleanup_started},
        %% The migration's own node watch stops when the failure reaches it.
        %% A node that goes down while the cleanup waits for it must still be
        %% reported, so that the cleanup, and its hold on the migration lock,
        %% do not wait out the whole deadline for it. This node is not
        %% watched: the cleanup ends with it.
        {_LockId, LockNodes} = Lock,
        Watch = start_node_watch(Gatherer, LockNodes -- [node()]),
        try
            clean_up_failed_preparation(Gatherer, Count, Prepared, Down, Held)
        after
            stop_node_watch(Watch),
            release_cleanup_lock(Lock, Held)
        end
    end),
    receive
        {Ref, cleanup_started} -> ok
    end.

%% Taken under the migration's own requester id, which still holds it, so it
%% does not wait for the migration.
take_cleanup_lock({LockId, Nodes}) ->
    case global:set_lock(LockId, Nodes, ?START_LOCK_RETRIES) of
        true ->
            true;
        false ->
            ?LOG_WARNING(
                "rqm: preparation cleanup could not take the migration lock; "
                "it will not resume listeners on nodes that prepare late"
            ),
            false
    end.

release_cleanup_lock({LockId, Nodes}, true) ->
    global:del_lock(LockId, Nodes);
release_cleanup_lock(_Lock, _Held) ->
    true.

%% Down lists the nodes counted as finished because they went down. One of
%% them may only have been disconnected, and may still prepare; its snapshot is
%% cleaned up, and its listeners resumed, if its result arrives while the
%% cleanup still waits.
clean_up_failed_preparation(Gatherer, Count, Prepared, Down, Held) ->
    Deadline = erlang:monotonic_time(millisecond) + ?PREPARATION_CLEANUP_WAIT_MS,
    ok = clean_up_preparation_snapshots(Prepared),
    {PreparedLater, Resumes} = collect_remaining_preparation(
        Gatherer, Count, {Prepared, Down}, #{}, Deadline, Held, []
    ),
    _ = catch rqm_gatherer:stop(Gatherer),
    ok = await_late_resumes(Resumes),
    clean_up_preparation_snapshots(PreparedLater).

%% A node that prepares after the failure has suspended its listeners, and
%% nothing else resumes them (#258). They are resumed as soon as its result
%% arrives, not once every node has reported (#292), and only while the
%% cleanup holds the migration lock. Each resume runs in a process of its
%% own, so that one that blocks does not stop the cleanup reading the results
%% of other nodes.
start_late_resume(true, Result, Resumes) ->
    {Pid, MRef} = spawn_monitor(fun() -> resume_late_preparation_listeners(Result) end),
    Started = erlang:monotonic_time(millisecond),
    [{Pid, MRef, Started} | Resumes];
start_late_resume(false, _Result, Resumes) ->
    Resumes.

%% The cleanup releases the migration lock only once every resume has ended,
%% so that none can resume listeners a later migration suspended (#258). The
%% wait is bounded by a resume's own timeout, and a margin, from the last one
%% started. A local resume process still running then is killed; a remote call
%% it already sent is not stopped, and may still run, but the node's listener
%% guard refuses it once a newer migration has suspended the node (#462).
await_late_resumes([]) ->
    ok;
await_late_resumes([{_Pid, _MRef, LastStarted} | _] = Resumes) ->
    Deadline = LastStarted + ?PREPARATION_CLEANUP_TIMEOUT_MS + ?LATE_RESUME_MARGIN_MS,
    lists:foreach(fun(Resume) -> await_late_resume(Resume, Deadline) end, Resumes).

await_late_resume({Pid, MRef, _Started}, Deadline) ->
    Timeout = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {'DOWN', MRef, process, Pid, _Reason} ->
            ok
    after Timeout ->
        true = erlang:demonitor(MRef, [flush]),
        true = exit(Pid, kill),
        ok
    end.

resume_late_preparation_listeners(PreparedLater) ->
    case maps:keys(PreparedLater) of
        [] ->
            ok;
        Nodes ->
            ?LOG_WARNING(
                "rqm: nodes ~tp prepared after the migration failed; resuming their listeners",
                [Nodes]
            ),
            Results = erpc:multicall(
                Nodes,
                ?MODULE,
                resume_preparation_listeners,
                [PreparedLater],
                ?PREPARATION_CLEANUP_TIMEOUT_MS
            ),
            lists:foreach(
                fun
                    ({_Node, {ok, {ok, _}}}) ->
                        ok;
                    ({Node, Failure}) ->
                        ?LOG_ERROR("rqm: could not resume listeners on ~tp: ~tp", [Node, Failure])
                end,
                lists:zip(Nodes, Results)
            )
    end.

%% Called on each node that prepared late, by resume_late_preparation_listeners/1.
-spec resume_preparation_listeners(map()) -> {ok, map()}.
%% If the listener guard resumes, or has resumed, this suspension, since the
%% failed migration told it so, it is left to the guard: a second resume here
%% would reopen the node a second time (#234). Otherwise, as when the guard
%% does not know the suspension, the listeners are resumed here.
%% A node an operator drained meanwhile is left suspended.
resume_preparation_listeners(PreparationState) ->
    #{connection_preparation_state := ConnectionPreparationState} =
        maps:get(node(), PreparationState),
    Token = maps:get(guard_token, ConnectionPreparationState, undefined),
    case {rqm_listener_guard:owns(Token), rqm_listener_guard:is_being_drained()} of
        {true, _} ->
            {ok, #{resumed_by => rqm_listener_guard}};
        {false, true} ->
            ?LOG_WARNING(
                "rqm: not resuming listeners after a failed preparation: "
                "this node is being drained"
            ),
            {ok, #{resumed => false, reason => draining}};
        {false, false} ->
            restore_connection_listeners(ConnectionPreparationState)
    end.

collect_remaining_preparation(_Gatherer, 0, {_Prepared, []}, Acc, _Deadline, _Held, Resumes) ->
    {Acc, Resumes};
collect_remaining_preparation(_Gatherer, 0, {_Prepared, Down}, Acc, _Deadline, _Held, Resumes) ->
    case [N || N <- Down, not is_map_key(N, Acc)] of
        [] ->
            ok;
        Lost ->
            ?LOG_WARNING(
                "rqm: node(s) ~tp went down during migration preparation, any snapshot "
                "they take, and their suspended listeners, are left to their own "
                "listener guards",
                [Lost]
            )
    end,
    {Acc, Resumes};
collect_remaining_preparation(
    Gatherer, Count, {Prepared, Down} = Seen, Acc, Deadline, Held, Resumes
) ->
    Timeout = max(0, Deadline - erlang:monotonic_time(millisecond)),
    try rqm_gatherer:out(Gatherer, Timeout) of
        empty ->
            {Acc, Resumes};
        {value, {ok, Result}} when is_map(Result) ->
            %% A node already counted as down takes no further slot.
            Late = [N || N <- maps:keys(Result), lists:member(N, Down)],
            Next = Count - 1 + length(Late),
            Resumes1 = start_late_resume(Held, Result, Resumes),
            collect_remaining_preparation(
                Gatherer, Next, Seen, maps:merge(Acc, Result), Deadline, Held, Resumes1
            );
        {value, {error, {node_down, Node}}} ->
            %% A node that already reported, or was already counted as down,
            %% is not another node's result.
            case
                is_map_key(Node, Prepared) orelse is_map_key(Node, Acc) orelse
                    lists:member(Node, Down)
            of
                true ->
                    collect_remaining_preparation(
                        Gatherer, Count, Seen, Acc, Deadline, Held, Resumes
                    );
                false ->
                    collect_remaining_preparation(
                        Gatherer,
                        Count - 1,
                        {Prepared, [Node | Down]},
                        Acc,
                        Deadline,
                        Held,
                        Resumes
                    )
            end;
        {value, _Failed} ->
            collect_remaining_preparation(
                Gatherer, Count - 1, Seen, Acc, Deadline, Held, Resumes
            )
    catch
        exit:Reason ->
            ?LOG_WARNING(
                "rqm: ~b node(s) did not finish migration preparation, any snapshot "
                "they take, and their suspended listeners, are left to their own "
                "listener guards: ~tp",
                [Count, Reason]
            ),
            {Acc, Resumes}
    end.

%% Each node cleans up its own snapshot, or tar archive, which is local to it,
%% by its own snapshot mode and cleanup_snapshots_on_success setting.
clean_up_preparation_snapshots(PreparationState0) ->
    PreparationState = maps:filter(
        fun(_Node, NodeState) ->
            maps:get(ebs_snapshot_state, NodeState, <<"none">>) =/= <<"none">>
        end,
        PreparationState0
    ),
    case maps:keys(PreparationState) of
        [] ->
            ok;
        Nodes ->
            ?LOG_WARNING(
                "rqm: preparation failed, nodes ~tp clean up the snapshots they took, "
                "as cleanup_snapshots_on_success says",
                [Nodes]
            ),
            rqm_config:cleanup_snapshots_on_success() orelse
                ?LOG_WARNING(
                    "rqm: cleanup_snapshots_on_success is false, keeping snapshots: ~ts",
                    [lists:join(", ", preparation_snapshot_ids(PreparationState))]
                ),
            Results = erpc:multicall(
                Nodes,
                ?MODULE,
                clean_up_preparation_snapshot,
                [PreparationState],
                ?PREPARATION_CLEANUP_TIMEOUT_MS
            ),
            Kept = lists:filtermap(
                fun
                    ({_Node, {ok, ok}}) ->
                        false;
                    ({Node, {ok, kept}}) ->
                        {true, Node};
                    ({Node, Failure}) ->
                        ?LOG_WARNING(
                            "rqm: could not clean up the snapshot ~ts taken on ~tp: ~tp",
                            [
                                lists:join(
                                    ", ",
                                    preparation_snapshot_ids(maps:with([Node], PreparationState))
                                ),
                                Node,
                                Failure
                            ]
                        ),
                        {true, Node}
                end,
                lists:zip(Nodes, Results)
            ),
            %% Listed in the migration's status, so that an operator can
            %% delete them. A node that was only cut off may still delete its
            %% own, through its listener guard, once it is back (#298).
            rqm_prep_snapshots:record_kept(
                preparation_migration_id(PreparationState),
                [
                    rqm_prep_snapshots:entry(
                        Node, maps:get(ebs_snapshot_state, maps:get(Node, PreparationState))
                    )
                 || Node <- Kept
                ]
            )
    end.

preparation_migration_id(PreparationState) ->
    case [Id || #{migration_id := Id} <- maps:values(PreparationState)] of
        [Id | _] -> Id;
        [] -> undefined
    end.

%% The snapshot ids, or tar archive paths, that preparation took on the nodes
%% in PreparationState, for logging
-spec preparation_snapshot_ids(map()) -> [binary()].
preparation_snapshot_ids(PreparationState) ->
    [
        Id
     || {_Node, Id, _Volume, _Instance} <- extract_snapshots_from_preparation_state(
            PreparationState
        ),
        Id =/= <<"none">>
    ].

%% Called on each node that prepared, by clean_up_preparation_snapshots/1.
%% Returns kept if the snapshot is kept. The node's listener guard may have
%% handled the snapshot already, as when the failed migration told it so.
-spec clean_up_preparation_snapshot(map()) -> ok | kept.
clean_up_preparation_snapshot(PreparationState) ->
    #{ebs_snapshot_state := SnapshotState} = NodeState = maps:get(node(), PreparationState),
    ConnectionPreparationState = maps:get(connection_preparation_state, NodeState, #{}),
    case rqm_listener_guard:take_snapshot(guard_token(ConnectionPreparationState)) of
        handled -> ok;
        _ -> rqm_prep_snapshots:delete(SnapshotState)
    end.

guard_token(ConnectionPreparationState) ->
    maps:get(guard_token, ConnectionPreparationState, undefined).

start_migration_preparation_on_each_node(Nodes, PrepGatherer, VHost, MigrationId) ->
    %% This process coordinates the migration. Each node resumes its own
    %% listeners if it is lost (#285).
    Owner = {self(), MigrationId},
    {ok, PidsAndRefs} = start_migration_preparation_on_each_node(
        Nodes, PrepGatherer, VHost, Owner, []
    ),
    ok = wait_for_monitored_processes(PidsAndRefs, ?PREPARATION_DISPATCH_TIMEOUT_MS).

start_migration_preparation_on_each_node([], _PrepGatherer, _VHost, _Owner, Acc) ->
    {ok, Acc};
start_migration_preparation_on_each_node([Node | Rest], PrepGatherer, VHost, Owner, Acc0) ->
    Args = [PrepGatherer, VHost, Owner],
    % elp:ignore W0014
    PidAndRef = spawn_monitor(Node, ?MODULE, start_migration_preparation_on_node, Args),
    Acc1 = [PidAndRef | Acc0],
    start_migration_preparation_on_each_node(Rest, PrepGatherer, VHost, Owner, Acc1).

start_migration_preparation_on_node(PrepGatherer, VHost, Owner) ->
    %% Migration preparation -
    %% 1 - stop connections
    %% 2 - quiesce node
    %% 3 - EBS snapshot
    ?LOG_DEBUG("rqm: preparation: node ~tp starting for vhost ~tp", [node(), VHost]),
    ok = rqm_gatherer:fork(PrepGatherer),
    PreparationFun = fun() ->
        try
            Result =
                try
                    do_migration_preparation(VHost, Owner)
                catch
                    Class:Reason:Stack ->
                        ?LOG_ERROR("rqm: preparation: exception: ~tp:~tp", [Class, Reason]),
                        ?LOG_ERROR("~tp", [Stack]),
                        {error, {migration_preparation, {Class, Reason}}}
                end,
            ok = rqm_gatherer:in(PrepGatherer, Result)
        after
            ?LOG_DEBUG("rqm: node ~tp finished migration preparation for vhost ~tp", [node(), VHost]),
            ok = rqm_gatherer:finish(PrepGatherer)
        end
    end,
    case submit_migration_work(PreparationFun) of
        ok ->
            ok;
        {error, no_pool} ->
            ?LOG_ERROR("rqm: preparation: the worker pool is not running on node ~tp", [node()]),
            ok = rqm_gatherer:in(
                PrepGatherer, {error, {migration_preparation, {error, worker_pool_not_running}}}
            ),
            ok = rqm_gatherer:finish(PrepGatherer)
    end.

do_migration_preparation(VHost, {_Coordinator, MigrationId} = Owner) ->
    {ok, ConnectionPreparationState} = prepare_node_connections(VHost, Owner),
    try
        {ok, _EbsPreparationState} = quiesce_and_flush_node(VHost),
        %% Noted after the snapshot is taken, so that no snapshot holds a
        %% note: one left by an earlier migration is removed first (#434).
        ok = rqm_prep_snapshots:clear_pending(),
        case rqm_snapshot:create_snapshot(VHost) of
            {ok, EbsSnapshotState} ->
                ok = rqm_prep_snapshots:save_pending(Owner, EbsSnapshotState),
                %% So that this node deletes the snapshot if the migration is
                %% lost before its queue work starts (#298, #335).
                ok = rqm_listener_guard:snapshot_taken(
                    guard_token(ConnectionPreparationState), Owner, EbsSnapshotState
                ),
                MigrationPreparationState = #{
                    vhost => VHost,
                    migration_id => MigrationId,
                    connection_preparation_state => ConnectionPreparationState,
                    ebs_snapshot_state => EbsSnapshotState,
                    preparation_timestamp => erlang:system_time(millisecond)
                },
                {ok, #{node() => MigrationPreparationState}};
            {error, _} = Error ->
                catch restore_connection_listeners(ConnectionPreparationState),
                Error
        end
    catch
        Class:Reason:Stack ->
            ok = restore_connection_listeners_after_failure(ConnectionPreparationState),
            erlang:raise(Class, Reason, Stack)
    end.

%% A preparation that fails resumes the listeners it suspended only while its
%% suspension is still the one the listener guard watches: a newer migration
%% may have suspended them since, or the guard resumes them itself once the
%% node's work ends.
restore_connection_listeners_after_failure(#{vhost := VHost} = ConnectionPreparationState) ->
    Token = maps:get(guard_token, ConnectionPreparationState, undefined),
    case rqm_listener_guard:release_if_current(Token) of
        true ->
            case catch restore_connection_listeners(ConnectionPreparationState) of
                {ok, _} ->
                    ok;
                Error ->
                    ?LOG_ERROR("rqm: normal operations NOT restored for vhost ~ts, ~tp", [
                        VHost, Error
                    ])
            end;
        false ->
            ?LOG_WARNING(
                "rqm: not resuming listeners for vhost ~ts after a failed preparation: "
                "a newer migration suspended them, or the listener guard resumes them",
                [VHost]
            )
    end.

post_migration_restore(Nodes, PreparationState, VHost, MigrationId) when
    is_map(PreparationState)
->
    ?LOG_DEBUG(
        "rqm: starting post-migration restore for vhost ~tp on nodes ~tp",
        [VHost, Nodes]
    ),
    RestoreStart = erlang:system_time(second),

    ?LOG_DEBUG("rqm: starting post-migration restore rqm_gatherer"),
    {ok, RestoreGatherer} = rqm_gatherer:start_link(),

    ?LOG_DEBUG("rqm: dispatching work to ~w nodes for post-migration restore", [length(Nodes)]),
    Watch = start_node_watch(RestoreGatherer, Nodes),
    Restored =
        try
            ok = start_post_migration_restore_on_each_node(
                Nodes, Watch, RestoreGatherer, PreparationState, VHost
            ),
            ?LOG_DEBUG("rqm: waiting for all workers to complete for post-migration restore"),
            Deadline = erlang:monotonic_time(millisecond) + ?RESTORE_WAIT_MS,
            collect_restore_results(RestoreGatherer, length(Nodes), #{}, Deadline)
        after
            stop_node_watch(Watch)
        end,
    case Restored of
        {ok, RestoreStates} ->
            ?LOG_DEBUG("rqm: RestoreStates ~tp", [RestoreStates]);
        {incomplete, RestoreStates, Reason} ->
            %% The queues are migrated, so the migration still completes.
            %% Each node that did not restore its listeners resumes them
            %% through its guard once its own work ends (#234).
            Missing = Nodes -- maps:keys(RestoreStates),
            ?LOG_WARNING(
                "rqm: nodes ~tp did not restore their listeners after the migration (~tp); "
                "their listener guards resume them",
                [Missing, Reason]
            ),
            ok = end_migration_on_nodes(Missing, MigrationId)
    end,

    RestoreEnd = erlang:system_time(second),
    RestoreDuration = RestoreEnd - RestoreStart,
    ?LOG_DEBUG("rqm: post-migration restore duration ~w seconds", [RestoreDuration]),
    ok.

%% Collects each node's restore result, bounded: a node lost before it
%% reported, a node whose dispatch failed (#480), or one not done by Deadline,
%% leaves the restore incomplete rather than waiting forever (#234). A node lost after it reported does not. The
%% other nodes' results are still collected until Deadline, and an error
%% that a node reports fails the restore, as before. The gatherer is stopped
%% on every path.
collect_restore_results(Gatherer, Count, Acc, Deadline) ->
    try collect_restore_results(Gatherer, Count, Acc, [], Deadline) of
        Result -> Result
    after
        _ = catch rqm_gatherer:stop(Gatherer)
    end.

collect_restore_results(_Gatherer, Count, Acc, [], _Deadline) when Count =< 0 ->
    {ok, Acc};
collect_restore_results(_Gatherer, Count, Acc, [Lost | _], _Deadline) when Count =< 0 ->
    {incomplete, Acc, Lost};
collect_restore_results(Gatherer, Count, Acc, Lost, Deadline) ->
    Timeout = max(0, Deadline - erlang:monotonic_time(millisecond)),
    try rqm_gatherer:out(Gatherer, Timeout) of
        empty ->
            %% Fewer nodes started their restore than were asked to.
            {incomplete, Acc, hd(Lost ++ [missing_results])};
        {value, {ok, Result}} when is_map(Result) ->
            %% A node counted as lost that still reported is not counted again.
            Late = [Down || {node_down, N} = Down <- Lost, is_map_key(N, Result)],
            collect_restore_results(
                Gatherer, Count - 1 + length(Late), maps:merge(Acc, Result), Lost -- Late, Deadline
            );
        {value, {error, {node_down, Node}}} when is_map_key(Node, Acc) ->
            collect_restore_results(Gatherer, Count, Acc, Lost, Deadline);
        {value, {error, {node_down, _} = Down}} ->
            collect_restore_results(Gatherer, Count - 1, Acc, Lost ++ [Down], Deadline);
        {value, {error, {dispatch_failed, _, _} = Failed}} ->
            %% Reported by the node watch: the node's restore never started.
            collect_restore_results(Gatherer, Count - 1, Acc, Lost ++ [Failed], Deadline);
        {value, {error, Error}} ->
            throw({error, {post_migration_restore, Error}})
    catch
        exit:{timeout, _} ->
            {incomplete, Acc, timeout}
    end.

%% Each node's restore is counted on the gatherer here, before its dispatch
%% starts, so that collecting the results waits for every node until the
%% deadline, and the dispatch makes no call back to this node, which could
%% stall while a node is being lost (#480). The dispatch is started through the
%% node watch, which reports it if it fails; nothing waits for it to end.
start_post_migration_restore_on_each_node([], _Watch, _RestoreGatherer, _PreparationState, _VHost) ->
    ok;
start_post_migration_restore_on_each_node(
    [Node | Rest], Watch, RestoreGatherer, PreparationState, VHost
) when
    is_map(PreparationState)
->
    NodePreparationState = maps:get(Node, PreparationState),
    ok = rqm_gatherer:fork(RestoreGatherer),
    Args = [RestoreGatherer, NodePreparationState, VHost],
    {_Pid, MRef} = spawn_dispatch(
        Watch, Node, {?MODULE, start_post_migration_restore_on_node, Args}
    ),
    true = erlang:demonitor(MRef, [flush]),
    start_post_migration_restore_on_each_node(
        Rest, Watch, RestoreGatherer, PreparationState, VHost
    ).

start_post_migration_restore_on_node(RestoreGatherer, NodePreparationState, VHost) when
    is_map(NodePreparationState)
->
    %% Migration restore -
    %% 1 - restore connection listeners
    %% 2 - cleanup snapshots (if enabled)
    ?LOG_DEBUG("rqm: post-migration restore: node ~tp starting for vhost ~tp", [node(), VHost]),
    %% The coordinator counted this node's restore on the gatherer before it
    %% started this dispatch.
    RestoreFun = fun() ->
        try
            ConnectionPreparationState = maps:get(
                connection_preparation_state, NodePreparationState
            ),
            {ok, ConnectionRestorationState} = restore_connection_listeners(
                ConnectionPreparationState
            ),

            ok = cleanup_node_snapshots(NodePreparationState),

            Result = {ok, #{node() => ConnectionRestorationState}},
            ok = rqm_gatherer:in(RestoreGatherer, Result)
        catch
            Class:Reason:Stack ->
                ?LOG_ERROR("rqm: post-migration restore: exception: ~tp:~tp", [Class, Reason]),
                ?LOG_ERROR("~tp", [Stack]),
                ok = rqm_gatherer:in(RestoreGatherer, {error, {Class, Reason}})
        after
            ?LOG_DEBUG("rqm: node ~tp finished post-migration restore for vhost ~tp", [
                node(), VHost
            ]),
            ok = rqm_gatherer:finish(RestoreGatherer)
        end
    end,
    ok = submit_to_worker_pool(RestoreFun).

-spec cleanup_node_snapshots(map()) -> ok.
cleanup_node_snapshots(NodePreparationState) ->
    case rqm_config:cleanup_snapshots_on_success() of
        false ->
            ?LOG_DEBUG("rqm: snapshot cleanup disabled, skipping cleanup"),
            ok;
        true ->
            case node_snapshot(NodePreparationState) of
                none ->
                    ?LOG_DEBUG("rqm: no snapshots to clean up for node ~tp", [node()]),
                    ok;
                {SnapshotId, _VolumeId, _InstanceId} ->
                    cleanup_single_snapshot(SnapshotId)
            end
    end.

%% The snapshot a node's preparation state holds, as rqm_snapshot:create_snapshot/1
%% returned it: an EBS snapshot's id, volume and instance, or a tar archive's
%% path, directory and host; none if the node took none. Snapshot mode none
%% returns the placeholder <<"none">>, which is kept as the entry
%% {<<"none">>, <<"none">>, <<>>}: the migration record lists it like a
%% snapshot, so that the record shows that queue work may have started
%% (rqm_prep_snapshots:queue_work_may_have_started/1), and the readers of
%% the record skip it as a snapshot to restore from.
-spec node_snapshot(map()) -> none | {binary(), binary(), binary()}.
node_snapshot(NodeState) ->
    case maps:get(ebs_snapshot_state, NodeState, undefined) of
        undefined ->
            none;
        <<"none">> ->
            {<<"none">>, <<"none">>, <<>>};
        {SnapshotId, VolumeId, _InstanceId} = Snapshot when
            is_binary(SnapshotId) andalso is_binary(VolumeId)
        ->
            Snapshot;
        Other ->
            ?LOG_WARNING("rqm: unexpected snapshot state format: ~p", [Other]),
            none
    end.

-spec cleanup_single_snapshot(binary()) -> ok.
cleanup_single_snapshot(SnapshotId) ->
    case rqm_snapshot:cleanup_snapshot(SnapshotId) of
        ok ->
            ?LOG_DEBUG("rqm: successfully cleaned up snapshot: ~p", [SnapshotId]);
        {error, Reason} ->
            ?LOG_WARNING("rqm: failed to clean up snapshot ~p: ~p", [SnapshotId, Reason])
    end,
    ok.

mcq_qq_migration(
    PreparationState,
    Nodes,
    #migration_opts{
        migration_id = MigrationId,
        vhost = VHost
    } = Opts
) ->
    ?LOG_INFO(
        "rqm: starting migration ~s for vhost ~tp on nodes ~tp",
        [format_migration_id(MigrationId), VHost, Nodes]
    ),
    Start = erlang:system_time(second),

    ok = store_snapshot_information(MigrationId, PreparationState),

    ?LOG_DEBUG("rqm: starting rqm_gatherer for migration ~s", [format_migration_id(MigrationId)]),
    {ok, Gatherer} = rqm_gatherer:start_link(),
    {ok, QueueCountGatherer} = rqm_gatherer:start_link(),

    ?LOG_DEBUG(
        "rqm: dispatching work to ~w nodes for migration ~s",
        [length(Nodes), format_migration_id(MigrationId)]
    ),

    NodeAllocations = compute_node_allocations(Nodes, Opts),
    %% A node lost from here on fails the migration at once (#234, #287).
    Watch = start_node_watch([QueueCountGatherer, Gatherer], Nodes),
    try
        {ok, PidsAndRefs} = start_migration_on_each_node(
            NodeAllocations, QueueCountGatherer, Gatherer, Opts, Watch, []
        ),
        NodeQueues =
            case wait_for_total_queue_count(QueueCountGatherer, Nodes) of
                {ok, NodeQueues0} ->
                    NodeQueues0;
                {node_lost, Node, Reason, NodeQueues0} ->
                    fail_lost_node(
                        {MigrationId, QueueCountGatherer, Gatherer},
                        Nodes,
                        Node,
                        Reason,
                        NodeQueues0
                    )
            end,
        TotalQueueCount = lists:sum([length(Rs) || Rs <- maps:values(NodeQueues)]),

        ?LOG_DEBUG(
            "rqm: waiting for all workers to complete migrating ~tp queues (migration ~s)",
            [TotalQueueCount, format_migration_id(MigrationId)]
        ),

        ok = wait_for_monitored_processes(PidsAndRefs, rqm_config:max_migration_duration_ms()),
        case wait_for_per_queue_migration_results(Gatherer, TotalQueueCount) of
            {node_lost, LostNode, LostReason} ->
                fail_lost_node(
                    {MigrationId, QueueCountGatherer, Gatherer},
                    Nodes,
                    LostNode,
                    LostReason,
                    NodeQueues
                );
            Result ->
                handle_migration_result(Result, MigrationId, Start)
        end
    after
        stop_node_watch(Watch)
    end.

%% A node was lost after the work was dispatched. Lost nodes are rare, and
%% are seen at once, so the migration does not wait for the other nodes: it
%% stops further work, which their queued queues see and abort, marks the
%% unfinished queues of each lost node failed, clears those queues' migration
%% shovels, and ends failed, releasing the lock. Every node of the migration
%% that is not connected by then is taken as lost too. Queues the other nodes
%% are already migrating may still finish. Each node resumes its listeners
%% once its own work ends, through the failure path. The snapshots are kept:
%% they were recorded when the run started, and only a completed migration,
%% or a failed preparation, cleans them up (#234).
-spec fail_lost_node({term(), pid(), pid()}, [node()], node(), term(), map()) -> no_return().
fail_lost_node({MigrationId, QueueCountGatherer, Gatherer}, Nodes, Node, Reason, NodeQueues) ->
    Error = {node_lost, Node, Reason},
    ?LOG_ERROR(
        "rqm: migration ~s lost node ~tp (~tp); stopping the migration. Queues already "
        "migrating on other nodes may still finish",
        [format_migration_id(MigrationId), Node, Reason]
    ),
    %% First, so that no queue starts from here on.
    {ok, _} = rqm_db:update_migration_failed(MigrationId, format_migration_error(error, Error)),
    _ = catch rqm_gatherer:stop(QueueCountGatherer),
    _ = catch rqm_gatherer:stop(Gatherer),
    Connected = [node() | nodes()],
    LostNodes = lists:usort([Node | [N || N <- Nodes, not lists:member(N, Connected)]]),
    Failed = mark_lost_node_queues(MigrationId, LostNodes, NodeQueues),
    lists:foreach(fun clear_migration_shovels/1, Failed),
    error(Error).

%% Marks failed each unfinished queue of the migration that is a lost node's,
%% and returns them. A queue is the node's that reported it. A queue that no
%% node reported, as from a node lost before it reported, is the node's that
%% leads it, so that a queue of a node that has not reported yet is not taken
%% for a lost node's (#287).
mark_lost_node_queues(MigrationId, LostNodes, NodeQueues) ->
    ReportedBy = maps:from_list([{R, N} || {N, Rs} <- maps:to_list(NodeQueues), R <- Rs]),
    IsLost = maps:from_keys(LostNodes, true),
    Lost = [
        {R, N}
     || #queue_migration_status{queue_resource = R, status = S} <-
            rqm_db:get_queue_statuses_for_migration(MigrationId),
        S =:= pending orelse S =:= in_progress,
        N <- [queue_node(R, ReportedBy)],
        is_map_key(N, IsLost)
    ],
    ?LOG_WARNING("rqm: marking ~b queue(s) of lost node(s) ~tp failed", [length(Lost), LostNodes]),
    [R || {R, N} <- Lost, fail_unfinished_queue(R, MigrationId, N)].

fail_unfinished_queue(Resource, MigrationId, Node) ->
    case rqm_db:fail_unfinished_queue(Resource, MigrationId, {node_lost, Node}) of
        {ok, failed} ->
            true;
        {ok, not_unfinished} ->
            false;
        {error, Reason} ->
            ?LOG_ERROR("rqm: could not mark ~ts failed: ~tp", [rabbit_misc:rs(Resource), Reason]),
            false
    end.

queue_node(Resource, ReportedBy) ->
    case ReportedBy of
        #{Resource := Node} -> Node;
        #{} -> leader_node(Resource)
    end.

leader_node(Resource) ->
    try rabbit_amqqueue:lookup(Resource) of
        {ok, Q} -> node(amqqueue:get_pid(Q));
        _ -> undefined
    catch
        _:_ -> undefined
    end.

handle_migration_result({ok, _Results}, MigrationId, Start) ->
    ?LOG_INFO("rqm: migration ~s completed", [format_migration_id(MigrationId)]),
    End = erlang:system_time(second),
    Duration = End - Start,
    {ok, Duration, completed};
handle_migration_result({interrupted, Results}, MigrationId, Start) ->
    ?LOG_INFO("rqm: migration ~s interrupted", [format_migration_id(MigrationId)]),
    InterruptedQueues = [Resource || {aborted, Resource, interrupted} <- Results],
    _ = [
        rqm_db:create_skipped_queue_status(Resource, MigrationId, [interrupted])
     || Resource <- InterruptedQueues
    ],
    {ok, _} = rqm_db:update_migration_skipped_count(MigrationId),
    {ok, _} = rqm_db:update_migration_status(MigrationId, interrupted),
    End = erlang:system_time(second),
    Duration = End - Start,
    {ok, Duration, interrupted};
handle_migration_result({error, Errors}, MigrationId, _Start) ->
    ?LOG_WARNING(
        "rqm: checking rollback status for migration ~s",
        [format_migration_id(MigrationId)]
    ),
    {ok, MigrationRecord} = rqm_db:get_migration(MigrationId),
    case MigrationRecord#queue_migration.status of
        rollback_pending ->
            ?LOG_CRITICAL(
                "rqm: rollback_pending | migration_id ~s",
                [format_migration_id(MigrationId)]
            ),
            error({migration_failed_rollback_pending, {errors, Errors}});
        OtherStatus ->
            ?LOG_WARNING(
                "rqm: migration ~s failed but no rollback needed (status: ~tp)",
                [format_migration_id(MigrationId), OtherStatus]
            ),
            error({migration_failed_no_rollback, {errors, Errors}})
    end.

%% Each node's queues, as #{Node => [Resource]}, or the first node lost
%% before every node reported.
wait_for_total_queue_count(Gatherer, Nodes) ->
    wait_for_total_queue_count(Gatherer, length(Nodes), #{}).

wait_for_total_queue_count(Gatherer, 0, Acc) ->
    ok = rqm_gatherer:stop(Gatherer),
    {ok, Acc};
wait_for_total_queue_count(Gatherer, NodeCount, Acc0) ->
    case rqm_gatherer:out(Gatherer) of
        {value, {ok, {node_queues, Node, Resources}}} ->
            wait_for_total_queue_count(Gatherer, NodeCount - 1, Acc0#{Node => Resources});
        {value, {error, Lost}} when
            element(1, Lost) =:= node_down; element(1, Lost) =:= dispatch_failed
        ->
            {node_lost, element(2, Lost), Lost, Acc0};
        Unexpected ->
            error({unexpected_value, Unexpected})
    end.

%% Until stopped, puts an error in each of Gatherers for the first of Nodes
%% to fail, so that a wait for a result that node can no longer send ends, and
%% fails the migration through its usual path, rather than waiting forever
%% (#234). A node fails if it goes down, which a partition looks like too, or
%% if its worker pool exits while it stays connected, as when the plugin or
%% the broker app is stopped on it, since that ends every task it runs (#287).
%% A node that is already down, or runs no worker pool when the watch starts,
%% is reported at once. Either is reported as {node_down, Node}.
%%
%% A dispatch process started through spawn_dispatch/3 that exits other than
%% normally is reported as {dispatch_failed, Node, Reason} (#287). Each node
%% is reported once, for its first failure.
start_node_watch(Gatherers0, Nodes) ->
    Gatherers = lists:flatten([Gatherers0]),
    Self = self(),
    Ref = make_ref(),
    Pool = rqm_config:worker_pool_name(),
    Watch = spawn_link(fun() ->
        _ = [erlang:monitor_node(N, true) || N <- Nodes, N =/= node()],
        Pools = maps:from_list([{erlang:monitor(process, {Pool, N}), N} || N <- Nodes]),
        Self ! {Ref, watching},
        node_watch_loop(Gatherers, Pools, #{})
    end),
    receive
        {Ref, watching} -> Watch
    end.

node_watch_loop(Gatherers, Monitors, Reported) ->
    receive
        {nodedown, Node} ->
            ?LOG_ERROR("rqm: node ~tp went down during the migration", [Node]),
            report(Gatherers, Node, {node_down, Node}, Monitors, Reported);
        {spawn_dispatch, From, Ref, Node, {M, F, A}} ->
            %% Monitored as it starts, so that no exit goes unseen.
            {Pid, MRef} = spawn_monitor(Node, M, F, A),
            From ! {Ref, Pid},
            node_watch_loop(Gatherers, Monitors#{MRef => {dispatch, Node}}, Reported);
        {'DOWN', MRef, process, _, Reason} when is_map_key(MRef, Monitors) ->
            case maps:get(MRef, Monitors) of
                {dispatch, _Node} when Reason =:= normal ->
                    %% It reported, or failed through its own catch.
                    node_watch_loop(Gatherers, maps:remove(MRef, Monitors), Reported);
                {dispatch, Node} when Reason =:= noconnection ->
                    ?LOG_ERROR("rqm: node ~tp went down during the migration", [Node]),
                    report(
                        Gatherers, Node, {node_down, Node}, maps:remove(MRef, Monitors), Reported
                    );
                {dispatch, Node} ->
                    ?LOG_ERROR("rqm: the migration's dispatch on node ~tp failed: ~tp", [
                        Node, Reason
                    ]),
                    report(
                        Gatherers,
                        Node,
                        {dispatch_failed, Node, Reason},
                        maps:remove(MRef, Monitors),
                        Reported
                    );
                Node when Reason =:= noproc ->
                    ?LOG_ERROR(
                        "rqm: the migration worker pool is not running on node ~tp", [Node]
                    ),
                    report(
                        Gatherers, Node, {node_down, Node}, maps:remove(MRef, Monitors), Reported
                    );
                Node ->
                    ?LOG_ERROR(
                        "rqm: the migration worker pool on node ~tp exited during the "
                        "migration: ~tp",
                        [Node, Reason]
                    ),
                    report(
                        Gatherers, Node, {node_down, Node}, maps:remove(MRef, Monitors), Reported
                    )
            end
    end.

report(Gatherers, Node, _Error, Monitors, Reported) when is_map_key(Node, Reported) ->
    node_watch_loop(Gatherers, Monitors, Reported);
report(Gatherers, Node, Error, Monitors, Reported) ->
    lists:foreach(fun(G) -> ok = rqm_gatherer:in(G, {error, Error}) end, Gatherers),
    node_watch_loop(Gatherers, Monitors, Reported#{Node => true}).

%% Spawns M:F(A...) on Node through Watch, which watches it from its start
%% until Watch is stopped. Returns the process and a monitor on it, as
%% spawn_monitor/4 does.
spawn_dispatch(Watch, Node, {M, F, A}) when is_atom(M), is_atom(F), is_list(A) ->
    Ref = make_ref(),
    Watch ! {spawn_dispatch, self(), Ref, Node, {M, F, A}},
    receive
        {Ref, Pid} -> {Pid, erlang:monitor(process, Pid)}
    end.

stop_node_watch(Watch) ->
    true = unlink(Watch),
    true = exit(Watch, kill),
    ok.

wait_for_per_queue_migration_results(Gatherer, TotalQueueCount) ->
    wait_for_per_queue_migration_results(Gatherer, TotalQueueCount, false, false, []).

wait_for_per_queue_migration_results(Gatherer, 0, true = _IsError, _IsInterrupted, Acc) ->
    ok = rqm_gatherer:stop(Gatherer),
    {error, Acc};
wait_for_per_queue_migration_results(Gatherer, 0, false = _IsError, true = _IsInterrupted, Acc) ->
    ok = rqm_gatherer:stop(Gatherer),
    {interrupted, Acc};
wait_for_per_queue_migration_results(Gatherer, 0, false = _IsError, false = _IsInterrupted, Acc) ->
    ok = rqm_gatherer:stop(Gatherer),
    {ok, Acc};
wait_for_per_queue_migration_results(Gatherer, TotalQueueCount, IsError, IsInterrupted, Acc0) ->
    case rqm_gatherer:out(Gatherer) of
        empty ->
            Acc1 = [ok | Acc0],
            wait_for_per_queue_migration_results(
                Gatherer, TotalQueueCount - 1, IsError, IsInterrupted, Acc1
            );
        {value, ok} ->
            Acc1 = [ok | Acc0],
            wait_for_per_queue_migration_results(
                Gatherer, TotalQueueCount - 1, IsError, IsInterrupted, Acc1
            );
        {value, {ok, _, _} = Val} ->
            Acc1 = [Val | Acc0],
            wait_for_per_queue_migration_results(
                Gatherer, TotalQueueCount - 1, IsError, IsInterrupted, Acc1
            );
        {value, {aborted, _, interrupted} = Val} ->
            Acc1 = [Val | Acc0],
            wait_for_per_queue_migration_results(
                Gatherer, TotalQueueCount - 1, IsError, true, Acc1
            );
        {value, {error, _, _} = Val} ->
            Acc1 = [Val | Acc0],
            wait_for_per_queue_migration_results(
                Gatherer, TotalQueueCount - 1, true, IsInterrupted, Acc1
            );
        {value, {aborted, _, _} = Val} ->
            Acc1 = [Val | Acc0],
            wait_for_per_queue_migration_results(
                Gatherer, TotalQueueCount - 1, true, IsInterrupted, Acc1
            );
        {value, {error, {node_down, Node} = Lost}} ->
            {node_lost, Node, Lost};
        {value, {error, {dispatch_failed, Node, _} = Lost}} ->
            {node_lost, Node, Lost};
        Other ->
            ?LOG_WARNING("rqm: unexpected gatherer result: ~tp", [Other]),
            Acc1 = [Other | Acc0],
            wait_for_per_queue_migration_results(
                Gatherer, TotalQueueCount - 1, true, IsInterrupted, Acc1
            )
    end.

start_migration_on_each_node(
    [], _QueueCountGatherer, _Gatherer, _Opts, _Watch, Acc
) ->
    {ok, Acc};
start_migration_on_each_node(
    [{Node, NodeBatchSize} | Rest],
    QueueCountGatherer,
    Gatherer,
    #migration_opts{} = Opts,
    Watch,
    Acc0
) ->
    ok = rqm_gatherer:fork(QueueCountGatherer),
    %% This process coordinates the migration (#285).
    Args = [
        QueueCountGatherer, Gatherer, NodeBatchSize, Opts, self()
    ],
    PidAndRef = spawn_dispatch(Watch, Node, {?MODULE, start_migration_on_node, Args}),
    Acc1 = [PidAndRef | Acc0],
    start_migration_on_each_node(
        Rest, QueueCountGatherer, Gatherer, Opts, Watch, Acc1
    ).

%% The dispatch counts as migration work on this node, so that its listeners
%% are not resumed while it hands queues to the worker pool. It does not start
%% if this node already knows Coordinator is lost (#285).
start_migration_on_node(
    QueueCountGatherer,
    Gatherer,
    NodeBatchSize,
    #migration_opts{migration_id = MigrationId} = Opts,
    Coordinator
) ->
    case rqm_listener_guard:work_begin({Coordinator, MigrationId}) of
        {ok, Ticket} ->
            try
                start_node_queues(QueueCountGatherer, Gatherer, NodeBatchSize, Opts)
            catch
                Class:Reason:Stack ->
                    %% Reported to both gatherers, so that the coordinator
                    %% waits neither for this node's count nor, if it has
                    %% the count, for queues this node did not start (#287).
                    ?LOG_ERROR("rqm: dispatch on node ~tp failed: ~tp:~tp~n~tp", [
                        node(), Class, Reason, Stack
                    ]),
                    Failed = {error, {dispatch_failed, node(), {Class, Reason}}},
                    ok = rqm_gatherer:in(Gatherer, Failed),
                    ok = rqm_gatherer:in(QueueCountGatherer, Failed),
                    ok = rqm_gatherer:finish(QueueCountGatherer)
            after
                rqm_listener_guard:work_done(Ticket)
            end;
        {error, coordinator_lost} ->
            %% A failed dispatch, so that the coordinator, if it still runs,
            %% fails the migration rather than wait for this node (#287).
            Refused = {error, {dispatch_failed, node(), coordinator_lost}},
            ok = rqm_gatherer:in(QueueCountGatherer, Refused),
            ok = rqm_gatherer:finish(QueueCountGatherer)
    end.

start_node_queues(
    QueueCountGatherer,
    Gatherer,
    NodeBatchSize,
    #migration_opts{
        vhost = VHost,
        migration_id = MigrationId,
        batch_order = BatchOrder,
        queue_names = QueueNames,
        unsuitable_queues = UnsuitableQueues
    } = Opts
) ->
    ?LOG_DEBUG(
        "rqm: node ~tp starting migration ~s for vhost ~tp (batch: ~p, order: ~p)",
        [node(), format_migration_id(MigrationId), VHost, NodeBatchSize, BatchOrder]
    ),

    % The same selection as the pre-migration checks, scoped to the queues
    % led from this node. Skipped queues are the ones the checks recorded.
    % Only durable queues can be migrated, so read the durable queues, as
    % before: reading every queue would log a warning for each transient one.
    AllQueues = rabbit_db_queue:get_all_by_type_and_node(VHost, rabbit_classic_queue, node()),
    SelectedQueues = rqm_checks:select_migration_queues(
        AllQueues, QueueNames, fun log_ineligible_queue/2
    ),
    UnskippedQueues = rqm_checks:exclude_skipped(SelectedQueues, UnsuitableQueues),
    QueuesToMigrate = sort_and_limit_queues(
        UnskippedQueues, rqm_checks:batch_limit(NodeBatchSize, QueueNames), BatchOrder
    ),

    QueueCount = length(QueuesToMigrate),
    SkippedByStatus = length(SelectedQueues) - length(UnskippedQueues),
    SkippedByBatch = length(UnskippedQueues) - QueueCount,

    ?LOG_INFO(
        "rqm: node ~tp queue summary for migration ~s: ~w total classic, ~w eligible, ~w skipped (status), ~w excluded (batch), ~w to migrate",
        [
            node(),
            format_migration_id(MigrationId),
            length(AllQueues),
            length(SelectedQueues),
            SkippedByStatus,
            SkippedByBatch,
            QueueCount
        ]
    ),

    %% Reported before the queues start, so that if this node is lost, the
    %% coordinator knows which of the migration's queues were its (#287). The
    %% coordinator waits for every dispatch to end before it waits for the
    %% queues' results, so each queue's fork comes first.
    NodeQueues = {ok, {node_queues, node(), [amqqueue:get_name(Q) || Q <- QueuesToMigrate]}},
    % Update the migration record with the number of queues in a transaction
    case QueueCount > 0 of
        true ->
            % Update total queue count in the migration record and create queue status records
            case rqm_db:update_migration_with_queues(MigrationId, QueuesToMigrate, VHost) of
                {atomic, {ok, UpdatedQueueCount}} ->
                    ?LOG_DEBUG("rqm: updated migration record with ~w queues", [
                        UpdatedQueueCount
                    ]);
                Other ->
                    ?LOG_WARNING("rqm: unexpected result when updating migration record: ~tp", [
                        Other
                    ])
            end,
            ok = rqm_gatherer:in(QueueCountGatherer, NodeQueues),
            % Process the eligible queues
            process_queues_for_migration(QueuesToMigrate, Gatherer, Opts);
        false ->
            ok = rqm_gatherer:in(QueueCountGatherer, NodeQueues)
    end,
    %% NB: *must* do this after calling process_queues_for_migration,
    %% to ensure rqm_gatherer:fork(Gatherer) is called before finishing the
    %% QueueCountGatherer
    ok = rqm_gatherer:finish(QueueCountGatherer).

process_queues_for_migration([], _Gatherer, _Opts) ->
    ok;
process_queues_for_migration([ClassicQ | Rest], Gatherer, #migration_opts{} = Opts) ->
    MigrationFun = fun() -> do_migration(ClassicQ, Gatherer, Opts) end,
    ok = rqm_gatherer:fork(Gatherer),
    case submit_migration_work(MigrationFun) of
        ok -> ok;
        %% Raised to the dispatch, which reports this node's failure.
        {error, no_pool} -> error({worker_pool_not_running, node()})
    end,
    process_queues_for_migration(Rest, Gatherer, Opts).

%% Every queue a worker takes on must report exactly one result to the
%% gatherer, or the coordinator waits for it forever.
do_migration(ClassicQ, Gatherer, #migration_opts{migration_id = MigrationId} = Opts) ->
    Resource = amqqueue:get_name(ClassicQ),
    Result =
        try
            migrate_queue(ClassicQ, Resource, Opts)
        catch
            Class:Reason:Stack ->
                worker_crashed(Resource, MigrationId, undefined, Class, Reason, Stack)
        end,
    ok = rqm_gatherer:in(Gatherer, Result),
    ok = rqm_gatherer:finish(Gatherer),
    Result.

%% Whether work on a queue may start or go on: only while its migration is
%% in_progress. Otherwise the reason it stops, by the migration's status.
migration_abort_reason(MigrationId) ->
    case rqm_db:is_current_status(MigrationId, in_progress) of
        true ->
            proceed;
        false ->
            case rqm_db:get_migration_status_value(MigrationId) of
                interrupted -> {aborted, interrupted};
                rollback_pending -> {aborted, rollback_pending};
                _ -> {aborted, migration_stopped}
            end
    end.

%% No work starts on a queue unless its migration is still in_progress.
migrate_queue(ClassicQ, Resource, #migration_opts{migration_id = MigrationId} = Opts) ->
    case migration_abort_reason(MigrationId) of
        {aborted, interrupted} ->
            ?LOG_INFO("rqm: skipping migration for ~ts - migration interrupted", [
                rabbit_misc:rs(Resource)
            ]),
            {aborted, Resource, interrupted};
        {aborted, rollback_pending} ->
            ?LOG_ERROR("rqm: aborting migration for ~ts - rollback pending", [
                rabbit_misc:rs(Resource)
            ]),
            {aborted, Resource, rollback_pending};
        {aborted, migration_stopped} ->
            ?LOG_ERROR(
                "rqm: aborting migration for ~ts - overall migration no longer in progress",
                [rabbit_misc:rs(Resource)]
            ),
            {aborted, Resource, migration_stopped};
        proceed ->
            do_migration_work(ClassicQ, Resource, Opts)
    end.

do_migration_work(ClassicQ, Resource, #migration_opts{migration_id = MigrationId} = Opts0) ->
    %% The queue's one time budget: the worker waits this long for the child,
    %% and the child's shovel waits take what is left of it (#181).
    Opts = Opts0#migration_opts{
        queue_deadline = erlang:monotonic_time(millisecond) + queue_budget_ms()
    },
    ?LOG_DEBUG(
        "rqm: starting work on ~ts (migration ~s, node ~tp)",
        [rabbit_misc:rs(Resource), format_migration_id(MigrationId), node()]
    ),
    Ref = make_ref(),
    PPid = self(),

    % Store original queue metadata for potential rollback
    ?LOG_DEBUG("rqm: storing original metadata for ~ts", [rabbit_misc:rs(Resource)]),
    OriginalArgs = amqqueue:get_arguments(ClassicQ),
    OriginalBindings = rabbit_binding:list_for_destination(Resource),
    {ok, _} = rqm_db:store_original_queue_metadata(
        Resource, MigrationId, OriginalArgs, OriginalBindings
    ),
    ?LOG_DEBUG(
        "rqm: stored ~w bindings for ~ts",
        [length(OriginalBindings), rabbit_misc:rs(Resource)]
    ),

    ?LOG_DEBUG("rqm: marking ~ts as in_progress", [rabbit_misc:rs(Resource)]),
    {ok, TotalMessageCount} = rqm_db:get_message_count(Resource, ?QUEUE_INFO_TIMEOUT_MS),
    ?LOG_DEBUG(
        "rqm: ~ts has ~w messages to migrate",
        [rabbit_misc:rs(Resource), TotalMessageCount]
    ),
    {ok, Status} = rqm_db:update_queue_status_started(Resource, MigrationId, TotalMessageCount),

    Fun = fun() ->
        ok = kill_child_with_worker(PPid, self()),
        % Note:
        % In testing, it has been observed that some shovels exit with the following reason
        % when they are stopping:
        %
        % exit:{{{badmatch,[]},[{mirrored_supervisor,child,2,...
        %
        % This is caught in the "catch" clause of this function.
        ?LOG_DEBUG(
            "rqm: worker starting for ~ts (migration ~s)",
            [rabbit_misc:rs(Resource), format_migration_id(MigrationId)]
        ),
        % Checked again: since migrate_queue/3 checked, this worker stored the
        % queue's original metadata, read its message count and wrote its
        % started record, and the migration can have been interrupted or
        % failed meanwhile.
        _ =
            try
                case migration_abort_reason(MigrationId) of
                    {aborted, interrupted} ->
                        ?LOG_INFO(
                            "rqm: skipping migration work for ~ts - migration interrupted",
                            [rabbit_misc:rs(Resource)]
                        ),
                        PPid ! {self(), Ref, {aborted, Resource, interrupted}};
                    {aborted, rollback_pending} ->
                        ?LOG_WARNING(
                            "rqm: aborting migration work for ~ts - rollback pending",
                            [rabbit_misc:rs(Resource)]
                        ),
                        PPid ! {self(), Ref, {aborted, Resource, rollback_pending}};
                    {aborted, migration_stopped} ->
                        ?LOG_WARNING(
                            "rqm: aborting migration work for ~ts - status changed during startup",
                            [rabbit_misc:rs(Resource)]
                        ),
                        PPid ! {self(), Ref, {aborted, Resource, migration_stopped}};
                    proceed ->
                        try
                            % Check for zero-message optimization
                            {ok, QuorumQ} =
                                case TotalMessageCount of
                                    0 ->
                                        ?LOG_DEBUG(
                                            "rqm: ~ts has zero messages, using fast-path migration",
                                            [rabbit_misc:rs(Resource)]
                                        ),
                                        migrate_empty_queue_fast_path(
                                            ClassicQ, Resource, Status, Opts
                                        );
                                    _ ->
                                        % Existing two-phase migration process
                                        migrate_with_messages(ClassicQ, Resource, Status, Opts)
                                end,
                            PPid ! {self(), Ref, {ok, Resource, qstr(QuorumQ)}}
                        catch
                            Class:Reason:Stack ->
                                ?LOG_ERROR(
                                    "rqm: exception in ~ts (migration ~s): ~tp:~tp",
                                    [
                                        rabbit_misc:rs(Resource),
                                        format_migration_id(MigrationId),
                                        Class,
                                        Reason
                                    ]
                                ),
                                ?LOG_ERROR("~tp", [Stack]),

                                case Reason of
                                    {queue_not_found, _} ->
                                        ?LOG_WARNING("rqm: ~ts was deleted during migration", [
                                            rabbit_misc:rs(Resource)
                                        ]);
                                    {timeout, _} ->
                                        ?LOG_WARNING("rqm: timeout occurred for ~ts", [
                                            rabbit_misc:rs(Resource)
                                        ]);
                                    _ ->
                                        ?LOG_ERROR("rqm: unexpected error for ~ts: ~tp", [
                                            rabbit_misc:rs(Resource), Reason
                                        ])
                                end,

                                ok = fail_queue(
                                    Resource, MigrationId, Status, Class, Reason, Stack
                                ),
                                PPid ! {self(), Ref, {error, Resource, {Class, Reason, Stack}}}
                        end
                end
            catch
                CrashClass:CrashReason:CrashStack ->
                    PPid !
                        {
                            self(),
                            Ref,
                            worker_crashed(
                                Resource, MigrationId, Status, CrashClass, CrashReason, CrashStack
                            )
                        }
            end
    end,

    ?LOG_DEBUG("rqm: spawning worker process for ~ts", [rabbit_misc:rs(Resource)]),
    % Note: must be in its own process to handle ra event messages
    {CPid, MRef} = spawn_monitor(Fun),
    ?LOG_DEBUG(
        "rqm: waiting for worker completion for ~ts (timeout: ~w periods)",
        [rabbit_misc:rs(Resource), worker_wait_periods()]
    ),
    Result =
        case wait_for_migration(CPid, Ref, Resource, worker_wait_periods()) of
            {error, _, timeout} = Timeout ->
                completed_after_budget(stop_child(CPid, Ref, Timeout), Resource, MigrationId);
            {child_exited, ExitReason} ->
                child_exited(Resource, MigrationId, Status, ExitReason);
            Reported ->
                Reported
        end,
    true = erlang:demonitor(MRef, [flush]),

    case Result of
        {ok, _QueueResource, QueueName} ->
            ?LOG_DEBUG("rqm: migrated queue ~tp", [QueueName]),
            Result;
        {error, QueueResource, timeout} ->
            ?LOG_ERROR("rqm: failed for ~ts: ~tp", [rabbit_misc:rs(QueueResource), timeout]),
            % The child never reported, and, killed, it did not clear the
            % shovel it may have been running (#214). Marked first: clearing
            % can take minutes.
            TimedOut = fail_timed_out_queue(Resource, MigrationId, Status),
            ok = clear_migration_shovels(Resource),
            TimedOut;
        {error, QueueResource, ErrorDetails} ->
            ?LOG_ERROR("rqm: failed for ~ts: ~tp", [rabbit_misc:rs(QueueResource), ErrorDetails]),
            Result;
        {aborted, QueueResource, Reason} ->
            ?LOG_ERROR("rqm: aborted for ~ts: ~tp", [rabbit_misc:rs(QueueResource), Reason]),
            Result
    end.

%% A crash that the migration steps did not handle. Status is undefined when
%% the crash came before the queue status record was written.
worker_crashed(Resource, MigrationId, Status, Class, Reason, Stack) ->
    ?LOG_ERROR(
        "rqm: exception in ~ts (migration ~s): ~tp:~tp",
        [rabbit_misc:rs(Resource), format_migration_id(MigrationId), Class, Reason]
    ),
    ?LOG_ERROR("~tp", [Stack]),
    ok = fail_queue(Resource, MigrationId, Status, Class, Reason, Stack),
    {error, Resource, {Class, Reason, Stack}}.

%% The child ended without reporting, killed by an exit signal. It did not
%% clear the shovel it may have been running, which would otherwise go on
%% moving messages once listeners are resumed. The queue is marked failed
%% first, because clearing a shovel can take minutes on a contended lock
%% (#214), unless the child had already marked it failed, whose error is kept
%% (#286).
child_exited(Resource, MigrationId, Status, Reason) ->
    ?LOG_ERROR(
        "rqm: worker for ~ts (migration ~s) exited without reporting: ~tp",
        [rabbit_misc:rs(Resource), format_migration_id(MigrationId), Reason]
    ),
    Failed =
        case recorded_failure(Resource, MigrationId, "when its worker exited") of
            {ok, Error} ->
                {error, Resource, Error};
            none ->
                ok = fail_queue(Resource, MigrationId, Status, exit, Reason, []),
                {error, Resource, {exit, Reason, []}}
        end,
    ok = clear_migration_shovels(Resource),
    Failed.

%% Never raises: the caller must still report to the gatherer. Each shovel is
%% cleared in a short-lived process of its own: stopping a shovel takes a
%% global lock that a failed stop can leave held, and global releases it only
%% when its holder exits, which a pool worker does not. A clear that takes too
%% long is left to finish rather than killed: killed after deleting the
%% shovel's parameter, it would leave the shovel running with nothing left to
%% find it by.
clear_migration_shovels(Resource) ->
    lists:foreach(
        fun(Phase) -> clear_migration_shovel(Resource, Phase) end,
        [phase_one, phase_two]
    ).

clear_migration_shovel(Resource, Phase) ->
    {Pid, MRef} = spawn_monitor(fun() -> clear_migration_shovel_now(Resource, Phase) end),
    receive
        {'DOWN', MRef, process, Pid, _} -> ok
    after ?CLEAR_SHOVELS_TIMEOUT_MS ->
        true = erlang:demonitor(MRef, [flush]),
        ?LOG_ERROR("rqm: still clearing the ~ts migration shovel of ~ts, continuing", [
            Phase, rabbit_misc:rs(Resource)
        ])
    end,
    ok.

clear_migration_shovel_now(#resource{virtual_host = VHost} = Resource, Phase) ->
    ShovelName = create_migration_shovel_name(Resource, Phase),
    try
        case rabbit_runtime_parameters:lookup(VHost, <<"shovel">>, ShovelName) of
            %% A shovel can run on after its parameter is gone (#214).
            not_found -> rqm_shovel:stop_if_running(VHost, ShovelName);
            _ -> rqm_shovel:cleanup(ShovelName, VHost)
        end
    catch
        Class:Reason ->
            ?LOG_ERROR("rqm: could not clear shovel ~ts: ~tp:~tp", [
                ShovelName, Class, Reason
            ])
    end.

%% The child is monitored, not linked: an exit signal that kills it then
%% cannot also kill the worker before it reports. The child must still not
%% outlive the worker, as it did not when they were linked, so it starts this
%% guard before anything else; a worker already gone is reported to the guard
%% at once.
kill_child_with_worker(PPid, CPid) ->
    _ = spawn(fun() ->
        PMRef = erlang:monitor(process, PPid),
        CMRef = erlang:monitor(process, CPid),
        receive
            {'DOWN', PMRef, process, PPid, _} -> exit(CPid, kill);
            {'DOWN', CMRef, process, CPid, _} -> ok
        end
    end),
    ok.

%% A child can complete its queue after the budget ends but before it
%% reports. Its queue then exists as a quorum queue and is marked completed,
%% so report it so (#181). complete_queue/2 counts the queue after marking it;
%% mark and count again in case the child was killed in between. A Mnesia
%% fault does not crash the worker (#269): if the status cannot be read, the
%% timeout is reported, so that the queue's shovels are still cleared; once
%% it reads completed, the queue is reported completed even if writing it
%% again fails.
completed_after_budget({error, _, timeout} = Timeout, Resource, MigrationId) ->
    case read_queue_status(Resource, MigrationId) of
        {ok, #queue_migration_status{status = completed}} ->
            ?LOG_WARNING(
                "rqm: ~ts completed just as its time ran out; reporting it completed",
                [rabbit_misc:rs(Resource)]
            ),
            ok = mark_completed_again(Resource, MigrationId),
            {ok, Resource, rabbit_misc:rs(Resource)};
        _ ->
            Timeout
    end;
completed_after_budget(Reported, _Resource, _MigrationId) ->
    Reported.

read_queue_status(Resource, MigrationId) ->
    try
        rqm_db:get_queue_status(Resource, MigrationId)
    catch
        Class:Reason ->
            ?LOG_WARNING(
                "rqm: could not tell whether ~ts completed as its time ran out: ~tp:~tp",
                [rabbit_misc:rs(Resource), Class, Reason]
            ),
            {error, Reason}
    end.

%% Written again: the child can be killed after writing this node's copy of
%% the record and before the others.
mark_completed_again(Resource, MigrationId) ->
    try
        {ok, _} = rqm_db:update_queue_status_completed(Resource, MigrationId),
        {ok, _} = rqm_db:update_migration_completed_count(MigrationId),
        ok
    catch
        Class:Reason ->
            ?LOG_WARNING(
                "rqm: could not mark ~ts completed again after its time ran out: ~tp:~tp",
                [rabbit_misc:rs(Resource), Class, Reason]
            )
    end.

queue_budget_ms() ->
    rqm_config:queue_migration_timeout_ms() * rqm_config:queue_migration_timeout_retries().

%% The worker waits the budget, then long enough on top of it for a child
%% whose shovel wait timed out to clear its shovel, which can take
%% CLEAR_SHOVELS_TIMEOUT_MS on a contended shovel lock, and report (#181).
worker_wait_periods() ->
    PeriodMs = rqm_config:queue_migration_timeout_ms(),
    rqm_config:queue_migration_timeout_retries() +
        (?CLEAR_SHOVELS_TIMEOUT_MS + PeriodMs - 1) div PeriodMs + 1.

%% Kills a child that did not report in time. A child can report just before
%% it is killed; that result is used, and taking it out of the mailbox matters
%% because a pool worker stops on any message it does not expect. The child's
%% messages arrive before its 'DOWN', so none can come later.
stop_child(CPid, Ref, Timeout) ->
    MRef = erlang:monitor(process, CPid),
    unlink(CPid),
    exit(CPid, kill),
    receive
        {'DOWN', MRef, process, CPid, _} -> ok
    end,
    receive
        {CPid, Ref, Late} -> Late
    after 0 -> Timeout
    end.

%% A child can mark its queue failed and be stopped before it reports. Its
%% reason is then kept rather than replaced by the worker's timeout, and is
%% what the worker reports, so that the migration's error names it too
%% (#260). The migration is marked rollback_pending in case the child was
%% stopped before it did so. Returns the result to report; never raises,
%% like fail_queue/6.
fail_timed_out_queue(Resource, MigrationId, Status) ->
    case recorded_failure(Resource, MigrationId, "when its time ran out") of
        {ok, Error} ->
            {error, Resource, Error};
        none ->
            ok = fail_queue(Resource, MigrationId, Status, error, timeout, []),
            {error, Resource, timeout}
    end.

%% A child stopped before it reported may already have marked its queue
%% failed. Its error is then kept, rather than replaced by the reason it was
%% stopped, and the migration is marked rollback_pending with it (#263, #286).
%% Returns none when the queue's record does not say failed. Never raises.
recorded_failure(Resource, MigrationId, When) ->
    Recorded =
        try
            rqm_db:get_queue_status(Resource, MigrationId)
        catch
            _:_ -> {error, unavailable}
        end,
    case Recorded of
        {ok, #queue_migration_status{status = failed, error = Error}} ->
            ?LOG_ERROR(
                "rqm: ~ts was already marked failed ~ts; keeping its error",
                [rabbit_misc:rs(Resource), When]
            ),
            try
                {ok, _} = rqm_db:update_migration_rollback_pending(MigrationId, Error)
            catch
                Class:Reason ->
                    ?LOG_ERROR("rqm: could not mark migration ~s rollback_pending: ~tp:~tp", [
                        format_migration_id(MigrationId), Class, Reason
                    ])
            end,
            {ok, Error};
        _ ->
            none
    end.

%% Marks the queue failed and the migration rollback_pending. Never raises:
%% the caller must still report to the gatherer, and a retry would mark the
%% queue a second time.
fail_queue(Resource, MigrationId, Status, Class, Reason, Stack) ->
    try
        mark_queue_failed(Resource, MigrationId, Status, Class, Reason, Stack)
    catch
        FailClass:FailReason ->
            ?LOG_ERROR("rqm: could not mark ~ts as failed: ~tp:~tp", [
                rabbit_misc:rs(Resource), FailClass, FailReason
            ])
    end,
    ok.

mark_queue_failed(Resource, MigrationId, Status, Class, Reason, Stack) ->
    {StartedAt, TotalMessages, MigratedMessages} =
        case Status of
            #queue_migration_status{
                started_at = S, total_messages = T, migrated_messages = M
            } ->
                {S, T, M};
            undefined ->
                {undefined, 0, 0}
        end,
    ?LOG_DEBUG("rqm: marking ~ts as failed", [rabbit_misc:rs(Resource)]),
    {ok, _} = rqm_db:update_queue_status_failed(
        Resource,
        MigrationId,
        StartedAt,
        TotalMessages,
        MigratedMessages,
        {Class, Reason, Stack}
    ),

    % Any failed queue means the whole migration must be rolled back. Every
    % failure sets rollback_pending; the migration keeps the last failure's error.
    ?LOG_CRITICAL(
        "rqm: CRITICAL - failure detected for ~ts, setting migration status to rollback_pending",
        [rabbit_misc:rs(Resource)]
    ),
    ErrorReason = format_migration_error(Class, Reason),
    {ok, _} = rqm_db:update_migration_rollback_pending(MigrationId, ErrorReason),
    ?LOG_DEBUG("rqm: migration ~tp status updated to rollback_pending", [MigrationId]),
    ok.

%% Waits Retries times queue_migration_timeout_ms for the child's result.
%% Other messages do not extend a wait. The child's result arrives before its
%% 'DOWN', so a 'DOWN' first means it never reported.
wait_for_migration(_CPid, _Ref, Resource, 0) ->
    ?LOG_ERROR("rqm: final do_migration timeout!"),
    {error, Resource, timeout};
wait_for_migration(CPid, Ref, Resource, Retries) ->
    Deadline = erlang:monotonic_time(millisecond) + rqm_config:queue_migration_timeout_ms(),
    wait_for_migration(CPid, Ref, Resource, Retries, Deadline).

wait_for_migration(CPid, Ref, Resource, Retries0, Deadline) ->
    Timeout = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {CPid, Ref, {ok, QueueResource, QName}} ->
            ?LOG_DEBUG("rqm: migrated queue ~tp", [QName]),
            {ok, QueueResource, QName};
        {CPid, Ref, {error, QueueResource, ErrorDetails}} ->
            ?LOG_ERROR("rqm: failed for ~ts: ~tp", [rabbit_misc:rs(QueueResource), ErrorDetails]),
            {error, QueueResource, ErrorDetails};
        {CPid, Ref, {aborted, QueueResource, Reason}} ->
            ?LOG_ERROR("rqm: aborted for ~ts: ~tp", [rabbit_misc:rs(QueueResource), Reason]),
            {aborted, QueueResource, Reason};
        {'DOWN', _MRef, process, CPid, Reason} ->
            {child_exited, Reason};
        Other ->
            ?LOG_DEBUG("rqm: handled other message: ~tp", [Other]),
            wait_for_migration(CPid, Ref, Resource, Retries0, Deadline)
    after Timeout ->
        Retries1 = Retries0 - 1,
        ?LOG_ERROR("rqm: do_migration timeout, retrying. Retries remaining: ~B", [Retries1]),
        wait_for_migration(CPid, Ref, Resource, Retries1)
    end.

migrate_to_tmp_qq(FinalResource, Q, #migration_opts{} = Opts) ->
    AddTmpPrefixFun = fun rqm_queue_naming:add_temp_prefix/2,
    migrate(FinalResource, Q, AddTmpPrefixFun, phase_one, Opts).

tmp_qq_to_qq(FinalResource, Q, #migration_opts{} = Opts) ->
    RemoveTmpPrefixFun = fun rqm_queue_naming:remove_temp_prefix/2,
    migrate(FinalResource, Q, RemoveTmpPrefixFun, phase_two, Opts).

migrate_empty_queue_fast_path(ClassicQ, Resource, _Status, #migration_opts{
    migration_id = MigrationId
}) ->
    ?LOG_DEBUG("rqm: fast-path migration for empty ~ts", [rabbit_misc:rs(Resource)]),

    % Create final quorum queue directly (skip temporary queue)

    % Same name as original
    FinalResource = Resource,
    NewArgs = convert_args(amqqueue:get_arguments(ClassicQ)),

    % Copy bindings from classic to quorum queue
    Bindings = rabbit_binding:list_for_destination(Resource),
    ?LOG_DEBUG("rqm: copying ~w bindings for ~ts", [length(Bindings), rabbit_misc:rs(Resource)]),

    % Delete the source classic queue first (safe because AMQP is blocked)
    ok = delete_source_queue(ClassicQ, Resource),

    % Create the final quorum queue (no name conflict now)
    NewQ =
        case declare_quorum_queue(FinalResource, NewArgs) of
            {new, Queue} ->
                ?LOG_DEBUG("rqm: created final quorum ~ts", [rabbit_misc:rs(FinalResource)]),
                Queue;
            {existing, Queue} ->
                ?LOG_DEBUG("rqm: using existing quorum ~ts", [rabbit_misc:rs(FinalResource)]),
                Queue
        end,

    % Add bindings to the new quorum queue
    ok = copy_bindings(Bindings, Resource, FinalResource),

    ?LOG_DEBUG("rqm: marking empty ~ts as completed", [rabbit_misc:rs(Resource)]),
    ok = complete_queue(Resource, MigrationId),

    ?LOG_DEBUG("rqm: fast-path migration completed for ~ts", [rabbit_misc:rs(Resource)]),
    {ok, NewQ}.

migrate_with_messages(ClassicQ, Resource, Status, #migration_opts{} = Opts) ->
    ?LOG_DEBUG(
        "rqm: ~ts entering phase 1 - creating temporary quorum queue",
        [rabbit_misc:rs(Resource)]
    ),
    StartTime = erlang:system_time(millisecond),
    {ok, QuorumQ0} = migrate_to_tmp_qq(Resource, ClassicQ, Opts),
    Phase1Time = erlang:system_time(millisecond) - StartTime,
    ?LOG_DEBUG(
        "rqm: ~ts phase 1 completed in ~wms",
        [rabbit_misc:rs(Resource), Phase1Time]
    ),

    ?LOG_DEBUG(
        "rqm: ~ts entering phase 2 - migrating to final quorum queue",
        [rabbit_misc:rs(Resource)]
    ),
    Phase2Start = erlang:system_time(millisecond),
    {ok, QuorumQ1} = tmp_qq_to_qq(Resource, QuorumQ0, Opts),
    Phase2Time = erlang:system_time(millisecond) - Phase2Start,
    ?LOG_DEBUG(
        "rqm: ~ts phase 2 completed in ~wms",
        [rabbit_misc:rs(Resource), Phase2Time]
    ),

    ?LOG_DEBUG("rqm: marking ~ts as completed", [rabbit_misc:rs(Resource)]),
    ok = complete_queue(Resource, Status#queue_migration_status.migration_id),

    {ok, QuorumQ1}.

%% Marks a migrated queue completed and counts it. The status record keeps
%% the migrated count that verification measured.
complete_queue(Resource, MigrationId) ->
    {ok, _} = rqm_db:update_queue_status_completed(Resource, MigrationId),
    {ok, _} = rqm_db:update_migration_completed_count(MigrationId),
    ok.

migrate(FinalResource, Q, NameFun, Phase, #migration_opts{migration_id = MigrationId} = Opts) ->
    Resource = amqqueue:get_name(Q),
    QName = Resource#resource.name,
    NewQName = NameFun(QName, MigrationId),

    ?LOG_DEBUG("rqm: migrating ~tp to ~tp", [QName, NewQName]),

    NewResource = Resource#resource{name = NewQName},

    NewArgs = convert_args(amqqueue:get_arguments(Q)),

    NewQ =
        case declare_quorum_queue(NewResource, NewArgs) of
            {new, Queue} ->
                ?LOG_DEBUG("rqm: created new queue ~ts", [rabbit_misc:rs(NewResource)]),
                Queue;
            {existing, Queue} ->
                ?LOG_WARNING("rqm: using existing queue ~ts", [rabbit_misc:rs(NewResource)]),
                Queue
        end,

    Bindings = rabbit_binding:list_for_destination(Resource),
    ok = copy_bindings(Bindings, Resource, NewResource),

    ok = migrate_queue_messages(FinalResource, Q, NewQ, Phase, Opts),

    %% Delete the source queue after successful message migration
    ok = delete_source_queue(Q, Resource),

    {ok, NewQ}.

%% Adds the source's bindings to Destination, except its default exchange
%% binding, which Destination already has. A binding that fails is logged.
copy_bindings(Bindings, Source, Destination) ->
    FilteredBindings = filter_default_bindings(Bindings, Source#resource.name),
    ?LOG_DEBUG(
        "rqm: filtered ~w default bindings, ~w remaining for ~ts",
        [
            length(Bindings) - length(FilteredBindings),
            length(FilteredBindings),
            rabbit_misc:rs(Source)
        ]
    ),
    BindingResults = [
        rabbit_binding:add(B#binding{destination = Destination}, ?RQM_ACTING_USER)
     || B <- FilteredBindings
    ],
    case [R || R <- BindingResults, R =/= ok] of
        [] ->
            ?LOG_DEBUG("rqm: successfully created ~p bindings for ~ts", [
                length(FilteredBindings), rabbit_misc:rs(Source)
            ]);
        FailedBindings ->
            ?LOG_ERROR("rqm: ~p binding(s) failed for ~ts: ~tp", [
                length(FailedBindings), rabbit_misc:rs(Source), FailedBindings
            ])
    end.

%% Declares a durable quorum queue, the temporary or the final one, with the
%% converted arguments, as the migration's acting user.
declare_quorum_queue(Resource, Args) ->
    rabbit_amqqueue:declare(Resource, true, false, Args, none, ?RQM_ACTING_USER).

%% Deletes a queue the migration has moved, or an empty one it replaces.
delete_source_queue(Q, Resource) ->
    try
        case rabbit_amqqueue:delete(Q, false, false, ?RQM_ACTING_USER) of
            {ok, _} ->
                ?LOG_DEBUG("rqm: deleted source queue ~ts", [rabbit_misc:rs(Resource)]);
            Error ->
                ?LOG_ERROR("rqm: failed to delete source queue ~ts: ~tp", [
                    rabbit_misc:rs(Resource), Error
                ]),
                error({failed_to_delete_source_queue, Resource, Error})
        end
        %% LRB this really shouldn't be necessary
        %% See mqtt_node.erl line 167
    catch
        exit:{{shutdown, delete}, Stack} ->
            ?LOG_WARNING("rqm: unexpected exit when deleting QQ ~tp", [Stack])
    end.

migrate_queue_messages(FinalResource, OldQ, NewQ, Phase, #migration_opts{} = Opts) ->
    ok = migrate_queue_messages_with_shovel(FinalResource, OldQ, NewQ, Phase, Opts).

migrate_queue_messages_with_shovel(FinalResource, OldQ, NewQ, Phase, #migration_opts{} = Opts) ->
    OldQName = get_queue_name(OldQ),
    NewQName = get_queue_name(NewQ),
    VHost = get_vhost_from_resource(FinalResource),
    ShovelName = create_migration_shovel_name(FinalResource, Phase),

    {ok, MessagesToMigrate} = rqm_db:get_message_count(OldQ),
    {ok, DestInitialCount} = rqm_db:get_message_count(NewQ),

    ?LOG_DEBUG(
        "rqm: starting shovel-based migration from ~ts (~tp messages) to ~ts (~tp messages) (shovel: ~ts)",
        [OldQName, MessagesToMigrate, NewQName, DestInitialCount, ShovelName]
    ),

    case DestInitialCount of
        0 ->
            ok;
        Val when is_integer(Val) ->
            ?LOG_ERROR("rqm: expected 0 messages in queue ~tp, got ~tp", [NewQName, Val])
    end,

    %% Store pre-migration counts for verification
    PreMigrationCounts = #{
        source => MessagesToMigrate,
        destination => DestInitialCount,
        expected_total => MessagesToMigrate + DestInitialCount
    },

    ShovelDef = rqm_shovel:build_definition(OldQName, NewQName, MessagesToMigrate, VHost),

    try
        ?LOG_DEBUG("rqm: creating and verifying shovel ~ts", [ShovelName]),
        ok = rqm_shovel:create_and_verify(VHost, ShovelName, ShovelDef),

        ok = wait_for_shovel_completion(
            ShovelName, VHost, FinalResource, OldQ, NewQ, PreMigrationCounts, Opts
        )
    catch
        Class:Reason:Stack ->
            ?LOG_ERROR("rqm: shovel ~ts failed: ~tp:~tp", [ShovelName, Class, Reason]),
            ?LOG_ERROR("~tp", [Stack]),
            erlang:raise(Class, Reason, Stack)
    after
        rqm_shovel:cleanup(ShovelName, VHost)
    end.

%% NB: with relaxed_checks_on_redeclaration, a client redeclaring a migrated
%% queue as classic is still checked against the arguments below, so
%% convert_args/1 must keep them unchanged. From
%% deps/rabbit/src/rabbit_amqqueue.erl:
%%
%% perform_limited_equivalence_checks_on_qq_redeclaration(Q, NewArgs) ->
%%     QName = amqqueue:get_name(Q),
%%     ExistingArgs = amqqueue:get_arguments(Q),
%%     CheckTypeArgs = [<<"x-dead-letter-exchange">>,
%%                      <<"x-dead-letter-routing-key">>,
%%                      <<"x-expires">>,
%%                      <<"x-max-length">>,
%%                      <<"x-max-length-bytes">>,
%%                      <<"x-single-active-consumer">>,
%%                      <<"x-message-ttl">>],
%%     ok = rabbit_misc:assert_args_equivalence(ExistingArgs, NewArgs, QName, CheckTypeArgs).
convert_args(Args) ->
    QQType = {<<"x-queue-type">>, longstr, <<"quorum">>},
    NewArgs =
        lists:filtermap(
            fun
                %% reject-publish-dlx is not supported by quorum queues and reject-publish
                %% does not work the same way (no dead lettering). This should be caught
                %% by the compatibility checker and prevent migration.
                %% https://www.rabbitmq.com/docs/quorum-queues#dead-lettering
                ({<<"x-overflow">>, longstr, <<"reject-publish-dlx">>}) ->
                    ?LOG_WARNING(
                        "rqm: UNEXPECTED reject-publish-dlx found in convert_args/1. "
                        "This should have been caught by compatibility checking. "
                        "Converting to reject-publish (NOTE: dead lettering behavior will be lost)."
                    ),
                    {true, {<<"x-overflow">>, longstr, <<"reject-publish">>}};
                % Remove classic queue specific arguments that don't apply to quorum queues
                ({<<"x-max-priority">>, _, _}) ->
                    % Priority queues work differently in quorum queues
                    false;
                ({<<"x-queue-mode">>, _, _}) ->
                    % Lazy mode doesn't apply to quorum queues
                    false;
                ({<<"x-queue-type">>, _, _}) ->
                    % Will be replaced with quorum type
                    false;
                ({<<"x-queue-master-locator">>, _, _}) ->
                    % Master locator is classic queue specific
                    false;
                ({<<"x-queue-version">>, _, _}) ->
                    % Queue version is classic queue specific
                    false;
                % Keep all other arguments (including critical ones that will be checked)
                (Arg) ->
                    {true, Arg}
            end,
            Args
        ),
    [QQType | NewArgs].

create_migration_shovel_name(Resource, Phase) ->
    QueueName = Resource#resource.name,
    PhaseStr =
        case Phase of
            phase_one -> <<"_p1">>;
            phase_two -> <<"_p2">>
        end,
    <<"migration_", QueueName/binary, PhaseStr/binary>>.

get_queue_name(Q) ->
    Resource = amqqueue:get_name(Q),
    Resource#resource.name.

get_vhost_from_resource(Resource) ->
    Resource#resource.virtual_host.

%% Filter out default exchange bindings to avoid duplicates
%% Default exchange bindings are automatically created for new queues
filter_default_bindings(Bindings, QueueName) ->
    lists:filter(
        fun(#binding{source = Source, key = Key}) ->
            not (Source#resource.name =:= <<"">> andalso Key =:= QueueName)
        end,
        Bindings
    ).

%% Wait for shovel to complete migration using message count-based detection
wait_for_shovel_completion(
    ShovelName,
    VHost,
    FinalResource,
    SrcQueue,
    DestQueue,
    PreMigrationCounts,
    #migration_opts{} = Opts
) when ?is_amqqueue(SrcQueue), ?is_amqqueue(DestQueue) ->
    wait_for_shovel_completion_stable(
        ShovelName,
        VHost,
        FinalResource,
        SrcQueue,
        DestQueue,
        PreMigrationCounts,
        shovel_wait_deadline(Opts),
        [],
        Opts
    ).

%% A shovel wait takes what is left of the queue's time budget (#181).
shovel_wait_deadline(#migration_opts{queue_deadline = QueueDeadline}) when
    is_integer(QueueDeadline)
->
    QueueDeadline.

wait_for_shovel_completion_stable(
    ShovelName,
    VHost,
    FinalResource,
    SrcQueue,
    DestQueue,
    PreMigrationCounts,
    WaitDeadline,
    DestCountHistory,
    #migration_opts{} = Opts
) ->
    {ok, SrcCount} = rqm_db:get_message_count(SrcQueue),
    {ok, DestCount} = rqm_db:get_message_count(DestQueue),

    % Keep last N destination counts for stability check
    NewHistory = [
        DestCount | lists:sublist(DestCountHistory, ?SHOVEL_STABILITY_ITERATIONS - 1)
    ],

    ExpectedTotal = maps:get(expected_total, PreMigrationCounts),

    %% Every reading is checked for completion before the deadline, so a
    %% phase whose wait starts late still completes if its first reading
    %% shows the transfer done: an empty source and exactly the expected count
    %% in the destination (#181). Any other first reading, for example after
    %% TTL expiry or duplicates, needs a stable history, so a late wait then
    %% fails with shovel_timeout at once.
    case check_shovel_completion_by_stability(ExpectedTotal, SrcCount, DestCount, NewHistory) of
        {completed, Reason} ->
            ?LOG_DEBUG(
                "rqm: shovel completed (~p) after ~w stability iterations - src: ~w, dest: ~w",
                [Reason, length(NewHistory), SrcCount, DestCount]
            ),
            {ok, _} = verify_and_update_progress(
                ExpectedTotal, FinalResource, SrcQueue, DestQueue, Opts
            ),
            ok;
        in_progress ->
            case erlang:monotonic_time(millisecond) >= WaitDeadline of
                true ->
                    ?LOG_ERROR("rqm: timeout waiting for message transfer completion"),
                    CurrentCounts = #{
                        src_count => SrcCount,
                        dest_count => DestCount,
                        total_count => SrcCount + DestCount
                    },
                    error({shovel_timeout, ExpectedTotal, CurrentCounts});
                false ->
                    SrcQueueName = amqqueue:get_name(SrcQueue),
                    DestQueueName = amqqueue:get_name(DestQueue),
                    ?LOG_DEBUG(
                        "rqm: shovel in progress - src: ~ts (~w), dest: ~ts (~w)",
                        [
                            rabbit_misc:rs(SrcQueueName),
                            SrcCount,
                            rabbit_misc:rs(DestQueueName),
                            DestCount
                        ]
                    ),
                    update_queue_status_progress(FinalResource, DestQueue, Opts),

                    timer:sleep(1000),

                    wait_for_shovel_completion_stable(
                        ShovelName,
                        VHost,
                        FinalResource,
                        SrcQueue,
                        DestQueue,
                        PreMigrationCounts,
                        WaitDeadline,
                        NewHistory,
                        Opts
                    )
            end
    end.

% This is the case where the destination count is exactly the expected total,
% with source count being 0. We're definitely done at this point!
check_shovel_completion_by_stability(ExpectedTotal, 0, ExpectedTotal, _DestCountHistory) ->
    {completed, source_empty_and_destination_exact_count};
check_shovel_completion_by_stability(_ExpectedTotal, 0, DestCount, DestCountHistory) ->
    % Even when source is empty, wait for destination count stability
    % to handle race conditions with quorum queue count updates
    case length(DestCountHistory) of
        N when N >= ?SHOVEL_STABILITY_ITERATIONS ->
            % Check if destination count has been stable for N iterations
            case lists:all(fun(Count) -> Count =:= DestCount end, DestCountHistory) of
                true ->
                    % Source empty AND destination stable - transfer complete
                    {completed, source_empty_and_destination_stable};
                false ->
                    % Source empty but destination still changing - wait for stability
                    in_progress
            end;
        _ ->
            % Source empty but not enough destination history yet
            in_progress
    end;
check_shovel_completion_by_stability(_ExpectedTotal, SrcCount, _DestCount, _DestCountHistory) when
    is_integer(SrcCount) andalso SrcCount > 0
->
    % Source still has messages - shovel must be in progress.
    in_progress.

update_queue_status_progress(#resource{} = FinalResource, DestQueue, #migration_opts{
    migration_id = MigrationId
}) when
    ?is_amqqueue(DestQueue)
->
    DestQueueResource = amqqueue:get_name(DestQueue),
    try
        {ok, TotalMessageCount} = rqm_db:get_message_count(DestQueueResource),
        case rqm_db:update_queue_status_progress(FinalResource, MigrationId, TotalMessageCount) of
            {ok, _} ->
                ok;
            {error, Reason0} ->
                ?LOG_WARNING(
                    "rqm: failed to update queue progress for ~ts: ~tp",
                    [rabbit_misc:rs(FinalResource), Reason0]
                ),
                ok
        end
    catch
        Class:Reason1:Stack ->
            ?LOG_ERROR(
                "rqm: unexpected error (~ts): ~tp:~tp",
                [rabbit_misc:rs(DestQueueResource), Class, Reason1]
            ),
            ?LOG_DEBUG("~tp", [Stack])
    end.

%% Verify message counts and update progress with actual counts
verify_and_update_progress(
    ExpectedTotal, FinalResource, SrcQueue, DestQueue, #migration_opts{} = Opts
) ->
    {ok, SrcFinalCount} = rqm_db:get_message_count(SrcQueue),
    {ok, DestFinalCount} = rqm_db:get_message_count(DestQueue),
    ActualTotal = SrcFinalCount + DestFinalCount,
    verify_message_counts(ExpectedTotal, ActualTotal, FinalResource, DestFinalCount, Opts).

verify_message_counts(Expected, Expected, FinalResource, DestFinalCount, #migration_opts{
    migration_id = MigrationId
}) ->
    rqm_db:update_queue_status_progress(FinalResource, MigrationId, DestFinalCount);
verify_message_counts(
    ExpectedTotal, ActualTotal, FinalResource, DestFinalCount, #migration_opts{} = Opts
) ->
    LostMessages = ExpectedTotal - ActualTotal,
    check_message_count_tolerance(
        LostMessages, ExpectedTotal, ActualTotal, FinalResource, DestFinalCount, Opts
    ).

check_message_count_tolerance(
    LostMessages,
    ExpectedTotal,
    ActualTotal,
    FinalResource,
    DestFinalCount,
    #migration_opts{tolerance = Tolerance} = Opts
) when
    LostMessages < 0
->
    % Over-delivery: ActualTotal > ExpectedTotal
    Diff = abs(LostMessages),
    TolerancePercent = get_tolerance_percent(Tolerance, over),
    ToleranceValue = round(ExpectedTotal * TolerancePercent / 100.0),
    check_within_tolerance(
        Diff =< ToleranceValue,
        over,
        TolerancePercent,
        ExpectedTotal,
        ActualTotal,
        LostMessages,
        FinalResource,
        DestFinalCount,
        Opts
    );
check_message_count_tolerance(
    LostMessages,
    ExpectedTotal,
    ActualTotal,
    FinalResource,
    DestFinalCount,
    #migration_opts{tolerance = Tolerance} = Opts
) when
    LostMessages > 0
->
    % Under-delivery: ActualTotal < ExpectedTotal
    Diff = abs(LostMessages),
    TolerancePercent = get_tolerance_percent(Tolerance, under),
    ToleranceValue = round(ExpectedTotal * TolerancePercent / 100.0),
    check_within_tolerance(
        Diff =< ToleranceValue,
        under,
        TolerancePercent,
        ExpectedTotal,
        ActualTotal,
        LostMessages,
        FinalResource,
        DestFinalCount,
        Opts
    ).

get_tolerance_percent(undefined, over) ->
    rqm_config:message_count_over_tolerance_percent();
get_tolerance_percent(undefined, under) ->
    rqm_config:message_count_under_tolerance_percent();
get_tolerance_percent(Tolerance, _Direction) when is_float(Tolerance) ->
    Tolerance.

check_within_tolerance(
    true,
    Direction,
    TolerancePercent,
    ExpectedTotal,
    ActualTotal,
    LostMessages,
    FinalResource,
    DestFinalCount,
    #migration_opts{migration_id = MigrationId}
) ->
    ?LOG_WARNING(
        "rqm: message count ~p-delivery within tolerance (~tp%) - Expected: ~tp, Actual: ~tp, Diff: ~tp",
        [Direction, TolerancePercent, ExpectedTotal, ActualTotal, LostMessages]
    ),
    rqm_db:update_queue_status_progress(FinalResource, MigrationId, DestFinalCount);
check_within_tolerance(
    false,
    Direction,
    TolerancePercent,
    ExpectedTotal,
    ActualTotal,
    LostMessages,
    _FinalResource,
    _DestFinalCount,
    _Opts
) ->
    ?LOG_ERROR(
        "rqm: message count ~p-delivery exceeds tolerance (~tp%) - Expected: ~tp, Actual: ~tp, Diff: ~tp",
        [Direction, TolerancePercent, ExpectedTotal, ActualTotal, LostMessages]
    ),
    error({message_count_mismatch, ExpectedTotal, ActualTotal, LostMessages}).
log_ineligible_queue(Q, Reason) ->
    ?LOG_WARNING(skipped_queue_format(Reason), [qstr(Q)]).

skipped_queue_format(not_classic) -> "rqm: skipping ~tp, not a classic queue";
skipped_queue_format(transient) -> "rqm: skipping ~tp, not durable";
skipped_queue_format(exclusive) -> "rqm: skipping exclusive queue ~tp";
skipped_queue_format(no_ha_policy) -> "rqm: skipping ~tp, no HA policy".

qstr(Q) when ?is_amqqueue(Q) ->
    Res = amqqueue:get_name(Q),
    rabbit_misc:rs(Res).

-spec get_queue_migrate_lock(list(node())) ->
    {true, {?MODULE, reference()}} | false.
get_queue_migrate_lock(Nodes) when is_list(Nodes) ->
    %% A fresh id for each start, not this process: a failed preparation's
    %% cleanup can still hold the last start's lock under its id, and global
    %% would let a retry from the same process join it (#258).
    Id = {?MODULE, make_ref()},
    %% Retried, as a validated start is, so that a status read or a check
    %% does not refuse it (#213).
    case global:set_lock(Id, Nodes, ?START_LOCK_RETRIES) of
        true ->
            {true, Id};
        false ->
            false
    end.

%% @doc Get rollback pending migration as JSON string for HOTW workflow
%% Returns the most recent rollback_pending migration, which may still be
%% running, as the JSON binary itself, not wrapped in {ok, _}, and
%% {error, not_found} if there is none. External callers depend on the bare
%% binary (#251).
-spec get_rollback_pending_migration_json() -> binary() | {error, not_found}.
get_rollback_pending_migration_json() ->
    case rqm_db:get_rollback_pending_migration() of
        {ok, Migration} ->
            rabbit_json:encode(rqm_mgmt:migration_to_json_detail(Migration));
        {error, not_found} ->
            {error, not_found}
    end.

%% @doc Mark a migration rollback_completed, after the cluster has been
%% restored from its snapshots. MigrationId is the id as
%% get_rollback_pending_migration_json/0 and the HTTP API return it. Applies
%% the same rule as the HTTP status endpoint (end_rollback/2), so a repeat
%% returns {ok, unchanged}. Like the HTTP API, which answers 503 then, it
%% changes nothing while the plugin on this node is not ready, whose tables
%% may not be loaded (#400): wait until rqm_init_state:status() returns
%% ready. Keep the id from before the restore, since the restored record is
%% no longer rollback_pending. rabbitmqctl eval exits 0 whatever this
%% returns, so a caller checks the printed result (#347).
-spec mark_rollback_completed(binary()) ->
    {ok, changed | unchanged}
    | {error,
        not_found
        | invalid_migration_id
        | {conflict, migration_status()}
        | {plugin_not_ready, initializing | failed | unavailable}}.
mark_rollback_completed(MigrationIdUrlEncoded) ->
    case rqm_util:parse_migration_id(MigrationIdUrlEncoded) of
        {ok, MigrationId} ->
            mark_rollback_completed_when_ready(MigrationId, rqm_checks:local_plugin_status());
        error ->
            {error, invalid_migration_id}
    end.

mark_rollback_completed_when_ready(MigrationId, ready) ->
    case end_rollback(MigrationId, rollback_completed) of
        {ok, Change, _Migration} ->
            {ok, Change};
        {error, not_found} ->
            {error, not_found};
        {error, {conflict, Status, _Running}} ->
            {error, {conflict, Status}}
    end;
mark_rollback_completed_when_ready(_MigrationId, Status) ->
    {error, {plugin_not_ready, Status}}.

%% @doc End a migration's pending rollback by marking it To. MigrationId is
%% the parsed id, from rqm_util:parse_migration_id/1, not the URL-safe one
%% that mark_rollback_completed/1 and the HTTP API take. The HTTP status
%% endpoint and mark_rollback_completed/1 both call this, so they apply one
%% rule. A conflict also says why, so a caller can explain it without
%% working the rule out again: a migration is running; the cluster is not
%% whole, so an unfinished migration's coordinator may still run; its
%% coordinator finished its interrupt (#294); or its status does not allow it.
-type rollback_end_conflict() :: running | cluster_not_whole | interrupt_finished | not_allowed.
-spec end_rollback(term(), rollback_completed | rollback_skipped) ->
    {ok, changed | unchanged, #queue_migration{}}
    | {error, not_found}
    | {error, {conflict, migration_status(), rollback_end_conflict()}}.
end_rollback(MigrationId, To) ->
    Running = rqm:migration_running(),
    From =
        rollback_end_from(To, Running, MigrationId) ++
            earlier_version_fix_from(MigrationId, Running),
    Result0 = rqm_db:transition_migration_status(MigrationId, From, To),
    case retry_if_fixed_meanwhile(Result0, MigrationId, From, To, Running) of
        {error, {conflict, Status}} ->
            {error, {conflict, Status, rollback_end_conflict(MigrationId, To, Status, Running)}};
        Result ->
            Result
    end.

rollback_end_conflict(_MigrationId, _To, _Status, true) ->
    running;
rollback_end_conflict(MigrationId, rollback_skipped, interrupted, false) ->
    case unfinished_interrupt_from(MigrationId) of
        [] -> interrupt_finished;
        [interrupted] -> cluster_not_whole
    end;
rollback_end_conflict(_MigrationId, rollback_skipped, in_progress, false) ->
    cluster_not_whole;
rollback_end_conflict(_MigrationId, _To, _Status, false) ->
    not_allowed.

%% A migration's rollback is marked completed or skipped only while no
%% migration is running. While one runs, a rollback_pending migration's
%% coordinator is still finishing and would overwrite the mark. With none
%% running, a rollback_pending migration can be marked either way. One left
%% in_progress or interrupted can also be marked rollback_completed: a cluster
%% restored from a migration's snapshots has that migration's record as it was
%% when the snapshot was taken. One left in_progress whose coordinator is
%% gone, or interrupted before its coordinator finished it, can also be
%% marked rollback_skipped, to keep the cluster as it is (#246). One whose
%% coordinator finished its interrupt has its outcome, which skipping would
%% overwrite (#294).
rollback_end_from(_To, true, _MigrationId) ->
    [];
rollback_end_from(rollback_completed, false, _MigrationId) ->
    [rollback_pending, in_progress, interrupted];
rollback_end_from(rollback_skipped, false, MigrationId) ->
    %% One left in_progress or interrupted is only known to be orphaned when
    %% every node is up and connected: across a partition its coordinator may
    %% still be running on the far side.
    case rqm_checks:orphans_detectable(true) of
        true -> [rollback_pending, in_progress] ++ unfinished_interrupt_from(MigrationId);
        false -> [rollback_pending]
    end.

%% No migration is running, so an unfinished interrupt stays unfinished
%% until it is marked.
unfinished_interrupt_from(MigrationId) ->
    case rqm_db:get_migration(MigrationId) of
        {ok, #queue_migration{status = interrupted} = Migration} ->
            case rqm_db:is_unfinished(Migration) of
                true -> [interrupted];
                false -> []
            end;
        _ ->
            []
    end.

%% A migration the one-time fix of records left by an earlier plugin version
%% marked failed can also be marked either way, since the fix cannot tell
%% whether it was rolled back (#365). Every other failed migration is
%% finished.
earlier_version_fix_from(_MigrationId, true) ->
    [];
earlier_version_fix_from(MigrationId, false) ->
    case rqm_db:failed_by_earlier_version_fix(MigrationId) of
        true -> [failed];
        false -> []
    end.

%% The one-time fix may have marked the migration failed after From was
%% built, for example on a cluster just restored from snapshots taken before
%% the upgrade. It writes the marker in the same transaction, and the marker
%% does not change afterwards, so read it again and repeat the transition
%% once.
retry_if_fixed_meanwhile({error, {conflict, failed}} = Conflict, MigrationId, From, To, Running) ->
    case
        not lists:member(failed, From) andalso
            earlier_version_fix_from(MigrationId, Running) =:= [failed]
    of
        true -> rqm_db:transition_migration_status(MigrationId, From ++ [failed], To);
        false -> Conflict
    end;
retry_if_fixed_meanwhile(Result, _MigrationId, _From, _To, _Running) ->
    Result.

%% Helper function to format migration ID for logging
%% Extracts timestamp from {Timestamp, Node} tuple and formats as string
format_migration_id({Timestamp, _Node}) ->
    integer_to_list(Timestamp).

%% Format error for storage in migration record
format_migration_error(_Class, {migration_failed_rollback_pending, {errors, Errors}}) ->
    {ErrorCount, AbortedCount} = count_errors_and_aborted(Errors),
    FirstError = format_first_error(Errors),
    rqm_util:unicode_format("Migration failed: ~p error(s), ~p aborted. Rollback pending.~ts", [
        ErrorCount, AbortedCount, FirstError
    ]);
format_migration_error(_Class, {migration_failed_no_rollback, {errors, Errors}}) ->
    {ErrorCount, AbortedCount} = count_errors_and_aborted(Errors),
    FirstError = format_first_error(Errors),
    rqm_util:unicode_format("Migration failed: ~p error(s), ~p aborted. No rollback needed.~ts", [
        ErrorCount, AbortedCount, FirstError
    ]);
format_migration_error(_Class, {queues_over_quorum_length_limit, Over, Unknown}) ->
    rqm_checks:format_over_quorum_length_limit_error(Over, Unknown);
format_migration_error(_Class, {preparation_failed, Reason}) when is_binary(Reason) ->
    <<"Preparation failed: ", Reason/binary>>;
format_migration_error(_Class, {preparation_failed, Reason}) ->
    rqm_util:unicode_format("Preparation failed: ~tp", [Reason]);
format_migration_error(
    _Class,
    {error,
        {migration_preparation, {snapshot_failed, _Volume, {snapshot_creation_failed, Details}}}}
) ->
    %% The AWS message is logged when the snapshot fails but not stored here:
    %% for UnauthorizedOperation it can name the instance role, and this text
    %% is shown to every management user who can see migration status.
    case rqm_ebs:error_code(Details) of
        {ok, Code} ->
            rqm_util:unicode_format("Snapshot creation failed: ~ts~ts", [
                Code, snapshot_error_hint(Code)
            ]);
        error ->
            <<"Snapshot creation failed">>
    end;
format_migration_error(_Class, {node_lost, Node, {dispatch_failed, _, {Class, Reason}}}) ->
    %% The node is still running: the dispatch of its queues failed.
    rqm_util:unicode_format(
        "The migration's dispatch on node ~ts failed (~ts:~tp). Queues already migrating "
        "on other nodes may still finish: check every queue before starting again",
        [Node, Class, Reason]
    );
format_migration_error(_Class, {node_lost, Node, _Reason}) ->
    rqm_util:unicode_format(
        "Node ~ts was lost during the migration. Queues already migrating on other "
        "nodes may still finish: check every queue before starting again",
        [Node]
    );
format_migration_error(Class, Ex) ->
    rqm_util:unicode_format("~tp: ~tp", [Class, Ex]).

%% EC2 returns UnauthorizedOperation for any refused permission, including the
%% CreateTags check on a tagged CreateSnapshot, which 1.x roles do not allow.
snapshot_error_hint("UnauthorizedOperation") ->
    " (the plugin's AWS credentials, normally the EC2 instance role, lack a required "
    "permission; "
    ?MISSING_CREATE_TAGS_HINT
    ")";
snapshot_error_hint(_) ->
    "".

%% Each node's share of the run. With a batch size, the batch is split evenly
%% across the nodes, as before, but no node gets more than the number of the
%% run's queues it leads, and the spare goes to nodes that lead more. Splitting
%% without that cap could give every share to nodes that lead none of the
%% queues. If the split would leave the leaders too uneven for the next start
%% to pass the leader balance check, queues are moved from the shares of the
%% nodes that would lead the fewest to the nodes that would lead the most,
%% one at a time, until it passes or no move helps (#188). If no move helps,
%% the nodes that lead the fewest queues, all of which this run can take, are
%% drained: the check does not count a node left leading none. If neither
%% gets the split to pass, the even split is kept and a warning is logged
%% (#217). The check counts the queues a run skips too, since they stay
%% classic queues. Each node then picks its share in batch_order among the
%% queues it leads.
compute_node_allocations(
    Nodes,
    #migration_opts{
        vhost = VHost,
        batch_size = BatchSize,
        queue_names = QueueNames,
        unsuitable_queues = UnsuitableQueues
    }
) ->
    case rqm_checks:batch_limit(BatchSize, QueueNames) of
        all ->
            [{Node, all} || Node <- Nodes];
        Limit ->
            AllQueues = rqm_checks:migration_queues(VHost, QueueNames),
            Led = count_by_leader(rqm_checks:exclude_skipped(AllQueues, UnsuitableQueues)),
            Held = maps:merge(maps:from_keys(Nodes, 0), count_by_leader(AllQueues)),
            Shares0 = spread_batch(Nodes, Led, Limit, maps:from_keys(Nodes, 0)),
            Shares =
                case keep_leaders_balanced(Nodes, Led, Held, Shares0) of
                    {balanced, Balanced} ->
                        Balanced;
                    unbalanced ->
                        case drain_lightest_nodes(Nodes, Led, Held, Limit) of
                            {balanced, Drained} ->
                                Drained;
                            unbalanced ->
                                warn_leaders_unbalanced(VHost, Nodes, Held, Shares0),
                                Shares0
                        end
                end,
            [{N, maps:get(N, Shares)} || N <- Nodes]
    end.

%% The nodes that hold queues and whose every queue this run can take, fewest
%% first, are drained one more at a time while their queues fit in the batch.
%% The rest of the batch is split over the other nodes as above. The first
%% split that passes the leader balance check is used.
drain_lightest_nodes(Nodes, Led, Held, Limit) ->
    Drainable = [
        N
     || {_, _, N} <- lists:sort([
            {maps:get(N, Held), I, N}
         || {I, N} <- lists:enumerate(Nodes),
            maps:get(N, Held) > 0,
            maps:get(N, Led, 0) =:= maps:get(N, Held)
        ])
    ],
    drain_lightest_nodes(Nodes, Led, Held, Limit, Drainable, #{}).

drain_lightest_nodes(_Nodes, _Led, _Held, _Left, [], _Drained) ->
    unbalanced;
drain_lightest_nodes(Nodes, Led, Held, Left, [Node | Drainable], Drained0) ->
    case maps:get(Node, Held) of
        Count when Count =< Left ->
            Drained = Drained0#{Node => Count},
            Rest = [N || N <- Nodes, not is_map_key(N, Drained)],
            RestShares0 = spread_batch(Rest, Led, Left - Count, maps:from_keys(Rest, 0)),
            case keep_leaders_balanced(Rest, Led, Held, RestShares0) of
                {balanced, RestShares} ->
                    {balanced, maps:merge(RestShares, Drained)};
                unbalanced ->
                    drain_lightest_nodes(Nodes, Led, Held, Left - Count, Drainable, Drained)
            end;
        _ ->
            unbalanced
    end.

warn_leaders_unbalanced(VHost, Nodes, Held, Shares) ->
    ?LOG_WARNING(
        "rqm: no split of the batch of ~b queues in vhost ~tp across the nodes keeps queue "
        "leaders balanced. After this run the nodes would lead ~tp classic queues, so the "
        "next start may fail the leader balance check",
        [
            lists:sum(maps:values(Shares)),
            VHost,
            maps:from_list([{N, maps:get(N, Held) - maps:get(N, Shares)} || N <- Nodes])
        ]
    ).

count_by_leader(Queues) ->
    lists:foldl(
        fun(Q, Acc) -> maps:update_with(amqqueue:qnode(Q), fun(C) -> C + 1 end, 1, Acc) end,
        #{},
        Queues
    ).

%% Hand out the batch one queue per node per round, in node order, skipping
%% nodes that have no more queues to give.
spread_batch(Nodes, Led, Left, Shares) ->
    case [N || N <- Nodes, maps:get(N, Shares) < maps:get(N, Led, 0)] of
        Open when Left > 0, Open =/= [] ->
            Given = lists:sublist(Open, Left),
            Shares1 = lists:foldl(
                fun(N, Acc) -> maps:update_with(N, fun(C) -> C + 1 end, Acc) end, Shares, Given
            ),
            spread_batch(Nodes, Led, Left - length(Given), Shares1);
        _ ->
            Shares
    end.

%% Held counts each node's queues as the leader balance check does, Led those
%% it can give to this run. Each move takes a queue from the share of the node
%% that would be left leading the fewest and gives it to the node that would
%% be left leading the most and can still give one, so the batch size is kept.
%% Moves between nodes that would still lead queues are tried first: the
%% check does not count a node left leading none, and taking from it makes the
%% check count it again, with one queue.
keep_leaders_balanced(Nodes, Led, Held, Shares) ->
    Remaining = fun(N) -> maps:get(N, Held) - maps:get(N, Shares) end,
    case rqm_checks:leaders_balanced(maps:from_list([{N, Remaining(N)} || N <- Nodes])) of
        true ->
            {balanced, Shares};
        false ->
            Givers = [N || N <- Nodes, maps:get(N, Shares) > 0],
            Takers = [N || N <- Nodes, maps:get(N, Led, 0) > maps:get(N, Shares)],
            Move =
                case leader_move(Remaining, [N || N <- Givers, Remaining(N) > 0], Takers) of
                    false -> leader_move(Remaining, Givers, Takers);
                    KeepsQueues -> KeepsQueues
                end,
            case Move of
                {From, To} ->
                    Shares1 = Shares#{
                        From := maps:get(From, Shares) - 1,
                        To := maps:get(To, Shares) + 1
                    },
                    keep_leaders_balanced(Nodes, Led, Held, Shares1);
                false ->
                    unbalanced
            end
    end.

%% The move from the giver left leading the fewest to the taker left leading
%% the most, if it narrows the gap between them.
leader_move(_Remaining, [], _Takers) ->
    false;
leader_move(_Remaining, _Givers, []) ->
    false;
leader_move(Remaining, Givers, Takers) ->
    From = min_by(Remaining, Givers),
    To = max_by(Remaining, Takers),
    case Remaining(To) - Remaining(From) > 1 of
        true -> {From, To};
        false -> false
    end.

%% The first of Nodes with the smallest, or largest, value of F.
min_by(F, [First | Rest]) ->
    lists:foldl(
        fun(N, Best) ->
            case F(N) < F(Best) of
                true -> N;
                false -> Best
            end
        end,
        First,
        Rest
    ).

max_by(F, [First | Rest]) ->
    lists:foldl(
        fun(N, Best) ->
            case F(N) > F(Best) of
                true -> N;
                false -> Best
            end
        end,
        First,
        Rest
    ).

%% Helper function to sort queues by size and limit to batch count
sort_and_limit_queues(Queues, all, _BatchOrder) ->
    Queues;
sort_and_limit_queues(_Queues, 0, _BatchOrder) ->
    [];
sort_and_limit_queues(Queues, Limit, BatchOrder) when is_integer(Limit) ->
    SortedQueues = sort_queues_by_size(Queues, BatchOrder),
    lists:sublist(SortedQueues, Limit).

%% A queue that does not report its size in time goes last, whatever the
%% order: if it still does not answer when its work starts, only that queue
%% fails (#268).
sort_queues_by_size(Queues, BatchOrder) ->
    QueuesWithSize = lists:map(
        fun(Q) ->
            try rqm_db:classic_queue_info(Q, [message_bytes], ?QUEUE_INFO_TIMEOUT_MS) of
                Info -> {proplists:get_value(message_bytes, Info, 0), Q}
            catch
                error:{message_count_unavailable, _, timeout} -> {unknown, Q}
            end
        end,
        Queues
    ),
    {Unknown, Known} = lists:partition(fun({Size, _}) -> Size =:= unknown end, QueuesWithSize),
    Sorted =
        case BatchOrder of
            smallest_first -> lists:keysort(1, Known);
            largest_first -> lists:reverse(lists:keysort(1, Known))
        end,
    [Q || {_Size, Q} <- Sorted ++ Unknown].

%% Helper function to count errors and aborted results
count_errors_and_aborted(Errors) ->
    ErrorCount = length([E || E <- Errors, element(1, E) =:= error]),
    AbortedCount = length([A || A <- Errors, element(1, A) =:= aborted]),
    {ErrorCount, AbortedCount}.

%% Helper function to format the first error for display
format_first_error(Errors) ->
    case [E || E <- Errors, element(1, E) =:= error] of
        [] ->
            "";
        [{error, Resource, {_Class, Reason, _Stack}} | _] ->
            QueueName =
                case Resource of
                    #resource{name = Name} -> Name;
                    _ -> <<"unknown">>
                end,
            ReasonStr = format_error_reason(Reason),
            io_lib:format(" First error: ~ts - ~ts", [QueueName, ReasonStr]);
        [{error, Resource, Reason} | _] ->
            QueueName =
                case Resource of
                    #resource{name = Name} -> Name;
                    _ -> <<"unknown">>
                end,
            ReasonStr = format_error_reason(Reason),
            io_lib:format(" First error: ~ts - ~ts", [QueueName, ReasonStr])
    end.

format_error_reason({message_count_mismatch, Expected, Actual, Diff}) ->
    io_lib:format("message count mismatch (expected: ~p, actual: ~p, diff: ~p)", [
        Expected, Actual, Diff
    ]);
%% A reason already recorded as text, as a timed-out queue's is (#260).
format_error_reason(Reason) when is_binary(Reason) ->
    Reason;
format_error_reason(Reason) ->
    io_lib:format("~tp", [Reason]).

%% @doc Prepare the RabbitMQ node connections for migration
%% 1. Suspend non-HTTP listeners (blocks AMQP connections, keeps HTTP API available)
%% 2. Close the client connections of every protocol, and wait for them to go
%% Returns {ok, ConnectionPreparationState} on success for use in restoration
-type connection_preparation_state() :: #{
    node := node(),
    vhost := rabbit_types:vhost(),
    closed_connections := integer(),
    preparation_timestamp := integer(),
    suspended_listeners := list(rabbit_types:listener()),
    guard_token => reference() | undefined,
    migration_id => term()
}.

-spec prepare_node_connections(rabbit_types:vhost(), {pid(), term()}) ->
    {ok, connection_preparation_state()}.

prepare_node_connections(VHost, {_Coordinator, MigrationId} = Owner) ->
    ?LOG_DEBUG("rqm: connection preparation: starting for vhost ~ts", [VHost]),

    % Step 1: Suspend non-HTTP listeners to block new AMQP connections
    % Keep HTTP API available for monitoring and control
    ?LOG_DEBUG("rqm: connection preparation: suspending non-HTTP listeners"),
    %% Resumed by rqm_listener_guard if the coordinator is lost first (#285).
    {SuspendedListeners, GuardToken} =
        case rqm_listener_guard:suspend(Owner) of
            {ok, Listeners, Token} -> {Listeners, Token};
            {error, SuspendError} -> error({listeners_not_suspended, SuspendError})
        end,

    % Step 2: Close existing client connections, of every protocol, and wait
    % for them to close (#300). Then close any connection still on the
    % suspended listeners, such as a client still authenticating, which
    % registers too late for that wait (#331). If either fails, the listeners
    % are resumed at once: the failure does not reach the restore that a
    % later failure gets (#290).
    {NConnections, AllClosed} =
        try
            {Asked, Closed} = rqm_util:close_and_list_client_connections(),
            NKilled = rqm_util:close_listener_connections(SuspendedListeners, Asked),
            _ =
                NKilled > 0 andalso
                    ?LOG_INFO(
                        "rqm: connection preparation: closed ~b connections still on the "
                        "suspended listeners",
                        [NKilled]
                    ),
            {length(Asked), Closed}
        catch
            Class:Reason:Stack ->
                SuspendedState = #{
                    node => node(),
                    vhost => VHost,
                    suspended_listeners => SuspendedListeners,
                    guard_token => GuardToken,
                    migration_id => MigrationId
                },
                ok = restore_connection_listeners_after_failure(SuspendedState),
                erlang:raise(Class, Reason, Stack)
        end,
    case AllClosed of
        true ->
            ?LOG_DEBUG("rqm: connection preparation: verified no local connections");
        _ ->
            ?LOG_ERROR("rqm: connection preparation: local connections still exist!")
    end,

    ConnectionPreparationState = #{
        node => node(),
        vhost => VHost,
        closed_connections => NConnections,
        suspended_listeners => SuspendedListeners,
        guard_token => GuardToken,
        migration_id => MigrationId,
        preparation_timestamp => erlang:system_time(millisecond)
    },

    ?LOG_DEBUG("rqm: connection preparation: completed successfully for vhost ~ts", [VHost]),
    {ok, ConnectionPreparationState}.

%% @doc Restore node connection listeners after successful migration
%% This function reverses the preparation steps:
%% 1. Resume suspended listeners
%% 2. Allow new connections
-type restoration_state() :: #{
    restoration_timestamp := integer(),
    restored_listeners := list(any()),
    vhost := rabbit_types:vhost()
}.

-spec restore_connection_listeners(connection_preparation_state()) ->
    {ok, restoration_state()}.

restore_connection_listeners(
    #{
        node := Node,
        vhost := VHost,
        suspended_listeners := SuspendedListeners
    } = ConnectionPreparationState
) when Node =:= node() ->
    ?LOG_DEBUG("rqm: restoring normal operations for vhost ~ts", [VHost]),

    % Step 1: Resume suspended listeners to allow new AMQP connections. The
    % guard resumes them and stops watching them in one step, so that it does
    % not resume them again if this coordinator exits afterwards (#297).
    ?LOG_DEBUG("rqm: resuming suspended listeners"),
    case
        rqm_listener_guard:resume(
            maps:get(guard_token, ConnectionPreparationState, undefined),
            maps:get(migration_id, ConnectionPreparationState, undefined),
            SuspendedListeners
        )
    of
        {ok, _ResumedByGuard} ->
            ok;
        {error, ResumeError} ->
            %% As before the guard resumed them: the restore fails.
            error({listeners_not_resumed, ResumeError});
        guard_resumes ->
            ?LOG_DEBUG("rqm: the listener guard resumes the listeners for vhost ~ts", [VHost]);
        {superseded, NewerMigrationId} ->
            ?LOG_WARNING(
                "rqm: not resuming listeners for vhost ~ts: migration ~tp has suspended them since",
                [VHost, NewerMigrationId]
            );
        not_held ->
            {ok, _ResumedListeners} = rqm_util:resume_non_http_listeners(SuspendedListeners)
    end,

    RestorationState = #{
        vhost => VHost,
        restored_listeners => SuspendedListeners,
        restoration_timestamp => erlang:system_time(millisecond)
    },

    ?LOG_DEBUG("rqm: normal operations restored for vhost ~ts", [VHost]),
    {ok, RestorationState};
restore_connection_listeners(#{
    node := WrongNode,
    vhost := VHost,
    suspended_listeners := SuspendedListeners
}) ->
    ?LOG_ERROR(
        "rqm: unexpected node ~tp when restoring normal operations for vhost ~ts",
        [WrongNode, VHost]
    ),
    RestorationState = #{
        vhost => VHost,
        restored_listeners => SuspendedListeners,
        restoration_timestamp => erlang:system_time(millisecond)
    },
    {ok, RestorationState}.

%% @doc Prepare the RabbitMQ cluster for EBS snapshot creation
%% This function implements the pre-snapshot quiescing workflow:
%% 1. Quiesce cluster state (stub - to be implemented)
%% 2. Flush disk operations (stub - to be implemented)
%% Returns {ok, EbsPreparationState} on success for use in restoration
-type ebs_preparation_state() :: #{
    vhost := rabbit_types:vhost(),
    preparation_timestamp := integer()
}.

-spec quiesce_and_flush_node(rabbit_types:vhost()) ->
    {ok, ebs_preparation_state()}.

quiesce_and_flush_node(VHost) ->
    ?LOG_DEBUG("rqm: quiescing and flushing node ~tp for vhost ~ts", [node(), VHost]),

    % Sync filesystem to ensure all data is written to disk
    % This is the most critical step for EBS snapshot consistency
    ?LOG_DEBUG("rqm: syncing filesystem"),
    case os:type() of
        {unix, _} ->
            _ = os:cmd("sync"),
            ok;
        _ ->
            % On non-Unix systems, we can't easily force a sync
            ?LOG_DEBUG("rqm: filesystem sync not available on this platform"),
            ok
    end,

    EbsPreparationState = #{
        vhost => VHost,
        preparation_timestamp => erlang:system_time(millisecond)
    },

    ?LOG_DEBUG("rqm: node ~tp successfully quiesced and flushed for vhost ~ts", [node(), VHost]),
    {ok, EbsPreparationState}.

submit_to_worker_pool(Fun) ->
    ok = rqm_pool:submit_async(rqm_config:worker_pool_name(), Fun).

%% The task counts as migration work on this node until it ends, so that the
%% listener guard does not resume this node's listeners meanwhile (#285).
submit_migration_work(Fun) ->
    rqm_listener_guard:submit(rqm_config:worker_pool_name(), Fun).

%% @doc Extract and store snapshot information from preparation state
-spec store_snapshot_information(term(), map()) -> ok.
store_snapshot_information(MigrationId, PreparationState) ->
    Snapshots = extract_snapshots_from_preparation_state(PreparationState),
    case Snapshots of
        [] ->
            ?LOG_DEBUG("rqm: no snapshots to store for migration ~s", [
                format_migration_id(MigrationId)
            ]);
        _ ->
            ?LOG_DEBUG("rqm: storing ~p snapshots for migration ~s", [
                length(Snapshots), format_migration_id(MigrationId)
            ]),
            {ok, _} = rqm_db:update_migration_snapshots(MigrationId, Snapshots)
    end,
    ok.

%% @doc Create one skipped queue status record per unsuitable queue, holding
%% the list of its skip reasons
-spec create_skipped_queue_records(term(), list()) -> ok.
create_skipped_queue_records(MigrationId, UnsuitableQueues) ->
    ReasonsByQueue = lists:foldl(
        fun(#unsuitable_queue{resource = Resource, reason = Reason}, Acc) ->
            maps:update_with(
                Resource,
                fun(Reasons) ->
                    case lists:member(Reason, Reasons) of
                        true -> Reasons;
                        false -> Reasons ++ [Reason]
                    end
                end,
                [Reason],
                Acc
            )
        end,
        #{},
        UnsuitableQueues
    ),
    maps:foreach(
        fun(Resource, Reasons) ->
            {ok, _} = rqm_db:create_skipped_queue_status(Resource, MigrationId, Reasons)
        end,
        ReasonsByQueue
    ).

%% @doc Extract snapshot information from preparation state
-spec extract_snapshots_from_preparation_state(map()) -> [{atom(), binary(), binary(), binary()}].
extract_snapshots_from_preparation_state(PreparationState) ->
    maps:fold(fun extract_node_snapshots/3, [], PreparationState).

%% @doc Extract snapshots from a single node's preparation state
extract_node_snapshots(Node, NodeState, Acc) ->
    case node_snapshot(NodeState) of
        none ->
            Acc;
        {SnapshotId, VolumeId, InstanceId} ->
            [{Node, SnapshotId, VolumeId, InstanceId} | Acc]
    end.

wait_for_monitored_processes(PidsAndRefs, TimeoutMs) when
    is_integer(TimeoutMs) andalso TimeoutMs > 0
->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    % Map Ref -> Pid for quick membership & sanity-check
    % elp:ignore W0036
    RefsMap = maps:from_list([{Ref, Pid} || {Pid, Ref} <- PidsAndRefs]),
    wait_for_monitored_processes_loop(RefsMap, Deadline).

wait_for_monitored_processes_loop(RefsMap, _Deadline) when map_size(RefsMap) =:= 0 ->
    ok;
wait_for_monitored_processes_loop(RefsMap0, Deadline) ->
    Now = erlang:monotonic_time(millisecond),
    Rem = Deadline - Now,
    if
        Rem =< 0 ->
            error(wait_for_processes_timeout);
        true ->
            receive
                {'DOWN', Ref, process, Pid, normal} when is_map_key(Ref, RefsMap0) ->
                    {Pid, RefsMap1} = maps:take(Ref, RefsMap0),
                    wait_for_monitored_processes_loop(RefsMap1, Deadline);
                {'DOWN', Ref, process, Pid, Unexpected} when is_map_key(Ref, RefsMap0) ->
                    {Pid, RefsMap1} = maps:take(Ref, RefsMap0),
                    ?LOG_ERROR("rqm: unexpected monitor result: ~tp", [Unexpected]),
                    wait_for_monitored_processes_loop(RefsMap1, Deadline)
            after Rem ->
                error(wait_for_processes_timeout)
            end
    end.

opts_add_unsuitable_queues([], #migration_opts{unsuitable_queues = Existing} = Opts) ->
    Opts#migration_opts{unsuitable_queues = lists:reverse(Existing)};
opts_add_unsuitable_queues([Q | Rest], #migration_opts{unsuitable_queues = Existing} = Opts0) ->
    Opts1 = Opts0#migration_opts{unsuitable_queues = [Q | Existing]},
    opts_add_unsuitable_queues(Rest, Opts1).
