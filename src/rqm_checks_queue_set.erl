%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% Which queues a migration covers, how many, and how their leaders are
%% spread across the nodes.
-module(rqm_checks_queue_set).

-export([
    vhost_queues/1,
    migration_queues/2,
    select_migration_queues/2,
    select_migration_queues/3,
    exclude_skipped/2,
    batch_limit/2,
    queue_info/3,
    check_leader_balance/2,
    check_leader_balance/3,
    leader_balance/3,
    leaders_balanced/1,
    check_eligible_queue_count/1,
    check_eligible_queue_count/2
]).

%% Exported for testing
-ifdef(TEST).
-export([
    check_balance/3,
    unmatched_queue_names/2
]).
-endif.

-include("rqm.hrl").

-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").
-include_lib("rabbit/include/amqqueue.hrl").

%% @doc Check if the leaders of the queues this migration would move are
%% relatively well balanced across cluster nodes.
%% Returns {ok, balanced} if leaders are well distributed,
%% {error, {imbalanced, Details}} if not balanced enough for migration.
-spec check_leader_balance(rabbit_types:vhost(), undefined | [binary()]) ->
    {ok, balanced} | {error, {imbalanced, map()}}.
check_leader_balance(VHost, QueueNames) ->
    check_leader_balance(VHost, QueueNames, rqm_config:max_imbalance_ratio()).

%% @doc Check leader balance with custom imbalance ratio threshold.
-spec check_leader_balance(rabbit_types:vhost(), undefined | [binary()], float()) ->
    {ok, balanced} | {error, {imbalanced, map()}}.
check_leader_balance(VHost, QueueNames, MaxImbalanceRatio) ->
    leader_balance(QueueNames, MaxImbalanceRatio, vhost_queues(VHost)).

%% As check_leader_balance/3, over VHostQueues from vhost_queues/1.
leader_balance(QueueNames, MaxImbalanceRatio, VHostQueues) ->
    ClassicQueues = select_migration_queues(VHostQueues, QueueNames),
    QueueCount = length(ClassicQueues),
    case QueueCount < rqm_config:min_queues_for_balance_check() of
        true ->
            ?LOG_DEBUG(
                "rqm: leader balance check: only ~tp queues found, "
                "skipping balance check",
                [QueueCount]
            ),
            {ok, balanced};
        false ->
            Distribution = analyze_leader_distribution(ClassicQueues),
            check_balance(Distribution, MaxImbalanceRatio, QueueCount)
    end.

%% @doc Check if mirrored classic queues have more messages than is allowed.
%% Returns ok if no queue has too many messages.
%% {error, Details} if one or more queues have too many messages.
%%----------------------------------------------------------------------------
%% Internal functions
%%----------------------------------------------------------------------------

%% @doc The queues a migration of this vhost would move, cluster-wide: see
%% rqm_util:migration_eligibility/1, limited to QueueNames when given. Every
%% pre-migration check uses this set, so queues the migration would not move
%% never block it or get skipped records.
-spec migration_queues(rabbit_types:vhost(), undefined | [binary()]) -> [amqqueue:amqqueue()].
migration_queues(VHost, QueueNames) ->
    select_migration_queues(vhost_queues(VHost), QueueNames).

%% @doc VHost's classic queues, read once. The checks that take this list,
%% as VHostQueues, select from it as migration_queues/2 selects from its own
%% read, so /check reads it once and every per-queue row and system check of
%% its response sees the same queues, however queues change meanwhile (#278).
-spec vhost_queues(rabbit_types:vhost()) -> [amqqueue:amqqueue()].
vhost_queues(VHost) ->
    rqm_db_queue:get_all_by_vhost_and_type(VHost, rabbit_classic_queue).

%% @doc The queues in VHostQueues, from vhost_queues/1, that a migration
%% would move, limited to QueueNames when given.
-spec select_migration_queues([amqqueue:amqqueue()], undefined | [binary()]) ->
    [amqqueue:amqqueue()].
select_migration_queues(VHostQueues, QueueNames) ->
    select_migration_queues(VHostQueues, QueueNames, fun(_Q, _Reason) -> ok end).

%% @doc The queues in Queues that a migration would move, limited to
%% QueueNames when given. OnIneligible is called with each queue that cannot
%% be migrated and the reason. The checks and the workers both select with
%% this, so the checks cover exactly the queues the workers move.
-spec select_migration_queues(
    [amqqueue:amqqueue()],
    undefined | [binary()],
    fun((amqqueue:amqqueue(), atom()) -> term())
) -> [amqqueue:amqqueue()].
select_migration_queues(Queues, QueueNames, OnIneligible) ->
    Eligible = lists:filter(
        fun(Q) ->
            case rqm_util:migration_eligibility(Q) of
                ok ->
                    true;
                {error, Reason} ->
                    _ = OnIneligible(Q, Reason),
                    false
            end
        end,
        Queues
    ),
    rqm_util:filter_by_queue_names(Eligible, QueueNames).

%% @doc Queues less those a run skips. A queue can have several
%% unsuitable_queue records, one per issue.
-spec exclude_skipped([amqqueue:amqqueue()], [#unsuitable_queue{}]) -> [amqqueue:amqqueue()].
exclude_skipped(Queues, []) ->
    Queues;
exclude_skipped(Queues, UnsuitableQueues) ->
    Skipped = sets:from_list(
        [R#unsuitable_queue.resource || R <- UnsuitableQueues], [{version, 2}]
    ),
    [Q || Q <- Queues, not sets:is_element(amqqueue:get_name(Q), Skipped)].

%% @doc The most queues a run, or a node's share of it, migrates:
%% queue_names overrides batch_size. A node's share can be 0.
-spec batch_limit(all | non_neg_integer(), undefined | [binary()]) -> all | non_neg_integer().
batch_limit(_BatchSize, QueueNames) when is_list(QueueNames) ->
    all;
batch_limit(BatchSize, undefined) ->
    BatchSize.

%% @doc Analyze the distribution of queue leaders across cluster nodes
-spec analyze_leader_distribution([amqqueue:amqqueue()]) -> #{node() => non_neg_integer()}.
analyze_leader_distribution(Queues) ->
    % Get all cluster nodes first to ensure we account for nodes with zero queues
    ClusterNodes = rabbit_nodes:list_running(),
    % Initialize distribution map with all nodes set to 0
    InitialDistribution = maps:from_list([{Node, 0} || Node <- ClusterNodes]),
    % Count queues per leader node
    Distribution = lists:foldl(
        fun(Queue, Acc) ->
            LeaderNode = amqqueue:qnode(Queue),
            case LeaderNode of
                undefined ->
                    % Skip queues without clear leader
                    Acc;
                Node ->
                    maps:update_with(Node, fun(Count) -> Count + 1 end, 1, Acc)
            end
        end,
        InitialDistribution,
        Queues
    ),
    % Log current distribution
    ?LOG_DEBUG("rqm: leader balance check: current distribution:"),
    maps:fold(
        fun(Node, Count, _) ->
            ?LOG_DEBUG("  ~tp: ~tp queues", [Node, Count])
        end,
        ok,
        Distribution
    ),
    Distribution.

%% @doc Check if the leader distribution is balanced enough for migration
-spec check_balance(#{node() => non_neg_integer()}, float(), non_neg_integer()) ->
    {ok, balanced} | {error, {imbalanced, map()}}.
check_balance(Distribution, MaxImbalanceRatio, TotalQueues) ->
    Counts = maps:values(Distribution),
    NonZeroCounts = [Count || Count <- Counts, Count > 0],
    case length(NonZeroCounts) < 2 of
        true ->
            % Single node with queues - considered balanced
            ?LOG_DEBUG(
                "rqm: leader balance check: single node cluster or "
                "all queues on one node"
            ),
            {ok, balanced};
        false ->
            MinCount = lists:min(NonZeroCounts),
            MaxCount = lists:max(NonZeroCounts),
            % Calculate imbalance ratio, avoiding division by zero
            ImbalanceRatio = imbalance_ratio(MinCount, MaxCount),
            Balanced = within_ratio(NonZeroCounts, MaxImbalanceRatio),
            Details = #{
                total_queues => TotalQueues,
                node_count => maps:size(Distribution),
                min_queues_per_node => MinCount,
                max_queues_per_node => MaxCount,
                imbalance_ratio => ImbalanceRatio,
                max_allowed_ratio => MaxImbalanceRatio,
                distribution => Distribution
            },
            ?LOG_DEBUG(
                "rqm: leader balance check: analysis: "
                "min=~tp, max=~tp, ratio=~.2f, threshold=~.2f, balanced=~tp",
                [MinCount, MaxCount, ImbalanceRatio, MaxImbalanceRatio, Balanced]
            ),
            balance_result(Balanced, ImbalanceRatio, MaxImbalanceRatio, Details)
    end.

imbalance_ratio(0, _MaxCount) ->
    infinity;
imbalance_ratio(MinCount, MaxCount) ->
    MaxCount / MinCount.

balance_result(true, _ImbalanceRatio, _MaxImbalanceRatio, _Details) ->
    {ok, balanced};
balance_result(false, ImbalanceRatio, MaxImbalanceRatio, Details) ->
    ?LOG_WARNING(
        "rqm: queue leaders are not well balanced for migration. "
        "Consider rebalancing before starting migration. "
        "Imbalance ratio: ~.2f (threshold: ~.2f)",
        [ImbalanceRatio, MaxImbalanceRatio]
    ),
    {error, {imbalanced, Details}}.

%% @doc Whether a distribution of queue leaders, as check_leader_balance/2
%% counts them, would pass that check. Logs nothing.
-spec leaders_balanced(#{node() => non_neg_integer()}) -> boolean().
leaders_balanced(Distribution) ->
    NonZeroCounts = [Count || Count <- maps:values(Distribution), Count > 0],
    lists:sum(NonZeroCounts) < rqm_config:min_queues_for_balance_check() orelse
        length(NonZeroCounts) < 2 orelse
        within_ratio(NonZeroCounts, rqm_config:max_imbalance_ratio()).

within_ratio(NonZeroCounts, MaxImbalanceRatio) ->
    lists:max(NonZeroCounts) / lists:min(NonZeroCounts) =< MaxImbalanceRatio.

%% As rabbit_amqqueue:info/2, which waits for a classic queue's answer with
%% no timeout, but returns `timeout' if it does not answer in time (#213), and
%% `unreachable' if the call exits otherwise, for example because the queue's
%% process or node is gone (#254).
-spec queue_info(amqqueue:amqqueue(), [atom()], timeout()) ->
    [{atom(), term()}] | timeout | unreachable.
queue_info(Queue, Items, Timeout) when ?amqqueue_is_classic(Queue) ->
    QPid = amqqueue:get_pid(Queue),
    try delegate:invoke(QPid, {gen_server2, call, [{info, Items}, Timeout]}) of
        {ok, Result} -> Result;
        {error, _} -> [];
        Result when is_list(Result) -> Result
    catch
        exit:{timeout, _} ->
            ?LOG_WARNING(
                "rqm: disk: queue ~ts did not report its size within ~b ms",
                [rabbit_misc:rs(amqqueue:get_name(Queue)), Timeout]
            ),
            timeout;
        exit:Reason ->
            ?LOG_WARNING(
                "rqm: disk: queue ~ts could not be asked for its size: ~tp",
                [rabbit_misc:rs(amqqueue:get_name(Queue)), Reason]
            ),
            unreachable
    end;
queue_info(Queue, Items, _Timeout) ->
    rabbit_amqqueue:info(Queue, Items).

%% @doc Check if queues are suitable for migration based on count, message count, and size
%% Returns ok if all queues are suitable for migration.
%% {error, Details} if one or more queues are not suitable.
-spec check_eligible_queue_count(#migration_opts{}) ->
    {ok, #migration_opts{}}
    | {error, {
        no_eligible_queues | no_matching_queues | unsuitable_named_queues | too_many_queues, map()
    }}.
check_eligible_queue_count(#migration_opts{vhost = VHost} = Opts) ->
    check_eligible_queue_count(Opts, vhost_queues(VHost)).

%% As check_eligible_queue_count/1, over VHostQueues from vhost_queues/1.
check_eligible_queue_count(
    #migration_opts{
        mode = Mode,
        unsuitable_queues = UnsuitableQueues,
        skip_unsuitable_queues = Skipped,
        queue_names = QueueNames,
        batch_size = BatchSize
    } = Opts,
    VHostQueues
) ->
    AllQueues = select_migration_queues(VHostQueues, undefined),
    FilteredQueues =
        case QueueNames of
            undefined ->
                AllQueues;
            _ ->
                rqm_util:filter_by_queue_names(AllQueues, QueueNames)
        end,
    Eligible = exclude_skipped(FilteredQueues, UnsuitableQueues),
    %% Used only when no queue is eligible, so every filtered queue is unsuitable.
    Unsuitable = FilteredQueues,
    case Eligible of
        [_ | _] ->
            CountResult = check_queue_count(length(Eligible), BatchSize, QueueNames),
            queue_count_result(CountResult, Mode, FilteredQueues, QueueNames, Opts);
        [] when QueueNames =/= undefined, Unsuitable =:= [] ->
            {error,
                {no_matching_queues, #{
                    specified => QueueNames
                }}};
        [] when QueueNames =/= undefined ->
            Found = [(amqqueue:get_name(Q))#resource.name || Q <- Unsuitable],
            {error,
                {unsuitable_named_queues, #{
                    specified => QueueNames,
                    unsuitable => length(Unsuitable),
                    %% Each missing name once, however often it is given (#279).
                    not_found => unmatched_queue_names(Found, QueueNames)
                }}};
        [] ->
            {error,
                {no_eligible_queues, #{
                    total => length(AllQueues),
                    unsuitable => length(Unsuitable),
                    skipped => Skipped
                }}}
    end.

queue_count_result(ok, Mode, FilteredQueues, QueueNames, Opts) ->
    %% This check runs on the coordinator over the cluster-wide
    %% queue set, so a specified name that matches nothing here
    %% is not found anywhere in the cluster and is worth a single
    %% warning. Warn only for a start that passed every check
    %% before the EBS snapshot checks, not for /check or a start
    %% refused earlier.
    warn_unmatched_queue_names(Mode, FilteredQueues, QueueNames),
    {ok, Opts};
queue_count_result({error, _} = Error, _Mode, _FilteredQueues, _QueueNames, _Opts) ->
    Error.

%% @doc Check that the number of queues this run will migrate is within
%% max_queues_for_migration. EligibleCount excludes skipped queues. A run
%% migrates at most batch_size queues, unless queue_names is given, which
%% overrides batch_size. This is an upper bound: the coordinator gives a
%% node's unused share of batch_size to the nodes that lead more queues, so a
%% run migrates the smaller of batch_size and the eligible count, but queues
%% that go away after the check, such as auto-delete queues, are not migrated.
%% The limit applies to the run, so skipping queues cannot get past it;
%% batch_size or queue_names can.
-spec check_queue_count(non_neg_integer(), all | pos_integer(), undefined | [binary()]) ->
    ok | {error, {too_many_queues, map()}}.
check_queue_count(EligibleCount, BatchSize, QueueNames) ->
    QueueCount =
        case batch_limit(BatchSize, QueueNames) of
            all -> EligibleCount;
            N -> min(EligibleCount, N)
        end,
    MaxQueues = rqm_config:max_queues_for_migration(),
    case QueueCount > MaxQueues of
        true ->
            {error, {too_many_queues, #{queue_count => QueueCount, max_queues => MaxQueues}}};
        false ->
            ok
    end.

%% @doc Warn about specified queue names that match no queue in the cluster-wide
%% set. Only call this from a coordinator context that sees all queues; a
%% per-node caller cannot distinguish "not found anywhere" from "hosted
%% elsewhere". Warn only in migration mode, not for /check, and only for a
%% start that passed the check.
-spec warn_unmatched_queue_names(
    validation_only | migration, [amqqueue:amqqueue()], undefined | [binary()]
) -> ok.
warn_unmatched_queue_names(validation_only, _FilteredQueues, _QueueNames) ->
    ok;
warn_unmatched_queue_names(migration, _FilteredQueues, undefined) ->
    ok;
warn_unmatched_queue_names(migration, FilteredQueues, QueueNames) ->
    FoundNames = [
        begin
            #resource{name = QName} = amqqueue:get_name(Q),
            QName
        end
     || Q <- FilteredQueues
    ],
    _ = [
        ?LOG_WARNING("rqm: specified queue '~ts' not found or not eligible for migration", [QName])
     || QName <- unmatched_queue_names(FoundNames, QueueNames)
    ],
    ok.

%% Each name in QueueNames that is not in FoundNames, once, however often it
%% is listed.
unmatched_queue_names(FoundNames, QueueNames) ->
    lists:usort(QueueNames) -- FoundNames.
