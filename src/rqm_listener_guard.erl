%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% @doc Resumes this node's listeners when the migration that suspended them
%% loses its coordinator (#285, #288).
%%
%% A migration's preparation suspends each node's non-HTTP listeners through
%% suspend/1, naming the process that coordinates the migration and the
%% migration's id. This process monitors that coordinator. If the coordinator
%% ends before the migration restores the listeners or releases them, this
%% process resumes them from the state it saved at suspension.
%%
%% A lost connection is not taken as a lost coordinator: the coordinator may
%% still be running on the other side, and will restore the listeners itself.
%% This process checks again until the coordinator's node answers, and only
%% treats the coordinator as lost if it has ended, or if its node stays out of
%% reach for ?UNREACHABLE_LIMIT_MS.
%%
%% Rules that keep the resume safe:
%%
%%   * It does not resume while this node still has migration work queued or
%%     running. Each preparation and per-queue task is handed to the worker
%%     pool through submit/2, and each dispatch is counted with work_begin/1
%%     and work_done/1; the resume waits until no work is left. A task is
%%     counted from its submit until it ends, and stops counting if the
%%     process running it exits, or if the pool exits before it starts, so a
%%     task that never reports its end does not hold the listeners suspended
%%     (#296). A dispatch for a migration whose coordinator is known to be
%%     lost, or has ended it, is refused by work_begin/1, so it starts no
%%     queues.
%%   * It only resumes the listeners of the suspension it is watching. A
%%     suspension for an older migration than one already seen is refused, a
%%     newer suspension replaces the one watched, and release/1 stops the
%%     watch, so the loss of an older coordinator never resumes listeners a
%%     newer migration suspended.
%%   * A migration that fails tells each node through coordinator_done/1,
%%     which treats it as lost: the node resumes the listeners it suspended
%%     for it once its own work for it has ended, and refuses any later
%%     suspension or dispatch for it (#234, #287).
%%   * It does not resume the listeners of a node that is being drained.
%%   * A suspension for a coordinator that has already ended, or for a
%%     migration that has ended, is refused, so
%%     a preparation that runs after its coordinator is gone does not suspend
%%     listeners or close connections.
%%   * A suspension that fails part way, with some listeners suspended, is
%%     undone at once unless an earlier suspension is still watched, so those
%%     listeners are not left suspended with nothing watching them (#296).
%%
%% It also holds the snapshot this node took during the migration's
%% preparation, registered through snapshot_taken/3, until the migration
%% restores the listeners or is lost (#298, #335). When it is lost, the
%% snapshot is deleted if no queue work of the migration can have started,
%% and kept, with its id logged, otherwise (rqm_prep_snapshots). Whether queue
%% work may have started is known only to the coordinator's node: it is told
%% through coordinator_done/2, or, if the coordinator ended without saying,
%% asked of that node. A node that lost its connection to the coordinator
%% keeps its snapshot, since its copy of the migration record may be stale.
%% The coordinator's own cleanup of a failed preparation takes the snapshot
%% through take_snapshot/1, so that only one of them deletes it.
%%
%% If this process is not running (as in unit tests that do not start the
%% plugin), the calls fall back to the behaviour before this process existed.

-module(rqm_listener_guard).

-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").
-include("rqm.hrl").

-export([
    start_link/0,
    suspend/1,
    release/1,
    release_if_current/1,
    resume/3,
    coordinator_done/1,
    coordinator_done/2,
    snapshot_taken/3,
    take_snapshot/1,
    submit/2,
    work_begin/1,
    work_done/1,
    has_work/0,
    owns/1,
    is_being_drained/0,
    watch_unsafe/1,
    unsafe_done/1
]).

-ifdef(TEST).
-export([work_count/0, stranded_count/0]).
-endif.

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2
]).

-ifdef(TEST).
-define(RECHECK_INTERVAL_MS, 100).
-define(UNREACHABLE_LIMIT_MS, 1000).
-define(POOL_EXIT_GRACE_MS, 500).
-else.
%% How long a task stays counted after its pool exits without it starting.
%% This allowed for worker_pool, whose workers outlived it and could still
%% run a task it had handed to one. rqm_pool loses the tasks still waiting
%% when it exits, so the wait is now longer than needed; a task it had already
%% started counts through its own process.
-define(POOL_EXIT_GRACE_MS,
    (?QUEUE_MIGRATION_TIMEOUT_MS * ?QUEUE_MIGRATION_TIMEOUT_RETRIES + 600000)
).
-define(RECHECK_INTERVAL_MS, 5000).
%% A coordinator whose node stays out of reach this long is taken as lost.
-define(UNREACHABLE_LIMIT_MS, 300000).
-endif.
-define(ALIVE_CHECK_TIMEOUT_MS, 5000).
%% Lost coordinators remembered, so that a late dispatch from one is refused.
-define(LOST_REMEMBERED, 16).

-record(suspension, {
    coordinator :: pid(),
    migration_id :: term(),
    monitor :: reference() | undefined,
    listeners :: [rabbit_types:listener()],
    token :: reference(),
    %% When the coordinator's node went out of reach, if it has.
    unreachable_since :: integer() | undefined,
    %% The connection to the coordinator was lost at some point, so this
    %% node's copy of the migration record may miss its writes (#298).
    disconnected = false :: boolean(),
    %% The coordinator is lost; resume once the work count is zero.
    orphaned = false :: boolean()
}).

%% A task submitted to a pool and not started yet is watched through the
%% pool's monitor; a running task through a monitor on its process.
-type work() ::
    {queued, PoolMonitor :: reference()}
    | {stranded, Until :: integer()}
    | {running, reference()}.

-record(state, {
    suspension :: #suspension{} | undefined,
    work = #{} :: #{reference() => work()},
    %% A monitor on each pool that has queued tasks counted here.
    pools = #{} :: #{pid() => reference()},
    %% The newest migration this node has suspended its listeners for.
    newest :: term(),
    %% Migrations, as {Coordinator, MigrationId}, whose coordinator is lost or
    %% has ended them.
    lost = [] :: [{pid(), term()}],
    %% Tokens of suspensions this process resumed for a lost migration.
    resumed = [] :: [reference()],
    %% The snapshot this node took during preparation, by the token of the
    %% suspension it was taken under, with its migration (#298).
    snapshots = #{} :: #{reference() => {{pid(), term()}, term()}},
    %% What is done with the snapshot of a migration that is lost or has
    %% ended, including one registered later (#335).
    verdicts = [] :: [{{pid(), term()}, rqm_prep_snapshots:verdict(), string()}],
    %% Tokens whose snapshot this process has handled.
    handled = [] :: [reference()],
    %% Snapshots this process kept, by token, with their migration: a later
    %% word that no queue work started, from the migration or its
    %% preparation cleanup, still deletes them.
    kept = [] :: [{reference(), {pid(), term()}, term()}],
    %% Unsafe migrations, which suspend nothing, by the monitor on their
    %% coordinator: a coordinator lost before it ends its migration has
    %% later dispatches for it refused, as a safe migration's (#561).
    unsafe = #{} :: #{reference() => {pid(), term()}}
}).

-define(WHY_STARTED, "its queue work may have started").
-define(WHY_CUT_OFF,
    "this node lost its connection to the migration's coordinator, which may have started "
    "queue work meanwhile"
).
-define(WHY_SUPERSEDED, "a newer migration suspended this node's listeners before it ended").
-define(WHY_LOST, "its coordinator is lost").

-spec start_link() -> {ok, pid()} | ignore | {error, term()}.
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Suspends this node's non-HTTP listeners for migration MigrationId, run by
%% Coordinator, and watches Coordinator until the migration releases them.
-spec suspend({pid(), term()}) ->
    {ok, [rabbit_types:listener()], reference() | undefined} | {error, term()}.
suspend({Coordinator, _MigrationId} = Owner) when is_pid(Coordinator) ->
    try
        gen_server:call(?MODULE, {suspend, Owner}, infinity)
    catch
        exit:{noproc, _} ->
            case rqm_util:suspend_non_http_listeners() of
                {ok, Listeners} -> {ok, Listeners, undefined};
                {error, _} = Error -> Error
            end
    end.

%% An unsafe migration suspends no listener, but its coordinator is watched,
%% so that a dispatch that arrives after the coordinator is lost is refused
%% (#561). Nothing is resumed when it is lost or ends.
-spec watch_unsafe({pid(), term()}) -> ok.
watch_unsafe({Coordinator, _MigrationId} = Owner) when is_pid(Coordinator) ->
    call({watch_unsafe, Owner}, ok).

%% An unsafe migration has ended: later dispatches for it are refused, and
%% nothing is resumed.
-spec unsafe_done({pid(), term()}) -> ok.
unsafe_done({Coordinator, _MigrationId} = Owner) when is_pid(Coordinator) ->
    call({unsafe_done, Owner}, ok).

%% The migration restored the listeners itself; stop watching its coordinator.
-spec release(reference() | undefined) -> ok.
release(undefined) ->
    ok;
release(Token) when is_reference(Token) ->
    call({release, Token}, ok).

%% For a preparation that fails after it suspended the listeners: stops
%% watching the suspension with Token and returns true only if it is still the
%% one watched, and its coordinator is not lost, so the caller should resume
%% the listeners. Otherwise a newer migration's suspension has replaced it, or
%% this process resumes the listeners once the node's work ends, and it returns
%% false. With no token, or no running guard, it returns true, as before the
%% guard.
-spec release_if_current(reference() | undefined) -> boolean().
release_if_current(undefined) ->
    true;
release_if_current(Token) when is_reference(Token) ->
    call({release_if_current, Token}, true).

%% For the coordinator's own resume, when its migration restores the
%% listeners: resumes, in this process, the listeners suspended with Token,
%% and stops watching them in the same step, so that a coordinator that exits
%% afterwards does not have them resumed a second time (#297). It returns
%% {ok, Listeners} then, or {error, Reason} if the resume failed, leaving the
%% suspension watched. It returns guard_resumes if their coordinator is
%% lost, as this process resumes them once the node's work ends, or did
%% already.
%%
%% If it holds no such suspension, as when it restarted, it resumes Listeners,
%% the ones the caller suspended for migration MigrationId, itself, so that no
%% suspension can start between its check and the resume. But if it holds a
%% newer migration's suspension, it resumes nothing and returns
%% {superseded, NewerMigrationId}: the caller's resume came too late, as a
%% late preparation's resume that the cleanup gave up on can (#462). An older
%% migration's suspension, which this process can hold only after it
%% restarted, does not stop the resume. With no token, or no running guard, it
%% returns not_held, and the caller resumes them itself, as before the guard.
-spec resume(reference() | undefined, term(), [term()]) ->
    {ok, [term()]} | {error, term()} | guard_resumes | {superseded, term()} | not_held.
resume(undefined, _MigrationId, _Listeners) ->
    not_held;
resume(Token, MigrationId, Listeners) when is_reference(Token) ->
    call({resume, Token, MigrationId, Listeners}, not_held).

%% The coordinator ended migration Owner, {Coordinator, MigrationId}, without
%% restoring this node's listeners, as when the migration fails. The node
%% resumes the listeners it suspended for it once its own work for the
%% migration ends, and refuses any later suspension or dispatch for it. If
%% this node holds no suspension at all, as when its suspension failed part
%% way, or its guard restarted, or none was running when it suspended, every
%% non-HTTP listener is resumed at once, as before the guard, unless the node
%% is being drained. A suspension held for another migration is left alone.
%%
%% Started says whether queue work of the migration may have started: if
%% not, the node deletes the snapshot it took for it (#298).
-spec coordinator_done({pid(), term()}) -> ok | {error, term()}.
coordinator_done(Owner) ->
    coordinator_done(Owner, true).

-spec coordinator_done({pid(), term()}, boolean()) -> ok | {error, term()}.
coordinator_done({Coordinator, _MigrationId} = Owner, Started) when
    is_pid(Coordinator), is_boolean(Started)
->
    case call({coordinator_done, Owner, Started}, noproc) of
        noproc -> resume_all_unguarded();
        ok -> ok
    end.

%% With no guard running, every non-HTTP listener is resumed, as before the
%% guard.
resume_all_unguarded() ->
    case rqm_util:resume_all_non_http_listeners() of
        {ok, _} -> ok;
        {error, _} = Error -> Error
    end.

%% Registers the snapshot this node took for migration Owner, during the
%% preparation that suspended its listeners with Token (#298).
-spec snapshot_taken(reference() | undefined, {pid(), term()}, term()) -> ok.
snapshot_taken(undefined, _Owner, _SnapshotState) ->
    ok;
snapshot_taken(_Token, _Owner, <<"none">>) ->
    ok;
snapshot_taken(Token, {Coordinator, _MigrationId} = Owner, SnapshotState) when
    is_reference(Token), is_pid(Coordinator)
->
    call({snapshot_taken, Token, Owner, SnapshotState}, ok).

%% For the coordinator's cleanup of a failed preparation: hands over the
%% snapshot registered with Token, which the caller then deletes. Returns
%% handled if this process has handled it already, and unknown if it does
%% not know it, as when the migration restored the listeners, or with no
%% running guard; the caller then deletes it, as before the guard.
-spec take_snapshot(reference() | undefined) -> {ok, term()} | handled | unknown.
take_snapshot(undefined) ->
    unknown;
take_snapshot(Token) when is_reference(Token) ->
    call({take_snapshot, Token}, unknown).

%% Whether this process resumes, or has resumed, the suspension with Token,
%% so that its migration does not resume it a second time.
-spec owns(reference() | undefined) -> boolean().
owns(undefined) ->
    false;
owns(Token) when is_reference(Token) ->
    call({owns, Token}, false).

%% Hands Fun to worker pool Pool, counting it as migration work on this node
%% from now until it ends. Returns {error, no_pool} if no pool Pool runs, as
%% the task would never run.
-spec submit(atom(), fun(() -> term())) -> ok | {error, no_pool}.
submit(Pool, Fun) when is_function(Fun, 0) ->
    %% Handed to the pool process that the count watches, not to whichever
    %% process has its name by the time the task gets there.
    case call({work_queued, Pool}, undefined) of
        {Ticket, PoolPid} -> submit(PoolPid, Ticket, Fun);
        undefined -> submit(Pool, undefined, Fun);
        no_pool -> {error, no_pool}
    end.

submit(Target, Queued, Fun) ->
    rqm_pool:submit_async(Target, fun() ->
        %% The task runs whatever the guard does: a task that does not run
        %% never reports, and its migration would wait for it.
        Ticket = call({work_started, Queued}, undefined),
        try
            Fun()
        after
            ok = work_done(Ticket)
        end
    end).

%% Counts a dispatch for migration Owner, {Coordinator, MigrationId}, run by
%% the calling process, which starts migration work on this node, unless the
%% migration's coordinator is known to be lost or has ended it, in which case
%% it must not run. The ticket is passed to work_done/1.
-spec work_begin({pid(), term()}) -> {ok, reference() | undefined} | {error, coordinator_lost}.
work_begin({Coordinator, _MigrationId} = Owner) when is_pid(Coordinator) ->
    call({work_begin, Owner}, {ok, undefined}).

-spec work_done(reference() | undefined) -> ok.
work_done(undefined) ->
    ok;
work_done(Ticket) when is_reference(Ticket) ->
    gen_server:cast(?MODULE, {work_done, Ticket}).

%% Whether this node has migration work queued or running, not counting
%% tasks of an exited pool that never started: those find their migration
%% ended if they do start. False if the guard is not running.
-spec has_work() -> boolean().
has_work() ->
    call(has_work, false).

-ifdef(TEST).
work_count() ->
    map_size((sys:get_state(?MODULE))#state.work).

stranded_count() ->
    Work = (sys:get_state(?MODULE))#state.work,
    map_size(maps:filter(fun(_, W) -> element(1, W) =:= stranded end, Work)).
-endif.

%% Migration work goes on without the guard if it is not running, or exits
%% during the call; only the resume it would do is lost.
call(Request, Default) ->
    try
        gen_server:call(?MODULE, Request, infinity)
    catch
        exit:{noproc, _} ->
            Default;
        exit:Reason ->
            ?LOG_WARNING("rqm: listener guard call ~tp failed: ~tp", [Request, Reason]),
            Default
    end.

init([]) ->
    %% So that a lost migration's deferred resume still runs if this process
    %% is stopped (terminate/2).
    process_flag(trap_exit, true),
    {ok, #state{}}.

handle_call({suspend, {Coordinator, MigrationId}}, _From, #state{newest = Newest} = State) when
    Newest =/= undefined, MigrationId < Newest
->
    ?LOG_WARNING(
        "rqm: not suspending listeners for migration ~ts: a newer migration, ~ts, already "
        "suspended them on this node",
        [rqm_util:format_migration_id(MigrationId), rqm_util:format_migration_id(Newest)]
    ),
    {reply, {error, {superseded, Newest}}, State#state{
        lost = remember({Coordinator, MigrationId}, State)
    }};
handle_call({suspend, {Coordinator, MigrationId} = Owner}, _From, State0) ->
    case not is_lost(Owner, State0) andalso is_alive(Coordinator) of
        false ->
            ?LOG_WARNING(
                "rqm: not suspending listeners for migration ~ts: its coordinator ~tp has ended",
                [rqm_util:format_migration_id(MigrationId), Coordinator]
            ),
            {reply, {error, coordinator_lost}, State0#state{lost = remember(Owner, State0)}};
        true ->
            suspend_watched(Owner, State0)
    end;
%% The migration restored the listeners, so it handles its snapshots as
%% before the guard: a token released here is no longer known.
handle_call(
    {release, Token}, _From, #state{suspension = #suspension{token = Token} = S} = State0
) ->
    ok = forget(S),
    State = forget_snapshot(Token, State0),
    {reply, ok, State#state{suspension = undefined}};
handle_call({release, Stale}, _From, State) ->
    {reply, ok, forget_snapshot(Stale, State)};
handle_call(
    {resume, Token, _MigrationId, _Listeners},
    _From,
    #state{suspension = #suspension{token = Token, orphaned = false, listeners = Listeners} = S} =
        State
) ->
    %% Still watched if the resume fails, so that it is resumed again once
    %% the coordinator ends or is lost.
    try rqm_util:resume_non_http_listeners(Listeners) of
        {ok, _} ->
            ok = forget(S),
            {reply, {ok, Listeners}, State#state{suspension = undefined}};
        Error ->
            {reply, {error, Error}, State}
    catch
        Class:Reason ->
            {reply, {error, {Class, Reason}}, State}
    end;
handle_call(
    {resume, Token, _MigrationId, _Listeners},
    _From,
    #state{suspension = #suspension{token = Token, orphaned = true}} = State
) ->
    {reply, guard_resumes, State};
handle_call(
    {resume, Token, MigrationId, Listeners}, _From, #state{resumed = Resumed} = State
) ->
    case {lists:member(Token, Resumed), State#state.suspension} of
        {true, _} ->
            {reply, guard_resumes, State};
        {false, #suspension{migration_id = Newer}} when
            MigrationId =:= undefined; Newer > MigrationId
        ->
            {reply, {superseded, Newer}, State};
        {false, _NoneOrOlder} ->
            resume_unheld(Listeners, State)
    end;
handle_call(
    {release_if_current, Token},
    _From,
    #state{suspension = #suspension{token = Token, orphaned = false} = S} = State0
) ->
    ok = forget(S),
    State = forget_snapshot(Token, State0),
    {reply, true, State#state{suspension = undefined}};
handle_call({release_if_current, Token}, _From, State) ->
    {reply, false, forget_snapshot(Token, State)};
handle_call(
    {coordinator_done, {Coordinator, MigrationId} = Owner, Started},
    _From,
    #state{
        suspension = #suspension{coordinator = Coordinator, migration_id = MigrationId} = S
    } = State0
) ->
    ok = forget(S),
    %% The migration has ended, so tasks of an exited pool that have not
    %% started will find it ended if they do start: they no longer need to
    %% hold the listeners suspended.
    State = lose(drop_stranded_now(State0), Owner, migration_ended),
    {reply, ok, decide_final(Owner, done_verdict(Started), State)};
handle_call(
    {coordinator_done, Owner, Started}, _From, #state{suspension = undefined} = State
) ->
    ok = resume_all_unsuspended(),
    {reply, ok,
        decide_final(Owner, done_verdict(Started), State#state{
            lost = remember(Owner, State)
        })};
handle_call({coordinator_done, Owner, Started}, _From, State) ->
    %% The listeners are suspended for another migration, which resumes them.
    {reply, ok,
        decide_final(Owner, done_verdict(Started), State#state{
            lost = remember(Owner, State)
        })};
handle_call({watch_unsafe, {Coordinator, _} = Owner}, _From, #state{unsafe = Unsafe} = State) ->
    MRef = erlang:monitor(process, Coordinator),
    {reply, ok, State#state{unsafe = Unsafe#{MRef => Owner}}};
handle_call({unsafe_done, Owner}, _From, #state{unsafe = Unsafe} = State) ->
    Watching = maps:filter(fun(_MRef, O) -> O =:= Owner end, Unsafe),
    _ = [erlang:demonitor(MRef, [flush]) || MRef <- maps:keys(Watching)],
    {reply, ok, State#state{
        unsafe = maps:without(maps:keys(Watching), Unsafe), lost = remember(Owner, State)
    }};
handle_call({snapshot_taken, Token, Owner, SnapshotState}, _From, State) ->
    {reply, ok, snapshot_taken(Token, Owner, SnapshotState, State)};
handle_call({take_snapshot, Token}, _From, #state{snapshots = Snapshots} = State) ->
    case maps:take(Token, Snapshots) of
        {{_Owner, SnapshotState}, Rest} ->
            {reply, {ok, SnapshotState}, handled(Token, State#state{snapshots = Rest})};
        error ->
            take_kept_snapshot(Token, State)
    end;
handle_call({owns, Token}, _From, #state{suspension = S, resumed = Resumed} = State) ->
    Owns = lists:member(Token, Resumed) orelse holds_orphaned(Token, S),
    {reply, Owns, State};
handle_call({work_queued, Pool}, _From, #state{work = Work, pools = Pools} = State) ->
    case whereis(Pool) of
        undefined ->
            {reply, no_pool, State};
        PoolPid ->
            PoolMRef = pool_monitor(PoolPid, Pools),
            Ticket = make_ref(),
            {reply, {Ticket, PoolPid}, State#state{
                work = Work#{Ticket => {queued, PoolMRef}},
                pools = Pools#{PoolPid => PoolMRef}
            }}
    end;
handle_call({work_started, Queued}, {Pid, _}, #state{work = Work0} = State) ->
    %% A task whose queued entry was dropped, because its pool exited after
    %% the task reached it, is counted again from here.
    Work = maps:remove(Queued, Work0),
    MRef = erlang:monitor(process, Pid),
    {reply, MRef, State#state{work = Work#{MRef => {running, MRef}}}};
handle_call({work_begin, {Coordinator, _} = Owner}, {Pid, _}, #state{work = Work} = State) ->
    case is_lost(Owner, State) of
        true ->
            ?LOG_WARNING(
                "rqm: not starting this node's queues: their migration's coordinator ~tp is "
                "lost or has ended the migration",
                [Coordinator]
            ),
            {reply, {error, coordinator_lost}, State};
        false ->
            MRef = erlang:monitor(process, Pid),
            {reply, {ok, MRef}, State#state{work = Work#{MRef => {running, MRef}}}}
    end;
handle_call(has_work, _From, #state{work = Work} = State) ->
    HasWork = lists:any(fun(W) -> element(1, W) =/= stranded end, maps:values(Work)),
    {reply, HasWork, State};
handle_call(_Request, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast({work_done, Ticket}, #state{work = Work} = State) ->
    case maps:take(Ticket, Work) of
        {{running, MRef}, Rest} ->
            true = erlang:demonitor(MRef, [flush]),
            {noreply, maybe_resume(State#state{work = Rest})};
        {_, Rest} ->
            {noreply, maybe_resume(State#state{work = Rest})};
        error ->
            {noreply, State}
    end;
handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(
    {'DOWN', MRef, process, Coordinator, noconnection},
    #state{suspension = #suspension{monitor = MRef} = S} = State
) ->
    ?LOG_WARNING(
        "rqm: lost the connection to the migration coordinator ~tp; this node's listeners "
        "stay suspended while it checks whether the coordinator is still running",
        [Coordinator]
    ),
    Now = erlang:monotonic_time(millisecond),
    ok = schedule_recheck(MRef),
    {noreply, State#state{
        suspension = S#suspension{unreachable_since = Now, disconnected = true}
    }};
handle_info(
    {'DOWN', MRef, process, _Coordinator, Reason},
    #state{suspension = #suspension{monitor = MRef} = S} = State
) ->
    Owner = owner(State),
    {noreply, decide(Owner, lost_verdict(S), lose(State, Owner, Reason))};
handle_info({'DOWN', MRef, process, Coordinator, Reason}, #state{unsafe = Unsafe} = State) when
    is_map_key(MRef, Unsafe)
->
    {Owner, Rest} = maps:take(MRef, Unsafe),
    ?LOG_WARNING(
        "rqm: the coordinator ~tp of an unsafe migration is lost (~tp); refusing later "
        "dispatches for it",
        [Coordinator, Reason]
    ),
    {noreply, State#state{unsafe = Rest, lost = remember(Owner, State)}};
handle_info({'DOWN', MRef, process, Pid, Reason}, #state{work = Work, pools = Pools} = State) when
    is_map_key(MRef, Work) orelse is_map_key(Pid, Pools)
->
    {noreply, maybe_resume(work_ended(MRef, Pid, Reason, State))};
handle_info(drop_stranded, State) ->
    {noreply, maybe_resume(drop_stranded(State))};
handle_info({recheck, MRef}, #state{suspension = #suspension{monitor = MRef} = S} = State) ->
    Self = self(),
    Coordinator = S#suspension.coordinator,
    _ = spawn(fun() -> Self ! {recheck_result, MRef, alive_check(Coordinator)} end),
    {noreply, State};
handle_info(
    {recheck_result, MRef, Result},
    #state{suspension = #suspension{monitor = MRef, coordinator = Coordinator} = S} = State
) ->
    case Result of
        true ->
            ?LOG_INFO(
                "rqm: the migration coordinator ~tp is reachable and running again; "
                "it will restore this node's listeners",
                [Coordinator]
            ),
            NewMRef = erlang:monitor(process, Coordinator),
            {noreply, State#state{
                suspension = S#suspension{monitor = NewMRef, unreachable_since = undefined}
            }};
        false ->
            Owner = owner(State),
            {noreply, decide(Owner, lost_verdict(S), lose(State, Owner, ended))};
        unreachable ->
            still_unreachable(MRef, S, State)
    end;
handle_info(_Info, State) ->
    {noreply, State}.

%% Suspends the listeners for migration Owner, whose coordinator runs, and
%% watches the coordinator in place of any earlier suspension.
suspend_watched({Coordinator, MigrationId}, #state{suspension = Old} = State0) ->
    case suspend_listeners() of
        {ok, Listeners} ->
            ok = forget(Old),
            State1 = supersede(Old, State0),
            Token = make_ref(),
            Suspension = #suspension{
                coordinator = Coordinator,
                migration_id = MigrationId,
                monitor = erlang:monitor(process, Coordinator),
                listeners = Listeners,
                token = Token
            },
            State = State1#state{suspension = Suspension, newest = MigrationId},
            {reply, {ok, Listeners, Token}, State};
        {error, Error, Suspended} ->
            ok = undo_partial_suspend(Old, Suspended),
            {reply, {error, Error}, State0}
    end.

%% The resume of listeners this process does not hold suspended, for a
%% migration no newer than any suspension it holds.
resume_unheld(Listeners, State) ->
    try rqm_util:resume_non_http_listeners(Listeners) of
        {ok, _} ->
            {reply, {ok, Listeners}, State};
        Error ->
            {reply, {error, Error}, State}
    catch
        Class:Reason ->
            {reply, {error, {Class, Reason}}, State}
    end.

%% The cleanup of a failed preparation runs only when no queue work started,
%% so a snapshot this process kept is handed over.
take_kept_snapshot(Token, #state{kept = Kept, handled = Handled} = State) ->
    case lists:keytake(Token, 1, Kept) of
        {value, {Token, _Owner, SnapshotState}, Rest} ->
            {reply, {ok, SnapshotState}, State#state{kept = Rest}};
        false ->
            {reply, handled_or_unknown(lists:member(Token, Handled)), State}
    end.

handled_or_unknown(true) -> handled;
handled_or_unknown(false) -> unknown.

%% Monitors a pool once, however many of its tasks are counted.
pool_monitor(PoolPid, Pools) when is_map_key(PoolPid, Pools) ->
    map_get(PoolPid, Pools);
pool_monitor(PoolPid, _Pools) ->
    erlang:monitor(process, PoolPid).

%% The coordinator could not be reached again: it is taken as lost once it
%% has been unreachable for UNREACHABLE_LIMIT_MS.
still_unreachable(MRef, S, State) ->
    Waited = erlang:monotonic_time(millisecond) - S#suspension.unreachable_since,
    case Waited >= ?UNREACHABLE_LIMIT_MS of
        true ->
            Owner = owner(State),
            {noreply,
                decide(Owner, lost_verdict(S), lose(State, Owner, {unreachable_for_ms, Waited}))};
        false ->
            ok = schedule_recheck(MRef),
            {noreply, State}
    end.

%% A running task's process exited, or a pool with queued tasks did.
work_ended(MRef, Pid, Reason, #state{work = Work, pools = Pools} = State) ->
    case Pools of
        #{Pid := MRef} ->
            Until = erlang:monotonic_time(millisecond) + ?POOL_EXIT_GRACE_MS,
            Stranded = maps:map(
                fun
                    (_, {queued, M}) when M =:= MRef -> {stranded, Until};
                    (_, W) -> W
                end,
                Work
            ),
            N = map_size(maps:filter(fun(_, W) -> W =:= {stranded, Until} end, Stranded)),
            ok = log_stranded(N, Pid, Reason),
            _ = N > 0 andalso erlang:send_after(?POOL_EXIT_GRACE_MS, self(), drop_stranded),
            State#state{work = Stranded, pools = maps:remove(Pid, Pools)};
        #{} ->
            ?LOG_WARNING(
                "rqm: a migration task on this node exited before reporting its end: ~tp",
                [Reason]
            ),
            State#state{work = maps:remove(MRef, Work)}
    end.

log_stranded(0, _Pid, _Reason) ->
    ok;
log_stranded(N, Pid, Reason) ->
    ?LOG_WARNING(
        "rqm: the worker pool ~tp exited (~tp) with ~b migration task(s) not started; "
        "they hold this node's listeners suspended for ~b ms more unless they start",
        [Pid, Reason, N, ?POOL_EXIT_GRACE_MS]
    ).

%% Stops counting the tasks of an exited pool that have not started within
%% the grace period.
drop_stranded(#state{work = Work} = State) ->
    Now = erlang:monotonic_time(millisecond),
    Expired = maps:keys(
        maps:filter(
            fun
                (_, {stranded, Until}) -> Until =< Now;
                (_, _) -> false
            end,
            Work
        )
    ),
    Expired =/= [] andalso
        ?LOG_WARNING(
            "rqm: ~b migration task(s) of an exited worker pool never started; "
            "they no longer hold this node's listeners suspended",
            [length(Expired)]
        ),
    State#state{work = maps:without(Expired, Work)}.

owner(#state{suspension = #suspension{coordinator = Coordinator, migration_id = Id}}) ->
    {Coordinator, Id}.

lose(#state{suspension = S, work = Work} = State0, {Coordinator, _} = Owner, Reason) ->
    ?LOG_WARNING(
        "rqm: the migration coordinator ~tp is lost (~tp) before it restored the "
        "listeners on this node; resuming them once ~b local migration task(s) end",
        [Coordinator, Reason, map_size(Work)]
    ),
    State = State0#state{
        suspension = S#suspension{orphaned = true, monitor = undefined},
        lost = remember(Owner, State0)
    },
    maybe_resume(State).

maybe_resume(
    #state{
        suspension = #suspension{orphaned = true, listeners = Listeners, token = Token},
        work = Work,
        resumed = Resumed
    } = State
) when map_size(Work) =:= 0 ->
    ok = resume_lost(Listeners),
    State#state{
        suspension = undefined, resumed = lists:sublist([Token | Resumed], ?LOST_REMEMBERED)
    };
maybe_resume(State) ->
    State.

%% A migration that ended told this node whether its queue work may have
%% started. That is final, so it replaces what the loss of its coordinator
%% decided.
done_verdict(false) -> {delete, "no queue work of it started"};
done_verdict(true) -> {keep, ?WHY_STARTED}.

%% A coordinator that ended while this node could reach it is asked about
%% through its node; one that this node lost the connection to may have
%% started queue work that this node's copy of the record does not show.
lost_verdict(#suspension{disconnected = true}) -> {keep, ?WHY_CUT_OFF};
lost_verdict(#suspension{}) -> {check, ?WHY_STARTED}.

%% The suspension of a migration that is not lost is replaced: this process
%% no longer watches its coordinator, so it keeps its snapshot.
supersede(#suspension{orphaned = false, coordinator = Coordinator, migration_id = Id}, State) ->
    decide({Coordinator, Id}, {keep, ?WHY_SUPERSEDED}, State);
supersede(_Old, State) ->
    State.

%% Records what is done with migration Owner's snapshot, and does it to the
%% snapshot registered for it, if any. The first decision stands, unless the
%% migration says it has ended (decide_final/3).
decide(Owner, Decision, #state{verdicts = Verdicts} = State) ->
    case lists:keymember(Owner, 1, Verdicts) of
        true -> State;
        false -> decide_final(Owner, Decision, State)
    end.

decide_final(
    Owner,
    {Verdict, Why},
    #state{verdicts = Verdicts0, snapshots = Snapshots0, kept = Kept0} = State0
) ->
    Verdicts1 = lists:keydelete(Owner, 1, Verdicts0),
    Verdicts = lists:sublist([{Owner, Verdict, Why} | Verdicts1], ?LOST_REMEMBERED),
    %% A snapshot kept under an earlier decision is deleted now if the
    %% migration says no queue work of it started.
    {Snapshots, Kept} = revive_kept(Verdict, Owner, Snapshots0, Kept0),
    Mine = maps:filter(fun(_Token, {O, _}) -> O =:= Owner end, Snapshots),
    Rest = maps:without(maps:keys(Mine), Snapshots),
    State1 = State0#state{verdicts = Verdicts, snapshots = Rest, kept = Kept},
    maps:fold(
        fun(Token, {_, SnapshotState}, Acc) ->
            dispose(Token, Owner, SnapshotState, {Verdict, Why}, Acc)
        end,
        State1,
        Mine
    ).

revive_kept(delete, Owner, Snapshots, Kept0) ->
    {Revived, Kept} = lists:partition(fun({_, O, _}) -> O =:= Owner end, Kept0),
    {maps:merge(Snapshots, maps:from_list([{T, {O, S}} || {T, O, S} <- Revived])), Kept};
revive_kept(keep, _Owner, Snapshots, Kept) ->
    {Snapshots, Kept};
revive_kept(check, _Owner, Snapshots, Kept) ->
    {Snapshots, Kept}.

snapshot_taken(Token, Owner, SnapshotState, #state{verdicts = Verdicts} = State) ->
    case lists:keyfind(Owner, 1, Verdicts) of
        {Owner, Verdict, Why} ->
            dispose(Token, Owner, SnapshotState, {Verdict, Why}, State);
        false ->
            snapshot_taken_undecided(Token, Owner, SnapshotState, State)
    end.

%% No decision yet about migration Owner's snapshot: it is kept if the
%% migration is lost, and otherwise registered until one is made.
snapshot_taken_undecided(Token, Owner, SnapshotState, #state{snapshots = Snapshots} = State) ->
    case is_lost(Owner, State) of
        true ->
            dispose(Token, Owner, SnapshotState, {keep, ?WHY_LOST}, State);
        false ->
            State#state{snapshots = Snapshots#{Token => {Owner, SnapshotState}}}
    end.

%% Deleting a snapshot, and reading the migration record, can take long or
%% fail, so they run in a process of their own.
%% A snapshot kept only because this process could not tell whether queue
%% work started stays available to a later word that none did.
dispose(Token, Owner, SnapshotState, {keep, Why} = Decision, #state{kept = Kept} = State) when
    Why =/= ?WHY_STARTED
->
    ok = spawn_dispose(Owner, SnapshotState, Decision),
    State#state{
        kept = lists:sublist([{Token, Owner, SnapshotState} | Kept], ?LOST_REMEMBERED)
    };
dispose(Token, Owner, SnapshotState, Decision, State) ->
    ok = spawn_dispose(Owner, SnapshotState, Decision),
    handled(Token, State).

spawn_dispose(Owner, SnapshotState, {Verdict, Why}) ->
    _ = spawn(rqm_prep_snapshots, dispose, [Verdict, Owner, SnapshotState, Why]),
    ok.

handled(Token, #state{handled = Handled} = State) ->
    State#state{handled = lists:sublist([Token | Handled], ?LOST_REMEMBERED)}.

forget_snapshot(Token, #state{snapshots = Snapshots, kept = Kept} = State) ->
    State#state{snapshots = maps:remove(Token, Snapshots), kept = lists:keydelete(Token, 1, Kept)}.

terminate(_Reason, #state{suspension = #suspension{orphaned = true, listeners = Listeners}}) ->
    resume_lost(Listeners);
terminate(_Reason, _State) ->
    ok.

drop_stranded_now(#state{work = Work} = State) ->
    State#state{work = maps:filter(fun(_, W) -> element(1, W) =/= stranded end, Work)}.

%% This node holds no suspension, but a migration that ended may have left
%% listeners suspended: resume them all, as before the guard.
resume_all_unsuspended() ->
    resume_all_unsuspended(is_being_drained()).

resume_all_unsuspended(true) ->
    ?LOG_WARNING(
        "rqm: not resuming listeners after a migration ended: this node is being drained"
    );
resume_all_unsuspended(false) ->
    try rqm_util:resume_all_non_http_listeners() of
        {ok, _} ->
            ok;
        Error ->
            ?LOG_ERROR("rqm: could not resume listeners after a migration ended: ~tp", [Error])
    catch
        Class:Reason ->
            ?LOG_ERROR(
                "rqm: could not resume listeners after a migration ended: ~tp:~tp", [Class, Reason]
            )
    end.

resume_lost(Listeners) ->
    case is_being_drained() of
        true ->
            ?LOG_WARNING(
                "rqm: not resuming listeners for a lost migration: this node is being drained"
            );
        false ->
            ?LOG_WARNING("rqm: resuming ~b listener(s) suspended for a lost migration", [
                length(Listeners)
            ]),
            lists:foreach(fun resume_listener/1, Listeners)
    end,
    ok.

%% One at a time, so that a listener removed since the suspension does not
%% keep the others suspended.
resume_listener(Listener) ->
    try rqm_util:resume_non_http_listeners([Listener]) of
        {ok, _} ->
            ok;
        Error ->
            ?LOG_ERROR("rqm: could not resume listener ~tp: ~tp", [
                Listener, Error
            ])
    catch
        Class:Reason ->
            ?LOG_ERROR("rqm: could not resume listener ~tp: ~tp:~tp", [
                Listener, Class, Reason
            ])
    end.

%% Whether an operator is draining this node; its listeners are then left
%% suspended.
-spec is_being_drained() -> boolean().
is_being_drained() ->
    try
        rabbit_maintenance:is_being_drained_local_read(node())
    catch
        _:_ -> false
    end.

is_lost({_Coordinator, _MigrationId} = Owner, #state{lost = Lost, suspension = S}) ->
    lists:member(Owner, Lost) orelse holds_orphaned_for(Owner, S).

%% Whether the suspension held, if any, is an orphaned one: of migration
%% Owner, or with Token.
holds_orphaned_for(
    {Coordinator, MigrationId},
    #suspension{coordinator = Coordinator, migration_id = MigrationId, orphaned = true}
) ->
    true;
holds_orphaned_for(_Owner, _Suspension) ->
    false.

holds_orphaned(Token, #suspension{token = Token, orphaned = true}) ->
    true;
holds_orphaned(_Token, _Suspension) ->
    false.

remember(Owner, #state{lost = Lost}) ->
    lists:sublist([Owner | lists:delete(Owner, Lost)], ?LOST_REMEMBERED).

%% Whether Coordinator is running; a coordinator whose node can't be reached
%% is taken as running, so that the suspension still watches it.
is_alive(Coordinator) ->
    alive_check(Coordinator) =/= false.

alive_check(Coordinator) ->
    rqm_proc:remote_alive(Coordinator, ?ALIVE_CHECK_TIMEOUT_MS).

schedule_recheck(MRef) ->
    _ = erlang:send_after(?RECHECK_INTERVAL_MS, self(), {recheck, MRef}),
    ok.

suspend_listeners() ->
    try
        rqm_util:suspend_each_non_http_listener()
    catch
        Class:Reason:Stack ->
            %% Which listeners it suspended before the raise is not known.
            ?LOG_ERROR("rqm: could not suspend listeners: ~tp:~tp~n~tp", [Class, Reason, Stack]),
            {error, {Class, Reason}, []}
    end.

%% A suspension can fail after suspending some listeners. With no earlier
%% suspension watched, nothing would resume those, so they are resumed now,
%% unless this node is being drained. An earlier suspension still watched
%% covers the listeners it saved, but not one added since, which is resumed
%% now as well (#301).
undo_partial_suspend(undefined, []) ->
    ok;
undo_partial_suspend(undefined, Suspended) ->
    case is_being_drained() of
        true ->
            ?LOG_WARNING(
                "rqm: not resuming ~b listener(s) after a failed suspension: "
                "this node is being drained",
                [length(Suspended)]
            );
        false ->
            ?LOG_WARNING("rqm: resuming ~b listener(s) after a failed suspension", [
                length(Suspended)
            ]),
            lists:foreach(fun resume_listener/1, Suspended)
    end;
undo_partial_suspend(#suspension{listeners = Watched}, Suspended) ->
    %% A listener is suspended and resumed by its address and port, its
    %% ranch ref, so that is what is compared: a restarted listener's record
    %% can differ in other fields.
    WatchedAddrs = [listener_addr(L) || L <- Watched],
    undo_partial_suspend(undefined, [
        L
     || L <- Suspended, not lists:member(listener_addr(L), WatchedAddrs)
    ]).

listener_addr(#listener{ip_address = Addr, port = Port}) ->
    {Addr, Port}.

forget(undefined) ->
    ok;
forget(#suspension{monitor = undefined}) ->
    ok;
forget(#suspension{monitor = MRef}) ->
    true = erlang:demonitor(MRef, [flush]),
    ok.
