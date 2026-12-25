%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% Process helpers shared by the plugin's modules. They use only OTP calls,
%% so that any module can use them.
-module(rqm_proc).

-export([
    remote_alive/2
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
