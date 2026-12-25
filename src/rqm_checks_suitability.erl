%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% Whether the queues a migration would move can become quorum queues:
%% their mirrors are synchronized, and their arguments, policies, names and
%% lengths suit a quorum queue.
-module(rqm_checks_suitability).

-export([
    check_queue_synchronization/2,
    queue_synchronization/2,
    unsynchronized_queues/1,
    check_queue_suitability/2,
    check_queue_suitability/3,
    queue_suitability/3,
    over_quorum_length_limit_issues/1
]).

-include("rqm.hrl").
-include("rqm_checks.hrl").

-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").
-include_lib("rabbit/include/amqqueue.hrl").

%% @doc Check if all mirrored classic queues are fully synchronized
%% Returns ok if all queues have all mirrors synchronized,
%% {error, {unsynchronized_queues, Records}}, with an unsuitable_queue record for
%% each queue that is not fully synchronized.
-spec check_queue_synchronization(rabbit_types:vhost(), undefined | [binary()]) ->
    ok | {error, {unsynchronized_queues, [#unsuitable_queue{}]}}.
check_queue_synchronization(VHost, QueueNames) ->
    queue_synchronization(QueueNames, rqm_checks_queue_set:vhost_queues(VHost)).

%% As check_queue_synchronization/2, over VHostQueues from
%% rqm_checks_queue_set:vhost_queues/1.
queue_synchronization(QueueNames, VHostQueues) ->
    MigratableQueues = rqm_checks_queue_set:select_migration_queues(VHostQueues, QueueNames),
    case unsynchronized_queues(MigratableQueues) of
        [] ->
            ?LOG_DEBUG(
                "rqm: synchronization check: all ~tp migrate-able queues are fully synchronized",
                [length(MigratableQueues)]
            ),
            ok;
        UnsuitableRecords ->
            QueueNameBinaries = [
                rabbit_misc:rs(R#unsuitable_queue.resource)
             || R <- UnsuitableRecords
            ],
            ?LOG_ERROR(
                "rqm: synchronization check: ~tp queues are not fully synchronized: ~tp",
                [length(UnsuitableRecords), QueueNameBinaries]
            ),
            {error, {unsynchronized_queues, UnsuitableRecords}}
    end.

%% @doc The queues, of those given, that the synchronization check fails, as
%% the records a start with skip_unsuitable_queues skips them with. Logs
%% nothing. /check lists the records of the synchronization check instead,
%% from queue_check_results/3.
-spec unsynchronized_queues([amqqueue:amqqueue()]) -> [#unsuitable_queue{}].
unsynchronized_queues(Queues) ->
    [
        #unsuitable_queue{
            resource = amqqueue:get_name(Q),
            reason = unsynchronized,
            details = #{}
        }
     || Q <- Queues, not rqm_util:has_all_mirrors_synchronized(Q)
    ].

-spec check_queue_suitability(rabbit_types:vhost(), map()) ->
    ok | {error, {unsuitable_queues, map()}}.
check_queue_suitability(VHost, Opts) ->
    check_queue_suitability(VHost, Opts, rqm_checks_queue_set:vhost_queues(VHost)).

%% @doc As check_queue_suitability/2, over VHostQueues from
%% rqm_checks_queue_set:vhost_queues/1.
-spec check_queue_suitability(rabbit_types:vhost(), map(), [amqqueue:amqqueue()]) ->
    ok | {error, {unsuitable_queues, map()}}.
check_queue_suitability(VHost, Opts, VHostQueues) ->
    {Result, _TimedOut} = queue_suitability(VHost, Opts, VHostQueues),
    Result.

%% @doc As check_queue_suitability/3, with the queues that did not answer the
%% check of their count in time (over_quorum_length_limit_issues/1), for the
%% disk check to take as not reporting their size
%% (rqm_checks_resources:check_disk_space/5).
-spec queue_suitability(rabbit_types:vhost(), map(), [amqqueue:amqqueue()]) ->
    {ok | {error, {unsuitable_queues, map()}}, [rabbit_types:r(queue)]}.
queue_suitability(VHost, Opts, VHostQueues) ->
    Queues = rqm_checks_queue_set:select_migration_queues(
        VHostQueues, maps:get(queue_names, Opts, undefined)
    ),
    QueueCount = length(Queues),

    % Handle empty cluster case
    case QueueCount of
        0 ->
            ?LOG_DEBUG(
                "rqm: no queues to migrate in vhost ~ts, all queues suitable for migration", [
                    VHost
                ]
            ),
            {ok, []};
        _ ->
            % Collect ALL issues instead of stopping at the first one
            {AllIssues, Unanswered} = collect_all_suitability_issues(Queues, Opts),
            TimedOut = [Name || {Name, timeout} <- Unanswered],
            case AllIssues of
                [] -> {ok, TimedOut};
                _ -> {{error, {unsuitable_queues, #{problematic_queues => AllIssues}}}, TimedOut}
            end
    end.

%% @doc Collect all suitability issues from all queues, and the queues that
%% did not answer the check of their count
-spec collect_all_suitability_issues([amqqueue:amqqueue()], map()) ->
    {list(), [{rabbit_types:r(queue), timeout | unreachable}]}.
collect_all_suitability_issues(Queues, Opts) ->
    % Check for reject-publish-dlx issues
    RejectPublishDlxIssues = collect_reject_publish_dlx_issues(Queues),

    % Check for queue expiry issues
    QueueExpiresIssues = collect_queue_expires_issues(Queues),

    % Check for message TTL issues, unless the caller opted in to migrating
    % queues with a queue-level message TTL.
    MessageTtlIssues =
        case maps:get(allow_message_ttl, Opts, false) of
            true -> [];
            false -> collect_message_ttl_issues(Queues)
        end,

    % Check for a length limit that only the quorum queue would get (#427)
    QuorumLengthLimitIssues = collect_quorum_length_limit_issues(Queues),

    % Check for more messages than the quorum queue's length limit (#436)
    {OverQuorumLengthLimitIssues, Unanswered} = over_quorum_length_limit_issues(Queues),

    NameLengthIssues = collect_name_length_issues(Queues),

    % Combine all issues. The queue count limit applies to the run, not to
    % each queue: see check_queue_count/3.
    Issues =
        RejectPublishDlxIssues ++ QueueExpiresIssues ++ MessageTtlIssues ++
            QuorumLengthLimitIssues ++ OverQuorumLengthLimitIssues ++ NameLengthIssues,
    {Issues, Unanswered}.

%% @doc Collect reject-publish-dlx issues from queues
-spec collect_reject_publish_dlx_issues([amqqueue:amqqueue()]) -> list().
collect_reject_publish_dlx_issues(Queues) ->
    lists:filtermap(
        fun(Queue) ->
            Args = amqqueue:get_arguments(Queue),
            case rabbit_misc:table_lookup(Args, <<"x-overflow">>) of
                {_, <<"reject-publish-dlx">>} ->
                    {true, #unsuitable_queue{
                        resource = amqqueue:get_name(Queue),
                        reason = unsuitable_overflow,
                        details = #{overflow => <<"reject-publish-dlx">>}
                    }};
                _ ->
                    false
            end
        end,
        Queues
    ).

%% @doc Collect queue expires issues from queues
%% Queues with x-expires argument or expires policy are unsuitable because
%% the queue could expire and be deleted during the migration process
-spec collect_queue_expires_issues([amqqueue:amqqueue()]) -> list().
collect_queue_expires_issues(Queues) ->
    lists:filtermap(
        fun(Queue) ->
            Args = amqqueue:get_arguments(Queue),
            HasExpiresArg = rabbit_misc:table_lookup(Args, <<"x-expires">>) =/= undefined,
            HasExpiresPolicy = has_expires_policy(Queue),
            case HasExpiresArg orelse HasExpiresPolicy of
                true ->
                    {true, #unsuitable_queue{
                        resource = amqqueue:get_name(Queue),
                        reason = queue_expires,
                        details = #{
                            has_expires_arg => HasExpiresArg,
                            has_expires_policy => HasExpiresPolicy
                        }
                    }};
                false ->
                    false
            end
        end,
        Queues
    ).

%% @doc Check if queue has expires policy
-spec has_expires_policy(amqqueue:amqqueue()) -> boolean().
has_expires_policy(Queue) ->
    rqm_util:has_policy_key(Queue, <<"expires">>).

%% @doc Collect message TTL issues from queues
%% Queues with x-message-ttl argument or message-ttl policy are unsuitable because
%% messages could expire during the migration process, causing count mismatches
-spec collect_message_ttl_issues([amqqueue:amqqueue()]) -> list().
collect_message_ttl_issues(Queues) ->
    lists:filtermap(
        fun(Queue) ->
            Args = amqqueue:get_arguments(Queue),
            HasTtlArg = rabbit_misc:table_lookup(Args, <<"x-message-ttl">>) =/= undefined,
            HasTtlPolicy = has_message_ttl_policy(Queue),
            case HasTtlArg orelse HasTtlPolicy of
                true ->
                    {true, #unsuitable_queue{
                        resource = amqqueue:get_name(Queue),
                        reason = message_ttl,
                        details = #{
                            has_ttl_arg => HasTtlArg,
                            has_ttl_policy => HasTtlPolicy
                        }
                    }};
                false ->
                    false
            end
        end,
        Queues
    ).

%% @doc Collect name length issues from queues
%% A queue whose temporary name is too long for a shovel cannot be migrated:
%% its shovel would be refused after the temporary queue was declared (#309).
%% An empty queue needs no shovel, but it is refused too: messages can reach it
%% before preparation closes client connections.
-spec collect_name_length_issues([amqqueue:amqqueue()]) -> list().
collect_name_length_issues(Queues) ->
    Max = rqm_queue_naming:max_migratable_name_bytes(),
    lists:filtermap(
        fun(Queue) ->
            #resource{name = Name} = Resource = amqqueue:get_name(Queue),
            case byte_size(Name) > Max of
                true ->
                    {true, #unsuitable_queue{
                        resource = Resource,
                        reason = name_too_long,
                        details = #{name_bytes => byte_size(Name), max_name_bytes => Max}
                    }};
                false ->
                    false
            end
        end,
        Queues
    ).

%% @doc Check if queue has message-ttl policy
-spec has_message_ttl_policy(amqqueue:amqqueue()) -> boolean().
has_message_ttl_policy(Queue) ->
    rqm_util:has_policy_key(Queue, <<"message-ttl">>).

%% @doc Collect queues whose quorum queue would get a length limit that the
%% classic queue does not have, at the same or a lower value (#427). A policy
%% that applies only to quorum queues, or one that replaces the classic
%% queue's policy because that one does not apply to quorum queues (as an
%% ha-mode policy does not), would make the quorum queue drop or refuse the
%% messages beyond the limit. Both the quorum queue with the queue's own name
%% and the temporary one (tmp_<timestamp>_<name>) are checked, each with the
%% policy and operator policy RabbitMQ would give it.
-spec collect_quorum_length_limit_issues([amqqueue:amqqueue()]) -> list().
collect_quorum_length_limit_issues(Queues) ->
    %% The migration's own timestamp is not known yet; a policy pattern is
    %% not expected to depend on it.
    TmpId = {erlang:system_time(millisecond), node()},
    lists:filtermap(
        fun(Queue) ->
            #resource{name = Name} = Resource = amqqueue:get_name(Queue),
            TmpResource = Resource#resource{name = rqm_queue_naming:add_temp_prefix(Name, TmpId)},
            Limits = lists:usort(
                quorum_length_limits(Queue, Resource) ++ quorum_length_limits(Queue, TmpResource)
            ),
            case Limits of
                [] ->
                    false;
                _ ->
                    {true, #unsuitable_queue{
                        resource = Resource,
                        reason = quorum_length_limit,
                        details = #{limits => Limits}
                    }}
            end
        end,
        Queues
    ).

%% The length limits a quorum queue named Resource, declared as the migration
%% declares it from Queue, would get beyond those Queue already has.
quorum_length_limits(Queue, Resource) ->
    QQ = would_be_quorum_queue(Queue, Resource),
    [
        #{limit => Key, value => QuorumLimit}
     || Key <- [<<"max-length">>, <<"max-length-bytes">>],
        QuorumLimit <- [effective_length_limit(Key, QQ)],
        is_integer(QuorumLimit),
        not within_limit(effective_length_limit(Key, Queue), QuorumLimit)
    ].

%% A quorum queue named Resource, declared as the migration declares it from
%% Queue, with the policy and operator policy RabbitMQ would give it.
would_be_quorum_queue(Queue, Resource) ->
    %% The migration keeps the length limit arguments (rqm_phases:convert_args/1),
    %% and no other argument changes which policy applies.
    Args = [
        {<<"x-queue-type">>, longstr, <<"quorum">>}
        | [
            A
         || {K, _, _} = A <- amqqueue:get_arguments(Queue),
            K =:= <<"x-max-length">> orelse K =:= <<"x-max-length-bytes">>
        ]
    ],
    QQ0 = amqqueue:new(
        Resource,
        none,
        true,
        false,
        none,
        Args,
        Resource#resource.virtual_host,
        #{},
        rabbit_quorum_queue
    ),
    rabbit_policy:set(QQ0).

%% @doc The queues that hold more messages, or more message bytes, than their
%% quorum queue's length limit (#436). Whatever its overflow, the quorum queue
%% drops or refuses the messages beyond its limit. A classic queue with
%% x-overflow=reject-publish can hold more than its own limit, since it drops
%% none of the messages that are requeued, or that a lower limit leaves beyond
%% it. Unacknowledged messages count too: closing their connections returns
%% them to the queue. The limit is the lower of the final and the temporary
%% quorum queue's. The queues with a limit that did not answer are returned
%% apart, as {Name, timeout | unreachable}: a start's disk check refuses
%% them, and after preparation they fail the migration.
-spec over_quorum_length_limit_issues([amqqueue:amqqueue()]) ->
    {[#unsuitable_queue{}], [{rabbit_types:r(queue), timeout | unreachable}]}.
over_quorum_length_limit_issues(Queues) ->
    %% As in collect_quorum_length_limit_issues/1.
    TmpId = {erlang:system_time(millisecond), node()},
    Limited = [
        {Queue, Limits}
     || Queue <- Queues,
        Limits <- [quorum_queue_limits(Queue, TmpId)],
        Limits =/= []
    ],
    Infos = queues_info([Queue || {Queue, _} <- Limited], [messages, message_bytes]),
    Results = [
        over_quorum_length_limit_result(Queue, Limits, Info)
     || {{Queue, Limits}, Info} <- lists:zip(Limited, Infos)
    ],
    {[Issue || {over, Issue} <- Results], [U || {unanswered, U} <- Results]}.

%% Each length limit the quorum queues for Queue would get, as {Key, Limit},
%% the lower one if both the final and the temporary quorum queue get one.
quorum_queue_limits(Queue, TmpId) ->
    #resource{name = Name} = Resource = amqqueue:get_name(Queue),
    TmpResource = Resource#resource{name = rqm_queue_naming:add_temp_prefix(Name, TmpId)},
    QQs = [would_be_quorum_queue(Queue, R) || R <- [Resource, TmpResource]],
    [
        {Key, lists:min(Limits)}
     || Key <- [<<"max-length">>, <<"max-length-bytes">>],
        Limits <- [[L || QQ <- QQs, L <- [effective_length_limit(Key, QQ)], is_integer(L)]],
        Limits =/= []
    ].

over_quorum_length_limit_result(Queue, Limits, Info) when is_list(Info) ->
    Current = #{
        <<"max-length">> => proplists:get_value(messages, Info, 0),
        <<"max-length-bytes">> => proplists:get_value(message_bytes, Info, 0)
    },
    Over = [
        #{limit => Key, value => Limit, current => maps:get(Key, Current)}
     || {Key, Limit} <- Limits,
        maps:get(Key, Current) > Limit
    ],
    case Over of
        [] ->
            within;
        _ ->
            {over, #unsuitable_queue{
                resource = amqqueue:get_name(Queue),
                reason = over_quorum_length_limit,
                details = #{limits => Over}
            }}
    end;
over_quorum_length_limit_result(Queue, _Limits, Cause) ->
    {unanswered, {amqqueue:get_name(Queue), Cause}}.

%% Asks each queue for Items, as queue_info/3 does, each from a process of its
%% own and with one deadline, so that a queue that does not answer holds up
%% the others by one call timeout at most. Results keep the queues' order: a
%% queue's info, or `timeout' or `unreachable'.
queues_info(Queues, Items) ->
    Ref = make_ref(),
    Self = self(),
    Askers = [
        spawn_monitor(fun() ->
            Self !
                {Ref, self(), rqm_checks_queue_set:queue_info(Queue, Items, ?CHECK_CALL_TIMEOUT_MS)}
        end)
     || Queue <- Queues
    ],
    Deadline = erlang:monotonic_time(millisecond) + ?CHECK_CALL_TIMEOUT_MS + ?QUEUE_ASK_MARGIN_MS,
    [await_queue_info(Ref, Pid, MRef, Deadline) || {Pid, MRef} <- Askers].

await_queue_info(Ref, Pid, MRef, Deadline) ->
    Timeout = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Ref, Pid, Info} ->
            erlang:demonitor(MRef, [flush]),
            Info;
        {'DOWN', MRef, process, Pid, _} ->
            unreachable
    after Timeout ->
        exit(Pid, kill),
        receive
            {'DOWN', MRef, process, Pid, _} -> ok
        end,
        receive
            {Ref, Pid, Info} -> Info
        after 0 -> timeout
        end
    end.

%% A queue's limit is the lower of its argument and its policy's, as both
%% classic and quorum queues apply them.
effective_length_limit(Key, Queue) ->
    Arg =
        case rabbit_misc:table_lookup(amqqueue:get_arguments(Queue), <<"x-", Key/binary>>) of
            {_, V} when is_integer(V) -> V;
            _ -> undefined
        end,
    Policy =
        case rabbit_policy:get(Key, Queue) of
            P when is_integer(P) -> P;
            _ -> undefined
        end,
    case {Arg, Policy} of
        {undefined, _} -> Policy;
        {_, undefined} -> Arg;
        _ -> min(Arg, Policy)
    end.

%% Whether the classic queue's limit is already the quorum queue's, or lower.
within_limit(undefined, _QuorumLimit) -> false;
within_limit(ClassicLimit, QuorumLimit) -> ClassicLimit =< QuorumLimit.
