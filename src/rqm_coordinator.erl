%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% The coordinator's run of a created migration: preparation, the dispatch
%% of every node's queue work and the wait for its results, a lost node's
%% failure, the post-migration restore and statistics, and the handling of a
%% migration that raised.
-module(rqm_coordinator).

-include("rqm.hrl").
-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit/include/amqqueue.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").

-export([
    run_created_migration/3
]).

-ifdef(TEST).
-export([
    maybe_set_default_queue_type/3,
    wait_for_total_queue_count/2,
    wait_for_per_queue_migration_results/2,
    mark_lost_node_queues/3,
    fail_lost_node/5,
    kept_ebs_snapshot_ids/1,
    handle_migration_result/3
]).
-endif.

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
        set_default_queue_type = SetDefaultQueueType,
        migration_mode = Mode
    } = Opts
) ->
    %% Log the resolved options so a completed migration can be audited
    %% retroactively for exactly which options were in effect.
    ?LOG_INFO(
        "rqm: starting migration ~s for vhost ~ts with options: "
        "skip_unsuitable_queues=~w, batch_size=~w, batch_order=~w, "
        "queue_names=~tp, tolerance=~w, allow_message_ttl=~w, "
        "set_default_queue_type=~tp, mode=~w",
        [
            rqm_util:format_migration_id(MigrationId),
            VHost,
            SkipUnsuitableQueues,
            BatchSize,
            BatchOrder,
            QueueNames,
            Tolerance,
            AllowMessageTtl,
            SetDefaultQueueType,
            Mode
        ]
    ),
    try
        %% Written now, not after preparation: the migration record already
        %% counts these queues as skipped.
        ok = create_skipped_queue_records(MigrationId, UnsuitableQueues),

        {ok, PreparationState} = prepare(Mode, GlobalLockId, Nodes, VHost, MigrationId),

        ok = check_queues_within_quorum_length_limits(Opts),

        {ok, MigrationDuration, CompletionStatus} = migrate_queues(
            PreparationState, Nodes, Opts
        ),

        ok = restore(Mode, Nodes, PreparationState, VHost, MigrationId),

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
            ok = handle_migration_exception_on_nodes(Mode, Nodes, Class, Reason, MigrationId),
            ok = handle_migration_exception(Class, Reason, Stack, MigrationId),
            {error, {Class, Reason}}
    after
        global:del_lock(GlobalLockId)
    end.

%% An unsafe migration suspends no listener, closes no connection and takes no
%% snapshot: each node's listener guard only watches the coordinator, and is
%% told when the migration ends, with nothing to resume (#561).
prepare(safe, GlobalLockId, Nodes, VHost, MigrationId) ->
    rqm_prepare:pre_migration_preparation(GlobalLockId, Nodes, VHost, MigrationId);
prepare(unsafe, _GlobalLockId, Nodes, _VHost, MigrationId) ->
    ok = rqm_prepare:watch_unsafe_on_nodes(Nodes, MigrationId),
    {ok, #{}}.

restore(safe, Nodes, PreparationState, VHost, MigrationId) ->
    rqm_prepare:post_migration_restore(Nodes, PreparationState, VHost, MigrationId);
restore(unsafe, Nodes, _PreparationState, _VHost, MigrationId) ->
    rqm_prepare:end_unsafe_migration_on_nodes(Nodes, MigrationId).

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
%% In unsafe mode clients stay connected, so the counts can change at any time,
%% and messages are not protected: the check is not run (#561).
check_queues_within_quorum_length_limits(#migration_opts{migration_mode = unsafe}) ->
    ok;
check_queues_within_quorum_length_limits(#migration_opts{
    vhost = VHost, queue_names = QueueNames, unsuitable_queues = UnsuitableQueues
}) ->
    Queues = rqm_checks_queue_set:exclude_skipped(
        rqm_checks_queue_set:migration_queues(VHost, QueueNames), UnsuitableQueues
    ),
    {Issues, Unanswered} = rqm_checks_suitability:over_quorum_length_limit_issues(Queues),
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
-spec handle_migration_exception_on_nodes(migration_mode(), [node()], atom(), term(), term()) ->
    ok.
handle_migration_exception_on_nodes(safe, Nodes, Class, Reason, MigrationId) ->
    ?LOG_DEBUG("rqm: restoring listeners on ~w nodes after exception ~tp:~tp", [
        length(Nodes), Class, Reason
    ]),
    ok = rqm_prepare:end_migration_on_nodes(Nodes, MigrationId);
handle_migration_exception_on_nodes(unsafe, Nodes, _Class, _Reason, MigrationId) ->
    ok = rqm_prepare:end_unsafe_migration_on_nodes(Nodes, MigrationId).

handle_migration_exception(
    Class, {migration_failed_rollback_pending, {errors, Errors}} = Ex, Stack, MigrationId
) ->
    log_migration_exception(Class, Ex, Stack, MigrationId),
    {ErrorCount, AbortedCount} = rqm_migration_error:count_errors_and_aborted(Errors),
    ?LOG_WARNING(
        "rqm: migration ~s failed, rollback is pending! ~p error(s), ~p aborted",
        [rqm_util:format_migration_id(MigrationId), ErrorCount, AbortedCount]
    ),
    case rqm_db:get_migration(MigrationId) of
        {ok, #queue_migration{status = rollback_pending}} ->
            ?LOG_INFO(
                "rqm: migration ~s status is rollback_pending, updating error message for HOTW rollback",
                [rqm_util:format_migration_id(MigrationId)]
            ),
            ErrorReason = rqm_migration_error:format_migration_error(Class, Ex),
            {ok, _} = rqm_db:update_migration_error(MigrationId, ErrorReason),
            ok;
        _ ->
            update_migration_failed_safe(Class, Ex, MigrationId)
    end;
handle_migration_exception(Class, Ex, Stack, MigrationId) ->
    log_migration_exception(Class, Ex, Stack, MigrationId),
    case Ex of
        {badmatch, _} ->
            ?LOG_ERROR("rqm: badmatch error in migration ~s", [
                rqm_util:format_migration_id(MigrationId)
            ]);
        {migration_failed_no_rollback, {errors, Errors}} ->
            {ErrorCount, AbortedCount} = rqm_migration_error:count_errors_and_aborted(Errors),
            ?LOG_WARNING(
                "rqm: migration ~s failed but no rollback is needed! ~p error(s), ~p aborted",
                [rqm_util:format_migration_id(MigrationId), ErrorCount, AbortedCount]
            );
        _ ->
            ?LOG_ERROR("rqm: unexpected error in migration ~s: ~tp", [
                rqm_util:format_migration_id(MigrationId), Ex
            ])
    end,
    update_migration_failed_safe(Class, Ex, MigrationId).

log_migration_exception(Class, Ex, Stack, MigrationId) ->
    ?LOG_ERROR(
        "rqm: CRITICAL EXCEPTION in migration ~s: ~tp",
        [rqm_util:format_migration_id(MigrationId), Class]
    ),
    ?LOG_ERROR("~tp:~tp~n~tp", [Class, Ex, Stack]).

update_migration_failed_safe(Class, Ex, MigrationId) ->
    ErrorReason = rqm_migration_error:format_migration_error(Class, Ex),
    case rqm_db:update_migration_failed(MigrationId, ErrorReason) of
        {ok, _} ->
            ok;
        {error, not_found} ->
            ?LOG_DEBUG("rqm: migration ~s not found in database (failed before creation)", [
                rqm_util:format_migration_id(MigrationId)
            ]),
            ok
    end.

post_migration_stats(Nodes, MigrationId, MigrationDuration, CompletionStatus) ->
    ?LOG_INFO("rqm: retrieving final statistics for migration ~s", [
        rqm_util:format_migration_id(MigrationId)
    ]),
    {ok, Migration} = rqm_db:get_migration(MigrationId),
    TotalQueues = Migration#queue_migration.total_queues,
    CompletedQueues = Migration#queue_migration.completed_queues,

    ?LOG_INFO(
        "rqm: marking migration ~s as ~tp (~w of ~w queues completed)",
        [
            rqm_util:format_migration_id(MigrationId),
            CompletionStatus,
            CompletedQueues,
            TotalQueues
        ]
    ),
    {ok, _} = rqm_db:update_migration_completed(MigrationId, CompletionStatus),

    ?LOG_INFO("rqm: SUMMARY for migration ~s:", [
        rqm_util:format_migration_id(MigrationId)
    ]),
    ?LOG_INFO("rqm:   Duration: ~w seconds", [MigrationDuration]),
    ?LOG_INFO("rqm:   Total queues processed: ~w", [TotalQueues]),
    ?LOG_INFO("rqm:   Nodes involved: ~w", [length(Nodes)]),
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
        [rqm_util:format_migration_id(MigrationId), VHost, Nodes]
    ),
    Start = erlang:system_time(second),

    ok = store_snapshot_information(MigrationId, PreparationState),

    ?LOG_DEBUG("rqm: starting rqm_gatherer for migration ~s", [
        rqm_util:format_migration_id(MigrationId)
    ]),
    {ok, Gatherer} = rqm_gatherer:start_link(),
    {ok, QueueCountGatherer} = rqm_gatherer:start_link(),

    ?LOG_DEBUG(
        "rqm: dispatching work to ~w nodes for migration ~s",
        [length(Nodes), rqm_util:format_migration_id(MigrationId)]
    ),

    NodeAllocations = rqm_allocation:compute_node_allocations(Nodes, Opts),
    %% A node lost from here on fails the migration at once (#234, #287).
    Watch = rqm_dispatch:start_node_watch([QueueCountGatherer, Gatherer], Nodes),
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
            [TotalQueueCount, rqm_util:format_migration_id(MigrationId)]
        ),

        ok = rqm_dispatch:wait_for_monitored_processes(
            PidsAndRefs, rqm_config:max_migration_duration_ms()
        ),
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
        rqm_dispatch:stop_node_watch(Watch)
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
        [rqm_util:format_migration_id(MigrationId), Node, Reason]
    ),
    %% First, so that no queue starts from here on.
    {ok, _} = rqm_db:update_migration_failed(
        MigrationId, rqm_migration_error:format_migration_error(error, Error)
    ),
    _ = catch rqm_gatherer:stop(QueueCountGatherer),
    _ = catch rqm_gatherer:stop(Gatherer),
    Connected = [node() | nodes()],
    LostNodes = lists:usort([Node | [N || N <- Nodes, not lists:member(N, Connected)]]),
    Failed = mark_lost_node_queues(MigrationId, LostNodes, NodeQueues),
    lists:foreach(fun rqm_worker:clear_migration_shovels/1, Failed),
    Mode = rqm_db:migration_mode(MigrationId),
    lists:foreach(fun(Q) -> ok = rqm_unsafe:tidy_failed_queue(Mode, Q, MigrationId) end, Failed),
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
    ?LOG_INFO("rqm: migration ~s completed", [rqm_util:format_migration_id(MigrationId)]),
    End = erlang:system_time(second),
    Duration = End - Start,
    {ok, Duration, completed};
handle_migration_result({interrupted, Results}, MigrationId, Start) ->
    ?LOG_INFO("rqm: migration ~s interrupted", [
        rqm_util:format_migration_id(MigrationId)
    ]),
    InterruptedQueues = [Resource || {aborted, Resource, interrupted} <- Results],
    ok = lists:foreach(
        fun(Resource) -> ok = rqm_db:skip_interrupted_queue(Resource, MigrationId) end,
        InterruptedQueues
    ),
    {ok, _} = rqm_db:update_migration_skipped_count(MigrationId),
    {ok, _} = rqm_db:update_migration_status(MigrationId, interrupted),
    End = erlang:system_time(second),
    Duration = End - Start,
    {ok, Duration, interrupted};
handle_migration_result({error, Results}, MigrationId, _Start) ->
    ?LOG_WARNING(
        "rqm: checking rollback status for migration ~s",
        [rqm_util:format_migration_id(MigrationId)]
    ),
    Errors = in_failure_order(Results, MigrationId),
    {ok, MigrationRecord} = rqm_db:get_migration(MigrationId),
    case MigrationRecord#queue_migration.status of
        rollback_pending ->
            ?LOG_CRITICAL(
                "rqm: rollback_pending | migration_id ~s",
                [rqm_util:format_migration_id(MigrationId)]
            ),
            error({migration_failed_rollback_pending, {errors, Errors}});
        OtherStatus ->
            ?LOG_WARNING(
                "rqm: migration ~s failed but no rollback needed (status: ~tp)",
                [rqm_util:format_migration_id(MigrationId), OtherStatus]
            ),
            error({migration_failed_no_rollback, {errors, Errors}})
    end.

%% A failed run's results with its failed queues first, in the order their
%% records were marked failed, so that the migration's error names the first
%% queue to fail (#552). A queue that times out is marked failed, then clears
%% its shovels, which can take minutes, before it reports, so the order the
%% results came in is not enough. The rest keep that order: failed sorts
%% before later. A queue whose own shovel cleanup blocks after it fails is
%% marked failed only once the cleanup ends, so it can still sort late. The
%% order only chooses the error's first queue: if it cannot be worked out,
%% the results keep the order they came in, and the migration's outcome is
%% unchanged.
in_failure_order(Results, MigrationId) ->
    try
        ordered_by_failure(Results, MigrationId)
    catch
        Class:Reason:Stack ->
            ?LOG_WARNING(
                "rqm: migration ~s: could not order its failures by when they were "
                "recorded (~tp:~tp), keeping the order they were reported in: ~tp",
                [rqm_util:format_migration_id(MigrationId), Class, Reason, Stack]
            ),
            Results
    end.

ordered_by_failure(Results, MigrationId) ->
    Keyed = lists:zipwith(
        fun(Result, Index) -> {failure_order_key(Result, MigrationId, Index), Result} end,
        Results,
        lists:seq(1, length(Results))
    ),
    [Result || {_, Result} <- lists:keysort(1, Keyed)].

failure_order_key({error, Resource, _}, MigrationId, Index) ->
    failure_order_key(rqm_db:get_queue_status(Resource, MigrationId), Index);
failure_order_key(ok, _MigrationId, Index) ->
    {later, none, Index};
failure_order_key({ok, _, _}, _MigrationId, Index) ->
    {later, none, Index};
failure_order_key({aborted, _, _}, _MigrationId, Index) ->
    {later, none, Index}.

failure_order_key(
    {ok, #queue_migration_status{status = failed, completed_at = FailedAt}}, Index
) when FailedAt =/= undefined ->
    {failed, FailedAt, Index};
failure_order_key({ok, #queue_migration_status{}}, Index) ->
    {later, none, Index};
failure_order_key({error, not_found}, Index) ->
    {later, none, Index}.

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

wait_for_per_queue_migration_results(Gatherer, TotalQueueCount) ->
    wait_for_per_queue_migration_results(Gatherer, TotalQueueCount, false, false, []).

wait_for_per_queue_migration_results(Gatherer, 0, true = _IsError, _IsInterrupted, Acc) ->
    ok = rqm_gatherer:stop(Gatherer),
    %% In the order the results came (#552).
    {error, lists:reverse(Acc)};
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
    PidAndRef = rqm_dispatch:spawn_dispatch(
        Watch, Node, {rqm_worker, start_migration_on_node, Args}
    ),
    Acc1 = [PidAndRef | Acc0],
    start_migration_on_each_node(
        Rest, QueueCountGatherer, Gatherer, Opts, Watch, Acc1
    ).

%% @doc Extract and store snapshot information from preparation state
-spec store_snapshot_information(term(), map()) -> ok.
store_snapshot_information(MigrationId, PreparationState) ->
    Snapshots = rqm_node_prepare:extract_snapshots_from_preparation_state(PreparationState),
    case Snapshots of
        [] ->
            ?LOG_DEBUG("rqm: no snapshots to store for migration ~s", [
                rqm_util:format_migration_id(MigrationId)
            ]);
        _ ->
            ?LOG_DEBUG("rqm: storing ~p snapshots for migration ~s", [
                length(Snapshots), rqm_util:format_migration_id(MigrationId)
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
    write_skipped_queue_records(MigrationId, ReasonsByQueue).

write_skipped_queue_records(_MigrationId, ReasonsByQueue) when map_size(ReasonsByQueue) =:= 0 ->
    ok;
write_skipped_queue_records(MigrationId, ReasonsByQueue) ->
    rqm_db:create_skipped_queue_statuses(MigrationId, ReasonsByQueue).
