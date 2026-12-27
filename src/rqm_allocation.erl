%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% How a batch is split across the nodes: each node's share of the run,
%% capped at the queues it leads, and kept balanced enough for the next
%% start's leader balance check.
-module(rqm_allocation).

-include("rqm.hrl").
-include_lib("kernel/include/logger.hrl").

-export([
    compute_node_allocations/2
]).

%% Each node's share of the run. With a batch size, the batch is split evenly
%% across the nodes, as before, but no node gets more than the number of the
%% run's queues it leads, and the spare goes to nodes that lead more. Splitting
%% without that cap could give every share to nodes that lead none of the
%% queues. If the split would leave the leaders too uneven for the next start
%% to pass the leader balance check, queues are moved from the shares of the
%% nodes that would lead the fewest to the nodes that would lead the most,
%% one at a time, until it passes or no move helps (#188). If no move helps,
%% the nodes that lead the fewest queues, all of which this run can take, are
%% drained: the check does not count a node left leading none. If neither
%% gets the split to pass, the even split is kept and a warning is logged
%% (#217). The check counts the queues a run skips too, since they stay
%% classic queues. Each node then picks its share in batch_order among the
%% queues it leads.
compute_node_allocations(
    Nodes,
    #migration_opts{
        vhost = VHost,
        batch_size = BatchSize,
        queue_names = QueueNames,
        unsuitable_queues = UnsuitableQueues
    }
) ->
    case rqm_checks_queue_set:batch_limit(BatchSize, QueueNames) of
        all ->
            [{Node, all} || Node <- Nodes];
        Limit ->
            batch_allocations(Nodes, VHost, QueueNames, UnsuitableQueues, Limit)
    end.

batch_allocations(Nodes, VHost, QueueNames, UnsuitableQueues, Limit) ->
    AllQueues = rqm_checks_queue_set:migration_queues(VHost, QueueNames),
    Led = count_by_leader(rqm_checks_queue_set:exclude_skipped(AllQueues, UnsuitableQueues)),
    Held = maps:merge(maps:from_keys(Nodes, 0), count_by_leader(AllQueues)),
    Shares0 = spread_batch(Nodes, Led, Limit, maps:from_keys(Nodes, 0)),
    Shares = balanced_shares(Nodes, Led, Held, Limit, Shares0, VHost),
    [{N, maps:get(N, Shares)} || N <- Nodes].

%% The even split moved towards balance, or else with the lightest nodes
%% drained, or else as it is.
balanced_shares(Nodes, Led, Held, Limit, Shares0, VHost) ->
    case keep_leaders_balanced(Nodes, Led, Held, Shares0) of
        {balanced, Balanced} -> Balanced;
        unbalanced -> drained_shares(Nodes, Led, Held, Limit, Shares0, VHost)
    end.

drained_shares(Nodes, Led, Held, Limit, Shares0, VHost) ->
    case drain_lightest_nodes(Nodes, Led, Held, Limit) of
        {balanced, Drained} ->
            Drained;
        unbalanced ->
            ok = warn_leaders_unbalanced(VHost, Nodes, Held, Shares0),
            Shares0
    end.

%% The nodes that hold queues and whose every queue this run can take, fewest
%% first, are drained one more at a time while their queues fit in the batch.
%% The rest of the batch is split over the other nodes as above. The first
%% split that passes the leader balance check is used.
drain_lightest_nodes(Nodes, Led, Held, Limit) ->
    Drainable = [
        N
     || {_, _, N} <- lists:sort([
            {maps:get(N, Held), I, N}
         || {I, N} <- lists:enumerate(Nodes),
            maps:get(N, Held) > 0,
            maps:get(N, Led, 0) =:= maps:get(N, Held)
        ])
    ],
    drain_lightest_nodes(Nodes, Led, Held, Limit, Drainable, #{}).

drain_lightest_nodes(_Nodes, _Led, _Held, _Left, [], _Drained) ->
    unbalanced;
drain_lightest_nodes(Nodes, Led, Held, Left, [Node | Drainable], Drained0) ->
    case maps:get(Node, Held) of
        Count when Count =< Left ->
            drain_rest(Nodes, Led, Held, Left - Count, Drainable, Drained0#{Node => Count});
        Count when Count > Left ->
            unbalanced
    end.

%% The rest of the batch split over the nodes not drained, or, if that does
%% not pass the check, one more node drained.
drain_rest(Nodes, Led, Held, Left, Drainable, Drained) ->
    Rest = [N || N <- Nodes, not is_map_key(N, Drained)],
    RestShares0 = spread_batch(Rest, Led, Left, maps:from_keys(Rest, 0)),
    case keep_leaders_balanced(Rest, Led, Held, RestShares0) of
        {balanced, RestShares} -> {balanced, maps:merge(RestShares, Drained)};
        unbalanced -> drain_lightest_nodes(Nodes, Led, Held, Left, Drainable, Drained)
    end.

warn_leaders_unbalanced(VHost, Nodes, Held, Shares) ->
    ?LOG_WARNING(
        "rqm: no split of the batch of ~b queues in vhost ~tp across the nodes keeps queue "
        "leaders balanced. After this run the nodes would lead ~tp classic queues, so the "
        "next start may fail the leader balance check",
        [
            lists:sum(maps:values(Shares)),
            VHost,
            maps:from_list([{N, maps:get(N, Held) - maps:get(N, Shares)} || N <- Nodes])
        ]
    ).

count_by_leader(Queues) ->
    lists:foldl(
        fun(Q, Acc) -> maps:update_with(amqqueue:qnode(Q), fun(C) -> C + 1 end, 1, Acc) end,
        #{},
        Queues
    ).

%% Hand out the batch one queue per node per round, in node order, skipping
%% nodes that have no more queues to give.
spread_batch(Nodes, Led, Left, Shares) ->
    case [N || N <- Nodes, maps:get(N, Shares) < maps:get(N, Led, 0)] of
        Open when Left > 0, Open =/= [] ->
            Given = lists:sublist(Open, Left),
            Shares1 = lists:foldl(
                fun(N, Acc) -> maps:update_with(N, fun(C) -> C + 1 end, Acc) end, Shares, Given
            ),
            spread_batch(Nodes, Led, Left - length(Given), Shares1);
        _ ->
            Shares
    end.

%% Held counts each node's queues as the leader balance check does, Led those
%% it can give to this run. Each move takes a queue from the share of the node
%% that would be left leading the fewest and gives it to the node that would
%% be left leading the most and can still give one, so the batch size is kept.
%% Moves between nodes that would still lead queues are tried first: the
%% check does not count a node left leading none, and taking from it makes the
%% check count it again, with one queue.
keep_leaders_balanced(Nodes, Led, Held, Shares) ->
    Remaining = fun(N) -> maps:get(N, Held) - maps:get(N, Shares) end,
    case rqm_checks_queue_set:leaders_balanced(maps:from_list([{N, Remaining(N)} || N <- Nodes])) of
        true ->
            {balanced, Shares};
        false ->
            Givers = [N || N <- Nodes, maps:get(N, Shares) > 0],
            Takers = [N || N <- Nodes, maps:get(N, Led, 0) > maps:get(N, Shares)],
            Move = leader_move_keeping_queues(Remaining, Givers, Takers),
            apply_leader_move(Move, Nodes, Led, Held, Shares)
    end.

leader_move_keeping_queues(Remaining, Givers, Takers) ->
    case leader_move(Remaining, [N || N <- Givers, Remaining(N) > 0], Takers) of
        false -> leader_move(Remaining, Givers, Takers);
        {_From, _To} = Move -> Move
    end.

apply_leader_move({From, To}, Nodes, Led, Held, Shares) ->
    Shares1 = Shares#{
        From := maps:get(From, Shares) - 1,
        To := maps:get(To, Shares) + 1
    },
    keep_leaders_balanced(Nodes, Led, Held, Shares1);
apply_leader_move(false, _Nodes, _Led, _Held, _Shares) ->
    unbalanced.

%% The move from the giver left leading the fewest to the taker left leading
%% the most, if it narrows the gap between them.
leader_move(_Remaining, [], _Takers) ->
    false;
leader_move(_Remaining, _Givers, []) ->
    false;
leader_move(Remaining, Givers, Takers) ->
    From = min_by(Remaining, Givers),
    To = max_by(Remaining, Takers),
    case Remaining(To) - Remaining(From) > 1 of
        true -> {From, To};
        false -> false
    end.

%% The first of Nodes with the smallest, or largest, value of F.
min_by(F, [First | Rest]) ->
    lists:foldl(
        fun(N, Best) ->
            case F(N) < F(Best) of
                true -> N;
                false -> Best
            end
        end,
        First,
        Rest
    ).

max_by(F, [First | Rest]) ->
    lists:foldl(
        fun(N, Best) ->
            case F(N) > F(Best) of
                true -> N;
                false -> Best
            end
        end,
        First,
        Rest
    ).
