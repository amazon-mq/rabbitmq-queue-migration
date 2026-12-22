%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% @doc Bounded pool that runs the plugin's migration tasks (#301).
%%
%% Each task runs in a process of its own, started by the pool when a slot is
%% free and monitored from its start. At most Size tasks run at once; the
%% others wait, in the order they were submitted, until a running task exits
%% for any reason. RabbitMQ's worker_pool, which this replaces, hands a task to
%% a long-lived worker by message, so a worker that died with the task in its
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
%% Tasks are linked to the pool, which traps exits:
%%   * A shutdown from the supervisor asks each running task to stop, kills
%%     any still running after ?TASK_SHUTDOWN_MS, and waits for them all.
%%   * A crash of the pool unlinks the running tasks, which finish on their
%%     own, as worker_pool's workers outlived a crashed worker_pool. The tasks
%%     still waiting are lost with the pool. Callers that need to know watch
%%     the pool process: the migration's node watch and the listener guard
%%     do. A pool started again does not know the tasks that survived, so
%%     until they end up to twice Size tasks can run.
%%   * A pool killed outright takes its running tasks with it.
%%
%% Unexpected requests and messages are logged and ignored rather than
%% crashing the pool, as each restart counts against the plugin supervisor's
%% restart limit.

-module(rqm_pool).

-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").

-export([
    start_link/2,
    child_spec/2,
    submit_async/2
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2
]).

-ifdef(TEST).
-export([status/1, crash/1, task_shutdown_ms/0]).
-endif.

%% How long a shutdown waits for running tasks to stop before killing them.
%% The child spec's shutdown allows twice that, so terminate/2 can also wait
%% for the killed tasks before the supervisor kills the pool.
-ifdef(TEST).
-define(TASK_SHUTDOWN_MS, 500).
-else.
-define(TASK_SHUTDOWN_MS, 5000).
-endif.

-record(state, {
    size :: pos_integer(),
    %% The running tasks, each with the monitor on it.
    running = #{} :: #{pid() => reference()},
    waiting = queue:new() :: queue:queue(fun(() -> term()))
}).

-spec start_link(atom(), pos_integer()) -> {ok, pid()} | {error, term()}.
start_link(Name, Size) when is_atom(Name), is_integer(Size), Size >= 1 ->
    gen_server:start_link({local, Name}, ?MODULE, Size, []).

-spec child_spec(atom(), pos_integer()) -> supervisor:child_spec().
child_spec(Name, Size) ->
    #{
        id => Name,
        start => {?MODULE, start_link, [Name, Size]},
        restart => transient,
        shutdown => 2 * ?TASK_SHUTDOWN_MS,
        type => worker,
        modules => [?MODULE]
    }.

%% Runs Fun in a task process of pool Pool, a name or a pid, as soon as a
%% slot is free. Returns ok even when no such pool runs, as
%% worker_pool:submit_async/2 does; the message is the one worker_pool takes.
-spec submit_async(atom() | pid(), fun(() -> term())) -> ok.
submit_async(Pool, Fun) when is_function(Fun, 0) ->
    gen_server:cast(Pool, {run_async, Fun}).

-ifdef(TEST).
status(Pool) ->
    gen_server:call(Pool, status).

%% Crashes the pool from inside a callback, so that terminate/2 runs for a
%% crash; an exit signal from another process is ignored, as exits are
%% trapped.
crash(Pool) ->
    gen_server:cast(Pool, crash).

task_shutdown_ms() ->
    ?TASK_SHUTDOWN_MS.
-endif.

init(Size) ->
    process_flag(trap_exit, true),
    %% The line worker_pool_sup logged for the pool this replaces.
    ?LOG_INFO("Starting worker pool '~tp' with ~tp processes in it", [registered_name(), Size]),
    {ok, #state{size = Size}}.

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

handle_info({'DOWN', MRef, process, Pid, _Reason}, #state{running = Running} = State) ->
    case Running of
        #{Pid := MRef} ->
            State1 = State#state{running = maps:remove(Pid, Running)},
            {noreply, start_waiting(State1)};
        _ ->
            {noreply, State}
    end;
handle_info({'EXIT', _Pid, _Reason}, State) ->
    %% Each task's link reports its exit too; the monitor's 'DOWN' is what
    %% frees its slot. The supervisor's exit never gets here: gen_server
    %% terminates on its parent's exit itself.
    {noreply, State};
handle_info(Info, State) ->
    ?LOG_WARNING("rqm: worker pool ignored the message ~tp", [Info]),
    {noreply, State}.

terminate(Reason, #state{running = Running}) when
    Reason =:= normal;
    Reason =:= shutdown;
    is_tuple(Reason), tuple_size(Reason) =:= 2, element(1, Reason) =:= shutdown
->
    stop_tasks(Running);
terminate(_Reason, #state{running = Running}) ->
    _ = [unlink(Pid) || Pid <- maps:keys(Running)],
    ok.

start_task(Fun, #state{running = Running} = State) ->
    {Pid, MRef} = proc_lib:spawn_opt(
        fun() ->
            put(worker_pool_worker, true),
            Fun()
        end,
        [link, monitor]
    ),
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

%% Asks each running task to stop, kills any still running after
%% ?TASK_SHUTDOWN_MS, then waits for the killed ones, which cannot refuse.
stop_tasks(Running) ->
    _ = [exit(Pid, shutdown) || Pid <- maps:keys(Running)],
    Deadline = erlang:monotonic_time(millisecond) + ?TASK_SHUTDOWN_MS,
    Left = await_down(Running, Deadline),
    _ = [exit(Pid, kill) || Pid <- maps:keys(Left)],
    #{} = await_down(Left, infinity),
    ok.

await_down(Tasks, _Deadline) when map_size(Tasks) =:= 0 ->
    Tasks;
await_down(Tasks, Deadline) ->
    receive
        {'DOWN', MRef, process, Pid, _Reason} when is_map_key(Pid, Tasks) ->
            case Tasks of
                #{Pid := MRef} -> await_down(maps:remove(Pid, Tasks), Deadline);
                _ -> await_down(Tasks, Deadline)
            end
    after timeout(Deadline) ->
        Tasks
    end.

timeout(infinity) ->
    infinity;
timeout(Deadline) ->
    max(0, Deadline - erlang:monotonic_time(millisecond)).

registered_name() ->
    case process_info(self(), registered_name) of
        {registered_name, Name} -> Name;
        _ -> self()
    end.
