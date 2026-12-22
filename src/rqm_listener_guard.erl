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
    resume/1,
    coordinator_done/1,
    submit/2,
    work_begin/1,
    work_done/1,
    owns/1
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
    resumed = [] :: [reference()]
}).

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
%% already; and not_held if it holds no such suspension, as when it
%% restarted or none was running, so that the caller resumes them itself.
-spec resume(reference() | undefined) ->
    {ok, [term()]} | {error, term()} | guard_resumes | not_held.
resume(undefined) ->
    not_held;
resume(Token) when is_reference(Token) ->
    call({resume, Token}, not_held).

%% The coordinator ended migration Owner, {Coordinator, MigrationId}, without
%% restoring this node's listeners, as when the migration fails. The node
%% resumes the listeners it suspended for it once its own work for the
%% migration ends, and refuses any later suspension or dispatch for it. If
%% this node holds no suspension at all, as when its suspension failed part
%% way, or its guard restarted, or none was running when it suspended, every
%% non-HTTP listener is resumed at once, as before the guard, unless the node
%% is being drained. A suspension held for another migration is left alone.
-spec coordinator_done({pid(), term()}) -> ok | {error, term()}.
coordinator_done({Coordinator, _MigrationId} = Owner) when is_pid(Coordinator) ->
    case call({coordinator_done, Owner}, noproc) of
        noproc ->
            case rqm_util:resume_all_non_http_listeners() of
                {ok, _} -> ok;
                {error, _} = Error -> Error
            end;
        ok ->
            ok
    end.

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
        "rqm: not suspending listeners for migration ~tp: a newer migration, ~tp, already "
        "suspended them on this node",
        [MigrationId, Newest]
    ),
    {reply, {error, {superseded, Newest}}, State#state{
        lost = remember({Coordinator, MigrationId}, State)
    }};
handle_call(
    {suspend, {Coordinator, MigrationId} = Owner}, _From, #state{suspension = Old} = State0
) ->
    case not is_lost(Owner, State0) andalso is_alive(Coordinator) of
        false ->
            ?LOG_WARNING(
                "rqm: not suspending listeners for migration ~tp: its coordinator ~tp has ended",
                [MigrationId, Coordinator]
            ),
            {reply, {error, coordinator_lost}, State0#state{lost = remember(Owner, State0)}};
        true ->
            case suspend_listeners() of
                {ok, Listeners} ->
                    ok = forget(Old),
                    Token = make_ref(),
                    Suspension = #suspension{
                        coordinator = Coordinator,
                        migration_id = MigrationId,
                        monitor = erlang:monitor(process, Coordinator),
                        listeners = Listeners,
                        token = Token
                    },
                    State = State0#state{suspension = Suspension, newest = MigrationId},
                    {reply, {ok, Listeners, Token}, State};
                {error, Error, Suspended} ->
                    ok = undo_partial_suspend(Old, Suspended),
                    {reply, {error, Error}, State0}
            end
    end;
handle_call({release, Token}, _From, #state{suspension = #suspension{token = Token} = S} = State) ->
    ok = forget(S),
    {reply, ok, State#state{suspension = undefined}};
handle_call({release, _Stale}, _From, State) ->
    {reply, ok, State};
handle_call(
    {resume, Token},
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
    {resume, Token}, _From, #state{suspension = #suspension{token = Token, orphaned = true}} = State
) ->
    {reply, guard_resumes, State};
handle_call({resume, Token}, _From, #state{resumed = Resumed} = State) ->
    case lists:member(Token, Resumed) of
        true -> {reply, guard_resumes, State};
        false -> {reply, not_held, State}
    end;
handle_call(
    {release_if_current, Token},
    _From,
    #state{suspension = #suspension{token = Token, orphaned = false} = S} = State
) ->
    ok = forget(S),
    {reply, true, State#state{suspension = undefined}};
handle_call({release_if_current, _Token}, _From, State) ->
    {reply, false, State};
handle_call(
    {coordinator_done, {Coordinator, MigrationId} = Owner},
    _From,
    #state{
        suspension = #suspension{coordinator = Coordinator, migration_id = MigrationId} = S
    } = State
) ->
    ok = forget(S),
    %% The migration has ended, so tasks of an exited pool that have not
    %% started will find it ended if they do start: they no longer need to
    %% hold the listeners suspended.
    {reply, ok, lose(drop_stranded_now(State), Owner, migration_ended)};
handle_call({coordinator_done, Owner}, _From, #state{suspension = undefined} = State) ->
    ok = resume_all_unsuspended(),
    {reply, ok, State#state{lost = remember(Owner, State)}};
handle_call({coordinator_done, Owner}, _From, State) ->
    %% The listeners are suspended for another migration, which resumes them.
    {reply, ok, State#state{lost = remember(Owner, State)}};
handle_call({owns, Token}, _From, #state{suspension = S, resumed = Resumed} = State) ->
    Owns =
        lists:member(Token, Resumed) orelse
            case S of
                #suspension{token = Token, orphaned = true} -> true;
                _ -> false
            end,
    {reply, Owns, State};
handle_call({work_queued, Pool}, _From, #state{work = Work, pools = Pools} = State) ->
    case whereis(Pool) of
        undefined ->
            {reply, no_pool, State};
        PoolPid ->
            PoolMRef =
                case Pools of
                    #{PoolPid := MRef} -> MRef;
                    #{} -> erlang:monitor(process, PoolPid)
                end,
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
    {noreply, State#state{suspension = S#suspension{unreachable_since = Now}}};
handle_info(
    {'DOWN', MRef, process, _Coordinator, Reason},
    #state{suspension = #suspension{monitor = MRef}} = State
) ->
    {noreply, lose(State, owner(State), Reason)};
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
            {noreply, lose(State, owner(State), ended)};
        unreachable ->
            Waited = erlang:monotonic_time(millisecond) - S#suspension.unreachable_since,
            case Waited >= ?UNREACHABLE_LIMIT_MS of
                true ->
                    {noreply, lose(State, owner(State), {unreachable_for_ms, Waited})};
                false ->
                    ok = schedule_recheck(MRef),
                    {noreply, State}
            end
    end;
handle_info(_Info, State) ->
    {noreply, State}.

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

terminate(_Reason, #state{suspension = #suspension{orphaned = true, listeners = Listeners}}) ->
    resume_lost(Listeners);
terminate(_Reason, _State) ->
    ok.

drop_stranded_now(#state{work = Work} = State) ->
    State#state{work = maps:filter(fun(_, W) -> element(1, W) =/= stranded end, Work)}.

%% This node holds no suspension, but a migration that ended may have left
%% listeners suspended: resume them all, as before the guard.
resume_all_unsuspended() ->
    case is_being_drained() of
        true ->
            ?LOG_WARNING(
                "rqm: not resuming listeners after a migration ended: this node is being drained"
            );
        false ->
            try rqm_util:resume_all_non_http_listeners() of
                {ok, _} ->
                    ok;
                Error ->
                    ?LOG_ERROR("rqm: could not resume listeners after a migration ended: ~tp", [
                        Error
                    ])
            catch
                Class:Reason ->
                    ?LOG_ERROR(
                        "rqm: could not resume listeners after a migration ended: ~tp:~tp", [
                            Class, Reason
                        ]
                    )
            end
    end,
    ok.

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

is_being_drained() ->
    try
        rabbit_maintenance:is_being_drained_local_read(node())
    catch
        _:_ -> false
    end.

is_lost({Coordinator, MigrationId} = Owner, #state{lost = Lost, suspension = S}) ->
    lists:member(Owner, Lost) orelse
        case S of
            #suspension{coordinator = Coordinator, migration_id = MigrationId, orphaned = true} ->
                true;
            _ ->
                false
        end.

remember(Owner, #state{lost = Lost}) ->
    lists:sublist([Owner | lists:delete(Owner, Lost)], ?LOST_REMEMBERED).

%% Whether Coordinator is running; a coordinator whose node can't be reached
%% is taken as running, so that the suspension still watches it.
is_alive(Coordinator) ->
    alive_check(Coordinator) =/= false.

alive_check(Coordinator) when node(Coordinator) =:= node() ->
    is_process_alive(Coordinator);
alive_check(Coordinator) ->
    try
        erpc:call(
            node(Coordinator), erlang, is_process_alive, [Coordinator], ?ALIVE_CHECK_TIMEOUT_MS
        )
    catch
        _:_ -> unreachable
    end.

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
