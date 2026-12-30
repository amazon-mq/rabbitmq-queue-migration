%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

-module(rqm_db).

-include("rqm.hrl").

-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit/include/amqqueue.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").

%% How a quorum queue's message count is read: each attempt waits this long
%% for an answer, and a failed attempt is retried after a pause.
-define(QUORUM_COUNT_TIMEOUT_MS, 5000).
-define(QUORUM_COUNT_ATTEMPTS, 4).
-ifdef(TEST).
-define(QUORUM_COUNT_RETRY_MS, 0).
-else.
-define(QUORUM_COUNT_RETRY_MS, 1000).
-endif.

%% General queue operations
-export([get_message_count/1, get_message_count/2, strict_message_count/2, classic_queue_info/3]).

%% Migration record operations
-export([
    create_migration/6,
    create_migration/7,
    create_not_started_migration/5,
    create_not_started_migration/6,
    migration_mode/1,
    update_migration_status/2,
    transition_migration_status/3,
    update_migration_failed/2,
    update_migration_error/2,
    update_migration_rollback_pending/2,
    update_migration_queue_failed/2,
    update_migration_completed/2,
    update_migration_completed_count/1,
    update_migration_skipped_count/1,
    update_migration_snapshots/2,
    add_kept_snapshots/2,
    get_migration/1,
    get_all_migrations/0,
    is_current_status/2,
    get_migration_status_value/1
]).

%% Queue status record operations
-export([
    create_queue_status/2,
    create_skipped_queue_status/3,
    create_skipped_queue_statuses/2,
    skip_interrupted_queue/2,
    update_queue_status_started/3,
    update_queue_status_progress/3,
    update_queue_status_completed/2,
    update_queue_status_failed/6,
    fail_unfinished_queue/3,
    skip_unstarted_queue/3,
    get_queue_status/2,
    get_queue_statuses_for_migration/1,
    store_original_queue_metadata/4
]).

%% Transaction operations
-export([update_migration_with_queues/3]).

%% API for retrieving migration status
-export([
    get_queue_migration_status/1,
    queue_migration_exists/1,
    get_rollback_pending_migration/0,
    get_rollback_pending_migrations/0,
    get_unresolved_unsafe_migrations/0,
    is_unresolved_unsafe/1,
    get_in_progress_migrations/0,
    is_unfinished/1
]).

%% One-time fix of records left by an earlier plugin version
-export([fail_unfinished_from_earlier_version/0, failed_by_earlier_version_fix/1]).

%% General queue operations

%% @doc Get message count for a queue
-spec get_message_count(#resource{} | amqqueue:amqqueue()) -> {ok, non_neg_integer()}.
get_message_count(Queue) ->
    get_message_count(Queue, infinity).

%% As get_message_count/1, but a classic queue that does not answer within
%% Timeout raises {message_count_unavailable, QName, timeout}, as a quorum
%% queue whose count cannot be read does (#268). A quorum queue's read is
%% bounded either way.
-spec get_message_count(#resource{} | amqqueue:amqqueue(), timeout()) ->
    {ok, non_neg_integer()}.
get_message_count(Queue, _Timeout) when ?amqqueue_is_quorum(Queue) ->
    QName = amqqueue:get_name(Queue),
    Leader = amqqueue:get_pid(Queue),
    {_, LeaderNode} = Leader,
    Count = quorum_message_count(QName, Leader, ?QUORUM_COUNT_ATTEMPTS),
    ?LOG_DEBUG(
        "rqm: get_message_count ~tp: current_node=~tp, leader_node=~tp, is_leader=~tp, leader_count=~tp",
        [QName, node(), LeaderNode, node() =:= LeaderNode, Count]
    ),
    {ok, Count};
get_message_count(Queue, Timeout) when ?amqqueue_is_classic(Queue) ->
    case classic_queue_info(Queue, [messages], Timeout) of
        [{messages, Count}] ->
            {ok, Count};
        Unexpected ->
            ?LOG_DEBUG("rqm: ~tp Unexpected ~tp", [?FUNCTION_NAME, Unexpected]),
            {ok, 0}
    end;
get_message_count(Resource, Timeout) when is_record(Resource, resource) ->
    case rabbit_amqqueue:lookup(Resource) of
        {ok, Q} ->
            get_message_count(Q, Timeout);
        {error, not_found} ->
            ?LOG_DEBUG("rqm: ~tp NOT FOUND", [?FUNCTION_NAME]),
            {ok, 0}
    end.

%% @doc A queue's message count, read from the queue under the name now, for
%% unsafe mode, where no count verification catches a wrong read (#561). Raises
%% {message_count_unavailable, QName, Reason}, rather than read 0, when the
%% queue is gone or does not answer within Timeout.
-spec strict_message_count(rabbit_types:r(queue), timeout()) -> {ok, non_neg_integer()}.
strict_message_count(QName, Timeout) ->
    strict_count(rabbit_amqqueue:lookup(QName), QName, Timeout).

strict_count({ok, Q}, QName, Timeout) when ?amqqueue_is_classic(Q) ->
    classic_count(classic_queue_info(Q, [messages], Timeout), QName);
strict_count({ok, Q}, _QName, Timeout) when ?amqqueue_is_quorum(Q) ->
    get_message_count(Q, Timeout);
strict_count({error, not_found}, QName, _Timeout) ->
    erlang:error({message_count_unavailable, QName, not_found}).

classic_count([{messages, Count}], _QName) ->
    {ok, Count};
classic_count(Unexpected, QName) ->
    erlang:error({message_count_unavailable, QName, Unexpected}).

%% Counts the messages a shovel can move: ready, and checked out but not yet
%% settled, such as those a shovel has taken and not acknowledged (#322).
%% Messages held for at-least-once dead lettering are left out, as no shovel
%% moves them. A failed read is retried with the queue's current leader, which
%% can have changed since the caller read its record, and raises if it keeps
%% failing, because a count read as 0 could let a source that still holds
%% messages be deleted.
quorum_message_count(QName, Leader, AttemptsLeft) ->
    case ra:local_query(Leader, fun shovel_movable_count/1, ?QUORUM_COUNT_TIMEOUT_MS) of
        {ok, {_, Count}, _} when is_integer(Count) ->
            Count;
        Error when AttemptsLeft > 1 ->
            ?LOG_DEBUG("rqm: could not read the message count of ~ts, retrying: ~tp", [
                rabbit_misc:rs(QName), Error
            ]),
            timer:sleep(?QUORUM_COUNT_RETRY_MS),
            quorum_message_count(QName, current_leader(QName, Leader), AttemptsLeft - 1);
        Error ->
            erlang:error({message_count_unavailable, QName, Error})
    end.

%% rabbit_amqqueue:info/2 for a classic queue, but the queue process is
%% asked with Timeout rather than infinity, and one that does not answer in
%% time raises {message_count_unavailable, QName, timeout} (#268). With
%% infinity, or for a crashed or stopped queue, which is answered without
%% asking its process, it is rabbit_amqqueue:info/2.
-spec classic_queue_info(amqqueue:amqqueue(), [atom()], timeout()) -> rabbit_types:infos().
classic_queue_info(Queue, Items, infinity) ->
    rabbit_amqqueue:info(Queue, Items);
classic_queue_info(Queue, Items, _Timeout) when
    ?amqqueue_state_is(Queue, crashed) orelse ?amqqueue_state_is(Queue, stopped)
->
    rabbit_amqqueue:info(Queue, Items);
classic_queue_info(Queue, Items, Timeout) ->
    QPid = amqqueue:get_pid(Queue),
    Call = {gen_server2, call, [{info, Items}, Timeout]},
    try delegate:invoke(QPid, Call) of
        {ok, Result} -> Result;
        {error, _} -> [];
        Result when is_list(Result) -> Result
    catch
        exit:{timeout, _} ->
            QName = amqqueue:get_name(Queue),
            ?LOG_WARNING("rqm: ~ts did not answer within ~b ms", [
                rabbit_misc:rs(QName), Timeout
            ]),
            erlang:error({message_count_unavailable, QName, timeout})
    end.

shovel_movable_count(State) ->
    rabbit_fifo:query_messages_ready(State) + rabbit_fifo:query_messages_checked_out(State).

current_leader(QName, Leader) ->
    case rabbit_amqqueue:lookup(QName) of
        {ok, Q} -> amqqueue:get_pid(Q);
        {error, not_found} -> Leader
    end.

%% Migration record operations

%% @doc Create a new migration record, in a transaction that refuses an id
%% that already has a record, so a migration never replaces another's record
%% (#212).
-spec create_migration(
    term(), binary(), erlang:timestamp(), boolean(), non_neg_integer(), undefined | float()
) ->
    {ok, #queue_migration{}} | {error, exists}.
create_migration(MigrationId, VHost, StartTime, SkipUnsuitableQueues, SkippedCount, Tolerance) ->
    create_migration(
        MigrationId, VHost, StartTime, SkipUnsuitableQueues, SkippedCount, Tolerance, safe
    ).

-spec create_migration(
    term(),
    binary(),
    erlang:timestamp(),
    boolean(),
    non_neg_integer(),
    undefined | float(),
    migration_mode()
) ->
    {ok, #queue_migration{}} | {error, exists}.
create_migration(
    MigrationId, VHost, StartTime, SkipUnsuitableQueues, SkippedCount, Tolerance, Mode
) ->
    MigrationRecord = #queue_migration{
        id = MigrationId,
        vhost = VHost,
        started_at = StartTime,
        completed_at = undefined,
        total_queues = 0,
        completed_queues = 0,
        skipped_queues = SkippedCount,
        status = in_progress,
        snapshots = [],
        skip_unsuitable_queues = SkipUnsuitableQueues,
        tolerance = Tolerance
    },
    case create_new_migration(MigrationRecord, Mode) of
        ok -> {ok, MigrationRecord};
        {error, exists} = Error -> Error
    end.

%% @doc Record a migration that was validated but never started, already
%% failed with Error. Writes nothing if a migration with this id exists: the
%% migration that has the record must keep it.
-spec create_not_started_migration(term(), binary(), boolean(), undefined | float(), binary()) ->
    ok | {error, exists}.
create_not_started_migration(MigrationId, VHost, SkipUnsuitableQueues, Tolerance, Error) ->
    create_not_started_migration(MigrationId, VHost, SkipUnsuitableQueues, Tolerance, Error, safe).

-spec create_not_started_migration(
    term(), binary(), boolean(), undefined | float(), binary(), migration_mode()
) ->
    ok | {error, exists}.
create_not_started_migration(MigrationId, VHost, SkipUnsuitableQueues, Tolerance, Error, Mode) ->
    Now = os:timestamp(),
    create_new_migration(
        #queue_migration{
            id = MigrationId,
            vhost = VHost,
            started_at = Now,
            completed_at = Now,
            total_queues = 0,
            completed_queues = 0,
            skipped_queues = 0,
            status = failed,
            error = Error,
            snapshots = [],
            skip_unsuitable_queues = SkipUnsuitableQueues,
            tolerance = Tolerance
        },
        Mode
    ).

%% Write a migration record unless its id already has one. A sync
%% transaction returns once every node with a copy has logged the record, so
%% each node's preparation snapshot, taken after its log is synced, holds it
%% (#548). An unsafe migration's mode is written in the same transaction; a
%% safe one writes none (#561).
create_new_migration(#queue_migration{id = MigrationId} = MigrationRecord, Mode) ->
    F = fun() ->
        case mnesia:read(queue_migration, MigrationId, write) of
            [_] ->
                {error, exists};
            [] ->
                ok = mnesia:write(MigrationRecord),
                write_migration_mode(MigrationId, Mode)
        end
    end,
    case mnesia:sync_transaction(F) of
        {atomic, Result} -> Result;
        {aborted, Reason} -> error({migration_create_aborted, MigrationId, Reason})
    end.

write_migration_mode(_MigrationId, safe) ->
    ok;
write_migration_mode(MigrationId, unsafe) ->
    mnesia:write(#queue_migration_meta{
        key = {migration_mode, MigrationId}, value = #{mode => unsafe}
    }).

%% @doc A migration's mode: unsafe if its record was created with that mode,
%% otherwise safe (#561). The mode is written once, with the migration's
%% record, and never changes, so a dirty read is enough. A read that fails,
%% as before the table exists, is safe.
-spec migration_mode(term()) -> migration_mode().
migration_mode(MigrationId) ->
    try mnesia:dirty_read(queue_migration_meta, {migration_mode, MigrationId}) of
        [#queue_migration_meta{value = #{mode := unsafe}}] -> unsafe;
        _ -> safe
    catch
        _:_ -> safe
    end.

%% @doc Update migration status
-spec update_migration_status(term(), migration_status()) ->
    {ok, #queue_migration{}} | {error, not_found}.
update_migration_status(MigrationId, Status) ->
    update_migration(MigrationId, fun(M) -> set_status(M, Status) end).

%% @doc Move a migration to status To, but only from one of the statuses in
%% From. Returns `{ok, unchanged, Migration}' when the migration is already in
%% status To, so a repeated request does not fail, and
%% `{error, {conflict, Status}}' when its current status is neither To nor in
%% From. The check and the write happen in one transaction, so a migration
%% that finishes in between cannot be overwritten. This does not go through
%% update_migration/2, so keep_rollback_pending/2 does not apply: From may
%% include rollback_pending only when To ends the rollback (ends_rollback/1).
-spec transition_migration_status(term(), [migration_status()], migration_status()) ->
    {ok, changed | unchanged, #queue_migration{}}
    | {error, not_found}
    | {error, {conflict, migration_status()}}.
transition_migration_status(MigrationId, From, To) ->
    true = ends_rollback(To) orelse not lists:member(rollback_pending, From),
    F = fun() ->
        case mnesia:read(queue_migration, MigrationId, write) of
            [] ->
                {error, not_found};
            [#queue_migration{status = To} = Migration] ->
                {ok, unchanged, Migration};
            [#queue_migration{status = Status} = Migration] ->
                transition_from(lists:member(Status, From), Migration, To)
        end
    end,
    update_transaction(F, MigrationId).

%% In transition_migration_status/3's transaction.
transition_from(true, Migration0, To) ->
    Migration1 = set_status(Migration0, To),
    ok = mnesia:write(Migration1),
    {ok, changed, Migration1};
transition_from(false, #queue_migration{status = Status}, _To) ->
    {error, {conflict, Status}}.

%% Run F in a transaction that updates migration MigrationId; raise if it
%% aborts.
update_transaction(F, MigrationId) ->
    case mnesia:transaction(F) of
        {atomic, Result} -> Result;
        {aborted, Reason} -> error({migration_update_aborted, MigrationId, Reason})
    end.

%% Run F in a transaction, returning {ok, Result} or {error, Reason}.
ok_transaction(F) ->
    case mnesia:transaction(F) of
        {atomic, Result} -> {ok, Result};
        {aborted, Reason} -> {error, Reason}
    end.

set_status(M, rollback_completed) ->
    M#queue_migration{status = rollback_completed, rollback_completed_at = os:timestamp()};
set_status(M, Status) ->
    M#queue_migration{status = Status}.

%% @doc Update migration as failed with error reason
-spec update_migration_failed(term(), term()) -> {ok, #queue_migration{}} | {error, not_found}.
update_migration_failed(MigrationId, Error) ->
    F = fun(M) ->
        M#queue_migration{status = failed, error = Error, completed_at = os:timestamp()}
    end,
    update_migration(MigrationId, F).

%% @doc Update migration error message (without changing status or completed_at)
-spec update_migration_error(term(), term()) -> {ok, #queue_migration{}} | {error, not_found}.
update_migration_error(MigrationId, Error) ->
    F = fun(M) ->
        M#queue_migration{error = Error}
    end,
    update_migration(MigrationId, F).

%% @doc Update migration as rollback_pending with error reason and completion
%% timestamp. A migration that already failed, or is already rollback_pending,
%% keeps the error it has, whichever failure wrote it (a queue, a lost node or
%% the coordinator's exception), so that it shows the first failure while the
%% run goes on, and if its coordinator is lost before it writes its own (#556).
%% The coordinator's own writes (update_migration_error/2 and
%% update_migration_failed/2) still replace it.
-spec update_migration_rollback_pending(term(), term()) ->
    {ok, #queue_migration{}} | {error, not_found}.
update_migration_rollback_pending(MigrationId, Error) ->
    update_migration_rollback_pending(migration_mode(MigrationId), MigrationId, Error).

update_migration_rollback_pending(safe, MigrationId, Error) ->
    F = fun(M) ->
        M#queue_migration{
            status = rollback_pending,
            error = first_failure_error(M, Error),
            completed_at = os:timestamp()
        }
    end,
    update_migration(MigrationId, F);
%% An unsafe migration has no snapshots and is never rolled back, and a
%% failed queue does not stop it: its status is left as it is, so that its
%% other queues go on, and the coordinator ends it failed (#561). Its callers
%% do not call this for an unsafe migration; this is the safety net.
update_migration_rollback_pending(unsafe, MigrationId, Error) ->
    ?LOG_WARNING(
        "rqm: migration ~s is unsafe and is never rollback_pending; keeping its status",
        [rqm_util:format_migration_id(MigrationId)]
    ),
    update_migration_queue_failed(MigrationId, Error).

%% @doc A queue of an unsafe migration failed: the migration keeps the first
%% failure's error and its status, so that its other queues go on (#561).
-spec update_migration_queue_failed(term(), term()) ->
    {ok, #queue_migration{}} | {error, not_found}.
update_migration_queue_failed(MigrationId, Error) ->
    update_migration(MigrationId, fun(M) -> failed_again(keep_first_error(M, Error)) end).

%% A queue that fails after its migration was marked rollback_skipped, as on
%% a node that was still migrating when the coordinator ended the migration,
%% makes it failed again, so that it blocks later starts until it is looked at
%% and marked again (#561).
failed_again(#queue_migration{status = rollback_skipped} = M) ->
    M#queue_migration{status = failed};
failed_again(#queue_migration{} = M) ->
    M.

keep_first_error(#queue_migration{error = undefined} = M, Error) ->
    M#queue_migration{error = Error};
keep_first_error(#queue_migration{} = M, _Error) ->
    M.

first_failure_error(#queue_migration{status = S, error = Recorded}, _Error) when
    (S =:= rollback_pending orelse S =:= failed), Recorded =/= undefined
->
    Recorded;
first_failure_error(#queue_migration{}, Error) ->
    Error.

%% @doc Update migration as completed
-spec update_migration_completed(term(), migration_status()) ->
    {ok, #queue_migration{}} | {error, not_found}.
update_migration_completed(MigrationId, CompletionStatus) ->
    F = fun(M) ->
        M#queue_migration{
            status = CompletionStatus,
            completed_at = os:timestamp()
        }
    end,
    update_migration(MigrationId, F).

%% @doc Update migration completed count based on completed queue statuses
-spec update_migration_completed_count(term()) -> {ok, non_neg_integer()} | {error, not_found}.
update_migration_completed_count(MigrationId) ->
    % Counted inside the update, so a concurrent update of the record can't
    % write back an older count.
    F = fun(M) ->
        Count = length(
            mnesia:dirty_match_object(
                queue_migration_status,
                #queue_migration_status{migration_id = MigrationId, status = completed, _ = '_'}
            )
        ),
        M#queue_migration{completed_queues = Count}
    end,
    case update_migration(MigrationId, F) of
        {ok, #queue_migration{completed_queues = Count}} -> {ok, Count};
        {error, not_found} = Error -> Error
    end.

%% @doc Update migration skipped count based on skipped queue statuses
-spec update_migration_skipped_count(term()) -> {ok, non_neg_integer()} | {error, not_found}.
update_migration_skipped_count(MigrationId) ->
    % Counted inside the update, so a concurrent update of the record can't
    % write back an older count.
    F = fun(M) ->
        Count = length(
            mnesia:dirty_match_object(
                queue_migration_status,
                #queue_migration_status{migration_id = MigrationId, status = skipped, _ = '_'}
            )
        ),
        M#queue_migration{skipped_queues = Count}
    end,
    case update_migration(MigrationId, F) of
        {ok, #queue_migration{skipped_queues = Count}} -> {ok, Count};
        {error, not_found} = Error -> Error
    end.

%% @doc Update migration snapshots
-spec update_migration_snapshots(term(), list()) -> {ok, #queue_migration{}} | {error, not_found}.
update_migration_snapshots(MigrationId, Snapshots) ->
    update_migration(MigrationId, fun(M) -> M#queue_migration{snapshots = Snapshots} end).

%% @doc Add snapshots kept after a migration's preparation to its record,
%% after any already listed (#298)
-spec add_kept_snapshots(term(), [tuple()]) -> {ok, #queue_migration{}} | {error, not_found}.
add_kept_snapshots(MigrationId, Entries) ->
    update_migration(MigrationId, fun(#queue_migration{snapshots = Snapshots0} = M) ->
        Snapshots1 =
            case Snapshots0 of
                undefined -> [];
                _ -> Snapshots0
            end,
        Added = [E || E <- Entries, not lists:member(E, Snapshots1)],
        M#queue_migration{snapshots = Snapshots1 ++ Added}
    end).

%% @doc Get migration by ID
-spec get_migration(term()) -> {ok, #queue_migration{}} | {error, not_found}.
get_migration(MigrationId) ->
    case mnesia:dirty_read(queue_migration, MigrationId) of
        [] -> {error, not_found};
        [Migration] -> {ok, Migration}
    end.

%% @doc Get all migrations
-spec get_all_migrations() -> [#queue_migration{}].
get_all_migrations() ->
    Migrations = mnesia:dirty_match_object(queue_migration, #queue_migration{_ = '_'}),
    % Sort by started_at descending (most recent first)
    lists:sort(
        fun(#queue_migration{started_at = A}, #queue_migration{started_at = B}) ->
            A >= B
        end,
        Migrations
    ).

%% Queue status record operations

%% @doc Create a queue status record
-spec create_queue_status(#resource{}, term()) -> {ok, #queue_migration_status{}}.
create_queue_status(Resource, MigrationId) ->
    QueueStatus = new_queue_status(Resource, MigrationId, pending),
    mnesia:dirty_write(QueueStatus),
    {ok, QueueStatus}.

%% @doc Create a skipped queue status record, without waiting for the other
%% nodes to log it. Records written before preparation use
%% create_skipped_queue_statuses/2 instead (#548).
-spec create_skipped_queue_status(#resource{}, term(), term()) -> {ok, #queue_migration_status{}}.
create_skipped_queue_status(Resource, MigrationId, SkipReason) ->
    New = new_queue_status(Resource, MigrationId, skipped),
    QueueStatus = New#queue_migration_status{
        started_at = os:timestamp(),
        completed_at = os:timestamp(),
        error = SkipReason
    },
    mnesia:dirty_write(QueueStatus),
    {ok, QueueStatus}.

%% @doc Create the skipped queue status records of a migration's unsuitable
%% queues, given each queue's skip reasons, before its preparation. They are
%% written in one sync transaction, which returns once every node with a copy
%% has logged them, so that each node's preparation snapshot holds them, as
%% it holds the migration record (#548). The table lock makes the
%% transaction take one lock, however many records it writes.
-spec create_skipped_queue_statuses(term(), #{#resource{} => [term()]}) -> ok.
create_skipped_queue_statuses(MigrationId, ReasonsByQueue) ->
    Now = os:timestamp(),
    F = fun() ->
        ok = mnesia:write_lock_table(queue_migration_status),
        maps:foreach(
            fun(Resource, Reasons) ->
                New = new_queue_status(Resource, MigrationId, skipped),
                ok = mnesia:write(New#queue_migration_status{
                    started_at = Now, completed_at = Now, error = Reasons
                })
            end,
            ReasonsByQueue
        )
    end,
    case mnesia:sync_transaction(F) of
        {atomic, ok} -> ok;
        {aborted, Reason} -> error({skipped_queue_records_aborted, MigrationId, Reason})
    end.

%% @doc Update queue status to in_progress with message count
-spec update_queue_status_started(#resource{}, term(), non_neg_integer()) ->
    {ok, #queue_migration_status{}} | {error, not_found}.
update_queue_status_started(Resource, MigrationId, TotalMessageCount) ->
    %% A queue without a record gets one.
    New = new_queue_status(Resource, MigrationId, in_progress),
    Status = queue_status_or(New),
    UpdatedStatus = Status#queue_migration_status{
        started_at = os:timestamp(),
        total_messages = TotalMessageCount,
        status = in_progress
    },
    mnesia:dirty_write(UpdatedStatus),
    {ok, UpdatedStatus}.

%% @doc Update queue migration progress
-spec update_queue_status_progress(#resource{}, term(), non_neg_integer()) ->
    {ok, #queue_migration_status{}} | {error, not_found}.
update_queue_status_progress(Resource, MigrationId, CurrentMigratedMessageCount) ->
    Key = {Resource, MigrationId},
    case mnesia:dirty_read(queue_migration_status, Key) of
        [] ->
            {error, not_found};
        [Status] ->
            UpdatedStatus = Status#queue_migration_status{
                migrated_messages = CurrentMigratedMessageCount
            },
            ok = mnesia:dirty_write(UpdatedStatus),
            {ok, UpdatedStatus}
    end.

%% @doc Mark a queue completed. The record keeps everything written while the
%% queue migrated: its start time, its message counts, including the
%% migrated count that verification measured, and its original arguments
%% and bindings.
-spec update_queue_status_completed(#resource{}, term()) -> {ok, #queue_migration_status{}}.
update_queue_status_completed(Resource, MigrationId) ->
    New = new_queue_status(Resource, MigrationId, completed),
    Status0 = queue_status_or(New),
    QueueStatus = Status0#queue_migration_status{
        completed_at = os:timestamp(),
        status = completed,
        error = undefined
    },
    ok = mnesia:dirty_write(QueueStatus),
    {ok, QueueStatus}.

%% @doc Update queue status to failed with specific error details. The record
%% keeps the queue's original arguments and bindings.
-spec update_queue_status_failed(
    #resource{},
    term(),
    erlang:timestamp() | undefined,
    non_neg_integer(),
    non_neg_integer(),
    term()
) ->
    {ok, #queue_migration_status{}} | {error, not_found}.
update_queue_status_failed(
    Resource, MigrationId, StartedAt, TotalMessages, MigratedMessages, ErrorDetails
) ->
    ErrorMsg = queue_error_text(ErrorDetails),
    %% Update the existing record, so the queue keeps its original arguments
    %% and bindings, its message counts, including the migrated count that
    %% verification measured, and its start time when the caller does not know
    %% it. The caller's counts are used only when there is no record.
    New = new_queue_status(Resource, MigrationId, failed),
    Default = New#queue_migration_status{
        total_messages = TotalMessages, migrated_messages = MigratedMessages
    },
    Status0 = queue_status_or(Default),
    Failed = failed_queue_status(Status0, ErrorMsg),
    QueueStatus = Failed#queue_migration_status{
        started_at =
            case StartedAt of
                undefined -> Status0#queue_migration_status.started_at;
                _ -> StartedAt
            end
    },
    ok = mnesia:dirty_write(QueueStatus),
    {ok, QueueStatus}.

%% @doc Marks the queue's record failed with ErrorDetails, as
%% update_queue_status_failed/6 does, but only if the queue is still pending
%% or in progress, checked in the same transaction: a queue that has ended
%% meanwhile keeps its status.
-spec fail_unfinished_queue(#resource{}, term(), term()) ->
    {ok, failed | not_unfinished} | {error, term()}.
fail_unfinished_queue(Resource, MigrationId, ErrorDetails) ->
    ErrorMsg = queue_error_text(ErrorDetails),
    Key = {Resource, MigrationId},
    Fail = fun() ->
        case mnesia:read(queue_migration_status, Key, write) of
            [#queue_migration_status{status = S} = Status] when
                S =:= pending; S =:= in_progress
            ->
                ok = mnesia:write(failed_queue_status(Status, ErrorMsg)),
                failed;
            _ ->
                not_unfinished
        end
    end,
    ok_transaction(Fail).

%% @doc Marks the queue's record skipped with SkipReason, and counts it in
%% the migration's skipped queues, but only if the queue is still pending or
%% in_progress, checked in the same transaction: a queue that has ended keeps
%% its status. For a queue its migration stopped before any work was done on
%% it, which only the caller knows: a worker writes in_progress before it
%% checks the migration a last time (#542).
-spec skip_unstarted_queue(#resource{}, term(), atom()) ->
    {ok, skipped | not_pending} | {error, term()}.
skip_unstarted_queue(Resource, MigrationId, SkipReason) ->
    Key = {Resource, MigrationId},
    Skip = fun() ->
        case mnesia:read(queue_migration_status, Key, write) of
            [#queue_migration_status{status = S} = Status] when
                S =:= pending; S =:= in_progress
            ->
                ok = mnesia:write(skipped_queue_status(Status, SkipReason)),
                {ok, _} = update_migration(MigrationId, fun count_one_more_skipped/1),
                skipped;
            [#queue_migration_status{}] ->
                not_pending;
            [] ->
                not_pending
        end
    end,
    ok_transaction(Skip).

%% @doc Record a queue an interrupt stopped as skipped, once the migration
%% ends interrupted. Its worker has normally recorded it already (#542). A
%% record left pending or in progress keeps its message count, arguments and
%% bindings, as the worker's would, and a queue with no record gets one; any
%% other record is kept as it is (#553). Every queue has reported its result
%% by then, so no process still writes its record. The commit that skipped
%% it on another node, from the queue's worker, child or dispatch, can still
%% be on its way here, and to the other copies, when this reads it. This
%% write and that commit then reach each copy in either order, so copies can
%% end with different started_at and completed_at. Nothing else differs: the
%% worker's earlier writes reached this node before it voted on that commit.
%% The caller counts the skipped queues again afterwards.
-spec skip_interrupted_queue(#resource{}, term()) -> ok.
skip_interrupted_queue(Resource, MigrationId) ->
    Records = mnesia:dirty_read(queue_migration_status, {Resource, MigrationId}),
    skip_interrupted_queue(Resource, MigrationId, Records).

skip_interrupted_queue(Resource, MigrationId, []) ->
    {ok, _} = create_skipped_queue_status(Resource, MigrationId, [interrupted]),
    ok;
skip_interrupted_queue(_Resource, _MigrationId, [#queue_migration_status{status = S} = Status]) when
    S =:= pending; S =:= in_progress
->
    mnesia:dirty_write(skipped_queue_status(Status, interrupted));
skip_interrupted_queue(_Resource, _MigrationId, [#queue_migration_status{status = S}]) when
    S =:= skipped; S =:= completed; S =:= failed
->
    ok.

skipped_queue_status(Status, SkipReason) ->
    Now = os:timestamp(),
    Status#queue_migration_status{
        started_at = Now, completed_at = Now, status = skipped, error = [SkipReason]
    }.

count_one_more_skipped(#queue_migration{skipped_queues = Count} = M) ->
    M#queue_migration{skipped_queues = Count + 1}.

%% A queue's status record before it is written: no times, no messages and
%% no error.
new_queue_status(Resource, MigrationId, Status) ->
    #queue_migration_status{
        key = {Resource, MigrationId},
        queue_resource = Resource,
        migration_id = MigrationId,
        total_messages = 0,
        migrated_messages = 0,
        status = Status
    }.

%% A queue's status record marked failed now, with the error's text.
failed_queue_status(Status, ErrorMsg) ->
    Status#queue_migration_status{
        completed_at = os:timestamp(), status = failed, error = ErrorMsg
    }.

%% The queue's stored status record, or Default if it has none.
queue_status_or(#queue_migration_status{key = Key} = Default) ->
    case mnesia:dirty_read(queue_migration_status, Key) of
        [Status] -> Status;
        [] -> Default
    end.

queue_error_text(ErrorDetails) ->
    case ErrorDetails of
        {_Class, {shovel_timeout, ExpectedCount, CurrentCounts}, _Stack} ->
            SrcCount = maps:get(src_count, CurrentCounts, 0),
            DestCount = maps:get(dest_count, CurrentCounts, 0),
            rqm_util:unicode_format(
                "Shovel timeout: expected ~w messages, found ~w in source + ~w in destination",
                [ExpectedCount, SrcCount, DestCount]
            );
        {Class, Reason, _Stack} ->
            rqm_util:unicode_format("~ts: ~tp", [Class, Reason]);
        {timeout, Details} ->
            rqm_util:unicode_format("Timeout: ~tp", [Details]);
        {queue_not_found, Details} ->
            rqm_util:unicode_format("Queue not found: ~tp", [Details]);
        {node_lost, Node} ->
            rqm_util:unicode_format("Node ~ts was lost during the migration", [Node]);
        Other ->
            rqm_util:unicode_format("Migration failed: ~tp", [Other])
    end.

%% @doc Get queue status by resource and migration ID
-spec get_queue_status(#resource{}, term()) -> {ok, #queue_migration_status{}} | {error, not_found}.
get_queue_status(Resource, MigrationId) ->
    Key = {Resource, MigrationId},
    case mnesia:dirty_read(queue_migration_status, Key) of
        [] -> {error, not_found};
        [Status] -> {ok, Status}
    end.

%% @doc Get all queue statuses for a migration
-spec get_queue_statuses_for_migration(term()) -> [#queue_migration_status{}].
get_queue_statuses_for_migration(MigrationId) ->
    mnesia:dirty_match_object(
        queue_migration_status,
        #queue_migration_status{migration_id = MigrationId, _ = '_'}
    ).

%% Transaction operations

%% @doc Update migration record and create queue status records in a transaction
-spec update_migration_with_queues(term(), [amqqueue:amqqueue()], binary()) ->
    {atomic, {ok, non_neg_integer()}} | {aborted, term()}.
update_migration_with_queues(MigrationId, Queues, _VHost) ->
    F = fun() ->
        [Migration] = mnesia:read(queue_migration, MigrationId),
        QueueCount = length(Queues),
        NewTotalQueues = Migration#queue_migration.total_queues + QueueCount,

        % Update migration record
        mnesia:write(Migration#queue_migration{
            total_queues = NewTotalQueues
        }),

        % Create queue status records
        _ = [
            mnesia:write(#queue_migration_status{
                key = {amqqueue:get_name(Q), MigrationId},
                queue_resource = amqqueue:get_name(Q),
                migration_id = MigrationId,
                started_at = undefined,
                completed_at = undefined,
                total_messages = 0,
                migrated_messages = 0,
                status = pending,
                error = undefined
            })
         || Q <- Queues
        ],

        {ok, NewTotalQueues}
    end,
    mnesia:transaction(F).

%% API for retrieving migration status

-spec queue_migration_exists(term()) -> boolean().
queue_migration_exists(MigrationId) ->
    case get_migration(MigrationId) of
        {error, not_found} ->
            false;
        {ok, _Migration} ->
            true
    end.

%% @doc Get detailed status of a specific migration
-spec get_queue_migration_status(term()) ->
    {ok, {#queue_migration{}, [#queue_migration_status{}]}}
    | {error, migration_not_found}.
get_queue_migration_status(MigrationId) ->
    case get_migration(MigrationId) of
        {error, not_found} ->
            {error, migration_not_found};
        {ok, Migration} ->
            QueueStatuses = get_queue_statuses_for_migration(MigrationId),
            {ok, {Migration, QueueStatuses}}
    end.

%% Check if migration has a specific status
-spec is_current_status(term(), atom()) -> boolean().
is_current_status(MigrationId, ExpectedStatus) ->
    case get_migration(MigrationId) of
        {ok, Migration} ->
            Migration#queue_migration.status =:= ExpectedStatus;
        {error, _} ->
            % Migration record not found
            false
    end.

-spec get_migration_status_value(term()) -> migration_status() | undefined.
get_migration_status_value(MigrationId) ->
    case get_migration(MigrationId) of
        {ok, Migration} ->
            Migration#queue_migration.status;
        {error, _} ->
            undefined
    end.

%% @doc Get the most recent migration with rollback_pending status
-spec get_rollback_pending_migration() -> {ok, #queue_migration{}} | {error, not_found}.
get_rollback_pending_migration() ->
    case get_rollback_pending_migrations() of
        [] -> {error, not_found};
        [MostRecent | _] -> {ok, MostRecent}
    end.

%% @doc Every migration with rollback_pending status, most recent first
-spec get_rollback_pending_migrations() -> [#queue_migration{}].
get_rollback_pending_migrations() ->
    Pattern = #queue_migration{status = rollback_pending, _ = '_'},
    newest_first(mnesia:dirty_match_object(queue_migration, Pattern)).

%% @doc Every failed unsafe migration that left a queue failed or unfinished,
%% newest first. Its queue's source and temporary queue may both still exist,
%% with messages split between them, so it must be looked at, and marked
%% rollback_skipped, before another migration starts (#561). A failed
%% migration that did not get that far, such as one not started because
%% another held the lock, left nothing to look at.
-spec get_unresolved_unsafe_migrations() -> [#queue_migration{}].
get_unresolved_unsafe_migrations() ->
    Failed = mnesia:dirty_match_object(queue_migration, #queue_migration{status = failed, _ = '_'}),
    newest_first([M || #queue_migration{id = Id} = M <- Failed, is_unresolved_unsafe(Id)]).

%% @doc Whether a failed migration is one get_unresolved_unsafe_migrations/0
%% returns.
-spec is_unresolved_unsafe(term()) -> boolean().
is_unresolved_unsafe(MigrationId) ->
    migration_mode(MigrationId) =:= unsafe andalso
        lists:any(
            fun(#queue_migration_status{status = S}) -> S =:= failed orelse S =:= in_progress end,
            get_queue_statuses_for_migration(MigrationId)
        ).

newest_first(Migrations) ->
    lists:sort(
        fun(A, B) -> A#queue_migration.started_at >= B#queue_migration.started_at end,
        Migrations
    ).

%% @doc Every migration with in_progress status, most recent first
%% Migrations whose coordinator never finished them: in_progress, or
%% interrupted before the coordinator wrote completed_at (#246). Newest first.
-spec get_in_progress_migrations() -> [#queue_migration{}].
get_in_progress_migrations() ->
    InProgress = mnesia:dirty_match_object(
        queue_migration, #queue_migration{status = in_progress, _ = '_'}
    ),
    Interrupted = mnesia:dirty_match_object(
        queue_migration, #queue_migration{status = interrupted, completed_at = undefined, _ = '_'}
    ),
    newest_first(InProgress ++ Interrupted).

-spec is_unfinished(#queue_migration{}) -> boolean().
is_unfinished(#queue_migration{status = in_progress}) ->
    true;
is_unfinished(#queue_migration{status = interrupted, completed_at = undefined}) ->
    true;
is_unfinished(#queue_migration{}) ->
    false.

%% @doc The first time this plugin version starts on a cluster, mark failed
%% every migration that an earlier version left unfinished (is_unfinished/1),
%% so that none of them refuses a start as orphaned (#365). Releases before
%% 2.2.0 do not refuse a start for such a record, so a cluster upgraded from
%% one can hold records that version never finished: for example one restored
%% from a migration's own snapshots, or one whose coordinator stopped.
%%
%% Whether the fix has run is kept in the queue_migration_meta table, which
%% is replicated to every disc node and survives restarts, and is written on the
%% first run even when there is nothing to fix, so a record left unfinished
%% after that is a real orphan and keeps refusing starts. Reading the marker,
%% failing the records and writing the marker are one transaction, which
%% write-locks the marker's key, so when several nodes start at once, one of
%% them does the fix and the others find the marker.
%%
%% rollback_pending migrations are left as they are: each one is an
%% operator's decision to make, and refuses starts until it is made.
-spec fail_unfinished_from_earlier_version() ->
    {ok, already_done} | {ok, {failed, [term()]}} | {error, term()}.
fail_unfinished_from_earlier_version() ->
    Version = rqm_util:plugin_version(),
    F = fun() ->
        case mnesia:read(queue_migration_meta, earlier_version_fix, write) of
            [_] ->
                already_done;
            [] ->
                ok = mnesia:write_lock_table(queue_migration),
                Now = os:timestamp(),
                Unfinished =
                    mnesia:match_object(
                        queue_migration, #queue_migration{status = in_progress, _ = '_'}, write
                    ) ++
                        mnesia:match_object(
                            queue_migration,
                            #queue_migration{
                                status = interrupted, completed_at = undefined, _ = '_'
                            },
                            write
                        ),
                Ids = [fail_left_by_earlier_version(M, Version, Now) || M <- Unfinished],
                ok = mnesia:write(#queue_migration_meta{
                    key = earlier_version_fix,
                    value = #{version => Version, node => node(), at => Now, failed => Ids}
                }),
                {failed, Ids}
        end
    end,
    ok_transaction(F).

%% @doc Whether the one-time fix marked this migration failed. Only such a
%% failed migration may later be marked rollback_completed or
%% rollback_skipped: the fix cannot tell whether it was rolled back, and a
%% restore of snapshots taken before the upgrade brings its record back
%% in_progress, for the fix to mark failed again.
-spec failed_by_earlier_version_fix(term()) -> boolean().
failed_by_earlier_version_fix(MigrationId) ->
    try mnesia:dirty_read(queue_migration_meta, earlier_version_fix) of
        [#queue_migration_meta{value = #{failed := Ids}}] -> lists:member(MigrationId, Ids);
        _ -> false
    catch
        exit:{aborted, _} -> false
    end.

fail_left_by_earlier_version(
    #queue_migration{id = Id, status = Status, error = Error0} = Migration0, Version, Now
) ->
    Error1 = left_by_earlier_version_error(Status, Version, Error0),
    Migration1 = Migration0#queue_migration{status = failed, completed_at = Now, error = Error1},
    ok = mnesia:write(Migration1),
    Id.

left_by_earlier_version_error(Status, Version, Error) ->
    Text = rqm_util:unicode_format(
        "Left ~ts by an earlier plugin version, which did not finish it. Marked failed by "
        "the one-time fix when version ~ts started on this cluster. The plugin cannot tell "
        "whether the cluster was restored from this migration's snapshots",
        [Status, Version]
    ),
    case Error of
        undefined ->
            Text;
        _ when is_binary(Error) ->
            rqm_util:unicode_format("~ts. Earlier error: ~ts", [Text, Error]);
        _ ->
            rqm_util:unicode_format("~ts. Earlier error: ~tp", [Text, Error])
    end.

%% Store original queue metadata for rollback
-spec store_original_queue_metadata(#resource{}, term(), term(), term()) ->
    {ok, term()} | {error, term()}.
store_original_queue_metadata(Resource, MigrationId, OriginalArgs, OriginalBindings) ->
    Key = {Resource, MigrationId},
    Fun = fun() ->
        case mnesia:read(queue_migration_status, Key, write) of
            [Status] ->
                UpdatedStatus = Status#queue_migration_status{
                    original_queue_args = OriginalArgs,
                    original_bindings = OriginalBindings
                },
                mnesia:write(UpdatedStatus),
                {ok, UpdatedStatus};
            [] ->
                {error, not_found}
        end
    end,
    case mnesia:transaction(Fun) of
        {atomic, Result} -> Result;
        {aborted, Reason} -> {error, Reason}
    end.

%% Workers on every node update the same record, so each update reads and
%% writes it in one transaction. A dirty read followed by a dirty write could
%% write back a stale record, for example turning rollback_pending back into
%% in_progress.
update_migration(MigrationId, UpdateFun) ->
    F = fun() ->
        case mnesia:read(queue_migration, MigrationId, write) of
            [] ->
                {error, not_found};
            [Migration0] ->
                Migration1 = keep_rollback_pending(Migration0, UpdateFun(Migration0)),
                ok = mnesia:write(Migration1),
                {ok, Migration1}
        end
    end,
    update_transaction(F, MigrationId).

%% A migration that needs a rollback stays rollback_pending until the rollback
%% completes or an administrator skips it, whatever else is updated.
keep_rollback_pending(
    #queue_migration{status = rollback_pending}, #queue_migration{status = S} = M
) ->
    case ends_rollback(S) of
        true -> M;
        false -> M#queue_migration{status = rollback_pending}
    end;
keep_rollback_pending(_Old, New) ->
    New.

%% The statuses that end a pending rollback: the cluster was restored from the
%% migration's snapshots, or an administrator chose to keep it as it is.
ends_rollback(rollback_completed) -> true;
ends_rollback(rollback_skipped) -> true;
ends_rollback(_) -> false.
