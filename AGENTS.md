# RabbitMQ Queue Migration Plugin - Codebase Summary

**Version**: RabbitMQ 3.13.x
**Purpose**: Migrate mirrored classic queues to quorum queues
**Plugin Name**: `rabbitmq_queue_migration`
**Repository**: https://github.com/amazon-mq/rabbitmq-queue-migration

## Overview

This plugin provides a production-ready solution for migrating mirrored classic queues to quorum queues in RabbitMQ clusters. It implements a two-phase migration process with comprehensive progress tracking, distributed execution across cluster nodes, and a RESTful HTTP API for control and monitoring.

## Architecture Components

### Core Modules

| Module | Purpose | Key Responsibilities |
|--------|---------|---------------------|
| `rqm_app.erl` | Application entry point | Worker pool setup, schema initialization, configuration validation |
| `rqm.erl` | Migration API | `start/1` and `validate_migration/1`, the migration awaiting rollback, and marking a rollback completed; the engine is in the `rqm_*` modules below |
| `rqm_lock.erl` | Migration lock | Takes the global migration lock for a start; whether a migration is running (`migration_running/0`, `status/0`) |
| `rqm_migration_error.erl` | Migration errors | The error text stored in a failed migration's record |
| `rqm_dispatch.erl` | Migration dispatch | The node watch that reports a lost node or a failed dispatch, the dispatch processes, and task submission to the worker pool |
| `rqm_allocation.erl` | Batch allocation | Each node's share of a batch, capped at the queues it leads and kept balanced for the leader balance check |
| `rqm_validation.erl` | Validation chain | The migration options a start runs with, and every check it runs, in order |
| `rqm_phases.erl` | Queue migration phases | The two phases of a queue's migration: destination declared, bindings copied, messages shovelled and verified, source deleted |
| `rqm_unsafe.erl` | Unsafe mode | An unsafe migration's phases (#561): the destination declared, a shovel that moves the source's count and deletes itself, the wait for it, and a failed queue's temporary queue's bindings moved to the queue under its name |
| `rqm_rollback.erl` | Ending a rollback | The rule for marking a migration `rollback_completed` or `rollback_skipped` |
| `rqm_node_prepare.erl` | Node preparation and restore | Each node's part of a migration's preparation (listeners suspended, client connections closed, node quiesced, snapshot taken) and of its restore |
| `rqm_worker.erl` | Queue workers | Each node's queue work: selecting its queues, starting each in the worker pool, and running each queue's migration in a child within its time budget |
| `rqm_prepare.erl` | Coordinating preparation and restore | Dispatches each node's preparation and collects the results, cleans up after a failed preparation, and dispatches and waits for each node's restore |
| `rqm_coordinator.erl` | Migration coordinator | The run of a created migration: preparation, every node's queue work and its results, a lost node's failure, the restore, statistics, and a migration that raised |
| `rqm_start.erl` | Starting a migration | Taking the migration lock, validating, creating the migration record and running it, for `rqm:start/1` and `POST /start` |
| `rqm_db.erl` | State management | Mnesia database operations, progress tracking, rollback state |
| `rqm_mgmt.erl` | HTTP API | REST endpoints for migration control and status monitoring |
| `rqm_mgmt_json.erl` | HTTP API JSON | Migration and queue status records as the HTTP API's JSON |
| `rqm_mgmt_options.erl` | HTTP API options | The request body of a start or check, and the migration options it gives |
| `rqm_mgmt_check.erl` | Compatibility check | The `/check` endpoints |
| `rqm_mgmt_reply.erl` | HTTP API error replies | The 400, 409 and 404 replies |
| `rqm_util.erl` | Utilities | URL-safe base64 encoding for migration IDs, HA policy checking |
| `rqm_config.erl` | Configuration management | Dynamic configuration calculation, safety limits, worker pool sizing |
| `rqm_checks.erl` | Pre-migration validation | The `/check` results: every check a start runs, in the same order, from the `rqm_checks_*` modules |
| `rqm_checks_format.erl` | Check failure reasons | The readable reasons for failed checks |
| `rqm_checks_cluster.erl` | Cluster checks | Shovel plugin, Khepri, relaxed checks setting, snapshots, partitions and running nodes |
| `rqm_checks_queue_set.erl` | Queue set | The queues a migration moves, how a run narrows them, leader balance and the queue count check |
| `rqm_checks_suitability.erl` | Queue suitability | Mirror synchronization, and whether each queue's arguments, policies, name and length suit a quorum queue |
| `rqm_checks_resources.erl` | Resource checks | Free disk space for the queues a migration would move, active alarms and memory use |
| `rqm_checks_plugin.erl` | Plugin readiness | Whether the queue migration plugin is ready on this node and on every running node |
| `rqm_checks_unresolved.erl` | Unresolved migrations | An earlier migration still `rollback_pending`, left `in_progress` by a lost coordinator, or with migration work still going on |
| `rqm_compat_checker.erl` | Queue compatibility analysis | Individual queue eligibility assessment |
| `rqm_snapshot.erl` | Snapshot management | Creates EBS or tar-based snapshots during pre-migration preparation |
| `rqm_ebs.erl` | AWS EBS operations | Low-level EBS snapshot creation/deletion, volume discovery |
| `rqm_db_queue.erl` | Queue database queries | Query queues by vhost/type, supports both Mnesia and Khepri |
| `rqm_proc.erl` | Process helpers | Process checks shared by the plugin's modules, using only OTP calls so that any module can use them |
| `rqm_gatherer.erl` | Distributed result collection | Coordinates asynchronous task results across cluster nodes |
| `rqm_listener_guard.erl` | Listener guard | Watches the coordinator of the migration that suspended this node's listeners, and resumes them if that coordinator is lost (after this node's own migration work ends); holds the snapshot this node took during preparation until the migration restores the listeners or is lost |
| `rqm_prep_snapshots.erl` | Preparation snapshots | Deletes, or keeps and lists, the snapshot a node took for a migration that failed or lost its coordinator before its queue work started (#298, #335). Preparation also notes the snapshot in `rqm_preparation_snapshot` in the node's data directory, removed before the next preparation's snapshot and when the snapshot is deleted. `recover_pending/0`, run when the plugin starts and before it reports ready, handles a note left across a restart: it checks that the coordinator has ended before it reads the record, deletes the snapshot if the record then lists no snapshot for a rollback and the snapshot mode is the one it was taken in, and otherwise keeps it, listing or logging it. Preparation fails if it cannot remove an earlier note (#434) |
| `rqm_shovel.erl` | Shovel management | Creates and manages shovels for message transfer with retry logic |
| `rqm_queue_naming.erl` | Queue naming | Generates unique temporary queue names using migration ID timestamp |

### Data Structures

#### Migration Record (`queue_migration`)
```erlang
-record(queue_migration, {
    id,                              % Unique migration ID (timestamp + node)
    vhost,                           % Virtual host being migrated
    started_at,                      % Timestamp when migration started
    completed_at,                    % Timestamp when migration completed (null if in progress)
    total_queues,                    % Total number of queues to migrate
    completed_queues,                % Number of queues completed
    skipped_queues = 0,              % Number of queues skipped
    status :: migration_status(),    % Status: 'pending', 'in_progress', 'completed', 'failed', 'interrupted', 'rollback_pending', 'rollback_completed', 'rollback_skipped'
    error,                           % Error details if failed (null otherwise)
    rollback_started_at,             % Timestamp when rollback started
    rollback_completed_at,           % Timestamp when rollback completed
    rollback_errors,                 % List of rollback errors per queue
    snapshots,                       % [{Node, SnapshotId, VolumeId, InstanceId}, ...], written before any queue work; a snapshot kept after preparation is {Node, SnapshotId, VolumeId, InstanceId, preparation}
    skip_unsuitable_queues = false   % Whether to skip unsuitable queues instead of blocking migration
}).
```

#### Queue Status Record (`queue_migration_status`)
```erlang
-record(queue_migration_status, {
    key,                             % Composite primary key: {QueueResource, MigrationId}
    queue_resource,                  % Queue resource record
    migration_id,                    % Reference to parent migration
    original_queue_args,             % Store original classic queue arguments for rollback
    original_bindings,               % Store original binding details for rollback
    started_at,                      % When this queue's migration started
    completed_at,                    % When this queue's migration completed (null if in progress)
    total_messages,                  % Total messages in queue at start
    migrated_messages,               % Number of messages migrated so far
    status :: queue_migration_status(), % Status: 'pending', 'in_progress', 'completed', 'failed', 'skipped'
    error,                           % Error details if failed or skip reason if skipped (null otherwise)
    rollback_started_at,             % When rollback started for this queue
    rollback_completed_at,           % When rollback completed for this queue
    rollback_error                   % Specific rollback error if any
}).
```

#### Mnesia Schema Compatibility (READ BEFORE CHANGING THESE RECORDS)

The `queue_migration` and `queue_migration_status` records are persisted as Mnesia tables (`disc_copies` on disc nodes, `ram_copies` on a RAM node, as RabbitMQ does for its own tables, #391), created in `rqm_init_state:try_setup_schema/0` with `{attributes, record_info(fields, Record)}`. Changing these records has upgrade implications that are easy to get wrong:

- **Mnesia rows are bare tuples; reads/writes are positional by arity.** Adding, removing, or reordering a field changes the record's tuple arity. On a node upgraded over an existing on-disk table, the new code's records no longer match the table's stored arity, and `mnesia:dirty_write` of the new shape fails with `{aborted, {bad_type, ...}}`. A fresh install hides this completely, because the table is created with the new arity from the start. So "it builds and works on my fresh cluster" does NOT prove upgrade safety.
- **Field names live in schema metadata, frozen at table-creation time.** `mnesia:table_info(Table, attributes)` returns the names from whoever first created the table; `rabbit_table:create/2` on an existing table is a no-op (`already_exists`) and does NOT update them. Renaming a field therefore leaves the on-disk attribute names diverged from the record forever on upgraded nodes. This is invisible to this plugin today only because the plugin's init path uses `rabbit_table:create/2` + `rabbit_table:wait/1`, and `rabbit_table:check_attributes` / `check_schema_integrity` (which would flag `table_attributes_mismatch`) only runs over core tables in `rabbit_table:definitions()`, never this plugin's tables. Do not rely on that without re-checking it.
- **Migrating an existing table requires `mnesia:transform_table/4`**, which rewrites every row and updates the schema attributes. It is a schema transaction (Mnesia serializes it cluster-wide), but running it safely during a live rolling upgrade needs care and an idempotent guard (transform only when `table_info(..., attributes)` still shows the old shape). The community-recommended safe path for clusters is to coordinate the upgrade rather than transform a live table casually.
- **Preferred pattern for evolvable options:** store options/extensible data as a single `map()` under one record field. Adding or removing a key is then a value change with no arity or schema change, avoiding `transform_table` entirely. Secondary indexes still require real record fields, but options are not indexed. See the follow-up issue on persisting migration options as a map.
- **Marker table:** `queue_migration_meta` (`{key, value}`, `value` a map) holds cluster-wide markers, created in the same place but with a disc copy on every running disc node from the start; a RAM node cannot hold one, so it is left out of the creation (#389) and adds a RAM copy of its own (#391). Key `earlier_version_fix` records that `rqm_db:fail_unfinished_from_earlier_version/0` has run: on the first start of 2.2.0 or later on a cluster, `rqm_init_state` runs it before reporting `ready`, and it marks `failed` every `in_progress` record, and every `interrupted` one without `completed_at`, left by an earlier version (#365). Marker check, fix and marker write are one transaction. Key `{migration_mode, MigrationId}`, value `#{mode => unsafe}`, records an unsafe migration (#561), written in the transaction that creates its record; a safe migration writes none, and `rqm_db:migration_mode/1` reads a missing row as `safe`. This keeps the mode out of the `queue_migration` record, as the notes above advise.
- **Worked example:** `allow_message_ttl` (added 2026) is deliberately NOT persisted in `queue_migration` for exactly these reasons. It lives only in the transient `migration_opts` record. The migration still reflects it indirectly via the persisted `tolerance` (the option forces tolerance to 100).

## Migration Process

### Prerequisites (BEFORE Migration)

1. **Cluster Health**: All cluster nodes must be running
2. **Plugins Enabled**: `rabbitmq_queue_migration` and `rabbitmq_shovel` must be loaded; the `rabbitmq_queue_migration` plugin must additionally have completed its async initialization on every running node (validation chain step `plugin_ready_on_all_nodes`)
3. **Queue Eligibility**: Only mirrored classic queues with HA policies
4. **Khepri Disabled**: Classic Mnesia required (Khepri not compatible)
5. **AWS Configuration**: For EBS snapshots, AWS credentials and region must be configured
6. **EBS Volume**: RabbitMQ data directory must be on EBS volume (configurable device path)
7. **Same Plugin Version**: Every node must run the same `rabbitmq_queue_migration` version. Migrations in mixed-version clusters (for example, partway through a rolling upgrade) are a non-goal: the validation chain does not detect them, and code changes need not keep cross-node calls compatible with other plugin versions. Upgrading over existing Mnesia tables still matters; see the record notes above.

**Note:** The plugin suspends non-HTTP listeners and closes client connections during migration. Active connections are not a prerequisite - they are handled automatically.

### Accepted Limitations

These are known, documented and accepted. Don't report them as findings in reviews, and don't file issues for them:

- **MQTT 5 delayed Wills** (#329): closing an MQTT 5 client that has a Will Delay Interval and a session expiry above 0 leaves its Will in a durable `mqtt-will-<client id>` queue. RabbitMQ publishes it when the delay ends, possibly during the migration. It could then reach a migrating queue, as a duplicate, as a lost Will or as a count mismatch, or the `mqtt-will-*` queue itself could be migrated. This is documented in [MIGRATION_GUIDE.md](docs/MIGRATION_GUIDE.md#connection-handling-during-migration).
- **Integration tests trust any TLS certificate in `--load-balancer` mode** (#468): `TlsUtils.createTrustAllSslContext()` accepts any certificate, so that the suite runs against test brokers whose certificate the JVM does not trust, such as a self-signed one. AMQP connections do not check the hostname either; the HTTPS calls still do, as the JDK's HTTP client always checks it. The suite is a test tool that an operator runs against their own test brokers, so checking the certificate (for example by pinning it, or passing a truststore) would cost every run more than it protects.

### Migration Modes (#561)

A start's `mode` option is `safe` (the default, everything below) or `unsafe`. An unsafe migration keeps clients connected and accepts message loss: it suspends no listeners, closes no connections, takes no snapshots (the snapshot checks are `not_applicable`), skips the quorum length check after preparation, and verifies no counts (`tolerance` is refused with it). Each phase's shovel moves the count the source held when it started (`src-delete-after`) and deletes itself; a phase that stalls or runs out of time goes on if its source is empty or a client was seen on it, and otherwise fails the queue, keeping its source. Phase 2 removes the `tmp_` queue's bindings once the final queue has them (`rqm_unsafe:unbind_phase_source/4`), because on 3.13 a channel's first publish to a quorum queue being deleted closes its connection (541). A failed queue does not stop the migration and leaves it `failed`, never `rollback_pending`; its `tmp_` queue is kept, never deleted, and its bindings are moved to the queue under the original name if there is one (`rqm_unsafe:tidy_failed_queue/3`, also for a lost node's queues); a queue that fails after the migration was marked `rollback_skipped` makes it `failed` again. Counts are read with `rqm_db:strict_message_count/2`, which raises rather than read 0, and a phase whose shovel parameter was cleared while its queue's record is no longer `in_progress` fails. A classic queue a client keeps declaring under the destination's name is deleted twice, then kept, and the queue fails; an empty queue's bindings are then added to it. Until that migration is marked `rollback_skipped` (`rollback_completed` is refused), the `no_rollback_pending` step refuses every start (`unsafe_failed`). The listener guard watches an unsafe migration's coordinator (`watch_unsafe/1`) only to refuse later dispatches once it is lost or done.

### Two-Phase Migration Algorithm

```
Pre-migration Preparation:
├── Stop connections to target virtual host
├── Quiesce all cluster nodes
├── Create EBS snapshots (or tar archives for testing)
└── Validate cluster state before proceeding

Phase 1: Classic Queue → Temporary Quorum Queue
├── Create temporary quorum queue with "tmp_<timestamp>_" prefix
├── Copy all bindings from classic to temporary queue
├── Shovel messages from the classic queue to the temporary queue, then verify the counts
├── Delete original classic queue
└── Progress: ~50% completion

Phase 2: Temporary Quorum Queue → Final Quorum Queue
├── Create final quorum queue with original name
├── Copy all bindings from temporary to final queue
├── Shovel messages from the temporary queue to the final queue, then verify the counts
├── Delete temporary queue
└── Progress: 100% completion

Post-migration Restore:
├── Restore connections to virtual host
├── Validate migration success
└── Generate migration statistics
```

### Queue Eligibility Criteria

A queue is eligible for migration if ALL conditions are met:
- **Queue Type**: Must be `rabbit_classic_queue`
- **Node Location**: Queue process runs on current node
- **Non-Exclusive**: Exclusive queues are skipped
- **HA Policy**: Must have high-availability policy applied

### Message Migration Details

- **Transfer Method**: Shovel-based message transfer between queues
- **Shovel Configuration**: `ack-mode: on-confirm` for reliable delivery
- **Prefetch**: Configurable (default: 128 messages)
- **Progress Updates**: Configurable frequency (default: every 10 messages)
- **Timeout Handling**: 2-minute timeout per queue, 15 retries (30 minutes total). This is the queue's one time budget: each phase's shovel wait takes what is left of it. The worker waits the budget plus enough for the child to clear a contended shovel (10 minutes) and report, and a queue that completes just as the budget ends is reported completed
- **Error Recovery**: Failed queues don't stop overall migration
- **Retry Logic**: Shovel creation retries up to 10 times (handles transient errors)

### Queue Argument Conversion

```erlang
% Automatic argument transformations:
x-queue-type: classic → quorum                    % Required change
x-max-priority: <removed>                         % Not supported in quorum
x-queue-mode: <removed>                          % Lazy mode works differently
x-queue-master-locator: <removed>                % Classic queue specific
x-queue-version: <removed>                       % Classic queue specific
```

**Unsuitable Arguments:**
- `x-overflow: reject-publish-dlx` - Not compatible with quorum queues, causes queue to be marked unsuitable
- Use `skip_unsuitable_queues` mode to skip these queues during migration

## HTTP API Endpoints

Reading status and the compatibility check need the `monitoring` tag; starting, interrupting and updating a migration's status need `administrator` (`rqm_mgmt:requires_admin/2`).

### Migration Control
```
POST /api/queue-migration/start           # Start migration on default vhost (/)
POST /api/queue-migration/start/:vhost    # Start migration on specific vhost
POST /api/queue-migration/check/:vhost    # Check compatibility before migration
POST /api/queue-migration/check-all-vhosts # Check compatibility of every vhost
POST /api/queue-migration/interrupt/:migration_id  # Interrupt running migration
```

**Start Request Body (optional):**
```json
{
  "skip_unsuitable_queues": true,
  "batch_size": 50,
  "batch_order": "smallest_first",
  "queue_names": ["queue1", "queue2"]
}
```

The full option list is in [HTTP_API.md](docs/HTTP_API.md#start-migration). `rqm_mgmt_options:parse_all_options/2` parses the body for both start and check. An empty body means the defaults. Invalid JSON, a body that isn't an object, an unknown key, an invalid value, or a `queue_names` item that isn't a string returns 400. A `vhost` key is accepted and ignored, as HTTP_API.md documents: the vhost always comes from the URL path. Keep that contract.

**Start Response:**
```json
{
  "migration_id": "base64url_encoded_migration_id",
  "status": "started"
}
```

### Status Monitoring
```
GET  /api/queue-migration/status          # Overall migration status + history
GET  /api/queue-migration/status/:id      # Specific migration details
```

### Status Response Structure
```json
{
  "status": "in_progress",
  "migrations": [
    {
      "id": "base64url_encoded_migration_id",
      "display_id": "/ (2025-06-17 20:35:08) on rabbit-1@node",
      "vhost": "/",
      "started_at": "2025-06-17 20:35:08",
      "completed_at": null,
      "total_queues": 64,
      "completed_queues": 32,
      "skipped_queues": 0,
      "progress_percentage": 50,
      "status": "in_progress",
      "skip_unsuitable_queues": false,
      "error": null
    }
  ]
}
```

## Implementation Details

### Worker Pool Architecture

- **Pool Name**: `rqm_worker_pool`, an `rqm_pool` (#301): each task runs in a process of its own, started and monitored when one of the pool's slots is free, so a task cannot be lost before it starts. Task processes set `worker_pool_worker`, as RabbitMQ's `worker_pool` workers do, so `rabbit_mnesia:execute_mnesia_transaction/1` runs inline in them. The task processes are temporary children of `rqm_pool_task_sup`, registered as `rqm_worker_pool_tasks`, which `rqm_sup` starts just before the pool: a shutdown stops the pool, then the task supervisor, which stops the running tasks (killing them after `TASK_SHUTDOWN_MS`). A pool that crashes or is killed leaves its running tasks running and loses the ones still waiting; the pool started again adopts the running ones, so they count towards its size
- **Dynamic Sizing**: Formula `min(schedulers, worker_pool_max())` caps pool at CPU core count
- **Default Maximum**: 32 workers (allows large instances to fully utilize cores)
- **Performance**: Testing shows optimal performance at scheduler count (2 workers on 2 vCPU = 2x speedup vs 1 worker)
- **Stability**: Exceeding scheduler count causes network saturation, timeouts, and cluster partitions
- **Async Processing**: Each queue migration runs in separate worker
- **Resource Management**: Proper cleanup and error handling
- **Shovel Retry**: Shovel creation retries up to 10 times on exceptions (handles transient `noproc` errors)

### Distributed Coordination

- **Global Locks**: Prevents concurrent migrations using the `rqm` lock (`rqm_lock`): `{rqm, reference()}`, shared by a `POST /start` and the migration it hands the lock to, `{rqm, status}`, shared by every status read so that overlapping reads do not see each other as a migration, and `{rqm, reference()}` for `rqm:start/1`, a fresh one for each start
- **Node-Specific Processing**: Each node processes queues local to it
- **Gatherer Pattern**: Coordinates completion across all cluster nodes
- **ERPC Communication**: Uses `erpc:call/4` for inter-node communication

- **Lost nodes after dispatch** (#234, #287): `rqm_dispatch:start_node_watch/2` watches each node for `nodedown`, for an exit of its `rqm_worker_pool` (as with `stop_app`) or no pool running when the watch starts, and for an abnormal exit of its dispatch process, which `rqm_dispatch:spawn_dispatch/3` starts from the watch so that it is monitored from its start. Each node is reported once to the count and per-queue gatherers. Each dispatch reports its queue list before it starts its queues, and reports a failure to both gatherers. On the first loss, `rqm_coordinator:fail_lost_node/5` marks the migration `failed` first, so that the other nodes' queued queues abort. Every node not connected is then taken as lost too. Their unfinished queues are marked `failed` with `{node_lost, Node}`, in one transaction per queue (`rqm_db:fail_unfinished_queue/3`). A queue belongs to the node that reported it, or, if none did, to the node that leads it. Their migration shovels are cleared, and it raises without waiting for the other nodes. The snapshots are kept. The post-migration restore wait is bounded too (`RESTORE_WAIT_MS`). It ignores a node lost after it reported. The coordinator counts each node's restore on the gatherer before it dispatches it, and dispatches it through the node watch without waiting for the dispatch to end, so a failed dispatch is reported and leaves the restore incomplete, and no dispatch calls back to the coordinator (#480). A node that misses the restore is told through `coordinator_done/1`, and its guard resumes it

### Database Operations

- **Storage**: Mnesia distributed database with disc_copies
- **Tables**: `queue_migration` and `queue_migration_status`
- **Transactions**: Atomic updates for consistency
- **Dirty Operations**: Used for performance where consistency allows
- **Migration record updates**: workers on every node update the same `queue_migration` record. `rqm_db:update_migration/2` reads it with a write lock and writes it in one transaction, and every status, error, count and snapshot update goes through it, except the HTTP API's checked transitions (below), which do the same read and write in their own transaction. Don't add a dirty read followed by a dirty write of this record: a stale write can undo another node's update (#178).
- **`rollback_pending` is sticky**: once a migration is `rollback_pending`, `keep_rollback_pending/2` lets its status change only to `rollback_completed` or `rollback_skipped` (`ends_rollback/1`). Other fields, such as the error, can still change. While any migration is `rollback_pending`, the `no_rollback_pending` validation step refuses every start, because restoring from that migration's snapshots would undo a later migration (#196).
- **The HTTP API changes status only from the expected state**: the interrupt endpoint and the status-update endpoint (through `rqm_rollback:end_rollback/2`) use `rqm_db:transition_migration_status/3`, which checks the current status and writes the new one in one transaction. Interrupt moves only `in_progress` to `interrupted`. Both statuses that end a rollback go through `rqm_rollback:end_rollback/2`, which the status endpoint and `mark_rollback_completed/1` share, and are set only while no migration is running (`rqm_rollback:rollback_end_from/3`). `rollback_completed` is set from `rollback_pending`, `in_progress` or `interrupted` (a record restored from a snapshot). `rollback_skipped` is set from `rollback_pending`, and also from `in_progress` or an unfinished `interrupted` (an orphaned migration; one whose coordinator finished its interrupt keeps its outcome) while every node is running and connected. Either can also be set on a `failed` migration that the one-time fix of records left by an earlier version marked failed (`rqm_rollback:earlier_version_fix_from/2`). A repeat of a change already made returns `200`; any other current status returns `409`. `transition_migration_status/3` does not go through `update_migration/2`, so `keep_rollback_pending/2` does not apply to it: never pass `rollback_pending` in its `From` list unless the target is a status that ends a rollback.
- **Queue status records keep their counts**: `update_queue_status_completed/2` and `update_queue_status_failed/6` update the existing record. They keep the migrated count that verification measured, and the original arguments and bindings that rollback needs.

### Progress Tracking

- **Update Frequency**: Configurable via `progress_update_frequency` (default: 10 messages between status writes)
- **Verification on completion**: After the shovel reports completion, `rqm_phases:verify_and_update_progress/5` reads the source and destination message counts and writes the actual delivered count via `rqm_db:update_queue_status_progress/3`
- **Real-time Updates**: Database updated as queues complete each phase
- **Percentage Calculation**: `rqm_mgmt_json:calculate_progress_percentage/2` computes `trunc((completed / total) * 100)`

**Note:** The setting `quorum_queue.property_equivalence.relaxed_checks_on_redeclaration = true` must be enabled **before** migration (validated during pre-migration checks). This allows applications to redeclare queues with classic arguments after migration without errors.

## Key Functions by Module

### `rqm.erl` (Core Migration Engine)

**Exported API:**
- `start/1` - Start migration with options map, in the calling process (`rqm_start:validate_and_run/2`)
- `validate_migration/1` - Pre-migration validation without starting
- `get_rollback_pending_migration_json/0` - Get migration requiring rollback
- `mark_rollback_completed/1` - Mark a migration `rollback_completed` by its URL-safe id, for `rabbitmqctl eval` after a restore from its snapshots; applies the status endpoint's rule through `rqm_rollback:end_rollback/2`, and returns `{error, {plugin_not_ready, Status}}` while the plugin on the node is not `ready`, so callers wait for `rqm_init_state:status()` to return `ready` first

### `rqm_lock.erl` (Migration Lock)

- `status/0` - Get overall migration system status: `{ok, in_progress}` while a migration runs or a start is being checked, `{ok, not_running}` otherwise
- `migration_running/0` - Whether a migration is running, as a start would find it; status reads share one requester id
- `get_queue_migrate_lock/1` - Take the migration lock on the given nodes for `rqm:start/1`, under a fresh id

### `rqm_start.erl` (Starting a Migration)

- `validate_and_start/1` - What `POST /start` calls: takes the migration lock (refusing while a migration or another start holds it), validates once, returns the migration id and starts it in the background, handing it the lock; a migration that cannot take the lock records a failed migration under that id
- `validate_and_run/2` - What `rqm:start/1` calls once it holds the migration lock: validates, creates the migration record and runs it in the calling process

### `rqm_coordinator.erl` (Migration Coordinator)

- `run_created_migration/3` - Run a migration whose record is created, holding the migration lock: preparation, the dispatch of every node's queue work, the post-migration restore, and the record's outcome; a migration that raises is marked failed and its nodes are told it ended
- `mcq_qq_migration/3` - Core two-phase migration logic: dispatches every node's queue work and waits for each node's count and each queue's result, failing the migration on the first lost node (`fail_lost_node/5`)

### `rqm_prepare.erl` (Coordinating Preparation and Restore)

- `pre_migration_preparation/4` - Dispatch every node's preparation through the node watch and collect the results; after a failed preparation, clean up the snapshots taken and resume the listeners of nodes that prepared late
- `post_migration_restore/4` - Dispatch every node's restore through the node watch and wait for it, bounded by `RESTORE_WAIT_MS`
- `end_migration_on_nodes/2` - Tell each node's listener guard that the migration has ended (`rqm_listener_guard:coordinator_done/2`), saying whether queue work may have started

### `rqm_worker.erl` (Queue Workers)

- `start_migration_on_node/5` - Distributed migration execution: the coordinator dispatches it on each node through the node watch; counted as this node's migration work, it reports the node's queues to the count gatherer and starts each in the worker pool, and does not start if this node knows the coordinator is lost (#285)
- `clear_migration_shovels/1` - Clear a queue's migration shovels, in a short-lived process of its own; a clear that takes too long is left to finish

### `rqm_node_prepare.erl` (Node Preparation and Restore)

The coordinator runs these on every node, as remote calls and dispatches.

- `start_migration_preparation_on_node/3` - Distributed preparation phase: submits this node's preparation as migration work, and reports its result to the preparation gatherer
- `start_post_migration_restore_on_node/3` - Distributed restoration phase: restores this node's listeners, cleans up its snapshot when the settings say so, and reports to the restore gatherer
- `resume_preparation_listeners/1` - Resume the listeners of a node that prepared after the migration failed
- `clean_up_preparation_snapshot/1` - Delete the snapshot this node took during a failed preparation, unless its listener guard has already handled it; returns `kept` if the snapshot is kept
- `extract_snapshots_from_preparation_state/1` - The snapshots the nodes took, from the preparation state, as `{Node, SnapshotId, VolumeId, InstanceId}`

### `rqm_rollback.erl` (Ending a Rollback)

- `end_rollback/2` - The rule for ending a rollback (`rollback_completed` or `rollback_skipped`), shared by the HTTP status endpoint and `rqm:mark_rollback_completed/1`; takes the parsed migration id, not the URL-safe one. A conflict also says why: `running`, `cluster_not_whole`, `interrupt_finished` or `not_allowed`

### `rqm_phases.erl` (Queue Migration Phases)

- `migrate_with_messages/4` - Migrate a queue that holds messages through both phases
- `migrate_empty_queue_fast_path/4` - Optimized path for empty queues
- `create_migration_shovel_name/2` - The name of a queue's migration shovel for a phase
- `migrate_to_tmp_qq/3` - Phase 1: Classic → Temporary quorum
- `tmp_qq_to_qq/3` - Phase 2: Temporary → Final quorum
- `verify_message_counts/5` - Message count verification with tolerances

### `rqm_validation.erl` (Validation Chain)

- `build_migration_opts/2` - The `migration_opts` record for a mode (`migration` or `validation_only`) and a start's options map, with the defaults; `allow_message_ttl` forces the tolerance to 100
- `pre_migration_validation/2` - Run the chain from a step: each `handle_check_*` handler returns an error for a failed check, or calls the next step; the chain's order and rules are in [VALIDATION_CHAIN.md](docs/VALIDATION_CHAIN.md)

### `rqm_allocation.erl` (Batch Allocation)

- `compute_node_allocations/2` - Each node's share of the run, `[{Node, all | Count}]`: `all` without a batch limit; otherwise the batch split evenly, no node given more than the queues it leads, then rebalanced for the leader balance check, as described under Batch Migration Feature below

### `rqm_dispatch.erl` (Migration Dispatch)

- `start_node_watch/2` - Watch the given nodes until stopped, putting `{node_down, Node}` or `{dispatch_failed, Node, Reason}` in each gatherer for the first failure of each node
- `spawn_dispatch/3` - Spawn a dispatch `{M, F, A}` on a node through the watch, which monitors it from its start; returns the process and a monitor on it
- `stop_node_watch/1` - Stop the watch
- `wait_for_monitored_processes/2` - Wait, up to a timeout, for the given monitored processes to exit; raises `wait_for_processes_timeout`
- `submit_to_worker_pool/1` - Hand a task to this node's worker pool
- `submit_migration_work/1` - Hand a task to the worker pool through the listener guard, so that it counts as this node's migration work until it ends (#285)

### `rqm_migration_error.erl` (Migration Errors)

- `format_migration_error/2` - The error stored in a failed migration's record, from the class and reason the migration raised: counts and the first queue error for a failed run, the reason for a failed preparation, the queues over their quorum queue's length limit, the error code (not the AWS message) for a failed snapshot, and the node for a lost one

### `rqm_db.erl` (State Management)

**Key Functions:**
- `create_migration/6` - Initialize migration record
- `update_migration_with_queues/3` - Update migration with queue list
- `update_migration_status/2` - Update migration status
- `update_migration_skipped_count/1` - Update skipped queue count
- `create_queue_status/2` - Create queue status record
- `create_skipped_queue_status/3` - Create skipped queue record, without waiting for the other nodes to log it; for records written after preparation
- `create_skipped_queue_statuses/2` - Create the skipped queue records of a migration's unsuitable queues before its preparation, in one sync transaction, so that every node's preparation snapshot holds them (#548)
- `skip_interrupted_queue/2` - Record a queue an interrupt stopped as skipped once the migration ends `interrupted`, marking a record left pending or in progress skipped with its counts, arguments and bindings, writing one for a queue without one, and keeping any other as it is (#553)
- `update_queue_status_*` - Various queue status updates
- `get_all_migrations/0` - Get all migrations
- `get_queue_migration_status/1` - Get specific migration details
- `get_message_count/1,2` - A queue's message count. A quorum queue's read is always bounded, and raises `{message_count_unavailable, QName, Reason}` if it keeps failing; `/2` bounds a classic queue's too, raising after the given timeout. The worker reads a queue's count with a 30-second bound before it starts the queue's child, so a queue that stops answering after the checks fails just that queue instead of blocking the worker (#268); the child's own reads are bounded by the worker's timeout
- `classic_queue_info/3` - `rabbit_amqqueue:info/2` for a classic queue, with a timeout; batch ordering uses it with the same 30-second bound, and puts a queue that does not answer last

### `rqm_mgmt.erl` (HTTP API)

**Endpoints:**
- `accept_migration_start/3` - Handle POST /api/queue-migration/start
- `accept_interrupt/3` - Handle POST /api/queue-migration/interrupt/:migration_id
- `to_json/2` - Format responses for status endpoints

### `rqm_mgmt_check.erl` (Compatibility Check)

- `accept_compatibility_check/3` - Handle POST /api/queue-migration/check/:vhost; `/check/all` checks every vhost, unless a vhost is named `all`
- `do_accept_compatibility_check/3` - Run the check for one vhost, or for every vhost (`all_vhosts`, also POST /api/queue-migration/check-all-vhosts), with the start endpoints' option parsing

### `rqm_mgmt_reply.erl` (HTTP API Error Replies)

- `bad_request/3`, `conflict_reply/5`, `not_found_reply/2` - The 400, 409 and 404 replies

### `rqm_mgmt_json.erl` (HTTP API JSON)

- `migration_to_json/1`, `migration_to_json_detail/1` - A migration record as JSON, for the status list and for one migration (with its snapshots); `rqm:get_rollback_pending_migration_json/0` uses the detail form
- `queue_status_to_json/1` - A queue status record as JSON, with `skip_reasons` for a skipped queue
- `json_text/1` - A binary that is valid UTF-8 as it is, any other as Latin-1, so that `rabbit_json` can encode it

### `rqm_mgmt_options.erl` (HTTP API Options)

- `parse_migration_options/2` - The start endpoints' options: the vhost from the URL path, and the request body's options
- `parse_options_from_body/1` - The compatibility check's options: the request body's only, with the same parser
- `parse_all_options/2` - Checks the body's keys, then validates and applies each option in turn, stopping at the first invalid one (exported for testing)

### `rqm_shovel.erl` (Shovel Management)

**Key Functions:**
- `setup_shovel/4` - Create shovel for message transfer
- `create_with_retry/4` - Retry shovel creation (10 attempts, 1-second delays). A raise from `set/5` leaves the parameter stored, and setting it again to the same value starts nothing, so the parameter is cleared before each retry (#223)
- `delete_shovel/2` - Delete shovel after migration
- `stop_if_running/2` - Stop a migration shovel that runs on with no parameter (#214), through the dynamic shovel supervisor, which is mirrored: if it is not running on this node, as after it crashed here and another node restarted this node's shovels, the stop runs on another node where it does (`stop_if_running_here/2`, #249)
- Shovel starts and stops (`rabbit_runtime_parameters:set/5` and `clear/4`) run in a short-lived linked process (`in_own_process/1`): on 3.13 the shovel plugin can raise while holding the lock shared by every dynamic shovel and never release it, so the lock must die with a process that does not carry on (#211)

### `rqm_queue_naming.erl` (Queue Naming)

**Key Functions:**
- `add_temp_prefix/2` - Create temporary name with timestamp
- `remove_temp_prefix/2` - Extract original name using migration ID

### `rqm_config.erl` (Configuration)

**Key Functions:**
- All configuration getters return values from application environment or defaults
- See Configuration Parameters section for complete list

### `rqm_listener_guard.erl` (Listener Guard)

A locally registered gen_server under `rqm_sup`. Preparation suspends listeners through it, naming the coordinator and migration id; it monitors the coordinator and resumes the saved listeners if the coordinator is lost.

**Key Functions:**
- `suspend/1` - Suspend non-HTTP listeners for `{Coordinator, MigrationId}`; refuses an older migration than one already seen, or an ended coordinator
- `release/1` - Stop watching once the migration restored the listeners itself
- `resume/3` - The migration's own resume, and a late preparation's: resumes the suspension with the given token and stops watching it in one step; with no suspension held, or an older migration's (possible only after the guard restarted), resumes the given listeners itself; while it holds a newer migration's suspension, resumes nothing and returns `{superseded, MigrationId}`, so a resume that arrives too late cannot reopen a newer migration's node (#462)
- `snapshot_taken/3`, `take_snapshot/1` - Preparation registers the snapshot it took under its suspension's token. When the migration is lost, the guard deletes it if no queue work can have started, and keeps it, logging its id, otherwise: `coordinator_done/2` says which, and for a coordinator that ended without saying, the guard asks `rqm_prep_snapshots:queue_work_may_have_started/1` on the coordinator's node, whose copy of the record has the coordinator's write. A node that lost its connection to the coordinator always keeps it. The coordinator's own cleanup takes it with `take_snapshot/1` (`{ok, S}`, `handled` or `unknown`), so only one of them deletes it. The post-migration restore takes it over with `take_snapshot/1` once the listeners are resumed, before it cleans it up, and `release/1` forgets it (#298, #335, #541)
- `coordinator_done/1` - The failure path, and a restore that did not reach every node, tell each node that migration `{Coordinator, MigrationId}` has ended: the node resumes what it suspended for it once its own work ends, and refuses later suspensions and dispatches for it. If the node holds no suspension (one that raised part way, or a guard restarted), or no guard runs, it resumes every non-HTTP listener at once, unless draining. A suspension held for another live migration is left alone. It also stops counting tasks of an exited pool that have not started. `coordinator_done/2` also says whether queue work may have started; `/1` assumes it may
- `owns/1` - Whether the guard resumes, or has resumed, the suspension with a token; the late-preparation cleanup resumes a node itself only if not
- `submit/2` - Hand a preparation or per-queue task to the worker pool process the count watches (`{error, no_pool}` if none runs), counted as this node's migration work until it ends or its process exits. If the pool exits first, the task stays counted for a queue's full time budget unless it starts, a wait kept from `worker_pool`, whose workers outlived it; `rqm_pool` loses the tasks still waiting when it exits
- `work_begin/1`, `work_done/1` - Count a dispatch for `{Coordinator, MigrationId}`; `work_begin/1` refuses a dispatch for a migration whose coordinator is lost or has ended it. The resume waits until no work is counted

**Safety rules:** no resume while local work is counted, a lost connection is rechecked (up to 5 minutes) rather than taken as a lost coordinator, a draining node is not resumed, and only the watched suspension is ever resumed.

### `rqm_proc.erl` (Process Helpers)

- `remote_alive/2` - Whether a process is running, asking its node with a bounded call if it is remote; `unreachable` if that node does not answer in time. The listener guard and `rqm_prep_snapshots` use it for the coordinator
- `await_down/2` - Wait until a deadline for monitored processes to exit, and return the ones still running, with their monitors removed; the caller decides whether to kill them. `rqm_util:close_listener_connections/2` and the late-resume wait of a failed preparation's cleanup (`rqm_prepare`) use it
- `run/2` - Run a function in a process of its own, killed if it takes longer than a timeout: `{ok, Result}`, `{'EXIT', Reason}` as `catch` gives it, or `timeout`, dropping a result sent just before the kill. `rqm_shovel` reads the shovel supervisor's children with it
- `run_all/2` - Run functions in processes of their own, all at once, for one timeout from when the last one started, taking each answer as it arrives: `{ok, Result}`, `{down, Reason}` or `timeout` for each, in order, keeping a result sent just before the kill. The disk check asks each queue for its size with it, and the over-length-limit check each queue for its length
- `stop/3` - Kill a monitored process, wait for it to be gone, and take the `{Pid, Ref, Result}` it sent just before, if any, out of the mailbox; `run/2`, `run_all/2` and the queue worker's `stop_child/3` use it

### `rqm_gatherer.erl` (Distributed Result Collection)

**Key Functions:**
- `fork/1` - Declare intent to produce results (increment producer count)
- `finish/1` - Signal completion of work (decrement producer count)
- `in/2` - Add result to gatherer queue (async)
- `sync_in/2` - Add result to gatherer queue (sync)
- `out/1` - Retrieve result from gatherer queue (blocks if empty and producers active)

### `rqm_config.erl`
- `calculate_worker_pool_size/0` - Dynamic worker pool sizing (min of schedulers and worker_pool_max)
- `max_queues_for_migration/0` - Maximum queue count limits
- `snapshot_mode/0` - Get snapshot mode configuration (tar, ebs, or none)
- `ebs_volume_device/0` - Get EBS volume device path configuration
- `message_count_over_tolerance_percent/0` - Get tolerance for over-delivery (default: 5.0%)
- `message_count_under_tolerance_percent/0` - Get tolerance for under-delivery (default: 0.0%)
- `shovel_prefetch_count/0` - Get shovel prefetch count (default: 128)

### `rqm_snapshot.erl`
- `create_snapshot/1` - Create snapshot using configured mode (tar or ebs)
- `create_snapshot/2` - Create snapshot with specific mode
- `check_no_snapshots_in_progress/0` - Validate no concurrent EBS snapshots (used by validation chain); its `DescribeVolumes` and `DescribeSnapshots` go through `rqm_ebs` with a 25-second deadline, so a refused request is not retried and no request or retry starts that could not end by the deadline (#326)
- `check_snapshot_permitted/0` - Find this node's data volume with `rqm_ebs:checked_instance_volumes/0`, then DryRun its tagged `CreateSnapshot` request; errors on `UnauthorizedOperation` from either, when no AWS credentials load, and when no attached volume, or more than one, has the configured device (used by validation chain via `rqm_checks_cluster`)
- `check_no_snapshots_in_progress/1` - Pattern match on snapshot mode (tar skips, ebs checks)
- `find_rabbitmq_volume/1` - Discover EBS volume for RabbitMQ data
- `create_ebs_snapshot/3` - Create EBS snapshot for discovered volume, tagged from the volume
- `cleanup_snapshot/1` - Clean up snapshot using configured mode
- `cleanup_snapshot/2` - Clean up snapshot with specific mode

### `rqm_ebs.erl`
- `instance_volumes/0` - List all EBS volumes attached to current instance
- `checked_instance_volumes/0` - Like `instance_volumes/0`, but returns EC2's error as `{ec2_error, ErrorData}` and an `UnauthorizedOperation` without retrying it, and `{error, credentials}` when no AWS credentials load (used by the snapshot dry run)
- `checked_instance_volumes/1`, `checked_get/3` - The same with a deadline (a monotonic time in milliseconds, or `infinity`): no request or retry starts that could not end before it, and one that could not returns `{error, {deadline_reached, Action}}`; `checked_get/3` sends any EC2 GET this way (used by the snapshot-in-progress check)
- `create_volume_snapshot/1` - Create snapshot for volume with default description
- `create_volume_snapshot/2` - Create snapshot with custom description and tags
- `error_code/1` - Extract the error code from a parsed EC2 error response
- `delete_volume_snapshot/1` - Delete snapshot with default region
- `delete_volume_snapshot/2` - Delete snapshot with specific region

### `rqm_db_queue.erl`
- `get_all_by_vhost_and_type/2` - Query queues by vhost and type (supports Mnesia and Khepri)

### `rqm_util.erl`
- `has_ha_policy/1` - Check if queue has HA policy applied
- `has_policy_key/2` - Whether the queue's effective policy sets a key; `has_ha_policy/1` and the checks' expires and message TTL lookups use it
- `has_all_mirrors_synchronized/1` - Check if all mirrors are synchronized
- `base64url_encode/1` - URL-safe base64 encoding for migration IDs
- `base64url_decode/1` - URL-safe base64 decoding
- `add_base64_padding/1` - Add appropriate padding to base64 data
- `format_migration_id/1` - Format migration ID using URL-safe encoding; every log line names a migration by this id, which the HTTP API takes
- `to_unicode/1` - Convert string to Unicode binary
- `unicode_format/2` - Format string using io_lib:format and convert to Unicode binary
- `term_text/1` - A term as text, printed with `~tp`
- `reason_text/1` - An error reason as text: a binary as it is, any other term as `term_text/1` prints it
- `node_list/1` - Node names as text, separated by `, `
- `queue_list/1` - Queue names as text, separated by `, `
- `capped_queue_list/1` - As `queue_list/1`, naming at most 20 queues and counting the rest; the readable check reasons and the `/check` synchronization row use it (#317)
- `datetime_text/1` - A `calendar:datetime()` as `YYYY-MM-DD HH:MM:SS`, as the status endpoints and `format_display_id/2` show times
- `suspend_non_http_listeners/0` - Suspend AMQP listeners for snapshot preparation
- `suspend_each_non_http_listener/0` - The same, but a failure also returns the listeners it suspended, so the listener guard can resume just those
- `resume_non_http_listeners/1` - Resume previously suspended listeners
- `close_local_client_connections/0` - Close the client connections of every protocol whose plugin runs (not shovels or other direct connections), and wait for them to go; returns how many were asked to close and whether all were seen to close
- `local_client_connections/0` - The client connections of those protocols, and the protocols whose connections could not be listed
- `close_client_connections/1` - Ask each of these connections to close, without waiting
- `close_and_list_client_connections/0` - As `close_local_client_connections/0`, but returns the connection processes it asked to close
- `close_listener_connections/2` - After that wait, kill every connection still on the given suspended client listeners (not Prometheus'), with its supervisor's children, such as a client still authenticating, which registers too late to be seen; connections the wait asked to close are left to finish, so MQTT Wills are still published (#331)
- `resume_all_non_http_listeners/0` - Resume all non-HTTP listeners on current node
- `format_iso8601_utc/0` - Format current time as ISO8601 UTC string

### `rqm_checks.erl`
- `queue_check_results/3` - The synchronization and suitability checks' results over `VHostQueues`, computed once by `/check` for its system checks and its per-queue results
- `cluster_check_results/0` - The results of the checks that do not depend on the vhost, keyed by check type, so that checking every vhost runs them once
- `check_system_migration_readiness/2` - Every check a start runs, in the same order, as `/check` results; with skip mode the disk and queue count checks leave out skipped queues; `/5` takes the `queue_check_results/3` results and the `VHostQueues` they came from

### `rqm_checks_cluster.erl` (Cluster Checks)

- `check_shovel_plugin/0` - Verify shovel plugin enabled, and (with one 5-second RPC to every running node) that its dynamic shovel supervisor runs on each (#136)
- `shovel_supervisor_status/0` - On this node, `not_enabled` without the shovel plugin, else whether its dynamic shovel supervisor is `running` or `stopped`; `check_shovel_plugin/0` calls it on every running node
- `check_khepri_disabled/0` - Verify Khepri not enabled
- `check_relaxed_checks_setting/0` - Verify `quorum_queue.property_equivalence.relaxed_checks_on_redeclaration` is enabled
- `check_snapshot_not_in_progress/0` - Verify no snapshot of any running node's data volume is in progress: runs `rqm_snapshot:check_no_snapshots_in_progress/0` on every running node; the first node with a snapshot in progress is reported, with `node` added to its details
- `check_cluster_partitions/0` - Verify no cluster partitions, and every member node running and booted; returns the running nodes
- `check_snapshot_permitted_on_all_nodes/0` - Runs `rqm_snapshot:check_snapshot_permitted/0` on every running node. In `ebs` mode, fail if EC2 refuses a running node's `DescribeVolumes`, or a `CreateSnapshot` DryRun of its tagged snapshot request, with `UnauthorizedOperation`, if a node has no AWS credentials (`no_aws_credentials_on_nodes`), or if no attached volume, or more than one, has a node's `ebs_volume_device` (`data_volume_not_found_on_nodes`); reported in that order, the others logged

### `rqm_checks_queue_set.erl` (Queue Set)

- `migration_queues/2` - The queues a migration would move, `(VHost, QueueNames)`; every queue-level check in `rqm_checks` uses this set
- `vhost_queues/1` - The vhost's classic queues, read once; `/check` reads them once per vhost and passes them, as `VHostQueues`, to every check it runs, so its rows and system checks see the same queues (#278)
- `select_migration_queues/2` - `migration_queues/2` over a given `VHostQueues` list
- `select_migration_queues/3` - The selection behind `migration_queues/2`, over a given queue list; the workers call it for their node's queues
- `exclude_skipped/2` - Remove the queues a run skips, given its `unsuitable_queue` records
- `batch_limit/2` - The most queues a run migrates: `batch_size`, or `all` when `queue_names` is given
- `check_leader_balance/2` - Ensure balanced queue distribution, `(VHost, QueueNames)`
- `check_eligible_queue_count/1` - At least one queue to migrate, and no more than `max_queues_for_migration`; `/2` takes `VHostQueues` too

### `rqm_checks_suitability.erl` (Queue Suitability)

- `check_queue_synchronization/2` - Verify all mirrors are synchronized, `(VHost, QueueNames)`
- `queue_synchronization/2` - The same over a given `VHostQueues` list, `(QueueNames, VHostQueues)`; `rqm_checks:queue_check_results/3` uses it
- `unsynchronized_queues/1` - The given queues that check fails, as `unsynchronized` records, without logging
- `check_queue_suitability/2` - Comprehensive queue eligibility, `(VHost, Opts)`; honours `queue_names` in `Opts`; `/3` takes `VHostQueues` too
- `queue_suitability/3` - As `check_queue_suitability/3`, with the queues whose count did not answer in time, which a start's disk check (`rqm_checks_resources:check_disk_space/5`) takes as not reporting their size
- `over_quorum_length_limit_issues/1` - The queues holding more messages or bytes than their quorum queue's length limit, as `unsuitable_queue` records, and apart from them the queues with a limit that did not answer; `rqm` runs it again after preparation, before any queue work (#436)

### `rqm_checks_resources.erl` (Resource Checks)

- `check_disk_space/3` - Disk space estimation and validation (signature: `(VHost, QueueNames, UnsuitableQueues)`); required free = total queue data x peak multiplier + min disk space buffer
- `check_disk_space/5` - The same over a given `VHostQueues` list, taking the queues that did not answer the suitability check (`rqm_checks_suitability:queue_suitability/3`) as not reporting their size, without asking them again
- `check_active_alarms/0` - Check for active RabbitMQ alarms
- `check_memory_usage/0` - Validate memory usage is within limits

### `rqm_checks_plugin.erl` (Plugin Readiness)

- `check_plugin_ready_on_all_nodes/0` - Verify the queue migration plugin is `ready` on every running cluster node: this node's state directly, every other node's with a 5-second RPC, and any RPC error as not ready
- `local_plugin_status/0` - The plugin's state on this node, without raising; when the init-state server does not answer, `failed` after a failed start and `unavailable` otherwise

### `rqm_checks_unresolved.erl` (Unresolved Migrations)

- `check_no_rollback_pending/1` - Refuse a start while an earlier migration is `rollback_pending`, listing each as `{Id, VHost, HasSnapshots}`, most recent first; or, when none is and orphans are detectable, while one was left `in_progress` by a lost coordinator (`orphaned_in_progress`), or while any node has migration work or any vhost a migration shovel parameter left (`earlier_migration_work`). The argument says whether the caller holds the migration lock
- `check_no_rollback_pending/0` - The same, for callers that do not hold the lock, such as `/check`
- `orphans_detectable/1` - Whether a migration left `in_progress` is known to have lost its coordinator: nothing runs, and every cluster node is up and connected

### `rqm_checks_format.erl`
- `format_validation_error/1` - The readable reason for a failed check, shared by the start endpoint's 400 and `/check`
- `format_too_many_queues_error/1`, `format_no_aws_credentials_error/1`, `format_data_volume_not_found_error/1`, `format_snapshot_not_permitted_error/1`, `format_over_quorum_length_limit_error/2` - The reasons for single checks, which `rqm` also logs
- `unsuitable_queue_count/1` - How many queues a list of `unsuitable_queue` records names

### `rqm_compat_checker.erl`
- `check_all_vhosts/0` - Check compatibility across all vhosts
- `check_vhost/1,2,3` - Per-queue results for the queues a migration of the vhost would move (`queue_names` honoured), with the suitability and synchronization checks' reasons
- `check_migration_readiness/1,2,3` - Complete migration readiness assessment; `/3` takes `rqm_checks:cluster_check_results/0`, so checking every vhost runs the cluster-wide checks once

## Configuration Parameters

### Using `rabbitmq.conf`
```ini
queue_migration.snapshot_mode = ebs
queue_migration.ebs_volume_device = /dev/sdh
queue_migration.cleanup_snapshots_on_success = true
queue_migration.worker_pool_max = 32
queue_migration.max_queues_for_migration = 10000
queue_migration.max_migration_duration_ms = 2700000
queue_migration.min_disk_space_buffer = 524288000
queue_migration.disk_usage_peak_multiplier = 2.0
queue_migration.max_memory_usage_percent = 40
queue_migration.message_count_over_tolerance_percent = 5.0
queue_migration.message_count_under_tolerance_percent = 0.0
queue_migration.shovel_prefetch_count = 128
```

### Application Environment
- `progress_update_frequency` - Messages between progress updates (default: 10)
- `worker_pool_max` - Maximum worker pool size (default: 32, capped at scheduler count)
- `snapshot_mode` - Snapshot mode: `tar` (testing), `ebs` (production EBS snapshots), or `none` (disabled) (default: ebs)
- `ebs_volume_device` - EBS device path for RabbitMQ data (default: "/dev/sdh")
- `cleanup_snapshots_on_success` - Delete snapshots after successful migration, and after a failed migration preparation (default: true)
- `max_queues_for_migration` - Maximum queues per migration (default: 10,000)
- `max_migration_duration_ms` - Maximum migration duration (default: 2,700,000ms / 45 minutes)
- `min_disk_space_buffer` - Minimum free disk space buffer (default: 524,288,000 bytes / 500MB)
- `disk_usage_peak_multiplier` - Peak disk usage multiplier (default: 2.0)
- `max_memory_usage_percent` - Maximum memory usage percentage (default: 40)
- `message_count_over_tolerance_percent` - Tolerance for extra messages (default: 5.0%)
- `message_count_under_tolerance_percent` - Tolerance for missing messages (default: 0.0%)
- `shovel_prefetch_count` - Shovel prefetch count for message transfer (default: 128)

### Constants (in header file)
- `QUEUE_MIGRATION_TIMEOUT_MS` - 120,000ms (2 minutes)
- `QUEUE_MIGRATION_TIMEOUT_RETRIES` - 15 retries (30 minutes total)
- `DEFAULT_PROGRESS_UPDATE_FREQUENCY` - 10 messages
- `DEFAULT_WORKER_POOL_MAX` - 32 workers (capped at scheduler count)
- `MAX_QUEUES_FOR_MIGRATION` - 10,000 queues maximum
- `MIN_DISK_SPACE_BUFFER` - 524,288,000 bytes (500MB)
- `DISK_USAGE_PEAK_MULTIPLIER` - 2.0x multiplier for peak disk usage estimation
- `MIN_DISK_USAGE_PEAK_MULTIPLIER` - 1.5x minimum safety margin
- `DEFAULT_EBS_VOLUME_DEVICE` - "/dev/sdh" default EBS device path
- `DEFAULT_MESSAGE_COUNT_OVER_TOLERANCE_PERCENT` - 5.0% tolerance for over-delivery
- `DEFAULT_MESSAGE_COUNT_UNDER_TOLERANCE_PERCENT` - 0.0% tolerance for under-delivery
- `DEFAULT_SHOVEL_PREFETCH_COUNT` - 128 messages
- `DEFAULT_CLEANUP_SNAPSHOTS_ON_SUCCESS` - true
- `MAX_MEMORY_USAGE_PERCENT` - 40%
- `MAX_MIGRATION_DURATION_MS` - 2,700,000ms (45 minutes)

## Rollback Functionality

### Current State

**Automatic rollback is not implemented in this open-source plugin.** The migration record includes rollback-related fields (`rollback_started_at`, `rollback_completed_at`, `rollback_errors`) but these are not currently used.

When a migration fails:
- Migration status is set to `rollback_pending`, and stays there until it is marked `rollback_completed` (after a restore) or `rollback_skipped` (kept as it is). No other migration can start until then
- Failed queue is marked with error details
- Shovels are cleaned up automatically
- Destination quorum queues remain (not automatically deleted)
- Classic queues remain with original data (if not yet deleted)

### Recovery Options

**Snapshot Restore (Recommended):**
1. Stop RabbitMQ on all nodes
2. Restore from snapshots (EBS or tar)
3. Restart RabbitMQ cluster

See `priv/tools/restore_snapshot_test.sh` for tar snapshot restoration example.

**Automatic Rollback:**
- Feature of Amazon MQ for RabbitMQ managed service
- Not planned for this open-source plugin
- Rollback fields in records reserved for potential future use

## Error Handling

### Migration Failures
- **Queue Level**: Individual queue failures don't stop overall migration
- **Error Storage**: Failed queue details stored in `queue_migration_status`
- **Logging**: Comprehensive error logging with stack traces
- **Status Tracking**: Migration status reflects partial failures
- **Summary Logging**: Exception handler logs error/aborted counts instead of full error lists

### Timeout Management
- **Per-Queue Timeout**: 2 minutes with 15 retries (30 minutes total)
- **Message Handling**: Waits for RA event confirmations
- **Graceful Degradation**: Continues with remaining queues on timeout

### Shovel Exception Handling
- **Creation Retry**: Shovel creation retries up to 10 times on exceptions (handles `noproc` errors)
- **Cleanup Exceptions**: Shovel cleanup uses `case catch` to handle badmatch and other exceptions gracefully
- **Benign Failures**: Cleanup failures are logged as warnings but don't fail the migration

### Message Count Verification
- **Configurable Tolerance**: Separate tolerances for over-delivery (5%) and under-delivery (2%)
- **Over-Delivery**: Extra messages logged as warning if within tolerance (may indicate timing or duplicates)
- **Under-Delivery**: Missing messages logged as warning if within tolerance (may indicate expiration)
- **Exceeds Tolerance**: Mismatches exceeding tolerance fail the migration
- **Strict Mode**: Set both tolerances to 0.0 for strict verification

## Testing Considerations

### Unit Tests

**Test Suite**: `unit_SUITE.erl` - Comprehensive unit test coverage with 8 test groups

**Test Groups:**
1. **base64url_encoding** - URL-safe base64 encoding tests
2. **base64url_decoding** - URL-safe base64 decoding tests
3. **roundtrip_tests** - Round-trip encoding/decoding validation
4. **migration_id_tests** - Migration ID generation and encoding
5. **padding_tests** - Base64 padding handling
6. **compatibility_tests** - URL-safety and standard base64 comparison
7. **migration_checks** - Leader balance, disk usage, synchronization checks
8. **queue_naming** - Temporary queue name generation with timestamp-based uniqueness

### Integration Tests

**Test Suite**: 11 integration tests in `test/integration/`

**Tests:**
1. **EndToEndMigrationTest** - Happy path migration validation
2. **InterruptionTest** - Migration interruption handling, the status changes allowed afterwards, and that a monitoring user's refused `rollback_completed` leaves the status unchanged
3. **SkipUnsuitableTest** - Skip unsuitable queues feature (25 suitable + 5 unsuitable)
4. **SkipMultiIssueTest** - Skip unsuitable queues that each have two issues (10 suitable + 2 unsuitable, one suitable and both unsuitable queues named in `queue_names`)
5. **UnsynchronizedQueueTest** - The 400 for a queue with unsynchronized mirrors (1 queue with manual sync)
6. **MigrationScopeTest** - Non-mirrored, exclusive and unnamed queues do not block a migration or get skipped records; the `max_queues_for_migration` limit over HTTP, which its Makefile target sets on every node for the run
7. **BatchMigrationTest** - Batch migration with batch_size/batch_order (50 queues in 3 batches)
8. **EmptyQueueTest** - Empty queue migration (20 queues, 0 messages)
9. **AlreadyQuorumTest** - Idempotency validation (15 classic + 10 quorum)
10. **AllowMessageTtlTest** - Migration of queues with a queue-level message TTL using `allow_message_ttl`, and that a queue whose messages expire reports fewer `migrated_messages` than `total_messages`
11. **AuthorizationTest** - Which user tags (administrator, monitoring, management, none) can call each HTTP API endpoint, and that a refused start creates no migration and a refused interrupt does not stop a running one

**CI Integration:** All tests run automatically in GitHub Actions

**Bug Discovery:** Integration tests caught:
- Batch migration using wrong queue list
- Skipped queue count not updated for interrupted migrations

### Prerequisites Testing
- Verify cluster health checks work correctly
- Test connection detection and blocking
- Validate queue eligibility filtering

### Migration Process Testing
- Empty queues (metadata-only migration)
- Various message volumes and sizes
- Complex binding patterns
- Mixed queue configurations
- Concurrent background load

### Error Scenario Testing
- Network interruptions during migration
- Node failures mid-migration
- Disk space exhaustion
- Memory pressure conditions

### API Testing
- All HTTP endpoints and methods
- Progress monitoring accuracy
- Error response handling
- Migration ID encoding/decoding

## Performance Characteristics

### Migration Performance

Performance varies significantly based on:
- Queue message counts
- Message sizes
- Worker pool size (capped at scheduler count)
- Disk I/O capacity
- Network bandwidth

**Example Results:**
- **500 queues, 100 messages each, 2 workers**: about 3 to 4 minutes (194 to 228 seconds over three runs, 130 to 155 queues/minute), from the start to the migration's completion, snapshots included. Measured in December 2026 with 2.1.0 and a 2.2.0 release candidate, which took the same time, on a three-node cluster of m7g.large nodes (2 vCPUs each), with persistent messages of about 12 bytes
- **5000 queues, 10 messages each**: 2.5 hours (33 queues/minute), measured in January 2026 with an earlier version and not measured since

**Note:** Empty queues migrate much faster using the fast-path optimization.

### Tested Performance (m7g.large, 2 vCPUs)
- **500 queues, 100 messages each**, measured in January 2026 with an earlier version, which took 14-15 minutes with 2 workers where 2.1.0 and the 2.2.0 release candidate take 3 to 4 (above). These figures compare worker counts only:
  - 1 worker: 29 minutes
  - 2 workers: 14-15 minutes (2x speedup)
  - 4 workers: Failed (network saturation, timeouts, partitions)
- **Optimal configuration**: Worker count = scheduler count

### Scalability Features
- **Worker pool scaling**: Capped at scheduler count for stability
- **Progress batching**: Reduces database write frequency
- **Distributed processing**: Leverages all cluster nodes
- **Configurable timeouts**: Adjustable for different environments
- **Configurable prefetch**: Shovel prefetch count tunable for different message sizes

### Resource Limits
- **Worker pool**: Never exceeds scheduler count (prevents cluster instability)
- **Disk space**: Total vhost size × configurable peak multiplier (default 2.0x) plus 500MiB minimum buffer

## Critical Behavioral Changes

### Queue Argument Differences
1. **Unsuitable Arguments**: Queues with `x-overflow: reject-publish-dlx` are marked unsuitable and skipped (use `skip_unsuitable_queues` mode)
2. **Priority Queues**: `x-max-priority` removed (quorum queues use high/low priority)
3. **Lazy Mode**: `x-queue-mode` removed (quorum queues handle memory management differently)
4. **Classic-Specific**: `x-queue-master-locator` and `x-queue-version` removed

### Application Impact
- Queues declared with `x-overflow=reject-publish-dlx` must be deleted and declared again without it before migration, or skipped; a policy cannot clear `unsuitable_overflow`
- Priority queue usage patterns may need adjustment
- Memory usage patterns will change with quorum queues

## Monitoring and Observability

### Log Messages
- Migration start/completion with duration
- Per-queue migration progress
- Error conditions with detailed stack traces
- Timeout warnings and retry attempts

### Metrics Available
- Total/completed queue counts
- Message migration progress
- Migration duration
- Error rates and types

### Status Endpoints
- Real-time progress percentages
- Historical migration data
- Per-queue detailed status
- Error details for failed queues

## Integration Points

### Web UI Components
- **JavaScript Assets**: `queue-migration.js`
- **Management Plugin Integration**: Extends RabbitMQ management interface with new navigation items
- **Template System**: Uses RabbitMQ management plugin template system for UI rendering
- **Migration Options**: `rqm_migration_options()` builds one request body for both the compatibility check and the start, so they agree. Skip Unsuitable Queues, Allow Message TTL and Mode are shown to every user. Tolerance, batch size and order, and Set Default Queue Type are shown to administrators only. Every option is saved to `localStorage` and restored after each re-render, so a new option needs both, except Mode, which is kept in `rqm_migration_mode` for the page's lifetime only, so that a page load always starts at Safe (#561); choosing Unsafe shows a warning, and starting asks for confirmation.
- **Real-time Updates**: Web interface for monitoring migration progress with auto-refresh
- **Navigation Integration**: Adds "Queue Migration" to Admin menu
- **Status Formatting**: Custom formatters for migration status, progress bars, and queue resources

### RabbitMQ Core
- **Queue Type System**: Uses pluggable queue type architecture
- **Binding Management**: Preserves all queue bindings during migration
- **Policy System**: Integrates with HA policy framework
- **Management Plugin**: Extends management API and UI

### External Dependencies
- **Mnesia**: For persistent state storage
- **Worker Pool**: For parallel processing
- **Global**: For distributed locking
- **ERPC**: For cluster communication
- **RabbitMQ AWS Plugin**: For EBS snapshot operations and AWS integration

### Build System
- **Build Tool**: Erlang.mk with RabbitMQ plugin framework
- **Dependencies**: `rabbit_common`, `rabbit`, `rabbitmq_management`, `rabbitmq_aws`
- **Test Dependencies**: `rabbitmq_ct_helpers`, `rabbitmq_ct_client_helpers`
- **Compilation**: Automatic .beam file generation in ebin/ directory
- **Plugin Structure**: Standard RabbitMQ plugin layout with priv/www/ for web assets
- **Project Configuration**: Makefile with proper broker version requirements and plugin metadata

## EBS Snapshot Integration

### Snapshot Modes
- **tar**: Creates tar.gz archives in `/tmp/rabbitmq_migration_snapshots/` for development/testing
- **ebs**: Creates real EBS snapshots using AWS EC2 API for production use

### EBS Snapshot Process
1. **Volume Discovery**: Automatically discovers EBS volumes attached to the instance
2. **Volume Filtering**: Identifies volumes mounted at the configured device path (default: `/dev/sdh`)
3. **Snapshot Creation**: Creates snapshots for all discovered RabbitMQ data volumes
4. **Metadata Storage**: Stores snapshot IDs and metadata for potential rollback use
5. **Error Handling**: Comprehensive error handling with fallback to tar mode if EBS fails
6. **Concurrent Snapshot Detection**: Validates no snapshots in progress before starting migration

### AWS Configuration Requirements
- **Credentials**: AWS credentials via environment variables, config files, or EC2 instance roles
- **Region**: AWS region configuration (defaults to us-east-1, should match peer discovery)
- **Permissions**: EC2 permissions for `ec2:DescribeVolumes`, `ec2:CreateSnapshot`, `ec2:DescribeSnapshots`, `ec2:DeleteSnapshot`, and `ec2:CreateTags` (required since 2.0.0, because `CreateSnapshot` tags the snapshot it creates). The plugin does not call `ec2:DescribeInstances`.
- **Volume Setup**: RabbitMQ data directory must be on EBS volume at configured device path

### Snapshot Timing
- **When**: Created during pre-migration preparation phase, after quiescing nodes
- **Purpose**: Provides point-in-time backup before migration starts
- **Usage**: Can be used for manual rollback if migration fails catastrophically
- **Validation**: Pre-migration check ensures no concurrent snapshots in progress

### Testing and Recovery Tools
- **Snapshot Restore Script**: `priv/tools/restore_snapshot_test.sh` - Bash script for testing snapshot recovery
- **Script Features**: Validates arguments, confirms destructive operations, supports force mode
- **Usage**: Restores tar-based snapshots to test data directory for migration testing
- **Safety**: Includes confirmation prompts and comprehensive error handling

## Recent Improvements (January 2026)

### Skip Unsuitable Queues Feature
- **Skip Mode**: `skip_unsuitable_queues` parameter allows migration to proceed by skipping problematic queues
- **Skip Reasons**: Tracks why queues were skipped. Validation produces seven reasons via `#unsuitable_queue{reason = ...}` (`unsynchronized`, `unsuitable_overflow`, `queue_expires`, `message_ttl`, `quorum_length_limit` (#427, computed from the policy and operator policy `rabbit_policy:set/1` gives a would-be quorum queue, for both the final and the `tmp_` name), `over_quorum_length_limit` (#436, a queue holding more messages or bytes than that quorum queue's limit; checked again after preparation, where it, or a queue with a limit that does not answer, fails the migration before any queue work; at validation, a queue that times out is handed to the disk check through `migration_opts.timed_out_queues` so it is asked once) and `name_too_long`); an eighth, `interrupted`, is recorded for queues from a previously interrupted migration, and a ninth, `migration_failed`, for the queues a failed migration did no work on. Both are recorded by the queue's worker, when it or its child finds the migration stopped, or by its node's dispatch for a queue it never handed to a worker because the coordinator stopped its gatherer (`rqm_db:skip_unstarted_queue/3`, #542); when the migration ends `interrupted`, the coordinator marks skipped any interrupted queue not yet recorded: a record left pending or in progress keeps its counts, arguments and bindings, a queue without one gets a new one, and every other record is left as it is (#553)
- **Integration Tests**: SkipUnsuitableTest validates feature works correctly

### Batch Migration Feature
- **Batch Size**: `batch_size` parameter limits number of queues per migration
- **Batch Order**: `batch_order` parameter controls selection order (smallest_first, largest_first)
- **Per-node split**: `rqm_allocation:compute_node_allocations/2` splits the batch evenly across the nodes, but never gives a node more than the eligible queues it leads; the spare goes to nodes that lead more. A run therefore moves `min(eligible, batch_size)` queues (#185). If that split would leave the leaders too uneven for the next start's leader balance check (which also counts skipped queues), queues are moved one at a time from the lightest node's share to the heaviest node that can give one, until it passes or no move helps; a node the run would leave leading none is taken from only when no other move helps (#188). If no move helps, the nodes leading the fewest queues, all of which the run can take, are drained, since the check ignores a node leading none; if that does not pass either, the even split is kept and a warning is logged (#217). Each node then picks its share in `batch_order` among the queues it leads.
- **Integration Tests**: BatchMigrationTest validates feature works correctly
- **Bug Fix**: Fixed batch migration using wrong queue list (EligibleQueues2 vs EligibleQueues3)

### Queue Naming Improvements
- **Unique Prefixes**: Temporary queues use `tmp_<timestamp>_<original_name>` format
- **Collision Prevention**: Timestamp from migration ID ensures uniqueness
- **Module**: `rqm_queue_naming` with comprehensive unit tests

### Integration Test Suite
- **6 Tests**: EndToEnd, Interruption, SkipUnsuitable, BatchMigration, EmptyQueue, AlreadyQuorum
- **CI Integration**: All tests run automatically in GitHub Actions
- **Bug Discovery**: Tests caught batch migration bug and skipped queue count bug

### Documentation Improvements
- **Comprehensive Guides**: Migration Guide, Snapshots Guide, API Examples, Troubleshooting Guide
- **Accuracy**: All documentation verified against actual code and API responses
- **Organization**: Detailed content moved to docs/ directory, README streamlined

### Validation Enhancements
- **Concurrent Snapshot Check**: Prevents migration when EBS snapshots are in progress
- **Complete Validation Chain**: All checks properly integrated

### Error Handling Improvements
- **Shovel Creation Retry**: Retries up to 10 times on exceptions (handles transient `noproc` errors)
- **Shovel Cleanup Safety**: Uses `case catch` to handle badmatch and other cleanup exceptions gracefully
- **Reduced Log Verbosity**: Per-queue messages moved to DEBUG level

This codebase represents a production-ready solution for RabbitMQ queue migration with comprehensive safety features, detailed progress tracking, robust error handling, and extensive testing infrastructure.
