%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% Migration checks of the cluster and node state: the shovel plugin, Khepri,
%% the relaxed checks setting, snapshots, partitions and running nodes.
-module(rqm_checks_cluster).

-export([
    check_shovel_plugin/0,
    shovel_supervisor_status/0,
    check_khepri_disabled/0,
    check_relaxed_checks_setting/0,
    check_snapshot_not_in_progress/0,
    check_cluster_partitions/0,
    check_snapshot_permitted_on_all_nodes/0
]).

-include("rqm.hrl").
-include("rqm_checks.hrl").

-include_lib("kernel/include/logger.hrl").

%%----------------------------------------------------------------------------
%% API
%%----------------------------------------------------------------------------

%% @doc Check if rabbitmq_shovel plugin is enabled, and that its dynamic
%% shovel supervisor is running on every running node.
%% This plugin is required for queue migration to work properly. On RabbitMQ
%% 3.13, a mirrored_supervisor crash (rabbitmq/rabbitmq-server#15229) can shut
%% the dynamic shovel supervisor down on a node for good; every shovel that
%% node then starts fails, so every non-empty queue it leads would fail to
%% migrate (#136). A node that does not answer is reported too, as the plugin
%% readiness check does. A node where the shovel plugin is not running is not
%% reported: as before, only the local node's plugins are checked.
-spec check_shovel_plugin() ->
    ok
    | {error,
        shovel_plugin_not_enabled
        | {shovel_supervisor_not_running, [{node(), stopped | {rpc_error, term()}}]}}.
check_shovel_plugin() ->
    ActivePlugins = rabbit_plugins:active(),
    case lists:member(rabbitmq_shovel, ActivePlugins) of
        true ->
            Nodes = rabbit_nodes:list_running(),
            Results = erpc:multicall(
                Nodes, ?MODULE, shovel_supervisor_status, [], ?STATUS_CALL_TIMEOUT_MS
            ),
            BadNodes = [
                {N, S}
             || {N, R} <- lists:zip(Nodes, Results),
                S <- [shovel_supervisor_answer(R)],
                S =/= running,
                S =/= not_enabled
            ],
            shovel_supervisors_running(BadNodes);
        false ->
            {error, shovel_plugin_not_enabled}
    end.

shovel_supervisors_running([]) ->
    ok;
shovel_supervisors_running([_ | _] = BadNodes) ->
    {error, {shovel_supervisor_not_running, BadNodes}}.

shovel_supervisor_answer({ok, Status}) -> Status;
shovel_supervisor_answer({error, {erpc, Reason}}) -> {rpc_error, Reason};
shovel_supervisor_answer({Class, Reason}) -> {rpc_error, {Class, Reason}}.

%% @doc On this node: whether the shovel plugin runs, and if so whether its
%% dynamic shovel supervisor is running, with both of the mirrored
%% supervisor's processes that a shovel start uses. A supervisor that is
%% shutting down does not answer in time, and counts as stopped.
-spec shovel_supervisor_status() -> running | stopped | not_enabled.
shovel_supervisor_status() ->
    case whereis(rabbit_shovel_sup) of
        undefined ->
            not_enabled;
        _ShovelSup ->
            dyn_worker_supervisor_status(whereis(rabbit_shovel_dyn_worker_sup_sup))
    end.

dyn_worker_supervisor_status(undefined) ->
    stopped;
dyn_worker_supervisor_status(Sup) ->
    shovel_supervisor_children(Sup).

shovel_supervisor_children(Sup) ->
    try gen_server:call(Sup, which_children, 3000) of
        Children ->
            Live = [Id || {Id, Pid, _, _} <- Children, is_pid(Pid)],
            case lists:member(delegate, Live) andalso lists:member(mirroring, Live) of
                true -> running;
                false -> stopped
            end
    catch
        exit:_ -> stopped
    end.

%% @doc Check if khepri_db is disabled.
%% Khepri must be disabled for queue migration to work properly.
-spec check_khepri_disabled() -> ok | {error, khepri_enabled}.
check_khepri_disabled() ->
    case rabbit_khepri:is_enabled() of
        false -> ok;
        true -> {error, khepri_enabled}
    end.

%% @doc Check if quorum_relaxed_checks_on_redeclaration is enabled.
%% This setting is required for queue migration to work properly as it allows
%% applications to continue declaring queues as classic after migration to quorum.
-spec check_relaxed_checks_setting() -> {ok, enabled} | {error, disabled}.
check_relaxed_checks_setting() ->
    case rabbit_misc:get_env(rabbit, quorum_relaxed_checks_on_redeclaration, false) of
        true -> {ok, enabled};
        false -> {error, disabled}
    end.

%% @doc Check, on every running node, that no EBS snapshot of the node's data
%% volume is in progress, since preparation snapshots every node's volume
%% (#227). Reports the first node found with one, adding `node' to its
%% details. A remote node that cannot be checked within 30 seconds is logged
%% and passes, as a node passes when EC2 does not answer it. This node is
%% checked in the calling process with no deadline, as before, so a slow
%% answer for its own volume is still waited for.
-spec check_snapshot_not_in_progress() -> ok | {error, {snapshot_in_progress, map()}}.
check_snapshot_not_in_progress() ->
    Deadline = erlang:monotonic_time(millisecond) + ?THIRTY_SECONDS_MS,
    Remote = rabbit_nodes:list_running() -- [node()],
    Requests = [
        {Node, erpc:send_request(Node, rqm_snapshot, check_no_snapshots_in_progress, [])}
     || Node <- Remote
    ],
    Local = rqm_snapshot:check_no_snapshots_in_progress(),
    first_snapshot_in_progress([
        {node(), {ok, Local}}
        | [{Node, remote_result(Request, Deadline)} || {Node, Request} <- Requests]
    ]).

remote_result(Request, Deadline) ->
    try
        {ok, erpc:receive_response(Request, {abs, Deadline})}
    catch
        Class:Reason -> {Class, Reason}
    end.

first_snapshot_in_progress([]) ->
    ok;
first_snapshot_in_progress([{_Node, {ok, ok}} | Rest]) ->
    first_snapshot_in_progress(Rest);
first_snapshot_in_progress([{Node, {ok, {error, {snapshot_in_progress, Details}}}} | _]) ->
    {error, {snapshot_in_progress, Details#{node => Node}}};
first_snapshot_in_progress([{Node, Result} | Rest]) ->
    ?LOG_WARNING("rqm: snapshots in progress not checked on node ~tp: ~tp", [Node, Result]),
    first_snapshot_in_progress(Rest).

%% @doc Check if cluster has any partitions and all nodes are up.
%% Returns ok if no partitions detected, {error, nodes_down| or {error, partitions_detected} otherwise
-spec check_cluster_partitions() ->
    {ok, [node()]} | {error, nodes_down} | {error, partitions_detected} | {error, nodes_not_booted}.
check_cluster_partitions() ->
    M = sets:from_list(rabbit_nodes:list_members(), [{version, 2}]),
    R = sets:from_list(rabbit_nodes:list_running(), [{version, 2}]),
    NodesHealthy = sets:is_subset(M, R) andalso sets:is_subset(R, M),
    case {NodesHealthy, rabbit_node_monitor:partitions()} of
        {true, []} ->
            % All nodes running and no partitions, now check if all are fully booted
            RunningNodes = sets:to_list(R),
            %% Bounded, like every other call the start makes while it
            %% holds the migration lock; a failed answer counts as not booted
            %% (#316).
            AllBooted = lists:all(
                fun(Result) -> Result =:= {ok, true} end,
                erpc:multicall(RunningNodes, rabbit, is_booted, [], ?CHECK_CALL_TIMEOUT_MS)
            ),
            booted_nodes(AllBooted, RunningNodes);
        {false, _} ->
            {error, nodes_down};
        {_, _Partitions} ->
            {error, partitions_detected}
    end.

booted_nodes(true, RunningNodes) ->
    {ok, RunningNodes};
booted_nodes(false, _RunningNodes) ->
    {error, nodes_not_booted}.

%% @doc Check, on every running node, that EC2 does not refuse the node's
%% migration snapshot, using a DryRun of the real request, that the node has
%% AWS credentials, and that its data volume can be found. Catching any of
%% these here avoids disconnecting every client first, which migration
%% preparation does before it takes the snapshots. A refusal is reported
%% first, then missing credentials, then a missing volume; the others found
%% are logged. A node that cannot be checked is logged and passes, like a dry
%% run that did not complete.
-spec check_snapshot_permitted_on_all_nodes() ->
    ok
    | {error, {snapshot_not_permitted_on_nodes, [node()]}}
    | {error, {no_aws_credentials_on_nodes, [node()]}}
    | {error, {data_volume_not_found_on_nodes, [{node(), rqm_snapshot:data_volume_not_found()}]}}.
check_snapshot_permitted_on_all_nodes() ->
    Nodes = rabbit_nodes:list_running(),
    Results = lists:zip(
        Nodes,
        erpc:multicall(Nodes, rqm_snapshot, check_snapshot_permitted, [], ?THIRTY_SECONDS_MS)
    ),
    Failures = lists:filtermap(fun failed_node/1, Results),
    Errors = [
        {error, {Kind, Items}}
     || {Kind, Items} <- [
            {snapshot_not_permitted_on_nodes, [N || {N, not_permitted} <- Failures]},
            {no_aws_credentials_on_nodes, [N || {N, no_aws_credentials} <- Failures]},
            {data_volume_not_found_on_nodes, [
                {N, Details}
             || {N, {data_volume_not_found, Details}} <- Failures
            ]}
        ],
        Items =/= []
    ],
    case Errors of
        [] ->
            ok;
        [First | Others] ->
            _ = [
                ?LOG_ERROR("rqm: ~ts", [rqm_checks_format:format_validation_error(E)])
             || E <- Others
            ],
            First
    end.

failed_node({_Node, {ok, ok}}) ->
    false;
failed_node({Node, {ok, {error, {snapshot_not_permitted, _}}}}) ->
    {true, {Node, not_permitted}};
failed_node({Node, {ok, {error, no_aws_credentials}}}) ->
    {true, {Node, no_aws_credentials}};
failed_node({Node, {ok, {error, {data_volume_not_found, Details}}}}) ->
    {true, {Node, {data_volume_not_found, Details}}};
failed_node({Node, Result}) ->
    ?LOG_WARNING("rqm: snapshot permissions not checked on node ~tp: ~tp", [Node, Result]),
    false.
