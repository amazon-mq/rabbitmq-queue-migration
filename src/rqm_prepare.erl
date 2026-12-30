%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% The coordinator's side of a migration's preparation and restore: it
%% dispatches each node's preparation and collects the results, cleans up
%% after a failed preparation (the snapshots taken, and the listeners of
%% nodes that prepared late), and afterwards dispatches each node's restore
%% and waits for it.
-module(rqm_prepare).

-include("rqm.hrl").
-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").

%% Long enough for rabbitmq_aws to make and retry a DeleteSnapshot request.
-define(PREPARATION_CLEANUP_TIMEOUT_MS, 60000).
%% How long, after a node fails preparation, to wait for the others to finish
%% theirs so that their snapshots can be cleaned up. A tar snapshot is slow.
-define(PREPARATION_CLEANUP_WAIT_MS, 600000).
%% How much longer than a late resume's own erpc timeout the cleanup waits for
%% it, so that the timeout, and the error it logs, come first.
-define(LATE_RESUME_MARGIN_MS, 5000).
%% After a run, how long to wait for every node to restore its listeners
%% (#234). A node that does not restore them in time has them
%% resumed by its listener guard.
-ifdef(TEST).
-define(RESTORE_WAIT_MS, 1000).
-else.
-define(RESTORE_WAIT_MS, 300000).
-endif.
-ifdef(TEST).
-define(PREPARATION_DISPATCH_TIMEOUT_MS, 1000).
-else.
-define(PREPARATION_DISPATCH_TIMEOUT_MS, ?THIRTY_SECONDS_MS).
-endif.

-export([
    pre_migration_preparation/4,
    post_migration_restore/4,
    end_migration_on_nodes/2,
    watch_unsafe_on_nodes/2,
    end_unsafe_migration_on_nodes/2
]).

-ifdef(TEST).
-export([
    start_post_migration_restore_on_each_node/5,
    collect_preparation_results/3,
    dispatch_migration_preparation/5,
    clean_up_preparation_snapshots/1,
    collect_remaining_preparation/7,
    collect_restore_results/4
]).
-endif.

%% Each node deletes the snapshot it took for the migration unless queue work
%% may have started (#298), which only this node's copy of the migration
%% record is sure to show.
end_migration_on_nodes(Nodes, MigrationId) ->
    Started = rqm_prep_snapshots:queue_work_may_have_started(MigrationId),
    {Results, BadNodes} = rpc:multicall(
        Nodes, rqm_listener_guard, coordinator_done, [{self(), MigrationId}, Started]
    ),
    BadNodes =/= [] andalso
        ?LOG_WARNING("rqm: failed to restore listeners on nodes: ~tp", [BadNodes]),
    _ = [
        ?LOG_WARNING("rqm: listener restoration returned error: ~tp", [Error])
     || {error, Error} <- Results
    ],
    ok.

%% An unsafe migration prepares nothing; each node's listener guard only
%% watches its coordinator (#561).
watch_unsafe_on_nodes(Nodes, MigrationId) ->
    multicall_guard(Nodes, watch_unsafe, MigrationId).

%% The end of an unsafe migration, however it ended: nothing is resumed.
end_unsafe_migration_on_nodes(Nodes, MigrationId) ->
    multicall_guard(Nodes, unsafe_done, MigrationId).

multicall_guard(Nodes, Function, MigrationId) ->
    {Results, BadNodes} = rpc:multicall(
        Nodes, rqm_listener_guard, Function, [{self(), MigrationId}]
    ),
    BadNodes =/= [] andalso
        ?LOG_WARNING("rqm: listener guard ~ts failed on nodes: ~tp", [Function, BadNodes]),
    _ = [
        ?LOG_WARNING("rqm: listener guard ~ts returned: ~tp", [Function, Result])
     || Result <- Results, Result =/= ok
    ],
    ok.

pre_migration_preparation(LockId, Nodes, VHost, MigrationId) ->
    ?LOG_DEBUG(
        "rqm: starting pre-migration preparation for vhost ~tp on nodes ~tp",
        [VHost, Nodes]
    ),
    PrepStart = erlang:system_time(second),

    ?LOG_DEBUG("rqm: starting preparation rqm_gatherer"),
    {ok, PrepGatherer} = rqm_gatherer:start_link(),

    ?LOG_DEBUG("rqm: dispatching work to ~w nodes for migration preparation", [length(Nodes)]),
    Watch = rqm_dispatch:start_node_watch(PrepGatherer, Nodes),
    {ok, PreparationState} =
        try
            ok = dispatch_migration_preparation(
                Nodes, PrepGatherer, VHost, MigrationId, {LockId, Nodes}
            ),
            ?LOG_DEBUG("rqm: waiting for all workers to complete for migration preparation"),
            collect_preparation_results(PrepGatherer, length(Nodes), {LockId, Nodes})
        after
            rqm_dispatch:stop_node_watch(Watch)
        end,
    ?LOG_DEBUG("rqm: PreparationState ~tp", [PreparationState]),

    PrepEnd = erlang:system_time(second),
    PrepDuration = PrepEnd - PrepStart,
    ?LOG_DEBUG("rqm: migration preparation duration ~w seconds", [PrepDuration]),

    {ok, PreparationState}.

%% A dispatch that fails, for example because a node's round trip to the
%% gatherer times out, still runs the cleanup a failed preparation runs: the
%% nodes it reached can go on to prepare, suspending their listeners and taking
%% snapshots, after the migration has failed (#291).
dispatch_migration_preparation(Nodes, Gatherer, VHost, MigrationId, Lock) ->
    try
        start_migration_preparation_on_each_node(Nodes, Gatherer, VHost, MigrationId)
    catch
        Class:Reason:Stack ->
            ?LOG_ERROR("rqm: dispatching migration preparation failed: ~tp:~tp", [Class, Reason]),
            ok = start_preparation_cleanup(Gatherer, length(Nodes), #{}, [], Lock),
            erlang:raise(Class, Reason, Stack)
    end.

%% Collects each node's preparation result. When a node fails, the
%% snapshots the other nodes took are cleaned up. No migration work has started,
%% so nothing can be rolled back to them, and nothing else records them. The
%% failure is raised at once, as before, and the cleanup runs in the background:
%% it waits for the nodes still preparing, so it must not hold up the restore of
%% connection listeners. It holds the migration lock until it ends, so that it
%% can resume the listeners of a node whose preparation succeeds late without
%% resuming ones a later migration suspended (#258). Lock is the migration's
%% {LockId, Nodes}.
collect_preparation_results(Gatherer, Count, Lock) ->
    collect_preparation_results(Gatherer, Count, Lock, #{}).

collect_preparation_results(Gatherer, 0, _Lock, Acc) ->
    ok = rqm_gatherer:stop(Gatherer),
    ?LOG_DEBUG("rqm: all workers completed successfully for ~tp", [migration_preparation]),
    {ok, Acc};
collect_preparation_results(Gatherer, Count, Lock, Acc) ->
    case rqm_gatherer:out(Gatherer) of
        empty ->
            %% Every node's task ended, but not every node sent a result, so
            %% a node did not prepare (#234).
            ?LOG_ERROR("rqm: ~b node(s) ended migration preparation without a result", [Count]),
            ok = start_preparation_cleanup(Gatherer, 0, Acc, [], Lock),
            throw({error, {migration_preparation, {missing_results, Count}}});
        {value, {ok, Result}} when is_map(Result) ->
            collect_preparation_results(Gatherer, Count - 1, Lock, maps:merge(Acc, Result));
        {value, {error, Error}} ->
            %% A node that went down after it reported still fails the
            %% migration, but the cleanup must go on waiting for every node
            %% that has not reported yet.
            {Remaining, Down} = still_preparing(Error, Count, Acc),
            ok = start_preparation_cleanup(Gatherer, Remaining, Acc, Down, Lock),
            throw({error, {migration_preparation, Error}})
    end.

%% How many nodes the cleanup still waits for after a failed node's result,
%% and the nodes that went down before they reported.
still_preparing({node_down, Node}, Count, Acc) when is_map_key(Node, Acc) ->
    {Count, []};
still_preparing({node_down, Node}, Count, _Acc) ->
    {Count - 1, [Node]};
still_preparing(_OtherError, Count, _Acc) ->
    {Count - 1, []}.

%% Returns once the cleanup has taken the migration lock, or failed to, or,
%% when it waits for no node, has decided not to: this process releases
%% its own hold when the failure reaches it.
start_preparation_cleanup(Gatherer, Count, Prepared, Down, Lock) ->
    %% The gatherer is linked to this process, which may not exit normally.
    true = unlink(Gatherer),
    Self = self(),
    Ref = make_ref(),
    _ = spawn(fun() ->
        %% The lock is held only so that a late node's listeners can be
        %% resumed; with no node left to wait for, there is none.
        Held = Count > 0 andalso take_cleanup_lock(Lock),
        Self ! {Ref, cleanup_started},
        %% The migration's own node watch stops when the failure reaches it.
        %% A node that goes down while the cleanup waits for it must still be
        %% reported, so that the cleanup, and its hold on the migration lock,
        %% do not wait out the whole deadline for it. This node is not
        %% watched: the cleanup ends with it.
        {_LockId, LockNodes} = Lock,
        Watch = rqm_dispatch:start_node_watch(Gatherer, LockNodes -- [node()]),
        try
            clean_up_failed_preparation(Gatherer, Count, Prepared, Down, Held)
        after
            rqm_dispatch:stop_node_watch(Watch),
            release_cleanup_lock(Lock, Held)
        end
    end),
    receive
        {Ref, cleanup_started} -> ok
    end.

%% Taken under the migration's own requester id, which still holds it, so it
%% does not wait for the migration.
take_cleanup_lock({LockId, Nodes}) ->
    case global:set_lock(LockId, Nodes, ?START_LOCK_RETRIES) of
        true ->
            true;
        false ->
            ?LOG_WARNING(
                "rqm: preparation cleanup could not take the migration lock; "
                "it will not resume listeners on nodes that prepare late"
            ),
            false
    end.

release_cleanup_lock({LockId, Nodes}, true) ->
    global:del_lock(LockId, Nodes);
release_cleanup_lock(_Lock, _Held) ->
    true.

%% Down lists the nodes counted as finished because they went down. One of
%% them may only have been disconnected, and may still prepare; its snapshot is
%% cleaned up, and its listeners resumed, if its result arrives while the
%% cleanup still waits.
clean_up_failed_preparation(Gatherer, Count, Prepared, Down, Held) ->
    Deadline = erlang:monotonic_time(millisecond) + ?PREPARATION_CLEANUP_WAIT_MS,
    ok = clean_up_preparation_snapshots(Prepared),
    {PreparedLater, Resumes} = collect_remaining_preparation(
        Gatherer, Count, {Prepared, Down}, #{}, Deadline, Held, []
    ),
    _ = catch rqm_gatherer:stop(Gatherer),
    ok = await_late_resumes(Resumes),
    clean_up_preparation_snapshots(PreparedLater).

%% A node that prepares after the failure has suspended its listeners, and
%% nothing else resumes them (#258). They are resumed as soon as its result
%% arrives, not once every node has reported (#292), and only while the
%% cleanup holds the migration lock. Each resume runs in a process of its
%% own, so that one that blocks does not stop the cleanup reading the results
%% of other nodes.
start_late_resume(true, Result, Resumes) ->
    {Pid, MRef} = spawn_monitor(fun() -> resume_late_preparation_listeners(Result) end),
    Started = erlang:monotonic_time(millisecond),
    [{Pid, MRef, Started} | Resumes];
start_late_resume(false, _Result, Resumes) ->
    Resumes.

%% The cleanup releases the migration lock only once every resume has ended,
%% so that none can resume listeners a later migration suspended (#258). The
%% wait is bounded by a resume's own timeout, and a margin, from the last one
%% started. A local resume process still running then is killed; a remote call
%% it already sent is not stopped, and may still run, but the node's listener
%% guard refuses it once a newer migration has suspended the node (#462).
await_late_resumes([]) ->
    ok;
await_late_resumes([{_Pid, _MRef, LastStarted} | _] = Resumes) ->
    Deadline = LastStarted + ?PREPARATION_CLEANUP_TIMEOUT_MS + ?LATE_RESUME_MARGIN_MS,
    Monitors = maps:from_list([{MRef, Pid} || {Pid, MRef, _Started} <- Resumes]),
    Left = rqm_proc:await_down(Monitors, Deadline),
    lists:foreach(fun(Pid) -> true = exit(Pid, kill) end, Left).

resume_late_preparation_listeners(PreparedLater) ->
    case maps:keys(PreparedLater) of
        [] ->
            ok;
        Nodes ->
            ?LOG_WARNING(
                "rqm: nodes ~tp prepared after the migration failed; resuming their listeners",
                [Nodes]
            ),
            Results = erpc:multicall(
                Nodes,
                rqm_node_prepare,
                resume_preparation_listeners,
                [PreparedLater],
                ?PREPARATION_CLEANUP_TIMEOUT_MS
            ),
            lists:foreach(
                fun
                    ({_Node, {ok, {ok, _}}}) ->
                        ok;
                    ({Node, Failure}) ->
                        ?LOG_ERROR("rqm: could not resume listeners on ~tp: ~tp", [Node, Failure])
                end,
                lists:zip(Nodes, Results)
            )
    end.

collect_remaining_preparation(_Gatherer, 0, {_Prepared, []}, Acc, _Deadline, _Held, Resumes) ->
    {Acc, Resumes};
collect_remaining_preparation(_Gatherer, 0, {_Prepared, Down}, Acc, _Deadline, _Held, Resumes) ->
    case [N || N <- Down, not is_map_key(N, Acc)] of
        [] ->
            ok;
        Lost ->
            ?LOG_WARNING(
                "rqm: node(s) ~tp went down during migration preparation, any snapshot "
                "they take, and their suspended listeners, are left to their own "
                "listener guards",
                [Lost]
            )
    end,
    {Acc, Resumes};
collect_remaining_preparation(
    Gatherer, Count, {Prepared, Down} = Seen, Acc, Deadline, Held, Resumes
) ->
    Timeout = max(0, Deadline - erlang:monotonic_time(millisecond)),
    try rqm_gatherer:out(Gatherer, Timeout) of
        empty ->
            {Acc, Resumes};
        {value, {ok, Result}} when is_map(Result) ->
            %% A node already counted as down takes no further slot.
            Late = [N || N <- maps:keys(Result), lists:member(N, Down)],
            Next = Count - 1 + length(Late),
            Resumes1 = start_late_resume(Held, Result, Resumes),
            collect_remaining_preparation(
                Gatherer, Next, Seen, maps:merge(Acc, Result), Deadline, Held, Resumes1
            );
        {value, {error, {node_down, Node}}} ->
            %% A node that already reported, or was already counted as down,
            %% is not another node's result.
            case
                is_map_key(Node, Prepared) orelse is_map_key(Node, Acc) orelse
                    lists:member(Node, Down)
            of
                true ->
                    collect_remaining_preparation(
                        Gatherer, Count, Seen, Acc, Deadline, Held, Resumes
                    );
                false ->
                    collect_remaining_preparation(
                        Gatherer,
                        Count - 1,
                        {Prepared, [Node | Down]},
                        Acc,
                        Deadline,
                        Held,
                        Resumes
                    )
            end;
        {value, _Failed} ->
            collect_remaining_preparation(
                Gatherer, Count - 1, Seen, Acc, Deadline, Held, Resumes
            )
    catch
        exit:Reason ->
            ?LOG_WARNING(
                "rqm: ~b node(s) did not finish migration preparation, any snapshot "
                "they take, and their suspended listeners, are left to their own "
                "listener guards: ~tp",
                [Count, Reason]
            ),
            {Acc, Resumes}
    end.

%% Each node cleans up its own snapshot, or tar archive, which is local to it,
%% by its own snapshot mode and cleanup_snapshots_on_success setting.
clean_up_preparation_snapshots(PreparationState0) ->
    PreparationState = maps:filter(
        fun(_Node, NodeState) ->
            maps:get(ebs_snapshot_state, NodeState, <<"none">>) =/= <<"none">>
        end,
        PreparationState0
    ),
    case maps:keys(PreparationState) of
        [] ->
            ok;
        Nodes ->
            ?LOG_WARNING(
                "rqm: preparation failed, nodes ~tp clean up the snapshots they took, "
                "as cleanup_snapshots_on_success says",
                [Nodes]
            ),
            rqm_config:cleanup_snapshots_on_success() orelse
                ?LOG_WARNING(
                    "rqm: cleanup_snapshots_on_success is false, keeping snapshots: ~ts",
                    [lists:join(", ", preparation_snapshot_ids(PreparationState))]
                ),
            Results = erpc:multicall(
                Nodes,
                rqm_node_prepare,
                clean_up_preparation_snapshot,
                [PreparationState],
                ?PREPARATION_CLEANUP_TIMEOUT_MS
            ),
            Kept = lists:filtermap(
                fun
                    ({_Node, {ok, ok}}) ->
                        false;
                    ({Node, {ok, kept}}) ->
                        {true, Node};
                    ({Node, Failure}) ->
                        ?LOG_WARNING(
                            "rqm: could not clean up the snapshot ~ts taken on ~tp: ~tp",
                            [
                                lists:join(
                                    ", ",
                                    preparation_snapshot_ids(maps:with([Node], PreparationState))
                                ),
                                Node,
                                Failure
                            ]
                        ),
                        {true, Node}
                end,
                lists:zip(Nodes, Results)
            ),
            %% Listed in the migration's status, so that an operator can
            %% delete them. A node that was only cut off may still delete its
            %% own, through its listener guard, once it is back (#298).
            rqm_prep_snapshots:record_kept(
                preparation_migration_id(PreparationState),
                [
                    rqm_prep_snapshots:entry(
                        Node, maps:get(ebs_snapshot_state, maps:get(Node, PreparationState))
                    )
                 || Node <- Kept
                ]
            )
    end.

preparation_migration_id(PreparationState) ->
    case [Id || #{migration_id := Id} <- maps:values(PreparationState)] of
        [Id | _] -> Id;
        [] -> undefined
    end.

%% The snapshot ids, or tar archive paths, that preparation took on the nodes
%% in PreparationState, for logging
-spec preparation_snapshot_ids(map()) -> [binary()].
preparation_snapshot_ids(PreparationState) ->
    [
        Id
     || {_Node, Id, _Volume, _Instance} <- rqm_node_prepare:extract_snapshots_from_preparation_state(
            PreparationState
        ),
        Id =/= <<"none">>
    ].

start_migration_preparation_on_each_node(Nodes, PrepGatherer, VHost, MigrationId) ->
    %% This process coordinates the migration. Each node resumes its own
    %% listeners if it is lost (#285).
    Owner = {self(), MigrationId},
    {ok, PidsAndRefs} = start_migration_preparation_on_each_node(
        Nodes, PrepGatherer, VHost, Owner, []
    ),
    ok = rqm_dispatch:wait_for_monitored_processes(PidsAndRefs, ?PREPARATION_DISPATCH_TIMEOUT_MS).

start_migration_preparation_on_each_node([], _PrepGatherer, _VHost, _Owner, Acc) ->
    {ok, Acc};
start_migration_preparation_on_each_node([Node | Rest], PrepGatherer, VHost, Owner, Acc0) ->
    Args = [PrepGatherer, VHost, Owner],
    % elp:ignore W0014
    PidAndRef = spawn_monitor(Node, rqm_node_prepare, start_migration_preparation_on_node, Args),
    Acc1 = [PidAndRef | Acc0],
    start_migration_preparation_on_each_node(Rest, PrepGatherer, VHost, Owner, Acc1).

post_migration_restore(Nodes, PreparationState, VHost, MigrationId) when
    is_map(PreparationState)
->
    ?LOG_DEBUG(
        "rqm: starting post-migration restore for vhost ~tp on nodes ~tp",
        [VHost, Nodes]
    ),
    RestoreStart = erlang:system_time(second),

    ?LOG_DEBUG("rqm: starting post-migration restore rqm_gatherer"),
    {ok, RestoreGatherer} = rqm_gatherer:start_link(),

    ?LOG_DEBUG("rqm: dispatching work to ~w nodes for post-migration restore", [length(Nodes)]),
    Watch = rqm_dispatch:start_node_watch(RestoreGatherer, Nodes),
    Restored =
        try
            ok = start_post_migration_restore_on_each_node(
                Nodes, Watch, RestoreGatherer, PreparationState, VHost
            ),
            ?LOG_DEBUG("rqm: waiting for all workers to complete for post-migration restore"),
            Deadline = erlang:monotonic_time(millisecond) + ?RESTORE_WAIT_MS,
            collect_restore_results(RestoreGatherer, length(Nodes), #{}, Deadline)
        after
            rqm_dispatch:stop_node_watch(Watch)
        end,
    case Restored of
        {ok, RestoreStates} ->
            ?LOG_DEBUG("rqm: RestoreStates ~tp", [RestoreStates]);
        {incomplete, RestoreStates, Reason} ->
            %% The queues are migrated, so the migration still completes.
            %% Each node that did not restore its listeners resumes them
            %% through its guard once its own work ends (#234).
            Missing = Nodes -- maps:keys(RestoreStates),
            ?LOG_WARNING(
                "rqm: nodes ~tp did not restore their listeners after the migration (~tp); "
                "their listener guards resume them",
                [Missing, Reason]
            ),
            ok = end_migration_on_nodes(Missing, MigrationId)
    end,

    RestoreEnd = erlang:system_time(second),
    RestoreDuration = RestoreEnd - RestoreStart,
    ?LOG_DEBUG("rqm: post-migration restore duration ~w seconds", [RestoreDuration]),
    ok.

%% Collects each node's restore result, bounded: a node lost before it
%% reported, a node whose dispatch failed (#480), or one not done by Deadline,
%% leaves the restore incomplete rather than waiting forever (#234). A node lost after it reported does not. The
%% other nodes' results are still collected until Deadline, and an error
%% that a node reports fails the restore, as before. The gatherer is stopped
%% on every path.
collect_restore_results(Gatherer, Count, Acc, Deadline) ->
    try collect_restore_results(Gatherer, Count, Acc, [], Deadline) of
        Result -> Result
    after
        _ = catch rqm_gatherer:stop(Gatherer)
    end.

collect_restore_results(_Gatherer, Count, Acc, [], _Deadline) when Count =< 0 ->
    {ok, Acc};
collect_restore_results(_Gatherer, Count, Acc, [Lost | _], _Deadline) when Count =< 0 ->
    {incomplete, Acc, Lost};
collect_restore_results(Gatherer, Count, Acc, Lost, Deadline) ->
    Timeout = max(0, Deadline - erlang:monotonic_time(millisecond)),
    try rqm_gatherer:out(Gatherer, Timeout) of
        empty ->
            %% Fewer nodes started their restore than were asked to.
            {incomplete, Acc, hd(Lost ++ [missing_results])};
        {value, {ok, Result}} when is_map(Result) ->
            %% A node counted as lost that still reported is not counted again.
            Late = [Down || {node_down, N} = Down <- Lost, is_map_key(N, Result)],
            collect_restore_results(
                Gatherer, Count - 1 + length(Late), maps:merge(Acc, Result), Lost -- Late, Deadline
            );
        {value, {error, {node_down, Node}}} when is_map_key(Node, Acc) ->
            collect_restore_results(Gatherer, Count, Acc, Lost, Deadline);
        {value, {error, {node_down, _} = Down}} ->
            collect_restore_results(Gatherer, Count - 1, Acc, Lost ++ [Down], Deadline);
        {value, {error, {dispatch_failed, _, _} = Failed}} ->
            %% Reported by the node watch: the node's restore never started.
            collect_restore_results(Gatherer, Count - 1, Acc, Lost ++ [Failed], Deadline);
        {value, {error, Error}} ->
            throw({error, {post_migration_restore, Error}})
    catch
        exit:{timeout, _} ->
            {incomplete, Acc, timeout}
    end.

%% Each node's restore is counted on the gatherer here, before its dispatch
%% starts, so that collecting the results waits for every node until the
%% deadline, and the dispatch makes no call back to this node, which could
%% stall while a node is being lost (#480). The dispatch is started through the
%% node watch, which reports it if it fails; nothing waits for it to end.
start_post_migration_restore_on_each_node([], _Watch, _RestoreGatherer, _PreparationState, _VHost) ->
    ok;
start_post_migration_restore_on_each_node(
    [Node | Rest], Watch, RestoreGatherer, PreparationState, VHost
) when
    is_map(PreparationState)
->
    NodePreparationState = maps:get(Node, PreparationState),
    ok = rqm_gatherer:fork(RestoreGatherer),
    Args = [RestoreGatherer, NodePreparationState, VHost],
    {_Pid, MRef} = rqm_dispatch:spawn_dispatch(
        Watch, Node, {rqm_node_prepare, start_post_migration_restore_on_node, Args}
    ),
    true = erlang:demonitor(MRef, [flush]),
    start_post_migration_restore_on_each_node(
        Rest, Watch, RestoreGatherer, PreparationState, VHost
    ).
