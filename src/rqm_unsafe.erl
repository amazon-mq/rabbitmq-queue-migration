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
    move_messages/5,
    phase_one_deadline/1,
    tidy_failed_queue/2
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
    source_low :: non_neg_integer(),
    destination_high :: non_neg_integer(),
    last_source :: non_neg_integer(),
    %% When the shovel last moved a message, or the stall timer last paused.
    progress_at :: integer(),
    %% Whether a client of the source has been seen: a consumer, or a source
    %% count that rose while the shovel ran.
    client_seen = false :: boolean()
}).

%% @doc Declares a phase's destination. A quorum queue already under the name
%% is used. A classic queue under the name was recreated by a client, as
%% clients that redeclare their queue when their consumer is cancelled do,
%% between the deletion of the old queue and this declaration: it is deleted,
%% with any message in it, and the declaration tried again.
-spec declare_destination(rabbit_types:r(queue), rabbit_framing:amqp_table()) ->
    {new | existing, amqqueue:amqqueue()}.
declare_destination(Resource, Args) ->
    declare_destination(Resource, Args, ?DECLARE_ATTEMPTS).

declare_destination(Resource, _Args, 0) ->
    error({destination_name_taken, Resource});
declare_destination(Resource, Args, AttemptsLeft) ->
    Declared = rqm_phases:declare_quorum_queue(Resource, Args),
    declared(Declared, Resource, Args, AttemptsLeft).

declared({new, Q}, _Resource, _Args, _AttemptsLeft) ->
    {new, Q};
declared({existing, Q}, Resource, Args, AttemptsLeft) ->
    existing(amqqueue:get_type(Q), Q, Resource, Args, AttemptsLeft).

existing(rabbit_quorum_queue, Q, _Resource, _Args, _AttemptsLeft) ->
    {existing, Q};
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
    %% Read with the plugin's own count, which raises rather than read 0 when
    %% the queue does not answer.
    {ok, Count} = rqm_db:get_message_count(OldQ),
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

phase_end(go_on, finished, _Wait) ->
    ok;
phase_end(go_on, Why, #wait{shovel = ShovelName, source = Source, last_source = Left}) ->
    ?LOG_WARNING(
        "rqm: shovel ~ts ~ts with ~b message(s) left in ~ts; they are lost when it is deleted",
        [ShovelName, Why, Left, rabbit_misc:rs(Source)]
    );
phase_end(fail, Why, #wait{source = Source, last_source = Left, destination_high = Moved}) ->
    error(
        {unsafe_phase_did_not_finish, Why, #{source => Source, left => Left, destination => Moved}}
    ).

%% @doc Whether a phase that ended may go on to delete its source. A shovel
%% that moved its count has finished. A phase that stalled or ran out of time
%% goes on if its source is empty, or a client was seen, which accounts for
%% what is left (loss accepted). Otherwise nothing a client did explains it,
%% and the queue fails, keeping its source.
-spec phase_verdict(finished | stalled | out_of_time, non_neg_integer(), boolean()) ->
    go_on | fail.
phase_verdict(finished, _Left, _ClientSeen) -> go_on;
phase_verdict(_Why, 0, _ClientSeen) -> go_on;
phase_verdict(_Why, _Left, true) -> go_on;
phase_verdict(_Why, _Left, false) -> fail.

wait(#wait{} = Wait0) ->
    Now = erlang:monotonic_time(millisecond),
    next_wait(shovel_finished(Wait0), Now, Wait0).

%% @doc The next step of a phase's wait at monotonic time Now.
-spec next_wait(boolean(), integer(), #wait{}) ->
    {finished | stalled | out_of_time, #wait{}}.
next_wait(true, _Now, Wait) ->
    {finished, Wait};
next_wait(false, Now, #wait{deadline = Deadline} = Wait) when Now >= Deadline ->
    {out_of_time, Wait};
next_wait(false, Now, #wait{} = Wait0) ->
    Wait1 = observe(Wait0),
    Paused = shovel_paused(Wait1) orelse alarm_active(),
    ProgressAt = progress_at(Paused, moved_since(Wait0, Wait1), Now, Wait0#wait.progress_at),
    Wait2 = Wait1#wait{progress_at = ProgressAt},
    stall_or_poll(Now - ProgressAt >= ?STALL_WINDOW_MS, Wait2).

stall_or_poll(true, Wait) ->
    {stalled, Wait};
stall_or_poll(false, Wait) ->
    ok = update_progress(Wait),
    timer:sleep(?POLL_INTERVAL_MS),
    wait(Wait).

%% @doc When the stall timer last restarted: it restarts when the shovel moved
%% a message (a new low in the source or a new high in the destination), and
%% while it is paused.
-spec progress_at(boolean(), boolean(), integer(), integer()) -> integer().
progress_at(true, _Moved, Now, _ProgressAt) -> Now;
progress_at(false, true, Now, _ProgressAt) -> Now;
progress_at(false, false, _Now, ProgressAt) -> ProgressAt.

moved_since(#wait{source_low = Low0, destination_high = High0}, #wait{
    source_low = Low1, destination_high = High1
}) ->
    Low1 < Low0 orelse High1 > High0.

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
    try rqm_db:get_message_count(Resource) of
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

%% Only the shovel clears its own parameter, once it has moved its count, until
%% the phase cleans it up.
shovel_finished(#wait{vhost = VHost, shovel = ShovelName}) ->
    rqm_shovel:parameter_gone(VHost, ShovelName).

update_progress(#wait{final = FinalResource, destination_queue = NewQ, opts = Opts}) ->
    rqm_phases:update_queue_status_progress(FinalResource, NewQ, Opts).

%% @doc After a queue failed in unsafe mode, removes the bindings of its
%% temporary queue, if it has one, so that it stops taking a copy of every
%% message routed to the queue with nothing to consume it. The temporary
%% queue and its messages are kept for the operator. Logs the failure for
%% alarms. Never raises.
-spec tidy_failed_queue(rabbit_types:r(queue), term()) -> ok.
tidy_failed_queue(#resource{name = Name} = Resource, MigrationId) ->
    ?LOG_ERROR("rqm: unsafe queue failed | migration_id ~s | queue ~ts", [
        rqm_util:format_migration_id(MigrationId), rabbit_misc:rs(Resource)
    ]),
    TmpName = rqm_queue_naming:add_temp_prefix(Name, MigrationId),
    Tmp = Resource#resource{name = TmpName},
    try
        unbind(rabbit_binding:list_for_destination(Tmp), Tmp)
    catch
        Class:Reason ->
            ?LOG_ERROR("rqm: could not unbind ~ts: ~tp:~tp", [rabbit_misc:rs(Tmp), Class, Reason])
    end.

unbind(Bindings, #resource{name = TmpName} = Tmp) ->
    Removable = rqm_phases:filter_default_bindings(Bindings, TmpName),
    Results = [rabbit_binding:remove(B, ?RQM_ACTING_USER) || B <- Removable],
    log_unbound(length(Removable), [R || R <- Results, R =/= ok], Tmp).

log_unbound(0, [], _Tmp) ->
    ok;
log_unbound(Count, [], Tmp) ->
    ?LOG_WARNING("rqm: removed ~b binding(s) of ~ts, which keeps its messages", [
        Count, rabbit_misc:rs(Tmp)
    ]);
log_unbound(_Count, Failed, Tmp) ->
    ?LOG_ERROR("rqm: could not remove ~b binding(s) of ~ts: ~tp", [
        length(Failed), rabbit_misc:rs(Tmp), Failed
    ]).
