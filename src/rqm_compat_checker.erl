%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

-module(rqm_compat_checker).

-include("rqm.hrl").

-include_lib("rabbit_common/include/rabbit.hrl").

%% Public API
-export([
    check_all_vhosts/0, check_all_vhosts/1,
    check_vhost/1, check_vhost/2, check_vhost/3,
    check_migration_readiness/1,
    check_migration_readiness/2,
    check_migration_readiness/3
]).

%% Check the queues a migration would move in every vhost that has any
check_all_vhosts() ->
    check_all_vhosts(all).

check_all_vhosts(FilterMode) ->
    [
        Result
     || VHost <- rabbit_vhost:list(),
        {_, _, #{total_queues := Total}} = Result <- [check_vhost(VHost, FilterMode, #{})],
        Total > 0
    ].

%% Check the queues a migration of this vhost would move
check_vhost(VHost) ->
    check_vhost(VHost, all, #{}).

check_vhost(VHost, FilterMode) ->
    check_vhost(VHost, FilterMode, #{}).

%% The same queues and the same rules as a migration start: the migration
%% set, limited to queue_names when given, and the reasons the suitability
%% and synchronization checks give for each queue. The queues are read once,
%% so the rows and the checks' reasons agree (#278).
check_vhost(VHost, FilterMode, Opts) when is_binary(VHost) ->
    VHostQueues = rqm_checks_queue_set:vhost_queues(VHost),
    Queues = rqm_checks_queue_set:select_migration_queues(
        VHostQueues, maps:get(queue_names, Opts, undefined)
    ),
    Records =
        suitability_records(
            rqm_checks_suitability:check_queue_suitability(VHost, Opts, VHostQueues)
        ) ++
            rqm_checks_suitability:unsynchronized_queues(Queues),
    check_vhost_internal(VHost, Queues, FilterMode, Records).

%% Private functions

%% Helper function to check all queues in a vhost and return summary statistics.
%% Records are the suitability and synchronization checks' records.
check_vhost_internal(VHost, Queues, FilterMode, Records) ->
    Reasons = reasons_by_queue(Records),

    AllResults = [
        {amqqueue:get_name(Q), check_queue_internal(Q, Reasons)}
     || Q <- Queues
    ],

    % Calculate summary statistics
    {Compatible, Unsuitable} = count_compatible_queues(AllResults),

    % Filter results if needed
    FilteredResults =
        case FilterMode of
            all ->
                AllResults;
            unsuitable_only ->
                lists:filter(
                    fun({_, {Status, _}}) -> Status =:= unsuitable end,
                    AllResults
                )
        end,

    % Return vhost, filtered results, and summary statistics
    TotalQueues = length(AllResults),
    CompatibilityPercentage =
        case TotalQueues of
            % No queues means 100% compatible
            0 -> 100;
            _ -> trunc((Compatible / TotalQueues) * 100)
        end,

    {VHost, FilteredResults, #{
        total_queues => TotalQueues,
        compatible_queues => Compatible,
        unsuitable_queues => Unsuitable,
        compatibility_percentage => CompatibilityPercentage
    }}.

%% Helper function to count compatible and unsuitable queues
count_compatible_queues(Results) ->
    lists:foldl(
        fun
            ({_, {compatible, _}}, {C, I}) -> {C + 1, I};
            ({_, {unsuitable, _}}, {C, I}) -> {C, I + 1}
        end,
        {0, 0},
        Results
    ).

%% A queue's issues are the suitability and synchronization checks' records
%% for it, one per reason
check_queue_internal(Queue, Reasons) ->
    case maps:get(amqqueue:get_name(Queue), Reasons, []) of
        [] -> {compatible, []};
        QueueReasons -> {unsuitable, [{R, issue_message(R)} || R <- lists:usort(QueueReasons)]}
    end.

%% Each queue's reasons, looked up once per queue rather than by scanning
%% every record for each queue.
reasons_by_queue(Records) ->
    maps:groups_from_list(
        fun(#unsuitable_queue{resource = R}) -> R end,
        fun(#unsuitable_queue{reason = Reason}) -> Reason end,
        Records
    ).

suitability_records(ok) ->
    [];
suitability_records({error, {unsuitable_queues, Details}}) ->
    maps:get(problematic_queues, Details, []).

synchronization_records(ok) ->
    [];
synchronization_records({error, {unsynchronized_queues, Records}}) ->
    Records.

issue_message(unsynchronized) ->
    "Not all of the queue's mirrors are synchronized. Wait for them to synchronize, "
    "synchronize them with 'rabbitmqctl sync_queue', "
    "or start with skip_unsuitable_queues to skip the queue";
issue_message(unsuitable_overflow) ->
    "x-overflow=reject-publish-dlx is not supported in quorum queues. Quorum queues support drop-head and reject-publish, but reject-publish does not provide dead lettering like reject-publish-dlx does in classic queues.";
issue_message(queue_expires) ->
    "Queues with x-expires argument or expires policy are unsuitable "
    "for migration because the queue could expire during the process";
issue_message(message_ttl) ->
    "Queues with x-message-ttl argument or message-ttl policy are unsuitable "
    "for migration because messages could expire during the process";
issue_message(quorum_length_limit) ->
    "A policy would give the quorum queue a max-length or max-length-bytes limit "
    "that the classic queue does not have, so the quorum queue could drop or refuse "
    "messages. Change the policies so that the limit applies to the classic queue "
    "too, or does not apply to the quorum queue, or skip the queue";
issue_message(over_quorum_length_limit) ->
    "The queue holds more messages, or more message bytes, than the max-length or "
    "max-length-bytes limit the quorum queue would get, so the quorum queue would drop "
    "or refuse the rest. Consume messages until the queue is within the limit, raise "
    "the limit, or start with skip_unsuitable_queues to skip the queue";
issue_message(name_too_long) ->
    rabbit_misc:format(
        "The queue's name is longer than ~b bytes. The migration's temporary name for "
        "the queue would be longer than a shovel accepts. Declare the queue again with a "
        "shorter name, or start with skip_unsuitable_queues to skip the queue",
        [rqm_queue_naming:max_migratable_name_bytes()]
    ).

%% @doc Run complete migration readiness check (system + queues)
-spec check_migration_readiness(rabbit_types:vhost()) -> map().
check_migration_readiness(VHost) ->
    check_migration_readiness(VHost, #{}).

-spec check_migration_readiness(rabbit_types:vhost(), map()) -> map().
check_migration_readiness(VHost, OptsMap) ->
    check_migration_readiness(VHost, OptsMap, rqm_checks:cluster_check_results()).

%% ClusterResults comes from rqm_checks:cluster_check_results/0, so a check of
%% several vhosts runs the cluster-wide checks once.
-spec check_migration_readiness(rabbit_types:vhost(), map(), #{atom() => map()}) -> map().
check_migration_readiness(VHost, OptsMap, ClusterResults) ->
    SkipUnsuitableQueues = maps:get(skip_unsuitable_queues, OptsMap, false),

    % Read the queues once, and their synchronization and suitability once,
    % for the system checks and the per-queue results alike, so they agree on
    % the queues and on their reasons (#278).
    VHostQueues = rqm_checks_queue_set:vhost_queues(VHost),
    QueueNames = maps:get(queue_names, OptsMap, undefined),
    Queues = rqm_checks_queue_set:select_migration_queues(VHostQueues, QueueNames),
    QueueCheckResults = rqm_checks:queue_check_results(VHost, OptsMap, VHostQueues),
    {Synchronization, Suitability, _TimedOut} = QueueCheckResults,

    % Run all system checks (never stops early)
    AllChecks = rqm_checks:check_system_migration_readiness(
        VHost, OptsMap, ClusterResults, QueueCheckResults, VHostQueues
    ),

    % Separate true system checks from queue-level checks
    QueueLevelCheckTypes = [queue_synchronization, queue_suitability],
    {SystemChecks, QueueLevelChecks} = lists:partition(
        fun(#{check_type := CheckType}) ->
            not lists:member(CheckType, QueueLevelCheckTypes)
        end,
        AllChecks
    ),

    % Run queue compatibility checks
    {VHost, QueueResults, QueueSummary} = check_vhost_internal(
        VHost,
        Queues,
        unsuitable_only,
        suitability_records(Suitability) ++ synchronization_records(Synchronization)
    ),

    % Determine overall readiness
    TrueSystemReady = lists:all(fun(#{status := Status}) -> Status =:= passed end, SystemChecks),
    QueueChecksReady = lists:all(
        fun(#{status := Status}) -> Status =:= passed end, QueueLevelChecks
    ),
    QueueReady = maps:get(unsuitable_queues, QueueSummary) =:= 0,
    %% The queue_count system check fails when there is nothing to migrate.
    OverallReady =
        case SkipUnsuitableQueues of
            true -> TrueSystemReady;
            false -> TrueSystemReady andalso QueueChecksReady andalso QueueReady
        end,

    % Format combined results (include all checks for display)
    #{
        vhost => VHost,
        overall_ready => OverallReady,
        skip_unsuitable_queues => SkipUnsuitableQueues,
        system_checks => #{
            all_passed => lists:all(fun(#{status := Status}) -> Status =:= passed end, AllChecks),
            checks => AllChecks
        },
        queue_checks => #{
            summary => QueueSummary,
            results => QueueResults
        }
    }.
