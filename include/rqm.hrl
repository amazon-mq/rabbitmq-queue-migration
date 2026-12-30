%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% The resource of the global migration lock. Every lock id is
%% {?RQM_LOCK_RESOURCE, Requester}, so every start, migration and status read
%% contends for the same lock.
-define(RQM_LOCK_RESOURCE, rqm).
%% A status read takes the migration lock for a moment, so a start retries
%% briefly before deciding that a migration holds it; global backs off for up
%% to a quarter, half and one second.
-define(START_LOCK_RETRIES, 3).

%% Worker pool configuration
-define(QUEUE_MIGRATION_WORKER_POOL, rqm_worker_pool).
-define(DEFAULT_WORKER_POOL_MAX, 32).

%% Message count verification configuration
-define(DEFAULT_MESSAGE_COUNT_OVER_TOLERANCE_PERCENT, 5.0).
-define(DEFAULT_MESSAGE_COUNT_UNDER_TOLERANCE_PERCENT, 0.0).
%% The range every tolerance percentage must be in.
-define(MIN_TOLERANCE_PERCENT, 0.0).
-define(MAX_TOLERANCE_PERCENT, 100.0).

%% Shovel configuration
-define(DEFAULT_SHOVEL_PREFETCH_COUNT, 128).

%% Timeout configuration

% 15 retries of 2 minutes each, 30 minutes total to migrate queue
-define(QUEUE_MIGRATION_TIMEOUT_RETRIES, 15).
% 2 minutes
-define(QUEUE_MIGRATION_TIMEOUT_MS, 120000).

%% Progress update configuration
-define(DEFAULT_PROGRESS_UPDATE_FREQUENCY, 10).

%% The acting user of the migration's changes to queues, bindings, the vhost
%% and its shovels' runtime parameters, as rabbitmq_shovel uses rmq-shovel
%% (#166, #474)
-define(RQM_ACTING_USER, <<"rmq-queue-migration">>).

%% The EC2 API version of every EC2 request
-define(EC2_VERSION_PARAM, "&Version=2016-11-15").

%% Snapshot cleanup configuration
-define(DEFAULT_CLEANUP_SNAPSHOTS_ON_SUCCESS, true).

%% Snapshot mode configuration
-define(DEFAULT_SNAPSHOT_MODE, ebs).

%% Queue leader balance configuration
-define(MAX_IMBALANCE_RATIO, 1.6).
-define(MIN_QUEUES_FOR_BALANCE_CHECK, 10).

%% Disk space configuration
% 500MiB
-define(MIN_DISK_SPACE_BUFFER, 524288000).
-define(DISK_USAGE_PEAK_MULTIPLIER, 2.0).
-define(MIN_DISK_USAGE_PEAK_MULTIPLIER, 1.5).

%% Memory usage configuration
-define(MAX_MEMORY_USAGE_PERCENT, 40).

%% Queue count configuration
-define(MAX_QUEUES_FOR_MIGRATION, 10000).

% 45 minutes
-define(MAX_MIGRATION_DURATION_MS, 2700000).

-define(THIRTY_SECONDS_MS, 30000).

%% Operator guidance for a role refused CreateSnapshot, shown in API responses
%% and stored migration errors. docs/ does not ship with the plugin.
-define(MISSING_CREATE_TAGS_HINT,
    "credentials set up for 1.x lack ec2:CreateTags; the required permissions are in "
    "https://github.com/amazon-mq/rabbitmq-queue-migration/blob/main/docs/EC2_SETUP.md"
).

%% Plugin init retry configuration (used by rqm_init_state)
% 10 attempts of 30 seconds each, 5 minutes total to set up Mnesia tables
-define(INIT_RETRY_ATTEMPTS, 10).
-define(INIT_RETRY_INTERVAL_MS, ?THIRTY_SECONDS_MS).

%% persistent_term key under which rqm_app records a failed start at broker
%% boot, read by rqm_init_state:start_failure_detail/0 (#341)
-define(START_FAILURE_KEY, {rqm_app, start_failure}).

-define(DEFAULT_EBS_VOLUME_DEVICE, "/dev/sdh").

%% Records for tracking migration progress

%% Record to track unsuitable queues during validation
-record(unsuitable_queue, {
    resource,
    reason :: atom(),
    details :: term()
}).

%% Record to track the overall migration status
%% Note: '_' in type specs allows Mnesia match patterns like #queue_migration{_ = '_'}
-record(queue_migration, {
    % Unique migration ID (timestamp + node)
    id,
    % Virtual host being migrated
    vhost,
    % Timestamp when migration started
    started_at,
    % Timestamp when migration completed (null if in progress)
    completed_at,
    % Total number of queues to migrate
    total_queues,
    % Number of queues completed
    completed_queues,
    % Number of queues skipped
    skipped_queues = 0,
    status :: migration_status() | '_',
    % Error details if failed (null otherwise)
    error,
    % Timestamp when rollback started
    rollback_started_at,
    % Timestamp when rollback completed
    rollback_completed_at,
    % List of rollback errors per queue
    rollback_errors,
    % List of snapshot info: [{Node, SnapshotId, VolumeId, InstanceId}, ...];
    % records written by 1.0.0 and 1.0.1 hold {Node, SnapshotId, VolumeId}
    snapshots,
    % Whether to skip unsuitable queues instead of blocking migration
    skip_unsuitable_queues = false :: boolean() | '_',
    % Message count tolerance percentage (overrides config for both over/under)
    tolerance = undefined :: undefined | float() | '_'
}).

%% Record to track individual queue migration status
%% Note: '_' in type specs allows Mnesia match patterns
-record(queue_migration_status, {
    % Composite primary key: {QueueResource, MigrationId}
    key,
    % Queue resource record
    queue_resource,
    % Reference to parent migration
    migration_id,
    % Store original classic queue arguments for rollback
    original_queue_args,
    % Store original binding details for rollback
    original_bindings,
    % When this queue's migration started
    started_at,
    % When this queue's migration completed (null if in progress)
    completed_at,
    % Total messages in queue at start
    total_messages,
    % Number of messages migrated so far
    migrated_messages,
    status :: queue_migration_status() | '_',
    % Error details if failed (null otherwise)
    error,
    % When rollback started for this queue
    rollback_started_at,
    % When rollback completed for this queue
    rollback_completed_at,
    % Specific rollback error if any
    rollback_error
}).

%% Record for the plugin's cluster-wide markers, one per key. The value is a
%% map, so what a marker records can change without changing the table. Key
%% `earlier_version_fix` records that the one-time fix of migrations left
%% unfinished by an earlier plugin version has run (#365). Key
%% `{migration_mode, MigrationId}` records an unsafe migration's mode (#561);
%% a migration without one is safe.
-record(queue_migration_meta, {
    key :: atom() | {migration_mode, term()} | '_',
    value :: map() | '_'
}).

%% Type definitions
-type migration_mode() :: safe | unsafe.
-type snapshot_id() :: binary().
-type volume_id() :: binary() | string().
-type instance_id() :: binary() | string().
-type snapshot_state() :: {snapshot_id(), volume_id(), instance_id()}.

-type migration_status() ::
    'pending'
    | 'in_progress'
    | 'completed'
    | 'failed'
    | 'interrupted'
    | 'rollback_pending'
    | 'rollback_completed'
    | 'rollback_skipped'.

-type queue_migration_status() ::
    'pending'
    | 'in_progress'
    | 'completed'
    | 'failed'
    | 'skipped'.

-record(migration_opts, {
    vhost :: binary(),
    mode :: validation_only | migration,
    skip_unsuitable_queues = false :: boolean(),
    unsuitable_queues = [] :: list(),
    batch_size = all :: all | pos_integer(),
    batch_order = smallest_first :: smallest_first | largest_first,
    queue_names = undefined :: undefined | [binary()],
    migration_id = undefined :: undefined | {integer(), atom()},
    tolerance = undefined :: undefined | float(),
    allow_message_ttl = false :: boolean(),
    set_default_queue_type = undefined :: undefined | binary(),
    %% When a queue's time budget ends (erlang:monotonic_time(millisecond)),
    %% set for the queue's migration child (#181).
    queue_deadline = undefined :: undefined | integer(),
    %% Whether the caller holds the migration lock while it validates, so
    %% that a migration record left in_progress cannot belong to a running
    %% migration (#246).
    lock_held = false :: boolean(),
    %% The queues the suitability check found not answering in time, which
    %% the disk check takes as not reporting their size without asking them
    %% again (#436).
    timed_out_queues = [] :: [rabbit_types:r(queue)],
    %% safe: listeners suspended, connections closed, snapshots taken, counts
    %% verified. unsafe: none of these; clients stay connected, messages are
    %% not protected, and no rollback is possible (#561).
    migration_mode = safe :: migration_mode()
}).
