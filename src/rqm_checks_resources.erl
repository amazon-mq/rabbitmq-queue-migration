%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% Whether the cluster has the resources a migration needs: free disk space
%% for the queues it would move, no active alarms, and memory use within the
%% limit.
-module(rqm_checks_resources).

-export([
    check_disk_space/3,
    check_disk_space/5,
    check_active_alarms/0,
    check_memory_usage/0
]).

%% Exported for testing
-ifdef(TEST).
-export([
    estimate_queues_disk_usage/2,
    determine_insufficient_space_reason/4
]).
-endif.

-include("rqm.hrl").
-include("rqm_checks.hrl").

-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").
-include_lib("rabbit/include/amqqueue.hrl").

-type unanswered_cause() :: timeout | unreachable.
-type unanswered_queue() :: {rabbit_types:r(queue), unanswered_cause()}.

%%----------------------------------------------------------------------------
%% Disk Space Validation
%%----------------------------------------------------------------------------

%% @doc Check if there is sufficient free disk space for queue migration
%% for the default virtual host.
%% Returns {ok, sufficient} if there is enough disk space,
%% {error, {insufficient_disk_space, Details}} if not enough space available.
-spec check_disk_space(rabbit_types:vhost(), undefined | [binary()], list()) ->
    {ok, sufficient} | {error, {insufficient_disk_space, map()}}.
check_disk_space(VHost, QueueNames, UnsuitableQueues) ->
    check_disk_space(
        VHost, QueueNames, UnsuitableQueues, rqm_checks_queue_set:vhost_queues(VHost), []
    ).

%% @doc As check_disk_space/3, over VHostQueues from
%% rqm_checks_queue_set:vhost_queues/1. The queues in TimedOut did not answer
%% the suitability check in time, which asked them moments ago
%% (rqm_checks_suitability:queue_suitability/3): they count as not reporting
%% their size, without being asked again, so that a queue that hangs costs a
%% start one timeout, not two.
-spec check_disk_space(
    rabbit_types:vhost(),
    undefined | [binary()],
    list(),
    [amqqueue:amqqueue()],
    [rabbit_types:r(queue)]
) ->
    {ok, sufficient} | {error, {insufficient_disk_space, map()}}.
check_disk_space(VHost, QueueNames, UnsuitableQueues, VHostQueues, TimedOut) ->
    RunningNodes = rabbit_nodes:list_running(),
    %% A start holds the migration lock while it is checked, so every call
    %% here has a finite timeout (#213). Both readings are asked for at
    %% once, so that a node that stalls costs one timeout, not two (#315).
    {FreeResults, LimitResults} = multicall_both(
        RunningNodes,
        {rabbit_disk_monitor, get_disk_free},
        {rabbit_disk_monitor, get_disk_free_limit}
    ),

    % Pair each node with its free/limit results
    NodeResults = lists:zip3(RunningNodes, FreeResults, LimitResults),

    % Find the node with the least available space (worst case)
    case find_most_constrained_node(NodeResults) of
        unknown ->
            ?LOG_WARNING("rqm: disk: unable to determine free disk space on one or more nodes"),
            {error,
                {insufficient_disk_space, #{
                    reason => disk_space_unknown,
                    message => "Unable to determine current free disk space"
                }}};
        none ->
            ?LOG_WARNING("rqm: disk: no running nodes found"),
            {error,
                {insufficient_disk_space, #{
                    reason => disk_space_unknown,
                    message => "Unable to determine current free disk space"
                }}};
        {CurrentFree, DiskFreeLimit} ->
            case
                estimate_migration_disk_usage(
                    VHost, QueueNames, UnsuitableQueues, VHostQueues, TimedOut
                )
            of
                {ok, EstimatedUsage} ->
                    RequiredFree = EstimatedUsage + rqm_config:min_disk_space_buffer(),
                    check_disk_space_sufficiency(
                        CurrentFree,
                        DiskFreeLimit,
                        RequiredFree,
                        EstimatedUsage,
                        VHost
                    );
                {error, {queue_size_unknown, Unanswered}} ->
                    %% Fail closed: a queue that does not answer now would
                    %% also stall the migration once clients are disconnected.
                    {error,
                        {insufficient_disk_space, #{
                            reason => queue_size_unknown,
                            queues => Unanswered,
                            timeout_ms => ?CHECK_CALL_TIMEOUT_MS
                        }}}
            end
    end.

%% Makes both erpc:multicall/5 calls at once, each with the check timeout,
%% and returns both results. Only RabbitMQ's own functions are called on the
%% other nodes, so a node where this plugin is not running gets its own
%% readiness refusal from a later check.
multicall_both(Nodes, {M1, F1}, {M2, F2}) ->
    Self = self(),
    Ref = make_ref(),
    {Pid, MRef} = spawn_monitor(fun() ->
        Self ! {Ref, erpc:multicall(Nodes, M2, F2, [], ?CHECK_CALL_TIMEOUT_MS)}
    end),
    First = erpc:multicall(Nodes, M1, F1, [], ?CHECK_CALL_TIMEOUT_MS),
    Second =
        receive
            {Ref, Results} ->
                erlang:demonitor(MRef, [flush]),
                Results;
            {'DOWN', MRef, process, Pid, Reason} ->
                [{error, {exception, Reason, []}} || _ <- Nodes]
        end,
    {First, Second}.

%% @doc Find the node with the least available disk space.
%% Returns {MinFree, CorrespondingLimit} or unknown if any node's data is unavailable.
-spec find_most_constrained_node([{node(), term(), term()}]) ->
    {non_neg_integer(), non_neg_integer()} | unknown | none.
find_most_constrained_node(NodeResults) ->
    lists:foldl(
        fun
            (_, unknown) ->
                unknown;
            ({Node, {ok, Free}, {ok, Limit}}, Acc) when is_integer(Free), is_integer(Limit) ->
                ?LOG_DEBUG(
                    "rqm: disk: node ~tp free=~tpMB limit=~tpMB",
                    [Node, Free div (1024 * 1024), Limit div (1024 * 1024)]
                ),
                Available = Free - Limit,
                case Acc of
                    none ->
                        {Free, Limit};
                    {AccFree, AccLimit} when Available < AccFree - AccLimit ->
                        {Free, Limit};
                    _ ->
                        Acc
                end;
            ({Node, FreeResult, LimitResult}, _Acc) ->
                ?LOG_WARNING(
                    "rqm: disk: unable to get disk space from node ~tp: free=~tp limit=~tp",
                    [Node, FreeResult, LimitResult]
                ),
                unknown
        end,
        none,
        NodeResults
    ).

%%----------------------------------------------------------------------------
%% Internal disk space functions
%%----------------------------------------------------------------------------

%% @doc Estimate the disk space required for migration
%% Refused if a queue does not report its size in time.
-spec estimate_migration_disk_usage(
    rabbit_types:vhost(),
    undefined | [binary()],
    list(),
    [amqqueue:amqqueue()],
    [rabbit_types:r(queue)]
) ->
    {ok, non_neg_integer()} | {error, {queue_size_unknown, [unanswered_queue()]}}.
estimate_migration_disk_usage(VHost, QueueNames, UnsuitableQueues, VHostQueues, TimedOut) ->
    MigratableQueues = rqm_checks_queue_set:exclude_skipped(
        rqm_checks_queue_set:select_migration_queues(VHostQueues, QueueNames), UnsuitableQueues
    ),

    QueueCount = length(MigratableQueues),

    case QueueCount of
        0 ->
            ?LOG_DEBUG("rqm: disk: no migratable queues found in vhost ~ts", [VHost]),
            {ok, 0};
        _ ->
            estimate_queues_disk_usage(MigratableQueues, TimedOut)
    end.

estimate_queues_disk_usage(Queues, TimedOut) ->
    Usages = queues_disk_usage(Queues, TimedOut),
    case [{Name, Cause} || {unanswered, Name, Cause} <- Usages] of
        [] ->
            {ok, estimate_peak_usage(length(Queues), lists:sum(Usages))};
        Unanswered ->
            {error, {queue_size_unknown, Unanswered}}
    end.

%% Ask every queue for its size at once, so that queues which do not answer
%% cost one call timeout in all rather than one each (#254). Each queue is
%% asked from its own process. A queue whose process has not answered by the
%% deadline counts as timed out, and one whose asker crashed as unreachable.
%% Answers are taken as they arrive, so a late queue does not make the
%% others wait behind it (#317); results keep the queues' order. A queue in
%% TimedOut is not asked, and counts as timed out.
-spec queues_disk_usage([amqqueue:amqqueue()], [rabbit_types:r(queue)]) ->
    [non_neg_integer() | {unanswered, rabbit_types:r(queue), unanswered_cause()}].
queues_disk_usage(Queues, TimedOut) ->
    Indexed = lists:enumerate(Queues),
    {NotAsked, ToAsk} = lists:partition(
        fun({_Index, Queue}) -> lists:member(amqqueue:get_name(Queue), TimedOut) end, Indexed
    ),
    _ = [
        ?LOG_WARNING(
            "rqm: disk: queue ~ts did not report its count to the suitability check in time, "
            "so it is not asked for its size",
            [rabbit_misc:rs(amqqueue:get_name(Queue))]
        )
     || {_, Queue} <- NotAsked
    ],
    Results0 = maps:from_list([
        {Index, {unanswered, amqqueue:get_name(Queue), timeout}}
     || {Index, Queue} <- NotAsked
    ]),
    Ref = make_ref(),
    Self = self(),
    %% A queue asked again after it could not be asked has only what is left
    %% of one call timeout, so that its answer still arrives before the
    %% deadline below.
    AskDeadline = erlang:monotonic_time(millisecond) + ?CHECK_CALL_TIMEOUT_MS,
    Askers = maps:from_list([
        begin
            {Pid, MRef} = spawn_monitor(fun() ->
                Self ! {Ref, self(), get_queue_disk_usage(Queue, AskDeadline)}
            end),
            {Pid, {Index, amqqueue:get_name(Queue), MRef}}
        end
     || {Index, Queue} <- ToAsk
    ]),
    %% Each call has its own timeout, so this deadline only bounds an asker
    %% that is stuck somewhere else.
    Deadline = erlang:monotonic_time(millisecond) + ?CHECK_CALL_TIMEOUT_MS + ?QUEUE_ASK_MARGIN_MS,
    Results = await_disk_usages(Ref, Askers, Deadline, Results0),
    [maps:get(Index, Results) || Index <- lists:seq(1, length(Queues))].

await_disk_usages(_Ref, Askers, _Deadline, Results) when map_size(Askers) =:= 0 ->
    Results;
await_disk_usages(Ref, Askers, Deadline, Results) ->
    Timeout = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Ref, Pid, Usage} when is_map_key(Pid, Askers) ->
            {Index, _Name, MRef} = maps:get(Pid, Askers),
            erlang:demonitor(MRef, [flush]),
            await_disk_usages(Ref, maps:remove(Pid, Askers), Deadline, Results#{Index => Usage});
        {'DOWN', _, process, Pid, Reason} when is_map_key(Pid, Askers) ->
            {Index, Name, _} = maps:get(Pid, Askers),
            ?LOG_WARNING(
                "rqm: disk: asking queue ~ts for its size failed: ~tp",
                [rabbit_misc:rs(Name), Reason]
            ),
            Results1 = Results#{Index => {unanswered, Name, unreachable}},
            await_disk_usages(Ref, maps:remove(Pid, Askers), Deadline, Results1)
    after Timeout ->
        maps:fold(
            fun(Pid, Asker, Acc) -> stop_disk_usage_asker(Ref, Pid, Asker, Acc) end, Results, Askers
        )
    end.

%% Stops an asker that has not answered by the deadline, and waits for it
%% to be gone, so that no answer it sent is left in the caller's mailbox. An
%% answer it sent just before it was stopped is still used.
stop_disk_usage_asker(Ref, Pid, {Index, Name, MRef}, Results) ->
    exit(Pid, kill),
    receive
        {'DOWN', MRef, process, Pid, _} -> ok
    end,
    receive
        {Ref, Pid, Usage} ->
            Results#{Index => Usage}
    after 0 ->
        ?LOG_WARNING("rqm: disk: queue ~ts did not report its size in time", [
            rabbit_misc:rs(Name)
        ]),
        Results#{Index => {unanswered, Name, timeout}}
    end.

estimate_peak_usage(QueueCount, TotalUsage) ->
    % Apply multiplier for peak usage during migration.
    % During migration, disk temporarily holds both classic queue data
    % AND quorum queue data before GC reclaims the classic segments.
    % Empirical testing shows peak disk usage reaches 1.5-1.8x baseline,
    % so 2x provides adequate safety margin.
    PeakMultiplier = rqm_config:disk_usage_peak_multiplier(),
    RequiredSpace = round(TotalUsage * PeakMultiplier),

    ?LOG_INFO(
        "rqm: disk: estimated peak usage for ~p queues: ~pMB "
        "(~pMB total × ~.1f multiplier)",
        [
            QueueCount,
            RequiredSpace div (1024 * 1024),
            TotalUsage div (1024 * 1024),
            PeakMultiplier
        ]
    ),

    RequiredSpace.

%% @doc Get disk usage for a single queue, or `{unanswered, QueueName, Cause}'
%% if it does not report it in time or cannot be asked. A queue that cannot
%% be asked is looked up again by name, since it may have been deleted or
%% moved since the queue list was read: a deleted queue counts as 0 bytes,
%% and a moved one is asked again (#317).
-spec get_queue_disk_usage(amqqueue:amqqueue(), integer()) ->
    non_neg_integer() | {unanswered, rabbit_types:r(queue), unanswered_cause()}.
get_queue_disk_usage(Queue, AskDeadline) ->
    case queue_disk_usage(Queue, ?CHECK_CALL_TIMEOUT_MS) of
        unreachable -> reread_queue_disk_usage(Queue, AskDeadline);
        Usage -> Usage
    end.

reread_queue_disk_usage(Queue, AskDeadline) ->
    QueueName = amqqueue:get_name(Queue),
    case rabbit_amqqueue:lookup(QueueName) of
        {error, not_found} ->
            ?LOG_DEBUG("rqm: disk: queue ~ts is gone, counting it as empty", [
                rabbit_misc:rs(QueueName)
            ]),
            0;
        {ok, Current} ->
            Left = AskDeadline - erlang:monotonic_time(millisecond),
            case amqqueue:get_pid(Current) =:= amqqueue:get_pid(Queue) orelse Left =< 0 of
                true -> {unanswered, QueueName, unreachable};
                false -> unanswered_cause(QueueName, queue_disk_usage(Current, Left))
            end
    end.

unanswered_cause(QueueName, unreachable) ->
    {unanswered, QueueName, unreachable};
unanswered_cause(_QueueName, Usage) ->
    Usage.

queue_disk_usage(Queue, Timeout) ->
    QueueName = amqqueue:get_name(Queue),
    % Get queue information including message count and message bytes usage
    case rqm_checks_queue_set:queue_info(Queue, [messages, message_bytes], Timeout) of
        timeout ->
            {unanswered, QueueName, timeout};
        unreachable ->
            unreachable;
        QueueInfo ->
            Messages = proplists:get_value(messages, QueueInfo, 0),
            MessageBytes = proplists:get_value(message_bytes, QueueInfo, 0),
            ?LOG_DEBUG(
                "rqm: disk: queue ~tp usage ~tp bytes (~tp messages)",
                [QueueName, MessageBytes, Messages]
            ),
            MessageBytes
    end.

%% @doc Check if current disk space is sufficient for migration
-spec check_disk_space_sufficiency(
    non_neg_integer(),
    non_neg_integer(),
    non_neg_integer(),
    non_neg_integer(),
    rabbit_types:vhost()
) ->
    {ok, sufficient} | {error, {insufficient_disk_space, map()}}.
check_disk_space_sufficiency(
    CurrentFree,
    DiskFreeLimit,
    RequiredFree,
    EstimatedUsage,
    VHost
) ->
    % Check against both current free space and disk free limit
    AvailableForMigration = CurrentFree - DiskFreeLimit,
    SpaceAfterMigration = CurrentFree - RequiredFree,

    Details = #{
        vhost => VHost,
        current_free_bytes => CurrentFree,
        disk_free_limit_bytes => DiskFreeLimit,
        available_for_migration_bytes => max(0, AvailableForMigration),
        estimated_migration_usage_bytes => EstimatedUsage,
        required_free_bytes => RequiredFree,
        space_after_migration_bytes => SpaceAfterMigration,
        buffer_bytes => rqm_config:min_disk_space_buffer(),

        % Human-readable sizes
        current_free_mb => CurrentFree div (1024 * 1024),
        disk_free_limit_mb => DiskFreeLimit div (1024 * 1024),
        available_for_migration_mb => max(0, AvailableForMigration) div (1024 * 1024),
        estimated_migration_usage_mb => EstimatedUsage div (1024 * 1024),
        required_free_mb => RequiredFree div (1024 * 1024)
    },

    ?LOG_INFO(
        "rqm: disk: current=~tpMB, limit=~tpMB, available=~tpMB, "
        "required=~tpMB, after_migration=~tpMB",
        [
            maps:get(current_free_mb, Details),
            maps:get(disk_free_limit_mb, Details),
            maps:get(available_for_migration_mb, Details),
            maps:get(required_free_mb, Details),
            SpaceAfterMigration div (1024 * 1024)
        ]
    ),

    % Check multiple conditions for sufficient space
    Sufficient =
        (AvailableForMigration >= RequiredFree) andalso
            (SpaceAfterMigration >= DiskFreeLimit),

    case Sufficient of
        true ->
            ?LOG_DEBUG("rqm: disk: sufficient space available for migration"),
            {ok, sufficient};
        false ->
            Reason = determine_insufficient_space_reason(
                CurrentFree,
                DiskFreeLimit,
                RequiredFree,
                AvailableForMigration
            ),
            ReasonMessage =
                case Reason of
                    already_below_limit ->
                        "Current free space is already below disk free limit";
                    insufficient_available_space ->
                        "Not enough space available for migration";
                    would_exceed_limit_after_migration ->
                        "Migration would push free space below disk free limit";
                    _ ->
                        "Unknown reason for insufficient disk space"
                end,
            ?LOG_WARNING(
                "rqm: disk: insufficient space for migration. ~s",
                [ReasonMessage]
            ),
            {error, {insufficient_disk_space, Details#{reason => Reason}}}
    end.

%% @doc Check if any RabbitMQ alarms are active
%% Returns ok if no alarms active, {error, alarms_active} otherwise
-spec check_active_alarms() -> ok | {error, alarms_active}.
check_active_alarms() ->
    case rabbit_alarm:get_alarms() of
        [] -> ok;
        _Alarms -> {error, alarms_active}
    end.

%% @doc Check memory usage across all cluster nodes
%% Returns {ok, sufficient} if all nodes are under the memory threshold,
%% {error, {memory_usage_too_high, Details}} if any is over it, and
%% {error, {memory_usage_unknown, Details}} if a node's usage could not be read
-spec check_memory_usage() ->
    {ok, sufficient}
    | {error, {memory_usage_too_high, map()}}
    | {error, {memory_usage_unknown, map()}}.
check_memory_usage() ->
    MaxPercent = rqm_config:max_memory_usage_percent(),
    RunningNodes = rabbit_nodes:list_running(),

    %% Both readings are asked for at once, so that a node that stalls costs
    %% one timeout, not two (#315).
    {RssResults, TotalResults} = multicall_both(
        RunningNodes,
        {vm_memory_monitor, get_rss_memory},
        {vm_memory_monitor, get_total_memory}
    ),

    Results = lists:zipwith3(
        fun
            (Node, {ok, Rss}, {ok, Total}) when is_integer(Rss), is_integer(Total), Total > 0 ->
                UsagePercent = round((Rss / Total) * 100),
                {Node, {ok, UsagePercent, Rss, Total}};
            (Node, RssResult, TotalResult) ->
                {Node, {error, {rss_result, RssResult, total_result, TotalResult}}}
        end,
        RunningNodes,
        RssResults,
        TotalResults
    ),

    TooHigh = [
        R
     || {_Node, {ok, UsagePercent, _Rss, _Total}} = R <- Results, UsagePercent > MaxPercent
    ],
    %% A node whose reading failed is not reported as over the limit: its
    %% usage is unknown, and the start is refused for that instead (#315).
    Unknown = [R || {_Node, {error, _}} = R <- Results],
    case {TooHigh, Unknown} of
        {[], []} ->
            {ok, sufficient};
        {[_ | _], _} ->
            Details = #{
                max_allowed_percent => MaxPercent,
                problematic_nodes => TooHigh,
                all_results => Results
            },
            {error, {memory_usage_too_high, Details}};
        {[], [_ | _]} ->
            {error, {memory_usage_unknown, #{nodes => Unknown, all_results => Results}}}
    end.

%% @doc Determine the specific reason for insufficient disk space
-spec determine_insufficient_space_reason(
    non_neg_integer(),
    non_neg_integer(),
    non_neg_integer(),
    integer()
) -> atom().
determine_insufficient_space_reason(
    CurrentFree, DiskFreeLimit, RequiredFree, AvailableForMigration
) ->
    if
        CurrentFree < DiskFreeLimit ->
            already_below_limit;
        AvailableForMigration < RequiredFree ->
            insufficient_available_space;
        (CurrentFree - RequiredFree) < DiskFreeLimit ->
            would_exceed_limit_after_migration;
        true ->
            unknown_reason
    end.
