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
%%     running. Each preparation, dispatch and per-queue task is counted with
%%     work_queued/0 or work_begin/1 and work_done/0, and the resume waits
%%     until the count is zero. A dispatch from a coordinator known to be lost
%%     is refused by work_begin/1, so it starts no queues.
%%   * It only resumes the listeners of the suspension it is watching. A
%%     suspension for an older migration than one already seen is refused, a
%%     newer suspension replaces the one watched, and release/1 and
%%     release_coordinator/1 stop the watch, so the loss of an older
%%     coordinator never resumes listeners a newer migration suspended.
%%   * It does not resume the listeners of a node that is being drained.
%%   * A suspension for a coordinator that has already ended is refused, so
%%     a preparation that runs after its coordinator is gone does not suspend
%%     listeners or close connections.
%%
%% If this process is not running (as in unit tests that do not start the
%% plugin), the calls fall back to the behaviour before this process existed.

-module(rqm_listener_guard).

-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").

-export([
    start_link/0,
    suspend/1,
    release/1,
    release_coordinator/1,
    work_queued/0,
    work_begin/1,
    work_done/0
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2
]).

-ifdef(TEST).
-define(RECHECK_INTERVAL_MS, 100).
-define(UNREACHABLE_LIMIT_MS, 1000).
-else.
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

-record(state, {
    suspension :: #suspension{} | undefined,
    work = 0 :: non_neg_integer(),
    %% The newest migration this node has suspended its listeners for.
    newest :: term(),
    lost = [] :: [pid()]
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

%% Coordinator resumed the listeners itself after its migration failed; stop
%% watching it.
-spec release_coordinator(pid()) -> ok.
release_coordinator(Coordinator) when is_pid(Coordinator) ->
    call({release_coordinator, Coordinator}, ok).

%% Counts a task that the migration has already started on this node, such as
%% a queue handed to the worker pool by its dispatch.
-spec work_queued() -> ok.
work_queued() ->
    call(work_queued, ok).

%% Counts a dispatch from Coordinator, which starts migration work on this
%% node, unless Coordinator is known to be lost, in which case it must not run.
-spec work_begin(pid()) -> ok | {error, coordinator_lost}.
work_begin(Coordinator) when is_pid(Coordinator) ->
    call({work_begin, Coordinator}, ok).

-spec work_done() -> ok.
work_done() ->
    gen_server:cast(?MODULE, work_done).

call(Request, Default) ->
    try
        gen_server:call(?MODULE, Request, infinity)
    catch
        exit:{noproc, _} -> Default
    end.

init([]) ->
    {ok, #state{}}.

handle_call({suspend, {Coordinator, MigrationId}}, _From, #state{newest = Newest} = State) when
    Newest =/= undefined, MigrationId < Newest
->
    ?LOG_WARNING(
        "rqm: not suspending listeners for migration ~tp: a newer migration, ~tp, already "
        "suspended them on this node",
        [MigrationId, Newest]
    ),
    {reply, {error, {superseded, Newest}}, State#state{lost = remember(Coordinator, State)}};
handle_call({suspend, {Coordinator, MigrationId}}, _From, #state{suspension = Old} = State0) ->
    case is_alive(Coordinator) of
        false ->
            ?LOG_WARNING(
                "rqm: not suspending listeners for migration ~tp: its coordinator ~tp has ended",
                [MigrationId, Coordinator]
            ),
            {reply, {error, coordinator_lost}, State0#state{lost = remember(Coordinator, State0)}};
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
                {error, _} = Error ->
                    {reply, Error, State0}
            end
    end;
handle_call({release, Token}, _From, #state{suspension = #suspension{token = Token} = S} = State) ->
    ok = forget(S),
    {reply, ok, State#state{suspension = undefined}};
handle_call({release, _Stale}, _From, State) ->
    {reply, ok, State};
handle_call(
    {release_coordinator, Coordinator},
    _From,
    #state{suspension = #suspension{coordinator = Coordinator} = S} = State
) ->
    ok = forget(S),
    {reply, ok, State#state{suspension = undefined}};
handle_call({release_coordinator, _Other}, _From, State) ->
    {reply, ok, State};
handle_call(work_queued, _From, #state{work = Work} = State) ->
    {reply, ok, State#state{work = Work + 1}};
handle_call({work_begin, Coordinator}, _From, #state{work = Work} = State) ->
    case is_lost(Coordinator, State) of
        true ->
            ?LOG_WARNING(
                "rqm: not starting this node's queues: their migration's coordinator ~tp is lost",
                [Coordinator]
            ),
            {reply, {error, coordinator_lost}, State};
        false ->
            {reply, ok, State#state{work = Work + 1}}
    end;
handle_call(_Request, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(work_done, #state{work = Work} = State) ->
    {noreply, maybe_resume(State#state{work = max(0, Work - 1)})};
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
    {'DOWN', MRef, process, Coordinator, Reason},
    #state{suspension = #suspension{monitor = MRef}} = State
) ->
    {noreply, lose(State, Coordinator, Reason)};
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
            {noreply, lose(State, Coordinator, ended)};
        unreachable ->
            Waited = erlang:monotonic_time(millisecond) - S#suspension.unreachable_since,
            case Waited >= ?UNREACHABLE_LIMIT_MS of
                true ->
                    {noreply, lose(State, Coordinator, {unreachable_for_ms, Waited})};
                false ->
                    ok = schedule_recheck(MRef),
                    {noreply, State}
            end
    end;
handle_info(_Info, State) ->
    {noreply, State}.

lose(#state{suspension = S, work = Work} = State0, Coordinator, Reason) ->
    ?LOG_WARNING(
        "rqm: the migration coordinator ~tp is lost (~tp) before it restored the "
        "listeners on this node; resuming them once ~b local migration task(s) end",
        [Coordinator, Reason, Work]
    ),
    State = State0#state{
        suspension = S#suspension{orphaned = true, monitor = undefined},
        lost = remember(Coordinator, State0)
    },
    maybe_resume(State).

maybe_resume(
    #state{suspension = #suspension{orphaned = true, listeners = Listeners}, work = 0} = State
) ->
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
    State#state{suspension = undefined};
maybe_resume(State) ->
    State.

%% One at a time, so that a listener removed since the suspension does not
%% keep the others suspended.
resume_listener(Listener) ->
    try rqm_util:resume_non_http_listeners([Listener]) of
        {ok, _} ->
            ok;
        Error ->
            ?LOG_ERROR("rqm: could not resume listener ~tp for a lost migration: ~tp", [
                Listener, Error
            ])
    catch
        Class:Reason ->
            ?LOG_ERROR("rqm: could not resume listener ~tp for a lost migration: ~tp:~tp", [
                Listener, Class, Reason
            ])
    end.

is_being_drained() ->
    try
        rabbit_maintenance:is_being_drained_local_read(node())
    catch
        _:_ -> false
    end.

is_lost(Coordinator, #state{lost = Lost, suspension = S}) ->
    lists:member(Coordinator, Lost) orelse
        case S of
            #suspension{coordinator = Coordinator, orphaned = true} -> true;
            _ -> false
        end.

remember(Coordinator, #state{lost = Lost}) ->
    lists:sublist([Coordinator | lists:delete(Coordinator, Lost)], ?LOST_REMEMBERED).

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
        rqm_util:suspend_non_http_listeners()
    catch
        Class:Reason:Stack ->
            ?LOG_ERROR("rqm: could not suspend listeners: ~tp:~tp~n~tp", [Class, Reason, Stack]),
            {error, {Class, Reason}}
    end.

forget(undefined) ->
    ok;
forget(#suspension{monitor = undefined}) ->
    ok;
forget(#suspension{monitor = MRef}) ->
    true = erlang:demonitor(MRef, [flush]),
    ok.
