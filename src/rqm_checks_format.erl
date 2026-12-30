%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% The readable reasons for failed migration checks, shared by the start
%% endpoint's 400, /check and the logs.
-module(rqm_checks_format).

-export([
    format_validation_error/1,
    format_too_many_queues_error/1,
    unsuitable_queue_count/1,
    format_no_aws_credentials_error/1,
    format_data_volume_not_found_error/1,
    format_snapshot_not_permitted_error/1,
    format_over_quorum_length_limit_error/2
]).

-include("rqm.hrl").
-include("rqm_checks.hrl").

-spec format_no_aws_credentials_error([node()]) -> binary().
format_no_aws_credentials_error(Nodes) ->
    rqm_util:unicode_format(
        "No AWS credentials could be loaded on ~b node(s): ~ts. In ebs snapshot mode the "
        "plugin needs credentials, normally from the EC2 instance role, that allow the "
        "permissions in "
        "https://github.com/amazon-mq/rabbitmq-queue-migration/blob/main/docs/EC2_SETUP.md",
        [length(Nodes), rqm_util:node_list(Nodes)]
    ).

-spec format_data_volume_not_found_error([{node(), rqm_snapshot:data_volume_not_found()}]) ->
    binary().
format_data_volume_not_found_error(NotFound) ->
    rqm_util:unicode_format(
        "The EBS data volume to snapshot was not found on ~b node(s): ~ts.",
        [
            length(NotFound),
            lists:join("; ", [
                rqm_util:unicode_format("~ts (~ts)", [atom_to_list(Node), volume_not_found(Details)])
             || {Node, Details} <- NotFound
            ])
        ]
    ).

volume_not_found(#{reason := no_rabbitmq_volumes_found, ebs_volume_device := Device}) ->
    rqm_util:unicode_format(
        "no attached EBS volume has device ~ts. Set queue_migration.ebs_volume_device to "
        "the device name EC2 reports for the RabbitMQ data volume's attachment, such as "
        "/dev/sdh, not the NVMe name the operating system shows, and restart the node",
        [Device]
    );
volume_not_found(#{
    reason := {multiple_rabbitmq_volumes_found, VolumeIds}, ebs_volume_device := Device
}) ->
    rqm_util:unicode_format(
        "~b attached EBS volumes have device ~ts: ~ts. The plugin snapshots exactly one "
        "volume; set queue_migration.ebs_volume_device to the RabbitMQ data volume's "
        "device and restart the node",
        [length(VolumeIds), Device, lists:join(", ", VolumeIds)]
    );
volume_not_found(#{reason := Reason}) ->
    rqm_util:term_text(Reason).

-spec format_snapshot_not_permitted_error([node()]) -> binary().
format_snapshot_not_permitted_error(RefusedNodes) ->
    rqm_util:unicode_format(
        "EC2 refused the EBS snapshot dry run (UnauthorizedOperation) on ~b node(s): ~ts. "
        "The AWS credentials the plugin uses (normally the EC2 instance role) must allow "
        "ec2:DescribeVolumes, ec2:CreateSnapshot and ec2:CreateTags; "
        ?MISSING_CREATE_TAGS_HINT,
        [length(RefusedNodes), rqm_util:node_list(RefusedNodes)]
    ).

%% @doc The migration status error for queues that, once preparation had
%% closed client connections, were over their quorum queue's length limit, or
%% did not report their count.
-spec format_over_quorum_length_limit_error([rabbit_types:r(queue)], [rabbit_types:r(queue)]) ->
    binary().
format_over_quorum_length_limit_error(Over, Unknown) ->
    Parts =
        [
            rqm_util:unicode_format(
                "~b queue(s) hold more messages than their quorum queue's length limit: ~ts",
                [length(Over), rqm_util:capped_queue_list(Over)]
            )
         || Over =/= []
        ] ++
            [
                rqm_util:unicode_format(
                    "~b queue(s) with a quorum queue length limit did not report their "
                    "message count: ~ts",
                    [length(Unknown), rqm_util:capped_queue_list(Unknown)]
                )
             || Unknown =/= []
            ],
    rqm_util:unicode_format(
        "Once client connections were closed, ~ts. No queue was migrated. Run the "
        "compatibility check, then start the migration again.",
        [lists:join("; ", Parts)]
    ).

format_shovel_supervisor_node({Node, stopped}) ->
    rqm_util:unicode_format("~ts (stopped)", [atom_to_list(Node)]);
format_shovel_supervisor_node({Node, {rpc_error, _}}) ->
    rqm_util:unicode_format("~ts (no answer)", [atom_to_list(Node)]).

%% @doc A readable reason for a validation failure, shared by the start
%% endpoint's 400 and /check.
-spec format_validation_error({error, term()}) -> binary().
format_validation_error({error, shovel_plugin_not_enabled}) ->
    <<
        "rabbitmq_shovel plugin must be enabled for migration. "
        "Enable the plugin with: rabbitmq-plugins enable rabbitmq_shovel"
    >>;
format_validation_error({error, {shovel_supervisor_not_running, BadNodes}}) ->
    rqm_util:unicode_format(
        "The rabbitmq_shovel plugin's dynamic shovel supervisor is not running, or did not "
        "answer, on ~b node(s): ~ts. No shovel can start on a node where it is stopped, so "
        "every non-empty queue that node leads would fail to migrate. A known RabbitMQ 3.13 "
        "shovel supervisor crash leaves it stopped. On each node listed, restart the shovel "
        "plugin ('rabbitmq-plugins disable rabbitmq_shovel' followed by "
        "'rabbitmq-plugins enable rabbitmq_shovel', and enable rabbitmq_shovel_management "
        "again if it was enabled), or restart RabbitMQ on that node.",
        [length(BadNodes), lists:join(", ", [format_shovel_supervisor_node(B) || B <- BadNodes])]
    );
format_validation_error({error, khepri_enabled}) ->
    <<
        "khepri_db must be disabled for migration. "
        "Khepri is not compatible with classic queue migration."
    >>;
format_validation_error({error, {rollback_pending, Migrations}}) ->
    format_rollback_pending_error(Migrations);
format_validation_error({error, {orphaned_in_progress, Migrations}}) ->
    format_orphaned_in_progress_error(Migrations);
format_validation_error({error, {unsafe_failed, Migrations}}) ->
    format_unsafe_failed_error(Migrations);
format_validation_error({error, {earlier_migration_work, Work}}) ->
    format_earlier_migration_work_error(Work);
format_validation_error({error, nodes_down}) ->
    <<"Some cluster nodes are down. Ensure all cluster nodes are running before migration.">>;
format_validation_error({error, nodes_not_booted}) ->
    <<"Some cluster nodes are not fully booted. Wait for all nodes to complete startup before migration.">>;
format_validation_error({error, partitions_detected}) ->
    <<"Cluster partitions detected. Resolve network partitions before migration.">>;
format_validation_error({error, {snapshot_not_permitted_on_nodes, Nodes}}) ->
    format_snapshot_not_permitted_error(Nodes);
format_validation_error({error, {data_volume_not_found_on_nodes, NotFound}}) ->
    format_data_volume_not_found_error(NotFound);
format_validation_error({error, {no_aws_credentials_on_nodes, Nodes}}) ->
    format_no_aws_credentials_error(Nodes);
format_validation_error({error, {plugin_not_ready_on_nodes, BadNodes}}) ->
    rqm_util:unicode_format(
        "The queue migration plugin cannot confirm it is ready on ~b node(s): ~ts. "
        "On each affected node, run 'rabbitmq-plugins disable rabbitmq_queue_migration' "
        "followed by 'rabbitmq-plugins enable rabbitmq_queue_migration'.",
        [length(BadNodes), rqm_util:node_list([N || {N, _} <- BadNodes])]
    );
format_validation_error({error, {no_eligible_queues, #{total := 0}}}) ->
    <<"No mirrored classic queues found in this vhost. Only durable, non-exclusive classic queues with an HA policy can be migrated.">>;
format_validation_error({error, {no_eligible_queues, _}}) ->
    <<"All mirrored classic queues in this vhost are unsuitable for migration.">>;
format_validation_error({error, {no_matching_queues, _}}) ->
    <<"No queue in queue_names is a mirrored classic queue in this vhost.">>;
format_validation_error({error, {unsuitable_named_queues, #{not_found := []}}}) ->
    <<"Every queue in queue_names is unsuitable for migration.">>;
format_validation_error({error, {unsuitable_named_queues, _}}) ->
    <<
        "No queue in queue_names can be migrated: each is unsuitable "
        "or is not a mirrored classic queue in this vhost."
    >>;
format_validation_error({error, {too_many_queues, Details}}) ->
    format_too_many_queues_error(Details);
format_validation_error({error, relaxed_checks_disabled}) ->
    <<
        "quorum_queue.property_equivalence.relaxed_checks_on_redeclaration must be set to true. "
        "It lets applications keep declaring queues as classic after they become quorum queues."
    >>;
format_validation_error({error, alarms_active}) ->
    <<"Active alarms detected. Resolve memory or disk alarms before migration.">>;
format_validation_error({error, {memory_usage_too_high, Details}}) ->
    Nodes = maps:get(problematic_nodes, Details, []),
    rqm_util:unicode_format(
        "Memory usage exceeds ~p% on ~b node(s): ~ts. Reduce memory usage before migration.",
        [
            maps:get(max_allowed_percent, Details, 0),
            length(Nodes),
            rqm_util:node_list([N || {N, _} <- Nodes])
        ]
    );
format_validation_error({error, {memory_usage_unknown, Details}}) ->
    Nodes = maps:get(nodes, Details, []),
    rqm_util:unicode_format(
        "Memory usage could not be read on ~b node(s): ~ts. Check that these nodes are responsive "
        "before migration.",
        [length(Nodes), rqm_util:node_list([N || {N, _} <- Nodes])]
    );
format_validation_error({error, {insufficient_disk_space, #{reason := disk_space_unknown}}}) ->
    <<"Unable to determine free disk space on one or more cluster nodes.">>;
format_validation_error({error, {snapshot_in_progress, Details}}) ->
    rqm_util:unicode_format(
        "EBS snapshot ~ts is in progress for volume ~ts~ts (state: ~ts). "
        "Wait for it to complete before starting a migration.",
        [
            maps:get(snapshot_id, Details, "unknown"),
            maps:get(volume_id, Details, "unknown"),
            case Details of
                #{node := Node} -> [" on node ", atom_to_list(Node)];
                #{} -> ""
            end,
            maps:get(state, Details, "unknown")
        ]
    );
format_validation_error({error, {unsuitable_queues, Details}}) ->
    rqm_util:unicode_format(
        "Found ~b unsuitable queue(s). Run the compatibility check to see each queue's "
        "reasons, or start with skip_unsuitable_queues to skip them.",
        [unsuitable_queue_count(maps:get(problematic_queues, Details, []))]
    );
%% A start refused because a migration or another start holds the lock, in the start's 400 and
%% in /check (#280).
format_validation_error({error, in_progress}) ->
    <<
        "A migration is running, or another start is being checked. "
        "Wait for GET /api/queue-migration/status to report not_running "
        "before starting a migration."
    >>;
format_validation_error(
    {error, {insufficient_disk_space, #{reason := queue_size_unknown, queues := Queues} = Details}}
) ->
    TimeoutMs = maps:get(timeout_ms, Details, ?CHECK_CALL_TIMEOUT_MS),
    TimedOut = [Name || {Name, timeout} <- Queues],
    Unreachable = [Name || {Name, unreachable} <- Queues],
    Parts =
        [
            rqm_util:unicode_format(
                "~b queue(s) did not report their size within ~b seconds: ~ts",
                [length(TimedOut), TimeoutMs div 1000, rqm_util:capped_queue_list(TimedOut)]
            )
         || TimedOut =/= []
        ] ++
            [
                rqm_util:unicode_format(
                    "~b queue(s) could not be asked for their size, because their process "
                    "or node is gone: ~ts",
                    [length(Unreachable), rqm_util:capped_queue_list(Unreachable)]
                )
             || Unreachable =/= []
            ],
    rqm_util:unicode_format(
        "The disk space needed cannot be estimated. ~ts. Check that these queues are "
        "responsive before migration.",
        [lists:join("; ", Parts)]
    );
format_validation_error({error, {insufficient_disk_space, Details}}) ->
    format_disk_space_error({insufficient_disk_space, Details});
format_validation_error({error, {queue_leaders_imbalanced, Details}}) ->
    format_leader_balance_error({imbalanced, Details});
%% The start's form, which names the queues in its own field.
format_validation_error({error, {unsynchronized_queues, QueueNames}}) ->
    rqm_util:unicode_format(
        "~b queue(s) have mirrors that are not synchronized. Wait for them to "
        "synchronize, synchronize them with 'rabbitmqctl sync_queue', "
        "or start with skip_unsuitable_queues to skip them.",
        [length(QueueNames)]
    );
format_validation_error({error, {migration_exists, _}}) ->
    <<"Another migration already has this start's migration ID. Start the migration again.">>;
format_validation_error({error, {not_started, _}}) ->
    <<"The migration failed before it started. See the broker logs, then start the migration again.">>;
%% Errors without a clause above keep this text.
format_validation_error({error, Other}) ->
    rqm_util:unicode_format("Migration validation failed: ~tp", [Other]).

%% Names each rollback_pending migration by vhost, start time and id, so a
%% record left from before an upgrade can be told from a fresh failure. A
%% restore is suggested only for a migration that recorded snapshots, whatever
%% the snapshot mode is now.
format_rollback_pending_error(Migrations) ->
    Names = migration_names(Migrations),
    AnySnapshots = lists:any(fun({_, _, HasSnapshots}) -> HasSnapshots end, Migrations),
    rqm_util:unicode_format(
        "~b earlier migration(s) are rollback_pending: ~ts. Before starting another migration, "
        "mark each one rollback_skipped to keep the cluster as it is~ts.",
        [length(Migrations), Names, rollback_pending_restore_advice(AnySnapshots)]
    ).

%% A failed unsafe migration took no snapshots, and a failed queue of it can
%% have its messages split between the queue and its temporary queue (#561).
format_unsafe_failed_error(Migrations) ->
    rqm_util:unicode_format(
        "~b earlier unsafe migration(s) failed: ~ts. A queue that failed can have messages "
        "both in it and in its temporary queue, named tmp_<timestamp>_<queue>, whose bindings "
        "were moved to the queue under its name, if there is one. Before starting another "
        "migration, wait for each one's queues to stop changing, check its failed queues, "
        "then mark it rollback_skipped.",
        [length(Migrations), migration_names(Migrations)]
    ).

%% A migration left unfinished whose coordinator is gone, for example after
%% a node crash (#246). The other nodes may still be migrating the queues
%% they were given, so the message does not say that nothing runs.
format_orphaned_in_progress_error(Migrations) ->
    AnySnapshots = lists:any(fun({_, _, HasSnapshots}) -> HasSnapshots end, Migrations),
    rqm_util:unicode_format(
        "~b earlier migration(s) did not finish, because their coordinator stopped: ~ts. "
        "Other nodes may still be migrating the queues they were given. Before starting "
        "another migration, mark each one rollback_skipped to keep the cluster as it is~ts. "
        "A cluster just restored from a migration's snapshots comes back with that "
        "migration's record unfinished: mark it rollback_completed. "
        "See Coordinator Stopped in the plugin's troubleshooting guide for what to check "
        "after marking it.",
        [
            length(Migrations),
            migration_names(Migrations),
            orphaned_restore_advice(AnySnapshots)
        ]
    ).

%% Work a lost coordinator left, after its migration was marked (#293).
format_earlier_migration_work_error(#{nodes := Nodes, shovels := Shovels}) ->
    Parts =
        [
            rqm_util:unicode_format(
                "migration tasks are still running, or did not answer, on ~ts", [
                    rqm_util:node_list(Nodes)
                ]
            )
         || Nodes =/= []
        ] ++
            [
                rqm_util:unicode_format("migration shovels are left: ~ts", [
                    lists:join(", ", [
                        io_lib:format("~ts in vhost ~ts", [Name, VHost])
                     || {VHost, Name} <- Shovels
                    ])
                ])
             || Shovels =/= []
            ],
    rqm_util:unicode_format(
        "Work from an earlier migration whose coordinator stopped is still going on: ~ts. "
        "Before starting another migration, wait for its queues' statuses to stop changing, "
        "and delete the migration shovels left for its queues. See Coordinator Stopped in "
        "the plugin's troubleshooting guide.",
        [lists:join("; ", Parts)]
    ).

migration_names(Migrations) ->
    lists:join(
        "; ",
        [
            [
                rqm_util:format_display_id(Id, VHost),
                " (id ",
                rqm_util:format_migration_id(Id),
                snapshots_note(HasSnapshots),
                ")"
            ]
         || {Id, VHost, HasSnapshots} <- Migrations
        ]
    ).

snapshots_note(true) -> "";
snapshots_note(false) -> ", no snapshots".

rollback_pending_restore_advice(false) ->
    "";
rollback_pending_restore_advice(true) ->
    ", or, for one with snapshots and only if no migration has completed since it failed, "
    "restore the cluster from its snapshots and mark it rollback_completed. Restoring from a "
    "migration's snapshots undoes every later migration".

%% As rollback_pending_restore_advice/1, for a migration that stopped rather
%% than failed (#294).
orphaned_restore_advice(false) ->
    "";
orphaned_restore_advice(true) ->
    ", or, for one with snapshots and only if no migration has completed since it stopped, "
    "restore the cluster from its snapshots and mark it rollback_completed. Restoring from a "
    "migration's snapshots undoes every later migration".

%% @doc A readable reason for a too_many_queues error.
-spec format_too_many_queues_error(map()) -> binary().
format_too_many_queues_error(#{queue_count := QueueCount, max_queues := MaxQueues}) ->
    rqm_util:unicode_format(
        "This migration would move ~p queues, more than the limit of ~p "
        "(max_queues_for_migration). Use batch_size or queue_names to migrate "
        "fewer queues per run.",
        [QueueCount, MaxQueues]
    ).

%% User-friendly error message formatters with specific details
format_leader_balance_error({imbalanced, Details}) ->
    % Extract specific imbalance details
    case Details of
        #{
            min_queues_per_node := MinQueues,
            max_queues_per_node := MaxQueues,
            imbalance_ratio := ImbalanceRatio,
            max_allowed_ratio := MaxAllowedRatio,
            node_count := NodeCount
        } ->
            rqm_util:unicode_format(
                "Queue leaders are not balanced across ~tp cluster nodes (min: ~tp queues, max: ~tp queues per node, ratio: ~.2f, threshold: ~.2f). Rebalance queue leaders before migration to ensure optimal performance.",
                [NodeCount, MinQueues, MaxQueues, ImbalanceRatio, MaxAllowedRatio]
            );
        _ ->
            rqm_util:unicode_format(
                "Queue leaders are not balanced across cluster nodes. Rebalance queue leaders before migration to ensure optimal performance.",
                []
            )
    end.

format_disk_space_error({insufficient_disk_space, Details}) ->
    % Extract specific disk space details from the error map
    RequiredMB = maps:get(required_free_mb, Details, 0),
    AvailableMB = maps:get(available_for_migration_mb, Details, 0),
    rqm_util:unicode_format(
        "Insufficient disk space for migration. Required: ~pMB, Available: ~pMB. "
        "Free up disk space before migration.",
        [RequiredMB, AvailableMB]
    ).

%% @doc Count the distinct queues in a list of unsuitable_queue records. A queue
%% has one record per issue.
-spec unsuitable_queue_count([#unsuitable_queue{}]) -> non_neg_integer().
unsuitable_queue_count(UnsuitableQueues) ->
    length(lists:usort([R#unsuitable_queue.resource || R <- UnsuitableQueues])).
