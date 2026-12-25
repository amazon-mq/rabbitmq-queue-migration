%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% Dispatching migration work to the nodes: the node watch that reports a lost
%% node or a failed dispatch to the migration's gatherers, the dispatch
%% processes it starts, the wait for them, and the submission of tasks to the
%% worker pool.
-module(rqm_dispatch).

-include_lib("kernel/include/logger.hrl").

-export([
    start_node_watch/2,
    spawn_dispatch/3,
    stop_node_watch/1,
    wait_for_monitored_processes/2,
    submit_to_worker_pool/1,
    submit_migration_work/1
]).

%% Until stopped, puts an error in each of Gatherers for the first of Nodes
%% to fail, so that a wait for a result that node can no longer send ends, and
%% fails the migration through its usual path, rather than waiting forever
%% (#234). A node fails if it goes down, which a partition looks like too, or
%% if its worker pool exits while it stays connected, as when the plugin or
%% the broker app is stopped on it, since that ends every task it runs (#287).
%% A node that is already down, or runs no worker pool when the watch starts,
%% is reported at once. Either is reported as {node_down, Node}.
%%
%% A dispatch process started through spawn_dispatch/3 that exits other than
%% normally is reported as {dispatch_failed, Node, Reason} (#287). Each node
%% is reported once, for its first failure.
start_node_watch(Gatherers0, Nodes) ->
    Gatherers = lists:flatten([Gatherers0]),
    Self = self(),
    Ref = make_ref(),
    Pool = rqm_config:worker_pool_name(),
    Watch = spawn_link(fun() ->
        _ = [erlang:monitor_node(N, true) || N <- Nodes, N =/= node()],
        Pools = maps:from_list([{erlang:monitor(process, {Pool, N}), N} || N <- Nodes]),
        Self ! {Ref, watching},
        node_watch_loop(Gatherers, Pools, #{})
    end),
    receive
        {Ref, watching} -> Watch
    end.

node_watch_loop(Gatherers, Monitors, Reported) ->
    receive
        {nodedown, Node} ->
            ?LOG_ERROR("rqm: node ~tp went down during the migration", [Node]),
            report(Gatherers, Node, {node_down, Node}, Monitors, Reported);
        {spawn_dispatch, From, Ref, Node, {M, F, A}} ->
            %% Monitored as it starts, so that no exit goes unseen.
            {Pid, MRef} = spawn_monitor(Node, M, F, A),
            From ! {Ref, Pid},
            node_watch_loop(Gatherers, Monitors#{MRef => {dispatch, Node}}, Reported);
        {'DOWN', MRef, process, _, Reason} when is_map_key(MRef, Monitors) ->
            case maps:get(MRef, Monitors) of
                {dispatch, _Node} when Reason =:= normal ->
                    %% It reported, or failed through its own catch.
                    node_watch_loop(Gatherers, maps:remove(MRef, Monitors), Reported);
                {dispatch, Node} when Reason =:= noconnection ->
                    ?LOG_ERROR("rqm: node ~tp went down during the migration", [Node]),
                    report(
                        Gatherers, Node, {node_down, Node}, maps:remove(MRef, Monitors), Reported
                    );
                {dispatch, Node} ->
                    ?LOG_ERROR("rqm: the migration's dispatch on node ~tp failed: ~tp", [
                        Node, Reason
                    ]),
                    report(
                        Gatherers,
                        Node,
                        {dispatch_failed, Node, Reason},
                        maps:remove(MRef, Monitors),
                        Reported
                    );
                Node when Reason =:= noproc ->
                    ?LOG_ERROR(
                        "rqm: the migration worker pool is not running on node ~tp", [Node]
                    ),
                    report(
                        Gatherers, Node, {node_down, Node}, maps:remove(MRef, Monitors), Reported
                    );
                Node ->
                    ?LOG_ERROR(
                        "rqm: the migration worker pool on node ~tp exited during the "
                        "migration: ~tp",
                        [Node, Reason]
                    ),
                    report(
                        Gatherers, Node, {node_down, Node}, maps:remove(MRef, Monitors), Reported
                    )
            end
    end.

report(Gatherers, Node, _Error, Monitors, Reported) when is_map_key(Node, Reported) ->
    node_watch_loop(Gatherers, Monitors, Reported);
report(Gatherers, Node, Error, Monitors, Reported) ->
    lists:foreach(fun(G) -> ok = rqm_gatherer:in(G, {error, Error}) end, Gatherers),
    node_watch_loop(Gatherers, Monitors, Reported#{Node => true}).

%% Spawns M:F(A...) on Node through Watch, which watches it from its start
%% until Watch is stopped. Returns the process and a monitor on it, as
%% spawn_monitor/4 does.
spawn_dispatch(Watch, Node, {M, F, A}) when is_atom(M), is_atom(F), is_list(A) ->
    Ref = make_ref(),
    Watch ! {spawn_dispatch, self(), Ref, Node, {M, F, A}},
    receive
        {Ref, Pid} -> {Pid, erlang:monitor(process, Pid)}
    end.

stop_node_watch(Watch) ->
    true = unlink(Watch),
    true = exit(Watch, kill),
    ok.

submit_to_worker_pool(Fun) ->
    ok = rqm_pool:submit_async(rqm_config:worker_pool_name(), Fun).

%% The task counts as migration work on this node until it ends, so that the
%% listener guard does not resume this node's listeners meanwhile (#285).
submit_migration_work(Fun) ->
    rqm_listener_guard:submit(rqm_config:worker_pool_name(), Fun).

wait_for_monitored_processes(PidsAndRefs, TimeoutMs) when
    is_integer(TimeoutMs) andalso TimeoutMs > 0
->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    % Map Ref -> Pid for quick membership & sanity-check
    % elp:ignore W0036
    RefsMap = maps:from_list([{Ref, Pid} || {Pid, Ref} <- PidsAndRefs]),
    wait_for_monitored_processes_loop(RefsMap, Deadline).

wait_for_monitored_processes_loop(RefsMap, _Deadline) when map_size(RefsMap) =:= 0 ->
    ok;
wait_for_monitored_processes_loop(RefsMap0, Deadline) ->
    Now = erlang:monotonic_time(millisecond),
    Rem = Deadline - Now,
    if
        Rem =< 0 ->
            error(wait_for_processes_timeout);
        true ->
            receive
                {'DOWN', Ref, process, Pid, normal} when is_map_key(Ref, RefsMap0) ->
                    {Pid, RefsMap1} = maps:take(Ref, RefsMap0),
                    wait_for_monitored_processes_loop(RefsMap1, Deadline);
                {'DOWN', Ref, process, Pid, Unexpected} when is_map_key(Ref, RefsMap0) ->
                    {Pid, RefsMap1} = maps:take(Ref, RefsMap0),
                    ?LOG_ERROR("rqm: unexpected monitor result: ~tp", [Unexpected]),
                    wait_for_monitored_processes_loop(RefsMap1, Deadline)
            after Rem ->
                error(wait_for_processes_timeout)
            end
    end.
