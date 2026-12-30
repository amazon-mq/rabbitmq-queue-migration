%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% The parts of a queue's migration that differ in unsafe mode (#561). Clients
%% stay connected, so a phase must end whatever they do: the destination is
%% declared even if a client recreated its name as a classic queue, the shovel
%% moves the number of messages the source held and then deletes itself, and a
%% phase also ends when nothing moves for a stall window or its deadline
%% passes. Messages are not protected from live clients, but with every client
%% of the queue stopped a phase never deletes a source that still holds
%% messages it was asked to move: it fails the queue instead.
-module(rqm_unsafe).

-include("rqm.hrl").
-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit/include/amqqueue.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").

-export([
    declare_destination/2,
    declare_final_queue/3,
    move_messages/5,
    phase_one_deadline/1,
    tidy_failed_queue/3,
    unbind_phase_source/4
]).

-ifdef(TEST).
-export([
    phase_verdict/3,
    progress_at/4,
    clients_listed/1,
    status_paused/1
]).
-endif.

%% How many times a destination recreated as a classic queue is deleted and
%% declared again before the queue fails.
-define(DECLARE_ATTEMPTS, 3).
%% How long a phase waits for its shovel to move a message, while the shovel
%% runs unblocked and no resource alarm is active, before it ends the phase.
-ifdef(TEST).
-define(STALL_WINDOW_MS, 3000).
-else.
-define(STALL_WINDOW_MS, 10000).
-endif.
-define(POLL_INTERVAL_MS, 1000).
-define(STATUS_TIMEOUT_MS, 5000).
%% The bound on the count read that sets a phase's shovel, as the worker's own
%% read before it starts a queue.
-define(COUNT_TIMEOUT_MS, 30000).
%% The shovel connects with the direct client's dummy user.
-define(SHOVEL_USERNAME, <<"none">>).

-record(wait, {
    vhost :: binary(),
    shovel :: binary(),
    final :: rabbit_types:r(queue),
    source :: rabbit_types:r(queue),
    destination :: rabbit_types:r(queue),
    destination_queue :: amqqueue:amqqueue(),
    opts :: #migration_opts{},
    deadline :: integer(),
    %% The lowest source count and the highest destination count read so far.
    %% Only the source's measures progress: live publishers can reach the
    %% destination through its copied bindings.
    source_low :: non_neg_integer(),
    destination_high :: non_neg_integer(),
    last_source :: non_neg_integer(),
    %% When the source last reached a new low, or the stall timer last paused.
    progress_at :: integer(),
    %% Whether a client of the source has been seen: a consumer, or a source
    %% count that rose while the shovel ran.
    client_seen = false :: boolean()
}).

%% @doc Declares a phase's destination. A quorum queue already under the name
%% is used. A classic queue under the name was recreated by a client, as
%% clients that redeclare their queue when their consumer is cancelled do,
%% between the deletion of the old queue and this declaration: it is deleted,
%% with any message in it, and the declaration tried again. The last one found
%% is kept, and the queue fails, so that a queue is left under the name.
-spec declare_destination(rabbit_types:r(queue), rabbit_framing:amqp_table()) ->
    {new | existing, amqqueue:amqqueue()}.
declare_destination(Resource, Args) ->
    declare_destination(Resource, Args, ?DECLARE_ATTEMPTS).

declare_destination(Resource, Args, AttemptsLeft) ->
    Declared = rqm_phases:declare_quorum_queue(Resource, Args),
    declared(Declared, Resource, Args, AttemptsLeft).

declared({new, Q}, _Resource, _Args, _AttemptsLeft) ->
    {new, Q};
declared({existing, Q}, Resource, Args, AttemptsLeft) ->
    existing(amqqueue:get_type(Q), Q, Resource, Args, AttemptsLeft).

existing(rabbit_quorum_queue, Q, _Resource, _Args, _AttemptsLeft) ->
    {existing, Q};
existing(rabbit_classic_queue, _Q, Resource, _Args, 1) ->
    error({destination_name_taken, Resource});
existing(rabbit_classic_queue, Q, Resource, Args, AttemptsLeft) ->
    ?LOG_WARNING(
        "rqm: ~ts was declared again as a classic queue during its migration; "
        "deleting it and declaring the quorum queue",
        [rabbit_misc:rs(Resource)]
    ),
    ok = rqm_phases:delete_source_queue(Q, Resource),
    declare_destination(Resource, Args, AttemptsLeft - 1);
existing(Type, _Q, Resource, _Args, _AttemptsLeft) ->
    error({destination_name_taken, Resource, Type}).

%% @doc Declares the final queue of an empty queue, whose source, and with it
%% its bindings, is already deleted. If the declaration fails, the bindings
%% are added to the queue a client left under the name, so that messages
%% routed to the queue still reach it.
-spec declare_final_queue(rabbit_types:r(queue), rabbit_framing:amqp_table(), [#binding{}]) ->
    amqqueue:amqqueue().
declare_final_queue(Resource, Args, Bindings) ->
    try declare_destination(Resource, Args) of
        {_, Q} -> Q
    catch
        error:Reason:Stack ->
            ok = kept_bindings(rehome_bindings(Bindings, Resource, Resource), Resource),
            erlang:raise(error, Reason, Stack)
    end.

kept_bindings(ok, _Resource) ->
    ok;
kept_bindings(no_queue, Resource) ->
    ?LOG_WARNING("rqm: no queue is named ~ts, so its bindings are lost", [rabbit_misc:rs(Resource)]).

%% @doc The deadline of a queue's first phase: half of what is left of its
%% time budget, so that the second phase always has the other half.
-spec phase_one_deadline(#migration_opts{}) -> integer().
phase_one_deadline(#migration_opts{queue_deadline = QueueDeadline}) when
    is_integer(QueueDeadline)
->
    Now = erlang:monotonic_time(millisecond),
    Now + max(0, QueueDeadline - Now) div 2.

%% @doc Moves a phase's messages with a shovel that moves as many as the
%% source holds, then deletes itself, and waits for the phase to end. Raises
%% if the phase ended with the source still holding messages that no client
%% can explain.
-spec move_messages(
    rabbit_types:r(queue),
    amqqueue:amqqueue(),
    amqqueue:amqqueue(),
    phase_one | phase_two,
    #migration_opts{}
) -> ok.
move_messages(FinalResource, OldQ, NewQ, Phase, #migration_opts{} = Opts) ->
    %% A count read as 0 would delete a source that holds messages, so the read
    %% raises rather than read 0 when the queue does not answer.
    {ok, Count} = rqm_db:strict_message_count(amqqueue:get_name(OldQ), ?COUNT_TIMEOUT_MS),
    move_count(Count, FinalResource, OldQ, NewQ, Phase, Opts).

move_count(0, FinalResource, OldQ, _NewQ, _Phase, _Opts) ->
    ?LOG_DEBUG("rqm: ~ts is empty, no shovel needed (migration of ~ts)", [
        rabbit_misc:rs(amqqueue:get_name(OldQ)), rabbit_misc:rs(FinalResource)
    ]);
move_count(Count, FinalResource, OldQ, NewQ, Phase, #migration_opts{} = Opts) ->
    #resource{virtual_host = VHost} = FinalResource,
    Source = amqqueue:get_name(OldQ),
    Destination = amqqueue:get_name(NewQ),
    ShovelName = rqm_phases:create_migration_shovel_name(FinalResource, Phase),
    ShovelDef = rqm_shovel:build_definition(
        Source#resource.name, Destination#resource.name, Count, VHost, Count
    ),
    ?LOG_DEBUG("rqm: shovel ~ts moves ~b messages from ~ts to ~ts", [
        ShovelName, Count, rabbit_misc:rs(Source), rabbit_misc:rs(Destination)
    ]),
    try
        ok = rqm_shovel:create_and_verify(VHost, ShovelName, ShovelDef, unsafe),
        Now = erlang:monotonic_time(millisecond),
        Wait = #wait{
            vhost = VHost,
            shovel = ShovelName,
            final = FinalResource,
            source = Source,
            destination = Destination,
            destination_queue = NewQ,
            opts = Opts,
            deadline = Opts#migration_opts.queue_deadline,
            source_low = Count,
            destination_high = 0,
            last_source = Count,
            progress_at = Now
        },
        ok = phase_end(wait(Wait))
    after
        rqm_shovel:cleanup(ShovelName, VHost, unsafe)
    end.

phase_end({Why, #wait{last_source = Left, client_seen = ClientSeen} = Wait}) ->
    phase_end(phase_verdict(Why, Left, ClientSeen), Why, Wait).

%% A phase that goes on records the destination's count, as its polls do: a
%% shovel that finished before the first poll would otherwise leave the
%% queue's status showing nothing moved.
phase_end(go_on, finished, Wait) ->
    update_progress(Wait);
phase_end(go_on, Why, #wait{shovel = ShovelName, source = Source, last_source = Left} = Wait) ->
    ?LOG_WARNING(
        "rqm: shovel ~ts ~ts with ~b message(s) left in ~ts; they are lost when it is deleted",
        [ShovelName, Why, Left, rabbit_misc:rs(Source)]
    ),
    update_progress(Wait);
phase_end(fail, Why, #wait{source = Source, last_source = Left, destination_high = Moved}) ->
    error(
        {unsafe_phase_did_not_finish, Why, #{source => Source, left => Left, destination => Moved}}
    ).

%% @doc Whether a phase that ended may go on to delete its source. A shovel
%% that moved its count has finished. A phase that stalled or ran out of time
%% goes on if its source is empty, or a client was seen, which accounts for
%% what is left (loss accepted). Otherwise nothing a client did explains it,
%% and the queue fails, keeping its source. A phase whose shovel parameter was
%% cleared by something else, as the coordinator does for a lost node's
%% queues, has stopped, and fails too.
-spec phase_verdict(finished | stalled | out_of_time | stopped, non_neg_integer(), boolean()) ->
    go_on | fail.
phase_verdict(stopped, _Left, _ClientSeen) -> fail;
phase_verdict(finished, _Left, _ClientSeen) -> go_on;
phase_verdict(_Why, 0, _ClientSeen) -> go_on;
phase_verdict(_Why, _Left, true) -> go_on;
phase_verdict(_Why, _Left, false) -> fail.

wait(#wait{} = Wait0) ->
    Now = erlang:monotonic_time(millisecond),
    next_wait(shovel_finished(Wait0), Now, Wait0).

%% @doc The next step of a phase's wait at monotonic time Now.
-spec next_wait(boolean(), integer(), #wait{}) ->
    {finished | stalled | out_of_time | stopped, #wait{}}.
next_wait(true, _Now, Wait) ->
    {still_in_progress(Wait), Wait};
next_wait(false, Now, #wait{deadline = Deadline} = Wait) when Now >= Deadline ->
    {out_of_time, Wait};
next_wait(false, Now, #wait{} = Wait0) ->
    Wait1 = observe(Wait0),
    Paused = shovel_paused(Wait1) orelse alarm_active(),
    ProgressAt = progress_at(Paused, source_fell(Wait0, Wait1), Now, Wait0#wait.progress_at),
    Wait2 = Wait1#wait{progress_at = ProgressAt},
    stall_or_poll(Now - ProgressAt >= ?STALL_WINDOW_MS, Wait2).

stall_or_poll(true, Wait) ->
    {stalled, Wait};
stall_or_poll(false, Wait) ->
    ok = update_progress(Wait),
    timer:sleep(?POLL_INTERVAL_MS),
    wait(Wait).

%% @doc When the stall timer last restarted: it restarts when the source
%% reaches a new low, and while it is paused. A destination that grows is not
%% progress: live publishers can reach it through the bindings copied to it, so
%% with them the timer would never fire and each phase would wait for its
%% deadline.
-spec progress_at(boolean(), boolean(), integer(), integer()) -> integer().
progress_at(true, _Moved, Now, _ProgressAt) -> Now;
progress_at(false, true, Now, _ProgressAt) -> Now;
progress_at(false, false, _Now, ProgressAt) -> ProgressAt.

source_fell(#wait{source_low = Low0}, #wait{source_low = Low1}) ->
    Low1 < Low0.

%% Reads the counts and the source's clients. A count that cannot be read is
%% no reading.
observe(#wait{source = Source, destination = Destination} = Wait0) ->
    Wait1 = observe_source(count(Source), Wait0),
    Wait2 = observe_destination(count(Destination), Wait1),
    observe_consumers(client_consumers(Source) > 0, Wait2).

observe_source(unknown, Wait) ->
    Wait;
observe_source(Count, #wait{source_low = Low, last_source = Last} = Wait) ->
    Wait#wait{
        source_low = min(Low, Count),
        last_source = Count,
        client_seen = Wait#wait.client_seen orelse Count > Last
    }.

observe_destination(unknown, Wait) ->
    Wait;
observe_destination(Count, #wait{destination_high = High} = Wait) ->
    Wait#wait{destination_high = max(High, Count)}.

observe_consumers(true, Wait) -> Wait#wait{client_seen = true};
observe_consumers(false, Wait) -> Wait.

count(Resource) ->
    try rqm_db:strict_message_count(Resource, ?STATUS_TIMEOUT_MS) of
        {ok, Count} -> Count
    catch
        error:{message_count_unavailable, _, _} -> unknown
    end.

%% The consumers of a queue other than a migration shovel, which connects with
%% the direct client's dummy user. 0 if they cannot be listed.
client_consumers(Resource) ->
    Listed = rqm_proc:run(fun() -> list_consumers(Resource) end, ?STATUS_TIMEOUT_MS),
    clients_listed(Listed).

clients_listed({ok, Consumers}) when is_list(Consumers) ->
    length([C || C <- Consumers, element(8, C) =/= ?SHOVEL_USERNAME]);
clients_listed(_NotListed) ->
    0.

list_consumers(Resource) ->
    case rabbit_amqqueue:lookup(Resource) of
        {ok, Q} -> rabbit_amqqueue:consumers(Q);
        {error, not_found} -> []
    end.

%% Whether the stall timer pauses for the shovel: it is held by credit flow or
%% blocked by a resource alarm. A status that cannot be read does not pause
%% it.
shovel_paused(#wait{vhost = VHost, shovel = ShovelName}) ->
    Looked = rqm_proc:run(
        fun() -> rabbit_shovel_status:lookup({VHost, ShovelName}) end, ?STATUS_TIMEOUT_MS
    ),
    status_paused(Looked).

status_paused({ok, Status}) when is_list(Status) ->
    info_paused(proplists:get_value(info, Status));
status_paused(_NotRead) ->
    false.

info_paused({running, Info}) when is_list(Info) ->
    lists:member(proplists:get_value(blocked_status, Info), [flow, blocked]);
info_paused(_Info) ->
    false.

alarm_active() ->
    try rabbit_alarm:get_alarms(?STATUS_TIMEOUT_MS) of
        Alarms -> Alarms =/= []
    catch
        _:_ -> false
    end.

%% The shovel clears its own parameter once it has moved its count; so does
%% the coordinator for a lost node's queues, which it marks failed first.
shovel_finished(#wait{vhost = VHost, shovel = ShovelName}) ->
    rqm_shovel:parameter_gone(VHost, ShovelName).

still_in_progress(#wait{final = FinalResource, opts = #migration_opts{migration_id = Id}}) ->
    queue_status_finished(rqm_db:get_queue_status(FinalResource, Id)).

queue_status_finished({ok, #queue_migration_status{status = in_progress}}) -> finished;
queue_status_finished({ok, #queue_migration_status{}}) -> stopped;
queue_status_finished({error, not_found}) -> stopped.

update_progress(#wait{final = FinalResource, destination_queue = NewQ, opts = Opts}) ->
    rqm_phases:update_queue_status_progress(FinalResource, NewQ, Opts).

%% @doc After a queue failed in unsafe mode, moves the bindings of its
%% temporary queue, if it has one, to the queue under the queue's name, if
%% there is one, so that the temporary queue stops taking a copy of every
%% message routed to the queue with nothing to consume it, and those messages
%% still reach a queue. With no queue under the name, the temporary queue
%% keeps them. The temporary queue and its messages are kept for the
%% operator. Logs the failure for alarms. Nothing for a safe migration. Never
%% raises.
-spec tidy_failed_queue(migration_mode(), rabbit_types:r(queue), term()) -> ok.
tidy_failed_queue(safe, _Resource, _MigrationId) ->
    ok;
tidy_failed_queue(unsafe, #resource{name = Name} = Resource, MigrationId) ->
    ?LOG_ERROR("rqm: unsafe queue failed | migration_id ~s | queue ~ts", [
        rqm_util:format_migration_id(MigrationId), rabbit_misc:rs(Resource)
    ]),
    Tmp = Resource#resource{name = rqm_queue_naming:add_temp_prefix(Name, MigrationId)},
    try
        move_bindings(rabbit_binding:list_for_destination(Tmp), Tmp, Resource)
    catch
        Class:Reason ->
            ?LOG_ERROR("rqm: could not move the bindings of ~ts: ~tp:~tp", [
                rabbit_misc:rs(Tmp), Class, Reason
            ])
    end.

move_bindings(Bindings, Tmp, Resource) ->
    moved(rehome_bindings(Bindings, Tmp, Resource), Bindings, Tmp, Resource).

moved(ok, Bindings, Tmp, Resource) ->
    {Count, Failed} = remove_bindings(Bindings, Tmp),
    log_moved(Count, Failed, Tmp, Resource);
moved(no_queue, _Bindings, Tmp, Resource) ->
    ?LOG_WARNING("rqm: no queue is named ~ts, so ~ts keeps its bindings", [
        rabbit_misc:rs(Resource), rabbit_misc:rs(Tmp)
    ]).

%% Adds Bindings, of queue From, to the queue named Resource, if there is one.
rehome_bindings(Bindings, From, Resource) ->
    rehome(rabbit_amqqueue:lookup(Resource), Bindings, From, Resource).

rehome({ok, _Q}, Bindings, From, Resource) ->
    rqm_phases:copy_bindings(Bindings, From, Resource);
rehome({error, not_found}, _Bindings, _From, _Resource) ->
    no_queue.

log_moved(0, [], _Tmp, _Resource) ->
    ok;
log_moved(Count, [], Tmp, Resource) ->
    ?LOG_WARNING("rqm: moved ~b binding(s) of ~ts, which keeps its messages, to ~ts", [
        Count, rabbit_misc:rs(Tmp), rabbit_misc:rs(Resource)
    ]);
log_moved(_Count, Failed, Tmp, _Resource) ->
    log_failed_removals(Failed, Tmp).

%% @doc In an unsafe migration's second phase, removes the temporary queue's
%% bindings once the final queue has them, so that publishers stop routing to
%% the queue the phase deletes: on 3.13, a channel's first publish to a quorum
%% queue that is deleted while it registers closes the client's connection.
%% The final queue receives every message published from then on, and a failed
%% queue's temporary queue is left as `tidy_failed_queue/3' leaves it. The
%% first phase's source keeps its bindings until it is deleted, and a safe
%% migration has no clients.
-spec unbind_phase_source(
    migration_mode(), phase_one | phase_two, [#binding{}], rabbit_types:r(queue)
) -> ok.
unbind_phase_source(safe, _Phase, _Bindings, _Source) ->
    ok;
unbind_phase_source(unsafe, phase_one, _Bindings, _Source) ->
    ok;
unbind_phase_source(unsafe, phase_two, Bindings, Tmp) ->
    {_Count, Failed} = remove_bindings(Bindings, Tmp),
    log_failed_removals(Failed, Tmp).

%% Removes Queue's bindings in Bindings, except its default exchange binding:
%% how many it removed, and the results of those that failed.
remove_bindings(Bindings, #resource{name = Name}) ->
    Removable = rqm_phases:filter_default_bindings(Bindings, Name),
    Results = [rabbit_binding:remove(B, ?RQM_ACTING_USER) || B <- Removable],
    {length(Removable), [R || R <- Results, R =/= ok]}.

log_failed_removals([], _Queue) ->
    ok;
log_failed_removals(Failed, Queue) ->
    ?LOG_ERROR("rqm: could not remove ~b binding(s) of ~ts: ~tp", [
        length(Failed), rabbit_misc:rs(Queue), Failed
    ]).
