%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% Whether the queue migration plugin is ready, on this node and on every
%% running node.
-module(rqm_checks_plugin).

-include("rqm.hrl").
-include("rqm_checks.hrl").

-export([
    check_plugin_ready_on_all_nodes/0,
    local_plugin_status/0
]).

%% @doc Check that the rabbitmq_queue_migration plugin is `ready` on every
%% running cluster node.
%%
%% Local node: call rqm_init_state:status/0 directly.
%% Remote nodes: erpc:call with a 5-second timeout. Any non-`ready` outcome -
%% including erpc errors such as `{erpc, timeout}` or `{erpc, noconnection}` -
%% is reported here so that a migration is never started while we cannot
%% confirm a peer's plugin readiness.
-spec check_plugin_ready_on_all_nodes() ->
    ok
    | {error, {plugin_not_ready_on_nodes, [{node(), atom() | {rpc_error, term()}}]}}.
check_plugin_ready_on_all_nodes() ->
    Nodes = rabbit_nodes:list_running(),
    Results = [{N, plugin_status_on(N)} || N <- Nodes],
    BadNodes = [{N, S} || {N, S} <- Results, S =/= ready],
    case BadNodes of
        [] -> ok;
        _ -> {error, {plugin_not_ready_on_nodes, BadNodes}}
    end.

plugin_status_on(Node) when Node =:= node() ->
    local_plugin_status();
plugin_status_on(Node) ->
    try
        erpc:call(Node, rqm_init_state, status, [], ?STATUS_CALL_TIMEOUT_MS)
    catch
        error:{erpc, Reason} -> {rpc_error, Reason};
        Class:Reason -> {rpc_error, {Class, Reason}}
    end.

%% @doc The plugin's state on this node, without raising. The local
%% init-state server may not be running, before the plugin has started it or
%% after it stops, or, when the plugin failed to start at broker boot, until
%% the plugin is disabled and enabled (#341). Report that as
%% rqm_mgmt:service_available/2 does: `failed' after a failed start,
%% `unavailable' otherwise.
-spec local_plugin_status() -> initializing | ready | failed | unavailable.
local_plugin_status() ->
    try
        rqm_init_state:status()
    catch
        exit:{Reason, _} when
            Reason =:= noproc; Reason =:= timeout; Reason =:= shutdown; Reason =:= normal
        ->
            case rqm_init_state:start_failure_detail() of
                undefined -> unavailable;
                _ -> failed
            end
    end.
