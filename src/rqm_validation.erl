%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% The validation chain a start runs: the migration options built from the
%% start's options map, and every check in order, each step's handler
%% logging a failure or calling the next check.
-module(rqm_validation).

-include("rqm.hrl").
-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").

-export([
    build_migration_opts/2,
    validated_migration_opts/2,
    check_options/1,
    pre_migration_validation/2
]).

-ifdef(TEST).
-export([
    message_ttl_opts/2
]).
-endif.

%% Private API

%% @doc The migration options of a start or check, once its options map is
%% checked (check_options/1).
-spec validated_migration_opts(validation_only | migration, map()) ->
    {ok, #migration_opts{}} | {error, {invalid_option, binary()}}.
validated_migration_opts(Mode, OptsMap) ->
    case check_options(OptsMap) of
        ok -> {ok, build_migration_opts(Mode, OptsMap)};
        {error, _} = Error -> Error
    end.

%% @doc Checks the options that a start's options map, from rqm:start/1 or the
%% HTTP API, must agree on: `mode` is `safe` or `unsafe`, and `tolerance` is
%% not given with `unsafe`, which verifies no counts (#561).
-spec check_options(map()) -> ok | {error, {invalid_option, binary()}}.
check_options(OptsMap) ->
    check_mode(maps:get(mode, OptsMap, safe), maps:is_key(tolerance, OptsMap)).

check_mode(safe, _HasTolerance) ->
    ok;
check_mode(unsafe, false) ->
    ok;
check_mode(unsafe, true) ->
    {error,
        {invalid_option, <<
            "Invalid value for option 'tolerance': cannot be used with mode \"unsafe\", "
            "which verifies no message counts"
        >>}};
check_mode(_Mode, _HasTolerance) ->
    {error,
        {invalid_option, <<"Invalid value for option 'mode': must be \"safe\" or \"unsafe\"">>}}.

build_migration_opts(Mode, OptsMap) ->
    VHost = maps:get(vhost, OptsMap, <<"/">>),
    SkipUnsuitableQueues = maps:get(skip_unsuitable_queues, OptsMap, false),
    BatchSize = maps:get(batch_size, OptsMap, all),
    BatchOrder = maps:get(batch_order, OptsMap, smallest_first),
    QueueNames = maps:get(queue_names, OptsMap, undefined),
    MigrationId = maps:get(migration_id, OptsMap, undefined),
    SetDefaultQueueType = maps:get(set_default_queue_type, OptsMap, undefined),
    MigrationMode = maps:get(mode, OptsMap, safe),
    {AllowMessageTtl, Tolerance} = message_ttl_opts(MigrationMode, OptsMap),
    #migration_opts{
        vhost = VHost,
        mode = Mode,
        skip_unsuitable_queues = SkipUnsuitableQueues,
        batch_size = BatchSize,
        batch_order = BatchOrder,
        queue_names = QueueNames,
        migration_id = MigrationId,
        tolerance = Tolerance,
        allow_message_ttl = AllowMessageTtl,
        set_default_queue_type = SetDefaultQueueType,
        migration_mode = MigrationMode
    }.

%% Resolve the coupled `allow_message_ttl` and `tolerance` options together,
%% since the former determines the latter.
%%
%% Opting in to migrating message-TTL queues means accepting that any or all
%% messages in those queues may expire during migration. In that case force the
%% tolerance to 100% (both directions) so verification never fails on the
%% resulting count difference, overriding any explicit tolerance the caller
%% passed. Note this is migration-wide: it relaxes count verification for every
%% queue in the run, not only the message-TTL queues.
%%
%% Otherwise use the caller-supplied tolerance, or undefined to fall back to the
%% configured defaults.
%%
%% An unsafe migration verifies no counts, so it has no tolerance (#561).
-spec message_ttl_opts(migration_mode(), map()) -> {boolean(), float() | undefined}.
message_ttl_opts(unsafe, OptsMap) ->
    {maps:get(allow_message_ttl, OptsMap, false), undefined};
message_ttl_opts(safe, OptsMap) ->
    allowed_ttl_opts(maps:get(allow_message_ttl, OptsMap, false), OptsMap).

allowed_ttl_opts(true, _OptsMap) ->
    {true, ?MAX_TOLERANCE_PERCENT};
allowed_ttl_opts(false, OptsMap) ->
    {false, maps:get(tolerance, OptsMap, undefined)}.

pre_migration_validation(shovel_plugin, Opts) ->
    handle_check_shovel_plugin(rqm_checks_cluster:check_shovel_plugin(), Opts);
pre_migration_validation(khepri_disabled, Opts) ->
    handle_check_khepri_disabled(rqm_checks_cluster:check_khepri_disabled(), Opts);
pre_migration_validation(no_rollback_pending, #migration_opts{lock_held = LockHeld} = Opts) ->
    handle_check_no_rollback_pending(
        rqm_checks_unresolved:check_no_rollback_pending(LockHeld), Opts
    );
pre_migration_validation(relaxed_checks_setting, Opts) ->
    handle_check_relaxed_checks_setting(rqm_checks_cluster:check_relaxed_checks_setting(), Opts);
pre_migration_validation(
    balanced_queue_leaders, #migration_opts{vhost = VHost, queue_names = QueueNames} = Opts
) ->
    handle_check_leader_balance(rqm_checks_queue_set:check_leader_balance(VHost, QueueNames), Opts);
pre_migration_validation(
    queue_synchronization, #migration_opts{vhost = VHost, queue_names = QueueNames} = Opts
) ->
    handle_check_queue_synchronization(
        rqm_checks_suitability:check_queue_synchronization(VHost, QueueNames), Opts
    );
pre_migration_validation(
    queue_suitability,
    #migration_opts{
        vhost = VHost, allow_message_ttl = AllowMessageTtl, queue_names = QueueNames
    } = Opts
) ->
    {Suitability, TimedOut} = rqm_checks_suitability:queue_suitability(
        VHost,
        #{allow_message_ttl => AllowMessageTtl, queue_names => QueueNames},
        rqm_checks_queue_set:vhost_queues(VHost)
    ),
    handle_check_queue_suitability(Suitability, Opts#migration_opts{timed_out_queues = TimedOut});
pre_migration_validation(
    disk_space,
    #migration_opts{
        vhost = VHost,
        queue_names = QueueNames,
        unsuitable_queues = UnsuitableQueues,
        timed_out_queues = TimedOut
    } = Opts
) ->
    handle_check_disk_space(
        rqm_checks_resources:check_disk_space(
            VHost, QueueNames, UnsuitableQueues, rqm_checks_queue_set:vhost_queues(VHost), TimedOut
        ),
        Opts
    );
pre_migration_validation(active_alarms, Opts) ->
    handle_check_active_alarms(rqm_checks_resources:check_active_alarms(), Opts);
pre_migration_validation(memory_usage, Opts) ->
    handle_check_memory_usage(rqm_checks_resources:check_memory_usage(), Opts);
pre_migration_validation(plugin_ready_on_all_nodes, Opts) ->
    handle_check_plugin_ready_on_all_nodes(
        rqm_checks_plugin:check_plugin_ready_on_all_nodes(), Opts
    );
pre_migration_validation(cluster_partitions, Opts) ->
    handle_check_cluster_partitions(rqm_checks_cluster:check_cluster_partitions(), Opts).

handle_check_shovel_plugin(ok, Opts) ->
    pre_migration_validation(khepri_disabled, Opts);
handle_check_shovel_plugin({error, shovel_plugin_not_enabled}, _Opts) ->
    ?LOG_ERROR(
        "rqm: rabbitmq_shovel plugin must be enabled for migration. "
        "Enable the plugin with: rabbitmq-plugins enable rabbitmq_shovel"
    ),
    {error, shovel_plugin_not_enabled};
handle_check_shovel_plugin({error, {shovel_supervisor_not_running, _}} = Error, _Opts) ->
    ?LOG_ERROR("rqm: ~ts", [rqm_checks_format:format_validation_error(Error)]),
    Error.

handle_check_khepri_disabled(ok, Opts) ->
    pre_migration_validation(no_rollback_pending, Opts);
handle_check_khepri_disabled({error, khepri_enabled}, _Opts) ->
    ?LOG_ERROR(
        "rqm: khepri_db must be disabled for migration. "
        "Khepri is not compatible with classic queue migration."
    ),
    {error, khepri_enabled}.

handle_check_no_rollback_pending(ok, Opts) ->
    pre_migration_validation(relaxed_checks_setting, Opts);
handle_check_no_rollback_pending({error, {Unresolved, _}} = Error, _Opts) when
    Unresolved =:= rollback_pending;
    Unresolved =:= unsafe_failed;
    Unresolved =:= orphaned_in_progress;
    Unresolved =:= earlier_migration_work
->
    ?LOG_ERROR("rqm: ~ts", [rqm_checks_format:format_validation_error(Error)]),
    Error;
handle_check_no_rollback_pending({error, {plugin_not_ready_on_nodes, _}} = Error, Opts) ->
    handle_check_plugin_ready_on_all_nodes(Error, Opts).

handle_check_relaxed_checks_setting({ok, enabled}, Opts) ->
    pre_migration_validation(balanced_queue_leaders, Opts);
handle_check_relaxed_checks_setting({error, disabled}, _Opts) ->
    Error = {error, relaxed_checks_disabled},
    ?LOG_ERROR("rqm: ~ts", [rqm_checks_format:format_validation_error(Error)]),
    Error.

handle_check_leader_balance({ok, balanced}, Opts) ->
    pre_migration_validation(queue_synchronization, Opts);
handle_check_leader_balance({error, {imbalanced, Details}}, _Opts) ->
    Error = {error, {queue_leaders_imbalanced, Details}},
    ?LOG_ERROR("rqm: stopping migration: ~ts", [rqm_checks_format:format_validation_error(Error)]),
    Error.

handle_check_queue_synchronization(ok, Opts) ->
    pre_migration_validation(queue_suitability, Opts);
handle_check_queue_synchronization(
    {error, {unsynchronized_queues, UnsuitableQueues}},
    #migration_opts{skip_unsuitable_queues = true} = Opts
) ->
    ?LOG_INFO(
        "rqm: found ~p unsynchronized queue(s), will skip during migration",
        [length(UnsuitableQueues)]
    ),
    UpdatedOpts = opts_add_unsuitable_queues(UnsuitableQueues, Opts),
    pre_migration_validation(queue_suitability, UpdatedOpts);
handle_check_queue_synchronization({error, {unsynchronized_queues, UnsuitableQueues}}, _Opts) ->
    ?LOG_ERROR(
        "rqm: stopping migration due to unsynchronized queues: ~ts. "
        "Wait for all mirrors to synchronize before migration.",
        [rqm_util:queue_list([R#unsuitable_queue.resource || R <- UnsuitableQueues])]
    ),
    {error,
        {unsynchronized_queues, [
            (R#unsuitable_queue.resource)#resource.name
         || R <- UnsuitableQueues
        ]}}.

handle_check_queue_suitability(ok, Opts) ->
    pre_migration_validation(disk_space, Opts);
handle_check_queue_suitability(
    {error, {unsuitable_queues, Details}},
    #migration_opts{skip_unsuitable_queues = true} = Opts
) ->
    ProblematicQueues = maps:get(problematic_queues, Details, []),
    ?LOG_INFO(
        "rqm: found ~p unsuitable queue(s), will skip during migration",
        [rqm_checks_format:unsuitable_queue_count(ProblematicQueues)]
    ),
    UpdatedOpts = opts_add_unsuitable_queues(ProblematicQueues, Opts),
    pre_migration_validation(disk_space, UpdatedOpts);
handle_check_queue_suitability({error, {unsuitable_queues, _}} = Error, _Opts) ->
    ?LOG_ERROR(
        "rqm: stopping migration due to unsuitable queues. ~ts",
        [rqm_checks_format:format_validation_error(Error)]
    ),
    Error.

handle_check_disk_space({ok, sufficient}, Opts) ->
    pre_migration_validation(active_alarms, Opts);
handle_check_disk_space(
    {error, {insufficient_disk_space, #{reason := Reason}}} = Error, _Opts
) when Reason =:= disk_space_unknown; Reason =:= queue_size_unknown ->
    ?LOG_ERROR("rqm: stopping migration: ~ts", [rqm_checks_format:format_validation_error(Error)]),
    Error;
handle_check_disk_space({error, {insufficient_disk_space, _}} = Error, _Opts) ->
    ?LOG_ERROR("rqm: stopping migration: ~ts", [rqm_checks_format:format_validation_error(Error)]),
    Error.

handle_check_active_alarms(ok, Opts) ->
    pre_migration_validation(memory_usage, Opts);
handle_check_active_alarms({error, alarms_active}, _Opts) ->
    ?LOG_ERROR("rqm: active alarms detected. Clear all alarms before migration."),
    {error, alarms_active}.

handle_check_memory_usage({ok, sufficient}, Opts) ->
    pre_migration_validation(plugin_ready_on_all_nodes, Opts);
handle_check_memory_usage({error, {memory_usage_too_high, Details}}, _Opts) ->
    MaxPercent = maps:get(max_allowed_percent, Details),
    ProblematicNodes = maps:get(problematic_nodes, Details),
    NodeCount = length(ProblematicNodes),
    ?LOG_ERROR(
        "rqm: ~p nodes have memory usage above ~p% threshold. "
        "Reduce memory usage before migration.",
        [NodeCount, MaxPercent]
    ),
    {error, {memory_usage_too_high, Details}};
handle_check_memory_usage({error, {memory_usage_unknown, _}} = Error, _Opts) ->
    ?LOG_ERROR("rqm: stopping migration: ~ts", [rqm_checks_format:format_validation_error(Error)]),
    Error.

handle_check_plugin_ready_on_all_nodes(ok, Opts) ->
    pre_migration_validation(cluster_partitions, Opts);
handle_check_plugin_ready_on_all_nodes(
    {error, {plugin_not_ready_on_nodes, BadNodes}}, _Opts
) ->
    NodeCount = length(BadNodes),
    ?LOG_ERROR(
        "rqm: ~p node(s) cannot confirm queue-migration plugin readiness: ~tp. "
        "On each affected node, recover with: "
        "'rabbitmq-plugins disable rabbitmq_queue_migration' followed by "
        "'rabbitmq-plugins enable rabbitmq_queue_migration'.",
        [NodeCount, BadNodes]
    ),
    {error, {plugin_not_ready_on_nodes, BadNodes}}.

%% This check and the dry run after it send EC2 requests from every node,
%% which count against the account's request rates, so they run only for a
%% start that every other step accepts (#124, #235).
handle_check_snapshot_not_in_progress(ok, Nodes, Opts) ->
    handle_check_snapshot_permitted(
        rqm_checks_cluster:check_snapshot_permitted_on_all_nodes(), Nodes, Opts
    );
handle_check_snapshot_not_in_progress(
    {error, {snapshot_in_progress, Details}}, _Nodes, _Opts
) ->
    VolumeId = maps:get(volume_id, Details, "unknown"),
    SnapshotId = maps:get(snapshot_id, Details, "unknown"),
    ?LOG_ERROR(
        "rqm: snapshot ~s is already in progress for volume ~s on node ~tp. "
        "Wait for the snapshot to complete before starting a new migration.",
        [SnapshotId, VolumeId, maps:get(node, Details, unknown)]
    ),
    {error, {snapshot_in_progress, Details}}.

handle_check_snapshot_permitted(ok, _Nodes, Opts) ->
    handle_recheck_cluster_partitions(rqm_checks_cluster:check_cluster_partitions(), Opts);
handle_check_snapshot_permitted(
    {error, {snapshot_not_permitted_on_nodes, RefusedNodes}} = Error, _Nodes, _Opts
) ->
    ?LOG_ERROR("rqm: ~ts", [rqm_checks_format:format_snapshot_not_permitted_error(RefusedNodes)]),
    Error;
handle_check_snapshot_permitted(
    {error, {no_aws_credentials_on_nodes, CredentialsNodes}} = Error, _Nodes, _Opts
) ->
    ?LOG_ERROR("rqm: ~ts", [rqm_checks_format:format_no_aws_credentials_error(CredentialsNodes)]),
    Error;
handle_check_snapshot_permitted(
    {error, {data_volume_not_found_on_nodes, NotFound}} = Error, _Nodes, _Opts
) ->
    ?LOG_ERROR("rqm: ~ts", [rqm_checks_format:format_data_volume_not_found_error(NotFound)]),
    Error.

%% The snapshot checks can take up to 30 seconds each, and pass a node they
%% cannot reach, so check again that every node is still up: the migration
%% needs each node it is given.
handle_recheck_cluster_partitions({ok, Nodes}, Opts) ->
    handle_recheck_plugin_ready(rqm_checks_plugin:check_plugin_ready_on_all_nodes(), Nodes, Opts);
handle_recheck_cluster_partitions({error, _} = Error, Opts) ->
    handle_check_cluster_partitions(Error, Opts).

%% A node restarted during the snapshot checks can be running and connected
%% while its plugin is not ready, so check that again too, before
%% preparation disconnects any client (#386).
handle_recheck_plugin_ready(ok, Nodes, Opts) ->
    {ok, Nodes, Opts};
handle_recheck_plugin_ready({error, _} = Error, _Nodes, Opts) ->
    handle_check_plugin_ready_on_all_nodes(Error, Opts).

handle_check_cluster_partitions({ok, Nodes}, Opts) ->
    handle_check_eligible_queue_count(rqm_checks_queue_set:check_eligible_queue_count(Opts), Nodes);
handle_check_cluster_partitions({error, nodes_down}, _Opts) ->
    ?LOG_ERROR("rqm: nodes are down. Ensure all cluster nodes are up before migration."),
    {error, nodes_down};
handle_check_cluster_partitions({error, nodes_not_booted}, _Opts) ->
    ?LOG_ERROR(
        "rqm: some cluster nodes are not fully booted. Wait for all nodes to complete startup before migration."
    ),
    {error, nodes_not_booted};
handle_check_cluster_partitions({error, partitions_detected}, _Opts) ->
    ?LOG_ERROR("rqm: cluster partitions detected. Resolve partitions before migration."),
    {error, partitions_detected}.

%% An unsafe migration takes no snapshot, so it skips the snapshot checks
%% (#561); the checks that follow them still run.
handle_check_eligible_queue_count({ok, #migration_opts{migration_mode = unsafe} = Opts}, Nodes) ->
    handle_check_snapshot_permitted(ok, Nodes, Opts);
handle_check_eligible_queue_count({ok, Opts}, Nodes) ->
    handle_check_snapshot_not_in_progress(
        rqm_checks_cluster:check_snapshot_not_in_progress(), Nodes, Opts
    );
handle_check_eligible_queue_count({error, {too_many_queues, Details}} = Error, _Nodes) ->
    ?LOG_ERROR("rqm: ~ts", [rqm_checks_format:format_too_many_queues_error(Details)]),
    Error;
handle_check_eligible_queue_count({error, _} = Error, _Nodes) ->
    Error.

opts_add_unsuitable_queues([], #migration_opts{unsuitable_queues = Existing} = Opts) ->
    Opts#migration_opts{unsuitable_queues = lists:reverse(Existing)};
opts_add_unsuitable_queues([Q | Rest], #migration_opts{unsuitable_queues = Existing} = Opts0) ->
    Opts1 = Opts0#migration_opts{unsuitable_queues = [Q | Existing]},
    opts_add_unsuitable_queues(Rest, Opts1).
