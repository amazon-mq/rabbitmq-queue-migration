%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% EUnit tests for rqm_pool (#301). Each test starts a pool of its own, and
%% its task supervisor, under a unique name, unlinked from the test process so
%% that a pool crash does not end the test, and stops both afterwards.

-module(rqm_pool_tests).

-include_lib("eunit/include/eunit.hrl").

-define(WAIT_MS, 5000).

%% ---------------------------------------------------------------------------
%% Fixtures and helpers
%% ---------------------------------------------------------------------------

pool_test_(Title, Size, Test) ->
    {Title,
        {setup, fun() -> start_pool(Size) end, fun stop_pool/1, fun(Pool) ->
            {timeout, 60, fun() -> Test(Pool) end}
        end}}.

start_pool(Size) ->
    Name = list_to_atom("rqm_pool_test_" ++ integer_to_list(erlang:unique_integer([positive]))),
    {ok, Tasks} = rqm_pool_task_sup:start_link(rqm_pool:tasks_name(Name)),
    true = unlink(Tasks),
    ok = restart_pool(Name, Size),
    Name.

restart_pool(Name, Size) ->
    {ok, Pid} = rqm_pool:start_link(Name, Size),
    true = unlink(Pid),
    ok.

%% Stops the pool, then its task supervisor, which ends the tasks left.
stop_pool(Pool) ->
    _ = [
        catch gen_server:stop(P)
     || P <- [Pool, rqm_pool:tasks_name(Pool)], whereis(P) =/= undefined
    ],
    ok.

task_pids(Pool) ->
    [Pid || {_, Pid, _, _} <- supervisor:which_children(rqm_pool:tasks_name(Pool))].

%% A task that reports its start and then waits to be released.
blocker(Id) ->
    Self = self(),
    fun() ->
        Self ! {started, Id, self()},
        receive
            {release, Id} -> ok
        end
    end.

await_started(Id) ->
    receive
        {started, Id, Pid} -> Pid
    after ?WAIT_MS ->
        error({not_started, Id})
    end.

refute_started(Id, Ms) ->
    receive
        {started, Id, _} -> error({started_early, Id})
    after Ms ->
        ok
    end.

release(Id, Pid) ->
    Pid ! {release, Id},
    ok.

%% Polls Check until it returns true, or fails after ?WAIT_MS. The pool learns
%% of a task's exit from that task's monitor, which is not ordered with a call
%% from the test, so a status read right after an exit can be stale.
wait_until(Check) ->
    wait_until(Check, erlang:monotonic_time(millisecond) + ?WAIT_MS).

wait_until(Check, Deadline) ->
    case Check() of
        true ->
            ok;
        false ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true ->
                    timer:sleep(5),
                    wait_until(Check, Deadline);
                false ->
                    error(wait_until_timed_out)
            end
    end.

wait_idle(Pool) ->
    wait_until(fun() ->
        #{running := Running, waiting := Waiting} = rqm_pool:status(Pool),
        Running =:= 0 andalso Waiting =:= 0
    end).

await_down(MRef) ->
    receive
        {'DOWN', MRef, process, _, Reason} -> Reason
    after ?WAIT_MS ->
        error(no_down)
    end.

%% ---------------------------------------------------------------------------
%% Running tasks
%% ---------------------------------------------------------------------------

runs_task_by_name_test_() ->
    pool_test_("runs a task submitted by name", 2, fun(Pool) ->
        Self = self(),
        ok = rqm_pool:submit_async(Pool, fun() -> Self ! ran end),
        ?assertEqual(
            ok,
            receive
                ran -> ok
            after ?WAIT_MS -> timeout
            end
        )
    end).

runs_task_by_pid_test_() ->
    pool_test_("runs a task submitted by pid", 2, fun(Pool) ->
        Self = self(),
        ok = rqm_pool:submit_async(whereis(Pool), fun() -> Self ! ran end),
        ?assertEqual(
            ok,
            receive
                ran -> ok
            after ?WAIT_MS -> timeout
            end
        )
    end).

each_task_runs_in_its_own_process_test_() ->
    pool_test_("each task runs in a process of its own", 1, fun(Pool) ->
        Self = self(),
        Report = fun() -> Self ! {ran_in, self()} end,
        ok = rqm_pool:submit_async(Pool, Report),
        ok = rqm_pool:submit_async(Pool, Report),
        P1 =
            receive
                {ran_in, A} -> A
            after ?WAIT_MS -> error(timeout)
            end,
        P2 =
            receive
                {ran_in, B} -> B
            after ?WAIT_MS -> error(timeout)
            end,
        ?assertNotEqual(P1, P2),
        ?assertNotEqual(whereis(Pool), P1)
    end).

caps_running_tasks_and_keeps_order_test_() ->
    pool_test_("runs at most Size tasks, and starts waiting ones in order", 2, fun(Pool) ->
        _ = [ok = rqm_pool:submit_async(Pool, blocker(Id)) || Id <- lists:seq(1, 5)],
        P1 = await_started(1),
        P2 = await_started(2),
        ok = refute_started(3, 100),
        ?assertMatch(#{size := 2, running := 2, waiting := 3}, rqm_pool:status(Pool)),
        ok = release(1, P1),
        P3 = await_started(3),
        ok = refute_started(4, 50),
        ok = release(2, P2),
        P4 = await_started(4),
        ok = release(3, P3),
        P5 = await_started(5),
        ok = release(4, P4),
        ok = release(5, P5),
        ok = wait_idle(Pool)
    end).

size_one_runs_tasks_one_at_a_time_test_() ->
    pool_test_("a pool of size 1 runs its tasks one after another", 1, fun(Pool) ->
        Self = self(),
        Task = fun(Id) ->
            fun() ->
                Self ! {begin_task, Id},
                timer:sleep(10),
                Self ! {end_task, Id}
            end
        end,
        _ = [ok = rqm_pool:submit_async(Pool, Task(Id)) || Id <- [1, 2, 3]],
        Events = [
            receive
                E -> E
            after ?WAIT_MS -> timeout
            end
         || _ <- lists:seq(1, 6)
        ],
        ?assertEqual(
            [
                {begin_task, 1},
                {end_task, 1},
                {begin_task, 2},
                {end_task, 2},
                {begin_task, 3},
                {end_task, 3}
            ],
            Events
        )
    end).

%% ---------------------------------------------------------------------------
%% Tasks that end in other ways
%% ---------------------------------------------------------------------------

any_task_outcome_frees_its_slot_test_() ->
    pool_test_("a task that raises, exits or throws frees its slot", 1, fun(Pool) ->
        Self = self(),
        Outcomes = [
            fun() -> ok end,
            fun() -> error(task_error) end,
            fun() -> exit(task_exit) end,
            fun() -> throw(task_throw) end,
            fun() -> exit(self(), kill) end
        ],
        _ = [ok = rqm_pool:submit_async(Pool, F) || F <- Outcomes],
        ok = rqm_pool:submit_async(Pool, fun() -> Self ! last_ran end),
        ?assertEqual(
            ok,
            receive
                last_ran -> ok
            after ?WAIT_MS -> timeout
            end
        ),
        ok = wait_idle(Pool)
    end).

task_killed_from_outside_frees_its_slot_test_() ->
    pool_test_("a running task killed by another process frees its slot", 1, fun(Pool) ->
        ok = rqm_pool:submit_async(Pool, blocker(1)),
        ok = rqm_pool:submit_async(Pool, blocker(2)),
        P1 = await_started(1),
        ok = refute_started(2, 50),
        true = exit(P1, kill),
        P2 = await_started(2),
        ok = release(2, P2),
        ok = wait_idle(Pool)
    end).

%% ---------------------------------------------------------------------------
%% The pool ending
%% ---------------------------------------------------------------------------

pool_crash_keeps_running_tasks_and_drops_waiting_ones_test_() ->
    pool_test_(
        "a crashed pool leaves its running tasks running and loses the waiting ones", 1, fun(
            Pool
        ) ->
            ok = rqm_pool:submit_async(Pool, blocker(1)),
            ok = rqm_pool:submit_async(Pool, blocker(2)),
            P1 = await_started(1),
            TaskRef = erlang:monitor(process, P1),
            PoolRef = erlang:monitor(process, whereis(Pool)),
            ok = rqm_pool:crash(Pool),
            ?assertMatch({crash_for_test, _}, await_down(PoolRef)),
            %% The running task outlives the pool, still supervised, and
            %% finishes on its own.
            ?assertEqual([P1], task_pids(Pool)),
            ok = release(1, P1),
            ?assertEqual(normal, await_down(TaskRef)),
            ok = refute_started(2, 50)
        end
    ).

restarted_pool_adopts_running_tasks_test_() ->
    pool_test_("a pool started again counts the tasks still running towards its size", 1, fun(
        Pool
    ) ->
        ok = rqm_pool:submit_async(Pool, blocker(1)),
        P1 = await_started(1),
        PoolRef = erlang:monitor(process, whereis(Pool)),
        ok = rqm_pool:crash(Pool),
        _ = await_down(PoolRef),
        ok = restart_pool(Pool, 1),
        ?assertMatch(#{running := 1, waiting := 0}, rqm_pool:status(Pool)),
        %% The survivor holds the only slot, so a new task waits for it.
        ok = rqm_pool:submit_async(Pool, blocker(2)),
        ok = refute_started(2, 100),
        ok = release(1, P1),
        P2 = await_started(2),
        ok = release(2, P2),
        ok = wait_idle(Pool)
    end).

killed_pool_leaves_running_tasks_test_() ->
    pool_test_("a pool killed outright leaves its running tasks to the next pool", 2, fun(Pool) ->
        ok = rqm_pool:submit_async(Pool, blocker(1)),
        ok = rqm_pool:submit_async(Pool, blocker(2)),
        ok = rqm_pool:submit_async(Pool, blocker(3)),
        Tasks = [await_started(Id) || Id <- [1, 2]],
        PoolRef = erlang:monitor(process, whereis(Pool)),
        true = exit(whereis(Pool), kill),
        ?assertEqual(killed, await_down(PoolRef)),
        ?assertEqual(lists:sort(Tasks), lists:sort(task_pids(Pool))),
        ok = restart_pool(Pool, 2),
        ?assertMatch(#{running := 2, waiting := 0}, rqm_pool:status(Pool)),
        %% The waiting task was lost with the pool.
        ok = refute_started(3, 50),
        _ = [release(Id, P) || {Id, P} <- lists:zip([1, 2], Tasks)],
        ok = wait_idle(Pool)
    end).

stopping_the_pool_leaves_running_tasks_test_() ->
    pool_test_("stopping the pool alone leaves its running tasks running", 2, fun(Pool) ->
        ok = rqm_pool:submit_async(Pool, blocker(1)),
        P1 = await_started(1),
        ok = gen_server:stop(Pool),
        ?assert(is_process_alive(P1)),
        ?assertEqual([P1], task_pids(Pool))
    end).

task_supervisor_stop_ends_running_tasks_test_() ->
    pool_test_("stopping the task supervisor ends the running tasks before it returns", 2, fun(
        Pool
    ) ->
        ok = rqm_pool:submit_async(Pool, blocker(1)),
        ok = rqm_pool:submit_async(Pool, blocker(2)),
        Tasks = [await_started(Id) || Id <- [1, 2]],
        ok = gen_server:stop(rqm_pool:tasks_name(Pool)),
        ?assertEqual([false, false], [is_process_alive(P) || P <- Tasks])
    end).

task_supervisor_kills_a_task_that_traps_exits_test_() ->
    pool_test_("the task supervisor kills a task that ignores the shutdown", 1, fun(Pool) ->
        Self = self(),
        ok = rqm_pool:submit_async(Pool, fun() ->
            process_flag(trap_exit, true),
            Self ! {started, 1, self()},
            receive
                {'EXIT', _, shutdown} -> Self ! asked_to_stop
            end,
            receive
                never -> ok
            end
        end),
        P1 = await_started(1),
        TaskRef = erlang:monitor(process, P1),
        Began = erlang:monotonic_time(millisecond),
        ok = gen_server:stop(rqm_pool:tasks_name(Pool)),
        ?assertEqual(
            ok,
            receive
                asked_to_stop -> ok
            after ?WAIT_MS -> not_asked
            end
        ),
        ?assertEqual(killed, await_down(TaskRef)),
        ?assert(erlang:monotonic_time(millisecond) - Began >= rqm_pool_task_sup:task_shutdown_ms())
    end).

task_supervisor_exit_stops_the_pool_test_() ->
    pool_test_("a pool whose task supervisor exits stops too", 1, fun(Pool) ->
        ok = rqm_pool:submit_async(Pool, blocker(1)),
        P1 = await_started(1),
        TaskRef = erlang:monitor(process, P1),
        PoolRef = erlang:monitor(process, whereis(Pool)),
        true = exit(whereis(rqm_pool:tasks_name(Pool)), kill),
        ?assertEqual(killed, await_down(TaskRef)),
        ?assertEqual({task_supervisor_down, killed}, await_down(PoolRef))
    end).

pool_needs_its_task_supervisor_test() ->
    Self = self(),
    _ = spawn(fun() ->
        process_flag(trap_exit, true),
        Self ! {start_result, rqm_pool:start_link(rqm_pool_test_no_tasks, 1)}
    end),
    ?assertEqual(
        {error, {no_task_supervisor, rqm_pool_test_no_tasks_tasks}},
        receive
            {start_result, R} -> R
        after ?WAIT_MS -> timeout
        end
    ).

supervisor_shutdown_ends_running_tasks_test() ->
    Pool = rqm_pool_sup_test,
    {ok, Sup} = supervisor:start_link(rqm_pool_tests_sup, rqm_pool:child_specs(Pool, 2)),
    true = unlink(Sup),
    try
        ok = rqm_pool:submit_async(Pool, blocker(1)),
        P1 = await_started(1),
        ok = gen_server:stop(Sup),
        ?assertNot(is_process_alive(P1))
    after
        catch gen_server:stop(Sup)
    end.

child_specs_start_the_task_supervisor_first_test() ->
    [TasksSpec, PoolSpec] = rqm_pool:child_specs(some_pool, 3),
    ?assertMatch(
        #{
            id := some_pool_tasks,
            start := {rqm_pool_task_sup, start_link, [some_pool_tasks]},
            restart := transient,
            shutdown := infinity,
            type := supervisor
        },
        TasksSpec
    ),
    ?assertMatch(
        #{
            id := some_pool,
            start := {rqm_pool, start_link, [some_pool, 3]},
            restart := transient,
            type := worker
        },
        PoolSpec
    ),
    ?assertEqual(some_pool_tasks, rqm_pool:tasks_name(some_pool)).

%% ---------------------------------------------------------------------------
%% What a task process looks like to RabbitMQ
%% ---------------------------------------------------------------------------

task_runs_worker_pool_submit_inline_test_() ->
    pool_test_("a task runs worker_pool:submit/1 inline, as a worker_pool worker does", 1, fun(
        Pool
    ) ->
        Self = self(),
        ok = rqm_pool:submit_async(Pool, fun() ->
            Flag = get(worker_pool_worker),
            %% No default worker pool runs in this test; outside a worker this
            %% call would wait for one forever.
            Ran = worker_pool:submit(fun() -> self() end),
            Self ! {inline, Flag, Ran =:= self()}
        end),
        ?assertEqual(
            {inline, true, true},
            receive
                {inline, _, _} = M -> M
            after ?WAIT_MS -> timeout
            end
        )
    end).

%% ---------------------------------------------------------------------------
%% Requests the pool does not expect, and bad arguments
%% ---------------------------------------------------------------------------

ignores_unexpected_requests_test_() ->
    pool_test_("unexpected calls, casts, messages and exits leave the pool running", 1, fun(Pool) ->
        PoolPid = whereis(Pool),
        ?assertEqual({error, unknown_request}, gen_server:call(Pool, bogus)),
        ok = gen_server:cast(Pool, bogus),
        PoolPid ! bogus,
        %% From a process that is not the pool's parent, which the pool
        %% would stop for.
        _ = spawn(fun() -> exit(PoolPid, boom) end),
        Self = self(),
        ok = rqm_pool:submit_async(Pool, fun() -> Self ! ran end),
        ?assertEqual(
            ok,
            receive
                ran -> ok
            after ?WAIT_MS -> timeout
            end
        ),
        ?assertEqual(PoolPid, whereis(Pool))
    end).

submit_without_a_pool_returns_ok_test() ->
    Fun = fun() -> ok end,
    ?assertEqual(ok, rqm_pool:submit_async(rqm_pool_test_no_such_pool, Fun)),
    Dead = spawn(fun() -> ok end),
    MRef = erlang:monitor(process, Dead),
    _ = await_down(MRef),
    ?assertEqual(ok, rqm_pool:submit_async(Dead, Fun)).

size_must_be_positive_test() ->
    ?assertError(function_clause, rqm_pool:start_link(rqm_pool_test_size_zero, 0)),
    ?assertError(function_clause, rqm_pool:start_link(rqm_pool_test_size_bad, many)).

%% ---------------------------------------------------------------------------
%% Load and random interleavings
%% ---------------------------------------------------------------------------

load_never_exceeds_size_test_() ->
    pool_test_("2000 tasks on 8 slots all run, never more than 8 at once", 8, fun(Pool) ->
        Counters = atomics:new(2, []),
        Self = self(),
        N = 2000,
        Task = fun() ->
            ok = note_start(Counters),
            erlang:yield(),
            atomics:sub(Counters, 1, 1),
            Self ! task_done
        end,
        _ = [ok = rqm_pool:submit_async(Pool, Task) || _ <- lists:seq(1, N)],
        ?assertEqual(N, count_messages(task_done, N)),
        ?assert(atomics:get(Counters, 2) =< 8),
        ok = wait_idle(Pool)
    end).

random_interleavings_test_() ->
    pool_test_("random durations, outcomes and submission times keep the invariants", 4, fun(Pool) ->
        Seed = erlang:phash2({erlang:monotonic_time(), self()}),
        try
            random_interleavings(Pool, Seed)
        catch
            Class:Reason:Stack ->
                ?debugFmt("random_interleavings failed with seed ~b", [Seed]),
                erlang:raise(Class, Reason, Stack)
        end
    end).

random_interleavings(Pool, Seed) ->
    _ = rand:seed(exsss, {Seed, Seed, Seed}),
    Counters = atomics:new(2, []),
    Runs = ets:new(rqm_pool_runs, [public, set]),
    Self = self(),
    N = 300,
    Plans = [{Id, rand:uniform(4) - 1, rand:uniform(4)} || Id <- lists:seq(1, N)],
    _ = [
        begin
            ok = rqm_pool:submit_async(Pool, planned_task(Self, Counters, Runs, Plan)),
            case rand:uniform(5) of
                1 -> timer:sleep(rand:uniform(3) - 1);
                _ -> ok
            end
        end
     || Plan <- Plans
    ],
    ?assertEqual(N, count_messages(task_ran, N)),
    ok = wait_idle(Pool),
    ?assert(atomics:get(Counters, 2) =< 4),
    ?assertEqual(lists:seq(1, N), lists:sort([Id || {Id, 1} <- ets:tab2list(Runs)])),
    ?assertEqual(N, ets:info(Runs, size)).

%% A task that records its run, sleeps for Ms, then ends as planned. It
%% reports before it ends, so the test can count it whatever its outcome.
planned_task(Self, Counters, Runs, {Id, Ms, Outcome}) ->
    fun() ->
        ok = note_start(Counters),
        _ = ets:update_counter(Runs, Id, 1, {Id, 0}),
        timer:sleep(Ms),
        atomics:sub(Counters, 1, 1),
        Self ! task_ran,
        case Outcome of
            1 -> ok;
            2 -> error(planned_error);
            3 -> exit(planned_exit);
            4 -> exit(self(), kill)
        end
    end.

%% Counts the task as running, and raises the recorded peak if it is the
%% highest yet.
note_start(Counters) ->
    Now = atomics:add_get(Counters, 1, 1),
    raise_peak(Counters, Now).

raise_peak(Counters, Now) ->
    Peak = atomics:get(Counters, 2),
    case Now > Peak of
        false ->
            ok;
        true ->
            case atomics:compare_exchange(Counters, 2, Peak, Now) of
                ok -> ok;
                _ -> raise_peak(Counters, Now)
            end
    end.

count_messages(_Msg, 0) ->
    0;
count_messages(Msg, Left) ->
    receive
        Msg -> 1 + count_messages(Msg, Left - 1)
    after ?WAIT_MS ->
        0
    end.
