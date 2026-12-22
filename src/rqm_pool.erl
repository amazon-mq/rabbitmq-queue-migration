%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% @doc Bounded pool that runs the plugin's migration tasks (#301).
%%
%% Each task runs in a process of its own, started when a slot is free and
%% monitored from its start. At most Size tasks run at once; the others wait,
%% in the order they were submitted, until a running task exits for any
%% reason. RabbitMQ's worker_pool, which this replaces, hands a task to a
%% long-lived worker by message, so a worker that died with the task in its
%% mailbox, or idle workers that never rejoined a restarted pool, lost tasks
%% without anything reporting them. Here a task is only ever held by the pool
%% until its process starts.
%%
%% A task process sets worker_pool_worker in its process dictionary, as a
%% worker_pool worker does. rabbit_mnesia:execute_mnesia_transaction/1 calls
%% worker_pool:submit/1, which runs the transaction inline in such a process
%% instead of queueing it on RabbitMQ's shared default pool and waiting for
%% one of its workers; the migration's transactions keep running inline, as
%% they did in worker_pool's workers.
%%
%% The task processes are children of an rqm_pool_task_sup registered under
%% tasks_name(Name), which child_specs/2 starts before the pool:
%%   * A shutdown stops the pool first, then the task supervisor, which asks
%%     each running task to stop and kills any still running after its
%%     shutdown time.
%%   * A pool that crashes, or is killed, leaves its running tasks running.
%%     The tasks still waiting are lost with it. Callers that need to know
%%     watch the pool process: the migration's node watch and the listener
%%     guard do. A pool started again adopts the tasks still running, so
%%     they count towards its Size.
%%   * A pool whose task supervisor exits stops too.
%%
%% Unexpected requests and messages are logged and ignored rather than
%% crashing the pool, as each restart counts against the plugin supervisor's
%% restart limit.

-module(rqm_pool).

-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").

-export([
    start_link/2,
    child_specs/2,
    tasks_name/1,
    submit_async/2
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2
]).

-ifdef(TEST).
-export([status/1, crash/1]).
-endif.

-record(state, {
    size :: pos_integer(),
    tasks :: atom(),
    tasks_ref :: reference(),
    %% The running tasks, each with the monitor on it.
    running = #{} :: #{pid() => reference()},
    waiting = queue:new() :: queue:queue(fun(() -> term()))
}).

%% Starts pool Name. Its task supervisor, tasks_name(Name), must be running.
-spec start_link(atom(), pos_integer()) -> {ok, pid()} | {error, term()}.
start_link(Name, Size) when is_atom(Name), is_integer(Size), Size >= 1 ->
    gen_server:start_link({local, Name}, ?MODULE, {tasks_name(Name), Size}, []).

%% The task supervisor and the pool, in the order a supervisor must start
%% them.
-spec child_specs(atom(), pos_integer()) -> [supervisor:child_spec()].
child_specs(Name, Size) ->
    Tasks = tasks_name(Name),
    [
        #{
            id => Tasks,
            start => {rqm_pool_task_sup, start_link, [Tasks]},
            restart => transient,
            shutdown => infinity,
            type => supervisor,
            modules => [rqm_pool_task_sup]
        },
        #{
            id => Name,
            start => {?MODULE, start_link, [Name, Size]},
            restart => transient,
            shutdown => 5000,
            type => worker,
            modules => [?MODULE]
        }
    ].

%% The registered name of pool Name's task supervisor.
-spec tasks_name(atom()) -> atom().
tasks_name(Name) ->
    list_to_atom(atom_to_list(Name) ++ "_tasks").

%% Runs Fun in a task process of pool Pool, a name or a pid, as soon as a
%% slot is free. Returns ok even when no such pool runs, as
%% worker_pool:submit_async/2 does; the message is the one worker_pool takes.
-spec submit_async(atom() | pid(), fun(() -> term())) -> ok.
submit_async(Pool, Fun) when is_function(Fun, 0) ->
    gen_server:cast(Pool, {run_async, Fun}).

-ifdef(TEST).
status(Pool) ->
    gen_server:call(Pool, status).

%% Crashes the pool from inside a callback; an exit signal from another
%% process is ignored, as exits are trapped.
crash(Pool) ->
    gen_server:cast(Pool, crash).
-endif.

init({Tasks, Size}) ->
    case whereis(Tasks) of
        undefined -> {stop, {no_task_supervisor, Tasks}};
        TasksPid -> init(Tasks, TasksPid, Size)
    end.

init(Tasks, TasksPid, Size) ->
    process_flag(trap_exit, true),
    TasksRef = erlang:monitor(process, TasksPid),
    %% The tasks a pool that ended before this one left running.
    Running = maps:from_list([
        {Pid, erlang:monitor(process, Pid)}
     || {_, Pid, _, _} <- supervisor:which_children(TasksPid), is_pid(Pid)
    ]),
    %% The line worker_pool_sup logged for the pool this replaces.
    ?LOG_INFO("Starting worker pool '~tp' with ~tp processes in it", [registered_name(), Size]),
    case map_size(Running) of
        0 -> ok;
        N -> ?LOG_INFO("rqm: worker pool adopted ~b running tasks", [N])
    end,
    {ok, #state{size = Size, tasks = Tasks, tasks_ref = TasksRef, running = Running}}.

-ifdef(TEST).
handle_call(status, _From, #state{size = Size, running = Running, waiting = Waiting} = State) ->
    {reply, #{size => Size, running => map_size(Running), waiting => queue:len(Waiting)}, State};
handle_call(Request, From, State) ->
    unexpected_call(Request, From, State).
-else.
handle_call(Request, From, State) ->
    unexpected_call(Request, From, State).
-endif.

unexpected_call(Request, _From, State) ->
    ?LOG_WARNING("rqm: worker pool ignored the call ~tp", [Request]),
    {reply, {error, unknown_request}, State}.

handle_cast({run_async, Fun}, #state{size = Size, running = Running} = State) when
    map_size(Running) < Size
->
    {noreply, start_task(Fun, State)};
handle_cast({run_async, Fun}, #state{waiting = Waiting} = State) ->
    {noreply, State#state{waiting = queue:in(Fun, Waiting)}};
handle_cast(Msg, State) ->
    handle_other_cast(Msg, State).

-ifdef(TEST).
handle_other_cast(crash, _State) ->
    error(crash_for_test);
handle_other_cast(Msg, State) ->
    unexpected_cast(Msg, State).
-else.
handle_other_cast(Msg, State) ->
    unexpected_cast(Msg, State).
-endif.

unexpected_cast(Msg, State) ->
    ?LOG_WARNING("rqm: worker pool ignored the message ~tp", [Msg]),
    {noreply, State}.

handle_info({'DOWN', TasksRef, process, _, Reason}, #state{tasks_ref = TasksRef} = State) ->
    {stop, {task_supervisor_down, Reason}, State};
handle_info({'DOWN', MRef, process, Pid, _Reason}, #state{running = Running} = State) ->
    case Running of
        #{Pid := MRef} ->
            State1 = State#state{running = maps:remove(Pid, Running)},
            {noreply, start_waiting(State1)};
        _ ->
            {noreply, State}
    end;
handle_info({'EXIT', _Pid, _Reason}, State) ->
    %% The pool links to nothing but its parent, whose exit gen_server
    %% handles itself; an exit signal from any other process is ignored.
    {noreply, State};
handle_info(Info, State) ->
    ?LOG_WARNING("rqm: worker pool ignored the message ~tp", [Info]),
    {noreply, State}.

start_task(Fun, #state{tasks = Tasks, running = Running} = State) ->
    {ok, Pid} = supervisor:start_child(Tasks, [Fun]),
    MRef = erlang:monitor(process, Pid),
    State#state{running = Running#{Pid => MRef}}.

start_waiting(#state{size = Size, running = Running, waiting = Waiting0} = State) when
    map_size(Running) < Size
->
    case queue:out(Waiting0) of
        {{value, Fun}, Waiting1} ->
            State1 = State#state{waiting = Waiting1},
            start_waiting(start_task(Fun, State1));
        {empty, _} ->
            State
    end;
start_waiting(State) ->
    State.

registered_name() ->
    case process_info(self(), registered_name) of
        {registered_name, Name} -> Name;
        _ -> self()
    end.
