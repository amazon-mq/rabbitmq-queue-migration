%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% Process helpers shared by the plugin's modules. They use only OTP calls,
%% so that any module can use them.
-module(rqm_proc).

-export([
    remote_alive/2,
    await_down/2,
    run/2,
    run_all/2,
    stop/3
]).

%% @doc Whether Pid is running, asking its node with a bounded call if it is
%% remote; unreachable if that node does not answer in TimeoutMs.
-spec remote_alive(pid(), timeout()) -> boolean() | unreachable.
remote_alive(Pid, _TimeoutMs) when node(Pid) =:= node() ->
    is_process_alive(Pid);
remote_alive(Pid, TimeoutMs) ->
    try
        erpc:call(node(Pid), erlang, is_process_alive, [Pid], TimeoutMs)
    catch
        _:_ -> unreachable
    end.

%% @doc Wait until Deadline, a monotonic time in milliseconds, for the
%% processes monitored by the keys of Monitors to exit. Returns the values of
%% the monitors still running then, which are removed, with any DOWN message
%% already sent. Ending them is the caller's choice.
-spec await_down(#{reference() => Value}, integer()) -> [Value].
await_down(Monitors, _Deadline) when map_size(Monitors) =:= 0 ->
    [];
await_down(Monitors, Deadline) ->
    Timeout = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {'DOWN', MRef, process, _, _} when is_map_key(MRef, Monitors) ->
            await_down(maps:remove(MRef, Monitors), Deadline)
    after Timeout ->
        _ = [erlang:demonitor(MRef, [flush]) || MRef <- maps:keys(Monitors)],
        maps:values(Monitors)
    end.

%% @doc Run Fun in a process of its own, killed if it takes longer than
%% Timeout. Returns {ok, Result}, or {'EXIT', Reason} if Fun raised (as
%% catch gives it) or its process exited; a thrown value is {ok, Thrown}. A
%% result sent just before the kill is dropped.
-spec run(fun(() -> T), timeout()) -> {ok, T} | {'EXIT', term()} | timeout.
run(Fun, Timeout) ->
    Caller = self(),
    Ref = make_ref(),
    {Pid, MRef} = spawn_monitor(fun() -> Caller ! {self(), Ref, catch Fun()} end),
    receive
        {Pid, Ref, {'EXIT', _} = Exit} ->
            true = erlang:demonitor(MRef, [flush]),
            Exit;
        {Pid, Ref, Result} ->
            true = erlang:demonitor(MRef, [flush]),
            {ok, Result};
        {'DOWN', MRef, process, Pid, Reason} ->
            {'EXIT', Reason}
    after Timeout ->
        _ = stop(Pid, MRef, Ref),
        timeout
    end.

%% @doc Run each of Funs in a process of its own, all at once, and wait for
%% them for TimeoutMs from when the last one started, taking each answer as
%% it arrives. Returns, in the order of Funs, {ok, Result}, {down, Reason}
%% for a process that exited without a result, or timeout for one killed at
%% the deadline. A result sent just before the kill is kept.
-spec run_all([fun(() -> T)], non_neg_integer()) -> [{ok, T} | {down, term()} | timeout].
run_all(Funs, TimeoutMs) ->
    Caller = self(),
    Ref = make_ref(),
    Runs = [spawn_monitor(fun() -> Caller ! {self(), Ref, Fun()} end) || Fun <- Funs],
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    Done = await_runs(Ref, maps:from_list(Runs), Deadline, #{}),
    [maps:get(Pid, Done) || {Pid, _MRef} <- Runs].

await_runs(_Ref, Pending, _Deadline, Done) when map_size(Pending) =:= 0 ->
    Done;
await_runs(Ref, Pending, Deadline, Done) ->
    Timeout = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Pid, Ref, Result} when is_map_key(Pid, Pending) ->
            true = erlang:demonitor(maps:get(Pid, Pending), [flush]),
            await_runs(Ref, maps:remove(Pid, Pending), Deadline, Done#{Pid => {ok, Result}});
        {'DOWN', _MRef, process, Pid, Reason} when is_map_key(Pid, Pending) ->
            await_runs(Ref, maps:remove(Pid, Pending), Deadline, Done#{Pid => {down, Reason}})
    after Timeout ->
        maps:fold(
            fun(Pid, MRef, Acc) -> Acc#{Pid => stopped_run(stop(Pid, MRef, Ref))} end,
            Done,
            Pending
        )
    end.

stopped_run({ok, _} = Late) -> Late;
stopped_run(none) -> timeout.

%% @doc Kill Pid, monitored by MRef, and wait for it to be gone. Returns the
%% result it sent as {Pid, Ref, Result} just before, if any, taking it out of
%% the mailbox; its messages arrive before its DOWN, so none can come later.
-spec stop(pid(), reference(), reference()) -> {ok, term()} | none.
stop(Pid, MRef, Ref) ->
    true = exit(Pid, kill),
    receive
        {'DOWN', MRef, process, Pid, _} -> ok
    end,
    receive
        {Pid, Ref, Result} -> {ok, Result}
    after 0 -> none
    end.
