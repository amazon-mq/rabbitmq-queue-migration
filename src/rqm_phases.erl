%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% The two phases of a queue's migration: classic queue to temporary quorum
%% queue, then to the final quorum queue. Each declares the destination,
%% copies the bindings, moves the messages with a shovel, verifies the
%% counts and deletes the source.
-module(rqm_phases).

-include("rqm.hrl").
-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit/include/amqqueue.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").

%% Shovel completion stability check iterations
-define(SHOVEL_STABILITY_ITERATIONS, 15).

-export([
    migrate_empty_queue_fast_path/4,
    migrate_with_messages/4,
    create_migration_shovel_name/2
]).

%% Shared with rqm_unsafe.
-export([
    copy_bindings/3,
    declare_quorum_queue/2,
    delete_source_queue/2,
    filter_default_bindings/2,
    update_queue_status_progress/3
]).

-ifdef(TEST).
-export([
    wait_for_shovel_completion/7
]).
-endif.

migrate_to_tmp_qq(FinalResource, Q, #migration_opts{} = Opts) ->
    AddTmpPrefixFun = fun rqm_queue_naming:add_temp_prefix/2,
    migrate(FinalResource, Q, AddTmpPrefixFun, phase_one, Opts).

tmp_qq_to_qq(FinalResource, Q, #migration_opts{} = Opts) ->
    RemoveTmpPrefixFun = fun rqm_queue_naming:remove_temp_prefix/2,
    migrate(FinalResource, Q, RemoveTmpPrefixFun, phase_two, Opts).

migrate_empty_queue_fast_path(ClassicQ, Resource, _Status, #migration_opts{
    migration_id = MigrationId, migration_mode = Mode
}) ->
    ?LOG_DEBUG("rqm: fast-path migration for empty ~ts", [rabbit_misc:rs(Resource)]),

    % Create final quorum queue directly (skip temporary queue)

    % Same name as original
    FinalResource = Resource,
    NewArgs = convert_args(amqqueue:get_arguments(ClassicQ)),

    % Copy bindings from classic to quorum queue
    Bindings = rabbit_binding:list_for_destination(Resource),
    ?LOG_DEBUG("rqm: copying ~w bindings for ~ts", [length(Bindings), rabbit_misc:rs(Resource)]),

    % Delete the source classic queue first (safe because AMQP is blocked)
    ok = delete_source_queue(ClassicQ, Resource),

    % Create the final quorum queue (no name conflict now)
    NewQ = declare_final_queue(Mode, FinalResource, NewArgs, Bindings),

    % Add bindings to the new quorum queue
    ok = copy_bindings(Bindings, Resource, FinalResource),

    ?LOG_DEBUG("rqm: marking empty ~ts as completed", [rabbit_misc:rs(Resource)]),
    ok = complete_queue(Resource, MigrationId),

    ?LOG_DEBUG("rqm: fast-path migration completed for ~ts", [rabbit_misc:rs(Resource)]),
    {ok, NewQ}.

%% In the fast path, unsafe mode's clients can have declared the name again
%% since the source was deleted (#561).
declare_final_queue(safe, FinalResource, NewArgs, _Bindings) ->
    case declare_quorum_queue(FinalResource, NewArgs) of
        {new, Queue} ->
            ?LOG_DEBUG("rqm: created final quorum ~ts", [rabbit_misc:rs(FinalResource)]),
            Queue;
        {existing, Queue} ->
            ?LOG_DEBUG("rqm: using existing quorum ~ts", [rabbit_misc:rs(FinalResource)]),
            Queue
    end;
declare_final_queue(unsafe, FinalResource, NewArgs, Bindings) ->
    rqm_unsafe:declare_final_queue(FinalResource, NewArgs, Bindings).

migrate_with_messages(ClassicQ, Resource, Status, #migration_opts{} = Opts) ->
    ?LOG_DEBUG(
        "rqm: ~ts entering phase 1 - creating temporary quorum queue",
        [rabbit_misc:rs(Resource)]
    ),
    StartTime = erlang:system_time(millisecond),
    {ok, QuorumQ0} = migrate_to_tmp_qq(Resource, ClassicQ, phase_one_opts(Opts)),
    Phase1Time = erlang:system_time(millisecond) - StartTime,
    ?LOG_DEBUG(
        "rqm: ~ts phase 1 completed in ~wms",
        [rabbit_misc:rs(Resource), Phase1Time]
    ),

    ?LOG_DEBUG(
        "rqm: ~ts entering phase 2 - migrating to final quorum queue",
        [rabbit_misc:rs(Resource)]
    ),
    Phase2Start = erlang:system_time(millisecond),
    {ok, QuorumQ1} = tmp_qq_to_qq(Resource, QuorumQ0, Opts),
    Phase2Time = erlang:system_time(millisecond) - Phase2Start,
    ?LOG_DEBUG(
        "rqm: ~ts phase 2 completed in ~wms",
        [rabbit_misc:rs(Resource), Phase2Time]
    ),

    ?LOG_DEBUG("rqm: marking ~ts as completed", [rabbit_misc:rs(Resource)]),
    ok = complete_queue(Resource, Status#queue_migration_status.migration_id),

    {ok, QuorumQ1}.

%% In unsafe mode each phase has its own deadline, so that the second phase is
%% never left without time (#561). In safe mode both phases take what is left
%% of the queue's budget (#181).
phase_one_opts(#migration_opts{migration_mode = safe} = Opts) ->
    Opts;
phase_one_opts(#migration_opts{migration_mode = unsafe} = Opts) ->
    Opts#migration_opts{queue_deadline = rqm_unsafe:phase_one_deadline(Opts)}.

%% Marks a migrated queue completed and counts it. The status record keeps
%% the migrated count that verification measured.
complete_queue(Resource, MigrationId) ->
    {ok, _} = rqm_db:update_queue_status_completed(Resource, MigrationId),
    {ok, _} = rqm_db:update_migration_completed_count(MigrationId),
    ok.

migrate(
    FinalResource,
    Q,
    NameFun,
    Phase,
    #migration_opts{migration_id = MigrationId, migration_mode = Mode} = Opts
) ->
    Resource = amqqueue:get_name(Q),
    QName = Resource#resource.name,
    NewQName = NameFun(QName, MigrationId),

    ?LOG_DEBUG("rqm: migrating ~tp to ~tp", [QName, NewQName]),

    NewResource = Resource#resource{name = NewQName},

    NewArgs = convert_args(amqqueue:get_arguments(Q)),

    NewQ = declare_phase_destination(Mode, NewResource, NewArgs),

    Bindings = rabbit_binding:list_for_destination(Resource),
    ok = copy_bindings(Bindings, Resource, NewResource),
    ok = rqm_unsafe:unbind_phase_source(Mode, Phase, Bindings, Resource),

    ok = migrate_queue_messages(FinalResource, Q, NewQ, Phase, Opts),

    %% Delete the source queue after successful message migration
    ok = delete_source_queue(Q, Resource),

    {ok, NewQ}.

declare_phase_destination(safe, NewResource, NewArgs) ->
    case declare_quorum_queue(NewResource, NewArgs) of
        {new, Queue} ->
            ?LOG_DEBUG("rqm: created new queue ~ts", [rabbit_misc:rs(NewResource)]),
            Queue;
        {existing, Queue} ->
            ?LOG_WARNING("rqm: using existing queue ~ts", [rabbit_misc:rs(NewResource)]),
            Queue
    end;
declare_phase_destination(unsafe, NewResource, NewArgs) ->
    {_, Queue} = rqm_unsafe:declare_destination(NewResource, NewArgs),
    Queue.

%% Adds the source's bindings to Destination, except its default exchange
%% binding, which Destination already has. A binding that fails is logged.
copy_bindings(Bindings, Source, Destination) ->
    FilteredBindings = filter_default_bindings(Bindings, Source#resource.name),
    ?LOG_DEBUG(
        "rqm: filtered ~w default bindings, ~w remaining for ~ts",
        [
            length(Bindings) - length(FilteredBindings),
            length(FilteredBindings),
            rabbit_misc:rs(Source)
        ]
    ),
    BindingResults = [
        rabbit_binding:add(B#binding{destination = Destination}, ?RQM_ACTING_USER)
     || B <- FilteredBindings
    ],
    case [R || R <- BindingResults, R =/= ok] of
        [] ->
            ?LOG_DEBUG("rqm: successfully created ~p bindings for ~ts", [
                length(FilteredBindings), rabbit_misc:rs(Source)
            ]);
        FailedBindings ->
            ?LOG_ERROR("rqm: ~p binding(s) failed for ~ts: ~tp", [
                length(FailedBindings), rabbit_misc:rs(Source), FailedBindings
            ])
    end.

%% Declares a durable quorum queue, the temporary or the final one, with the
%% converted arguments, as the migration's acting user.
declare_quorum_queue(Resource, Args) ->
    rabbit_amqqueue:declare(Resource, true, false, Args, none, ?RQM_ACTING_USER).

%% Deletes a queue the migration has moved, or an empty one it replaces.
delete_source_queue(Q, Resource) ->
    try
        case rabbit_amqqueue:delete(Q, false, false, ?RQM_ACTING_USER) of
            {ok, _} ->
                ?LOG_DEBUG("rqm: deleted source queue ~ts", [rabbit_misc:rs(Resource)]);
            Error ->
                ?LOG_ERROR("rqm: failed to delete source queue ~ts: ~tp", [
                    rabbit_misc:rs(Resource), Error
                ]),
                error({failed_to_delete_source_queue, Resource, Error})
        end
        %% LRB this really shouldn't be necessary
        %% See mqtt_node.erl line 167
    catch
        exit:{{shutdown, delete}, Stack} ->
            ?LOG_WARNING("rqm: unexpected exit when deleting QQ ~tp", [Stack])
    end.

migrate_queue_messages(
    FinalResource, OldQ, NewQ, Phase, #migration_opts{migration_mode = safe} = Opts
) ->
    ok = migrate_queue_messages_with_shovel(FinalResource, OldQ, NewQ, Phase, Opts);
migrate_queue_messages(
    FinalResource, OldQ, NewQ, Phase, #migration_opts{migration_mode = unsafe} = Opts
) ->
    ok = rqm_unsafe:move_messages(FinalResource, OldQ, NewQ, Phase, Opts).

migrate_queue_messages_with_shovel(FinalResource, OldQ, NewQ, Phase, #migration_opts{} = Opts) ->
    OldQName = get_queue_name(OldQ),
    NewQName = get_queue_name(NewQ),
    VHost = get_vhost_from_resource(FinalResource),
    ShovelName = create_migration_shovel_name(FinalResource, Phase),

    {ok, MessagesToMigrate} = rqm_db:get_message_count(OldQ),
    {ok, DestInitialCount} = rqm_db:get_message_count(NewQ),

    ?LOG_DEBUG(
        "rqm: starting shovel-based migration from ~ts (~tp messages) to ~ts (~tp messages) (shovel: ~ts)",
        [OldQName, MessagesToMigrate, NewQName, DestInitialCount, ShovelName]
    ),

    case DestInitialCount of
        0 ->
            ok;
        Val when is_integer(Val) ->
            ?LOG_ERROR("rqm: expected 0 messages in queue ~tp, got ~tp", [NewQName, Val])
    end,

    %% Store pre-migration counts for verification
    PreMigrationCounts = #{
        source => MessagesToMigrate,
        destination => DestInitialCount,
        expected_total => MessagesToMigrate + DestInitialCount
    },

    ShovelDef = rqm_shovel:build_definition(OldQName, NewQName, MessagesToMigrate, VHost),

    try
        ?LOG_DEBUG("rqm: creating and verifying shovel ~ts", [ShovelName]),
        ok = rqm_shovel:create_and_verify(VHost, ShovelName, ShovelDef),

        ok = wait_for_shovel_completion(
            ShovelName, VHost, FinalResource, OldQ, NewQ, PreMigrationCounts, Opts
        )
    catch
        Class:Reason:Stack ->
            ?LOG_ERROR("rqm: shovel ~ts failed: ~tp:~tp", [ShovelName, Class, Reason]),
            ?LOG_ERROR("~tp", [Stack]),
            erlang:raise(Class, Reason, Stack)
    after
        rqm_shovel:cleanup(ShovelName, VHost)
    end.

%% NB: with relaxed_checks_on_redeclaration, a client redeclaring a migrated
%% queue as classic is still checked against the arguments below, so
%% convert_args/1 must keep them unchanged. From
%% deps/rabbit/src/rabbit_amqqueue.erl:
%%
%% perform_limited_equivalence_checks_on_qq_redeclaration(Q, NewArgs) ->
%%     QName = amqqueue:get_name(Q),
%%     ExistingArgs = amqqueue:get_arguments(Q),
%%     CheckTypeArgs = [<<"x-dead-letter-exchange">>,
%%                      <<"x-dead-letter-routing-key">>,
%%                      <<"x-expires">>,
%%                      <<"x-max-length">>,
%%                      <<"x-max-length-bytes">>,
%%                      <<"x-single-active-consumer">>,
%%                      <<"x-message-ttl">>],
%%     ok = rabbit_misc:assert_args_equivalence(ExistingArgs, NewArgs, QName, CheckTypeArgs).
convert_args(Args) ->
    QQType = {<<"x-queue-type">>, longstr, <<"quorum">>},
    NewArgs =
        lists:filtermap(
            fun
                %% reject-publish-dlx is not supported by quorum queues and reject-publish
                %% does not work the same way (no dead lettering). This should be caught
                %% by the compatibility checker and prevent migration.
                %% https://www.rabbitmq.com/docs/quorum-queues#dead-lettering
                ({<<"x-overflow">>, longstr, <<"reject-publish-dlx">>}) ->
                    ?LOG_WARNING(
                        "rqm: UNEXPECTED reject-publish-dlx found in convert_args/1. "
                        "This should have been caught by compatibility checking. "
                        "Converting to reject-publish (NOTE: dead lettering behavior will be lost)."
                    ),
                    {true, {<<"x-overflow">>, longstr, <<"reject-publish">>}};
                % Remove classic queue specific arguments that don't apply to quorum queues
                ({<<"x-max-priority">>, _, _}) ->
                    % Priority queues work differently in quorum queues
                    false;
                ({<<"x-queue-mode">>, _, _}) ->
                    % Lazy mode doesn't apply to quorum queues
                    false;
                ({<<"x-queue-type">>, _, _}) ->
                    % Will be replaced with quorum type
                    false;
                ({<<"x-queue-master-locator">>, _, _}) ->
                    % Master locator is classic queue specific
                    false;
                ({<<"x-queue-version">>, _, _}) ->
                    % Queue version is classic queue specific
                    false;
                % Keep all other arguments (including critical ones that will be checked)
                (Arg) ->
                    {true, Arg}
            end,
            Args
        ),
    [QQType | NewArgs].

create_migration_shovel_name(Resource, Phase) ->
    QueueName = Resource#resource.name,
    PhaseStr =
        case Phase of
            phase_one -> <<"_p1">>;
            phase_two -> <<"_p2">>
        end,
    <<"migration_", QueueName/binary, PhaseStr/binary>>.

get_queue_name(Q) ->
    Resource = amqqueue:get_name(Q),
    Resource#resource.name.

get_vhost_from_resource(Resource) ->
    Resource#resource.virtual_host.

%% Filter out default exchange bindings to avoid duplicates
%% Default exchange bindings are automatically created for new queues
filter_default_bindings(Bindings, QueueName) ->
    lists:filter(
        fun(#binding{source = Source, key = Key}) ->
            not (Source#resource.name =:= <<"">> andalso Key =:= QueueName)
        end,
        Bindings
    ).

%% Wait for shovel to complete migration using message count-based detection
wait_for_shovel_completion(
    ShovelName,
    VHost,
    FinalResource,
    SrcQueue,
    DestQueue,
    PreMigrationCounts,
    #migration_opts{} = Opts
) when ?is_amqqueue(SrcQueue), ?is_amqqueue(DestQueue) ->
    wait_for_shovel_completion_stable(
        ShovelName,
        VHost,
        FinalResource,
        SrcQueue,
        DestQueue,
        PreMigrationCounts,
        shovel_wait_deadline(Opts),
        [],
        Opts
    ).

%% A shovel wait takes what is left of the queue's time budget (#181).
shovel_wait_deadline(#migration_opts{queue_deadline = QueueDeadline}) when
    is_integer(QueueDeadline)
->
    QueueDeadline.

wait_for_shovel_completion_stable(
    ShovelName,
    VHost,
    FinalResource,
    SrcQueue,
    DestQueue,
    PreMigrationCounts,
    WaitDeadline,
    DestCountHistory,
    #migration_opts{} = Opts
) ->
    {ok, SrcCount} = rqm_db:get_message_count(SrcQueue),
    {ok, DestCount} = rqm_db:get_message_count(DestQueue),

    % Keep last N destination counts for stability check
    NewHistory = [
        DestCount | lists:sublist(DestCountHistory, ?SHOVEL_STABILITY_ITERATIONS - 1)
    ],

    ExpectedTotal = maps:get(expected_total, PreMigrationCounts),

    %% Every reading is checked for completion before the deadline, so a
    %% phase whose wait starts late still completes if its first reading
    %% shows the transfer done: an empty source and exactly the expected count
    %% in the destination (#181). Any other first reading, for example after
    %% TTL expiry or duplicates, needs a stable history, so a late wait then
    %% fails with shovel_timeout at once.
    case check_shovel_completion_by_stability(ExpectedTotal, SrcCount, DestCount, NewHistory) of
        {completed, Reason} ->
            ?LOG_DEBUG(
                "rqm: shovel completed (~p) after ~w stability iterations - src: ~w, dest: ~w",
                [Reason, length(NewHistory), SrcCount, DestCount]
            ),
            {ok, _} = verify_and_update_progress(
                ExpectedTotal, FinalResource, SrcQueue, DestQueue, Opts
            ),
            ok;
        in_progress ->
            ok = check_wait_deadline(
                erlang:monotonic_time(millisecond), WaitDeadline, ExpectedTotal, SrcCount, DestCount
            ),
            SrcQueueName = amqqueue:get_name(SrcQueue),
            DestQueueName = amqqueue:get_name(DestQueue),
            ?LOG_DEBUG(
                "rqm: shovel in progress - src: ~ts (~w), dest: ~ts (~w)",
                [
                    rabbit_misc:rs(SrcQueueName),
                    SrcCount,
                    rabbit_misc:rs(DestQueueName),
                    DestCount
                ]
            ),
            update_queue_status_progress(FinalResource, DestQueue, Opts),

            timer:sleep(1000),

            wait_for_shovel_completion_stable(
                ShovelName,
                VHost,
                FinalResource,
                SrcQueue,
                DestQueue,
                PreMigrationCounts,
                WaitDeadline,
                NewHistory,
                Opts
            )
    end.

check_wait_deadline(Now, WaitDeadline, ExpectedTotal, SrcCount, DestCount) when
    Now >= WaitDeadline
->
    ?LOG_ERROR("rqm: timeout waiting for message transfer completion"),
    CurrentCounts = #{
        src_count => SrcCount,
        dest_count => DestCount,
        total_count => SrcCount + DestCount
    },
    error({shovel_timeout, ExpectedTotal, CurrentCounts});
check_wait_deadline(_Now, _WaitDeadline, _ExpectedTotal, _SrcCount, _DestCount) ->
    ok.

% This is the case where the destination count is exactly the expected total,
% with source count being 0. We're definitely done at this point!
check_shovel_completion_by_stability(ExpectedTotal, 0, ExpectedTotal, _DestCountHistory) ->
    {completed, source_empty_and_destination_exact_count};
% Even when source is empty, wait for destination count stability
% to handle race conditions with quorum queue count updates
check_shovel_completion_by_stability(_ExpectedTotal, 0, DestCount, DestCountHistory) when
    length(DestCountHistory) >= ?SHOVEL_STABILITY_ITERATIONS
->
    % Check if destination count has been stable for N iterations
    destination_stable(lists:all(fun(Count) -> Count =:= DestCount end, DestCountHistory));
check_shovel_completion_by_stability(_ExpectedTotal, 0, _DestCount, _DestCountHistory) ->
    % Source empty but not enough destination history yet
    in_progress;
check_shovel_completion_by_stability(_ExpectedTotal, SrcCount, _DestCount, _DestCountHistory) when
    is_integer(SrcCount) andalso SrcCount > 0
->
    % Source still has messages - shovel must be in progress.
    in_progress.

destination_stable(true) ->
    % Source empty AND destination stable - transfer complete
    {completed, source_empty_and_destination_stable};
destination_stable(false) ->
    % Source empty but destination still changing - wait for stability
    in_progress.

update_queue_status_progress(#resource{} = FinalResource, DestQueue, #migration_opts{
    migration_id = MigrationId
}) when
    ?is_amqqueue(DestQueue)
->
    DestQueueResource = amqqueue:get_name(DestQueue),
    try
        {ok, TotalMessageCount} = rqm_db:get_message_count(DestQueueResource),
        case rqm_db:update_queue_status_progress(FinalResource, MigrationId, TotalMessageCount) of
            {ok, _} ->
                ok;
            {error, Reason0} ->
                ?LOG_WARNING(
                    "rqm: failed to update queue progress for ~ts: ~tp",
                    [rabbit_misc:rs(FinalResource), Reason0]
                ),
                ok
        end
    catch
        Class:Reason1:Stack ->
            ?LOG_ERROR(
                "rqm: unexpected error (~ts): ~tp:~tp",
                [rabbit_misc:rs(DestQueueResource), Class, Reason1]
            ),
            ?LOG_DEBUG("~tp", [Stack])
    end.

%% Verify message counts and update progress with actual counts
verify_and_update_progress(
    ExpectedTotal, FinalResource, SrcQueue, DestQueue, #migration_opts{} = Opts
) ->
    {ok, SrcFinalCount} = rqm_db:get_message_count(SrcQueue),
    {ok, DestFinalCount} = rqm_db:get_message_count(DestQueue),
    ActualTotal = SrcFinalCount + DestFinalCount,
    verify_message_counts(ExpectedTotal, ActualTotal, FinalResource, DestFinalCount, Opts).

verify_message_counts(Expected, Expected, FinalResource, DestFinalCount, #migration_opts{
    migration_id = MigrationId
}) ->
    rqm_db:update_queue_status_progress(FinalResource, MigrationId, DestFinalCount);
verify_message_counts(
    ExpectedTotal, ActualTotal, FinalResource, DestFinalCount, #migration_opts{} = Opts
) ->
    LostMessages = ExpectedTotal - ActualTotal,
    check_message_count_tolerance(
        LostMessages, ExpectedTotal, ActualTotal, FinalResource, DestFinalCount, Opts
    ).

check_message_count_tolerance(
    LostMessages,
    ExpectedTotal,
    ActualTotal,
    FinalResource,
    DestFinalCount,
    #migration_opts{tolerance = Tolerance} = Opts
) when
    LostMessages < 0
->
    % Over-delivery: ActualTotal > ExpectedTotal
    Diff = abs(LostMessages),
    TolerancePercent = get_tolerance_percent(Tolerance, over),
    ToleranceValue = round(ExpectedTotal * TolerancePercent / 100.0),
    check_within_tolerance(
        Diff =< ToleranceValue,
        over,
        TolerancePercent,
        ExpectedTotal,
        ActualTotal,
        LostMessages,
        FinalResource,
        DestFinalCount,
        Opts
    );
check_message_count_tolerance(
    LostMessages,
    ExpectedTotal,
    ActualTotal,
    FinalResource,
    DestFinalCount,
    #migration_opts{tolerance = Tolerance} = Opts
) when
    LostMessages > 0
->
    % Under-delivery: ActualTotal < ExpectedTotal
    Diff = abs(LostMessages),
    TolerancePercent = get_tolerance_percent(Tolerance, under),
    ToleranceValue = round(ExpectedTotal * TolerancePercent / 100.0),
    check_within_tolerance(
        Diff =< ToleranceValue,
        under,
        TolerancePercent,
        ExpectedTotal,
        ActualTotal,
        LostMessages,
        FinalResource,
        DestFinalCount,
        Opts
    ).

get_tolerance_percent(undefined, over) ->
    rqm_config:message_count_over_tolerance_percent();
get_tolerance_percent(undefined, under) ->
    rqm_config:message_count_under_tolerance_percent();
get_tolerance_percent(Tolerance, _Direction) when is_float(Tolerance) ->
    Tolerance.

check_within_tolerance(
    true,
    Direction,
    TolerancePercent,
    ExpectedTotal,
    ActualTotal,
    LostMessages,
    FinalResource,
    DestFinalCount,
    #migration_opts{migration_id = MigrationId}
) ->
    ?LOG_WARNING(
        "rqm: message count ~p-delivery within tolerance (~tp%) - Expected: ~tp, Actual: ~tp, Diff: ~tp",
        [Direction, TolerancePercent, ExpectedTotal, ActualTotal, LostMessages]
    ),
    rqm_db:update_queue_status_progress(FinalResource, MigrationId, DestFinalCount);
check_within_tolerance(
    false,
    Direction,
    TolerancePercent,
    ExpectedTotal,
    ActualTotal,
    LostMessages,
    _FinalResource,
    _DestFinalCount,
    _Opts
) ->
    ?LOG_ERROR(
        "rqm: message count ~p-delivery exceeds tolerance (~tp%) - Expected: ~tp, Actual: ~tp, Diff: ~tp",
        [Direction, TolerancePercent, ExpectedTotal, ActualTotal, LostMessages]
    ),
    error({message_count_mismatch, ExpectedTotal, ActualTotal, LostMessages}).
