%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% Each node's part of a migration's queue work: the dispatch that selects
%% the node's queues and starts them in its worker pool, and each queue's
%% worker, which runs the queue's migration in a child process within the
%% queue's time budget and records how it ended.
-module(rqm_worker).

-include("rqm.hrl").
-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit/include/amqqueue.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").

%% Long enough for rabbitmq_shovel to stop a shovel while other shovels hold
%% its global lock.
-ifdef(TEST).
-define(CLEAR_SHOVELS_TIMEOUT_MS, 1000).
-else.
-define(CLEAR_SHOVELS_TIMEOUT_MS, 600000).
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

-export([
    start_migration_on_node/5,
    clear_migration_shovels/1
]).

-ifdef(TEST).
-export([
    do_migration/3,
    sort_and_limit_queues/3,
    wait_for_migration/4,
    stop_child/3,
    completed_after_budget/3
]).
-endif.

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
        [
            node(),
            rqm_migration_error:format_migration_id(MigrationId),
            VHost,
            NodeBatchSize,
            BatchOrder
        ]
    ),

    % The same selection as the pre-migration checks, scoped to the queues
    % led from this node. Skipped queues are the ones the checks recorded.
    % Only durable queues can be migrated, so read the durable queues, as
    % before: reading every queue would log a warning for each transient one.
    AllQueues = rabbit_db_queue:get_all_by_type_and_node(VHost, rabbit_classic_queue, node()),
    SelectedQueues = rqm_checks_queue_set:select_migration_queues(
        AllQueues, QueueNames, fun log_ineligible_queue/2
    ),
    UnskippedQueues = rqm_checks_queue_set:exclude_skipped(SelectedQueues, UnsuitableQueues),
    QueuesToMigrate = sort_and_limit_queues(
        UnskippedQueues, rqm_checks_queue_set:batch_limit(NodeBatchSize, QueueNames), BatchOrder
    ),

    QueueCount = length(QueuesToMigrate),
    SkippedByStatus = length(SelectedQueues) - length(UnskippedQueues),
    SkippedByBatch = length(UnskippedQueues) - QueueCount,

    ?LOG_INFO(
        "rqm: node ~tp queue summary for migration ~s: ~w total classic, ~w eligible, ~w skipped (status), ~w excluded (batch), ~w to migrate",
        [
            node(),
            rqm_migration_error:format_migration_id(MigrationId),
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
    case rqm_dispatch:submit_migration_work(MigrationFun) of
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
        [rabbit_misc:rs(Resource), rqm_migration_error:format_migration_id(MigrationId), node()]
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
            [rabbit_misc:rs(Resource), rqm_migration_error:format_migration_id(MigrationId)]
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
                                        rqm_phases:migrate_empty_queue_fast_path(
                                            ClassicQ, Resource, Status, Opts
                                        );
                                    _ ->
                                        % Existing two-phase migration process
                                        rqm_phases:migrate_with_messages(
                                            ClassicQ, Resource, Status, Opts
                                        )
                                end,
                            PPid ! {self(), Ref, {ok, Resource, qstr(QuorumQ)}}
                        catch
                            Class:Reason:Stack ->
                                ?LOG_ERROR(
                                    "rqm: exception in ~ts (migration ~s): ~tp:~tp",
                                    [
                                        rabbit_misc:rs(Resource),
                                        rqm_migration_error:format_migration_id(MigrationId),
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
        [
            rabbit_misc:rs(Resource),
            rqm_migration_error:format_migration_id(MigrationId),
            Class,
            Reason
        ]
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
        [rabbit_misc:rs(Resource), rqm_migration_error:format_migration_id(MigrationId), Reason]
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
    ShovelName = rqm_phases:create_migration_shovel_name(Resource, Phase),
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

%% A child can complete its queue after the budget ends but before it reports.
%% Its queue then exists as a quorum queue and is marked completed, so report it
%% so (#181). rqm_phases:complete_queue/2 counts the queue after marking it;
%% mark and count again in case the child was killed in between. A Mnesia fault
%% does not crash the worker (#269): if the status cannot be read, the timeout
%% is reported, so that the queue's shovels are still cleared; once it reads
%% completed, the queue is reported completed even if writing it again fails.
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
                        rqm_migration_error:format_migration_id(MigrationId), Class, Reason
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
    ErrorReason = rqm_migration_error:format_migration_error(Class, Reason),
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
log_ineligible_queue(Q, Reason) ->
    ?LOG_WARNING(skipped_queue_format(Reason), [qstr(Q)]).

skipped_queue_format(not_classic) -> "rqm: skipping ~tp, not a classic queue";
skipped_queue_format(transient) -> "rqm: skipping ~tp, not durable";
skipped_queue_format(exclusive) -> "rqm: skipping exclusive queue ~tp";
skipped_queue_format(no_ha_policy) -> "rqm: skipping ~tp, no HA policy".

qstr(Q) when ?is_amqqueue(Q) ->
    Res = amqqueue:get_name(Q),
    rabbit_misc:rs(Res).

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
