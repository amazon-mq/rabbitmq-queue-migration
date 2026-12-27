%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% Process helpers shared by the plugin's modules. They use only OTP calls,
%% so that any module can use them.
-module(rqm_proc).

-export([
    remote_alive/2,
    await_down/2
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
