# RabbitMQ Queue Migration Plugin - HTTP API Reference

Complete reference for the Queue Migration Plugin HTTP API endpoints.

## Base URL

All endpoints are prefixed with `/api/queue-migration/` and require authentication; see [Authentication](#authentication) for the user tag each one needs.

**Example:**
```
http://localhost:15672/api/queue-migration/status
```

## Authentication

All endpoints require RabbitMQ user authentication. Use HTTP Basic Auth with management plugin credentials.

Reading migration state and running the compatibility check need a user with the `monitoring` tag. Starting, interrupting or changing a migration needs the `administrator` tag. A user without the required tag gets `401` with reason `Not administrator user` or `Not monitor user`, or `Not management user` if it has no management tags at all.

| Endpoint | Method | Required tag |
|----------|--------|--------------|
| `/api/queue-migration/status` | GET | `monitoring` |
| `/api/queue-migration/status/:migration_id` | GET | `monitoring` |
| `/api/queue-migration/rollback-pending` | GET | `monitoring` |
| `/api/queue-migration/check/:vhost` | POST | `monitoring` |
| `/api/queue-migration/check-all-vhosts` | POST | `monitoring` |
| `/api/queue-migration/start` | POST | `administrator` |
| `/api/queue-migration/start/:vhost` | POST | `administrator` |
| `/api/queue-migration/interrupt/:migration_id` | POST | `administrator` |
| `/api/queue-migration/status/:migration_id` | POST | `administrator` |

`POST /api/queue-migration/status/:migration_id` ends a failed migration's pending rollback. It accepts two bodies; any other status gets `400`:

- `{"status": "rollback_completed"}` marks a migration as rolled back, for automation that restores a broker from its pre-migration snapshots.
- `{"status": "rollback_skipped"}` marks a `rollback_pending` migration, or one left `in_progress` or `interrupted` because its coordinator stopped, or one an earlier plugin version left unfinished and this version marked `failed`, as resolved without a restore: the cluster is kept as the migration left it. Restoring from that migration's snapshots afterwards would undo any later migration. A `failed` migration started with `"mode": "unsafe"` can be marked `rollback_skipped` too; it took no snapshots, so `rollback_completed` is refused for it with `409 Conflict`.

While any migration is `rollback_pending`, no other migration can start (see [Rollback Pending](#error-handling)), so one of the two must be set first. A migration can be marked only while no migration is running, that is, while `GET /api/queue-migration/status` reports `not_running`. For `rollback_completed`:

- A migration that is `rollback_pending` becomes `rollback_completed`, and the response is `200` with `"updated": true`. So does one that is `in_progress` or `interrupted`: the snapshots are taken after the migration's record is written, so a cluster restored from them has that record as it was then, usually `in_progress`.
- A migration that is already `rollback_completed` is left unchanged, and the response is `200` with `"updated": false`, so automation can safely repeat the request.
- A migration that is `completed` or `failed` is left unchanged, and the response is `409 Conflict`, except a `failed` one that the [one-time fix of records left by an earlier version](MIGRATION_GUIDE.md#one-time-fix-of-records-left-by-an-earlier-version) marked failed, which becomes `rollback_completed` (`200`, `"updated": true`). The status detail (`GET /api/queue-migration/status/:migration_id`) shows such a migration with `"failed_by_earlier_version_fix": true`.
- While a migration is running, the migration is left unchanged and the response is `409 Conflict`. A failed migration shows `rollback_pending` before it has finished, and it would overwrite the mark when it does, so wait for `not_running` and repeat the request.

```json
{
  "error": "conflict",
  "reason": "The migration is completed. Only a migration that is rollback_pending, or one left in_progress or interrupted by a snapshot restore, or one an earlier plugin version left unfinished and this version marked failed, can be marked rollback_completed.",
  "migration_id": "g2gCbgYAALIy8poBdwxyYWJiaXRAbm9kZTE",
  "status": "completed"
}
```

For tooling that runs on a cluster node, `rqm:mark_rollback_completed/1` does the same as `{"status": "rollback_completed"}`, through `rabbitmqctl eval`. Use it after the cluster has been restored from the migration's snapshots. The plugin on that node must report `ready` (`rabbitmqctl eval 'rqm_init_state:status().'`); otherwise the call changes nothing and returns `{error,{plugin_not_ready,Status}}`. If it reports `failed`, or the status call fails with `noproc` because the plugin failed to start, see [Plugin Initialization](TROUBLESHOOTING.md#plugin-initialization). It takes the migration's `id` exactly as this API and `rqm:get_rollback_pending_migration_json/0` return it, and applies the same rules:

```bash
rabbitmqctl eval 'rqm:mark_rollback_completed(<<"g2gCbgYAALIy8poBdwxyYWJiaXRAbm9kZTE">>).'
```

| Result | Meaning |
|--------|---------|
| `{ok,changed}` | The migration was `rollback_pending`, `in_progress` or `interrupted`, and is now `rollback_completed` (`"updated": true`) |
| `{ok,unchanged}` | The migration was already `rollback_completed` (`"updated": false`), so a repeat is safe |
| `{error,{conflict,Status}}` | The migration is left unchanged: its status, for example `completed`, does not allow the change, or a migration is running (`409 Conflict`). `Status` is its current status |
| `{error,not_found}` | No migration has this id (`404`) |
| `{error,invalid_migration_id}` | The id is not a migration id |
| `{error,{plugin_not_ready,Status}}` | Nothing was changed: the plugin on this node is `initializing`, `failed`, or `unavailable` (not running), and its tables may not be loaded (`503`) |

When tooling makes this call:

- **Keep the migration id from before the restore.** The restored record reads `in_progress`, as it did when the snapshots were taken, so `rqm:get_rollback_pending_migration_json/0` returns `{error,not_found}` afterwards.
- **Wait for the node with a bound.** Without `--timeout`, `rabbitmqctl await_startup` waits indefinitely. Give it one, in seconds, and then check that the plugin reports `ready`.
- **Pass the id as an argument.** `rabbitmqctl eval` binds the arguments after the expression to `_1`, `_2` and so on, as binaries. A shell variable inside the single-quoted expression is sent literally.
- **Check the printed result.** `rabbitmqctl eval` exits 0 whatever the function returns, `{error,_}` included.

```bash
declare -r migration_id='g2gCbgYAALIy8poBdwxyYWJiaXRAbm9kZTE'
rabbitmqctl await_startup --timeout 300
rabbitmqctl eval 'rqm_init_state:status().'
rabbitmqctl eval 'rqm:mark_rollback_completed(_1).' "$migration_id"
```

`rollback_skipped` follows the same rules: a migration that is `rollback_pending`, `in_progress` or `interrupted`, or `failed` by the one-time fix, can be marked, and any other status, apart from a repeat, gets `409 Conflict`. A migration that is `in_progress`, or `interrupted` without a completion time, while no migration is running did not finish, for example because its coordinating node was restarted, and no other migration can start until it is marked. Its other nodes may still be migrating the queues they were given; see Coordinator Stopped in the troubleshooting guide for what to do after marking it. While a cluster node is down or partitioned, such a migration's coordinator may still be running on the other side, so it can't be marked `rollback_skipped` and the response is `409 Conflict`.

**Example:**
```bash
curl -u guest:guest http://localhost:15672/api/queue-migration/status
```

## URL Encoding

Virtual host names and migration IDs must be URL-encoded when used in URL paths. This includes:

- `/` → `%2F`
- `&` → `%26`
- `#` → `%23`
- Unicode characters (e.g., `ü` → `%C3%BC`, `日本語` → `%E6%97%A5%E6%9C%AC%E8%AA%9E`)

**Examples:**
```bash
# Vhost "/" (default)
curl -u guest:guest http://localhost:15672/api/queue-migration/start/%2F

# Vhost "/test&foo"
curl -u guest:guest http://localhost:15672/api/queue-migration/start/%2Ftest%26foo

# Vhost "/test/über&co" (with unicode)
curl -u guest:guest http://localhost:15672/api/queue-migration/start/%2Ftest%2F%C3%BCber%26co

# Vhost "/test/日本語&queue" (with CJK characters)
curl -u guest:guest -X POST http://localhost:15672/api/queue-migration/check/%2Ftest%2F%E6%97%A5%E6%9C%AC%E8%AA%9E%26queue
```

### Names that are not valid UTF-8

A queue or virtual host name can hold bytes that are not valid UTF-8 when it was created through the management HTTP API, which takes names from percent-decoded URL path segments: for example `PUT /api/vhosts/caf%E9` creates a vhost whose name is the bytes `caf` followed by `0xE9`. AMQP 0-9-1 clients cannot create such names. JSON cannot carry them, so the plugin reads such a name as Latin-1 in its responses: queue and vhost names in status, `/check` and the all-vhosts check, and queue names in the start endpoint's `400` for unsynchronized queues. Each byte becomes one character, so the byte `0xE9` is shown as `é`.

A converted name cannot be sent back. It is valid UTF-8 once converted, so a converted vhost name in a `/start` or `/check` URL, a converted queue name in `queue_names`, or one passed to `rabbitmqctl sync_queue`, names a different vhost or queue, or none: a queue named with the single byte `0xE9` and one named `é` in UTF-8 (`0xC3 0xA9`) both appear as `é`. The response does not mark which names were converted, and a link built from a converted name, such as the management UI's queue link, opens the UTF-8 queue. The single-vhost routes refuse a vhost name in the URL that is not valid UTF-8, so a vhost with such a name can only be checked with the all-vhosts check, and not migrated.

---

## Plugin Initialization States

The plugin sets up its Mnesia tables asynchronously when the broker starts, and from 2.2.0 then runs the [one-time fix of records left by an earlier version](MIGRATION_GUIDE.md#one-time-fix-of-records-left-by-an-earlier-version). Until both complete, every endpoint listed below returns `503 Service Unavailable` with a JSON body identifying the plugin's init state. Callers must be prepared to handle 503 from any endpoint, including the status endpoints, until the plugin reports `ready`.

### `503` body while the plugin is initialising

```json
{
  "status": "initializing",
  "version": "1.2.1",
  "attempts": 3,
  "max_attempts": 10,
  "started_at": "2026-06-05T17:55:00Z"
}
```

The plugin is still attempting to set up its tables, or to run the one-time fix. The retry budget is 10 attempts. An attempt that waits for the plugin's tables waits up to `mnesia_table_loading_retry_timeout` (30 seconds by default), and the next attempt starts 30 seconds after one fails, so the plugin can stay `initializing` for about 10 minutes before it reports `failed`. Subsequent requests may succeed once the plugin transitions to `ready`. Callers can poll any endpoint until they receive a 2xx response.

### `503` body when the plugin failed to initialise

```json
{
  "status": "failed",
  "version": "1.2.1",
  "attempts": 10,
  "max_attempts": 10,
  "started_at": "2026-06-05T17:55:00Z",
  "failed_at": "2026-06-05T18:00:00Z",
  "error": "Table setup failed; the broker log has the last error, in an 'rqm: schema setup failed after 10 attempts' entry"
}
```

The plugin exhausted its retry budget. The body is sent before the caller is authorised, so `error` points to the broker log, which has the last setup error, rather than carrying it. The plugin's HTTP API will continue to return 503 until an operator runs `rabbitmq-plugins disable rabbitmq_queue_migration` followed by `rabbitmq-plugins enable rabbitmq_queue_migration` on each broker node.

The same `failed` body, with `attempts` and `max_attempts` both 1, is returned when the plugin failed to start at all during broker boot, for example because its supervisor could not start; `error` then points to the broker log, which has the reason (the body is sent before the caller is authorised, so it does not carry the reason itself). The broker keeps running without the plugin, and the broker log has an `[error] rqm: the plugin failed to start and is unavailable` entry after the error that caused it. On that node, `rabbitmqctl eval 'rqm_init_state:status().'` fails with `noproc`. Fix the cause, then disable and enable the plugin on that node (or restart the node). If the plugin fails to start on `rabbitmq-plugins enable` on a running broker, the command fails with `could_not_start` instead, and the node keeps running.

### `503` body when the plugin did not report its state

```json
{
  "status": "unavailable",
  "version": "1.2.1",
  "reason": "The plugin did not report its initialization state in time"
}
```

The plugin did not answer within 5 seconds, usually because it is in the middle of a setup attempt. Retry the request.

---

## Endpoints

### Start Migration

Start migration for all eligible queues on a vhost.

**Endpoints:**
```
POST /api/queue-migration/start
POST /api/queue-migration/start/:vhost
```

**Parameters:**
- `:vhost` - Virtual host name (URL-encoded). **Must be specified in the URL path.**

> [!IMPORTANT]
> The vhost must be specified in the URL, not in the request body. The `/api/queue-migration/start` endpoint (without a vhost path parameter) defaults to the `/` vhost. To migrate a different vhost, you must use `/api/queue-migration/start/:vhost` with the vhost name URL-encoded in the path.

**Request Body (optional):**
```json
{
  "skip_unsuitable_queues": true,
  "tolerance": 10.0,
  "batch_size": 10,
  "batch_order": "smallest_first",
  "allow_message_ttl": false,
  "set_default_queue_type": "quorum",
  "mode": "safe"
}
```

**Request Body Fields:**
- `skip_unsuitable_queues` (optional, boolean) - When `true`, skip queues that fail validation checks instead of blocking the entire migration. Defaults to `false`.
- `tolerance` (optional, number) - Per-queue message count tolerance percentage (0.0-100.0), applied to both under- and over-delivery. When unset, the configured defaults apply. See [Message Loss and Verification](MESSAGE_LOSS_AND_VERIFICATION.md#the-tolerance-migration-option) for how tolerance works, the defaults, and when to set it.
- `batch_size` (optional, integer or `"all"`) - Number of queues to migrate in this batch. Use `0` or `"all"` to migrate all eligible queues. Defaults to `all`. Ignored if `queue_names` is specified.
- `batch_order` (optional, string) - Order to select queues for batching: `"smallest_first"` or `"largest_first"`. Defaults to `"smallest_first"`. The batch is split across the nodes by the queues each one leads, and each node applies the order to its own queues, so a batch is not necessarily the smallest (or largest) queues in the whole vhost. To keep queue leaders balanced for the next start, a batch can also be concentrated on fewer nodes, migrating every queue some nodes lead. The split counts skipped queues as queues their nodes still lead. A queue skipped for `queue_expires` can expire before the next start, which then counts fewer leaders on that node than the split planned for, and may be refused with `Queue leaders are not balanced`. Before starting each batch, run the [compatibility check](#check-compatibility) with that batch's request body: its `leader_balance` result is the balance a start would see at that moment. If it reports the leaders unbalanced, re-balance them first, as in [Migration Interrupted](TROUBLESHOOTING.md#migration-interrupted). Ignored if `queue_names` is specified.
- `queue_names` (optional, array of strings) - Specific queue names to migrate. When provided, only these queues are migrated. Takes precedence over `batch_size` and `batch_order`. Non-existent or ineligible queues are logged and skipped; if none of the specified queues are eligible, the request fails with `400`.
- `allow_message_ttl` (optional, boolean) - When `true`, queues that have a queue-level message TTL (the `x-message-ttl` queue argument or the `message-ttl` policy key) are allowed to migrate instead of being treated as unsuitable. Defaults to `false`. This forces `tolerance` to 100% for the entire run, disabling message-count verification for every queue; see [Message Loss and Verification](MESSAGE_LOSS_AND_VERIFICATION.md). The migrated quorum queue retains its `x-message-ttl` argument. Note that deleting the TTL policy to make a queue pass the compatibility check instead of using this option does **not** avoid the problem: the expiry already stamped onto buffered messages survives removal and still fails verification with `message_count_mismatch`. See [A removed queue-level TTL policy can leave expiring messages behind](MESSAGE_LOSS_AND_VERIFICATION.md#a-removed-queue-level-ttl-policy-can-leave-expiring-messages-behind).
- `set_default_queue_type` (optional, string) - When set to `"quorum"` or `"classic"`, the virtual host's default queue type is set to that value after the migration completes successfully. Any other value is rejected. When unset, the vhost default queue type is left unchanged. This is useful after migrating to quorum so that clients which declare queues without an explicit `x-queue-type` (relying on the vhost default) resolve to the migrated queue type instead of failing redeclaration. It overwrites any existing default queue type, and only affects newly declared or redeclared queues, not existing ones. Setting the default is best-effort: if it fails, the failure is logged but the migration is still reported as successful.
- `mode` (optional, string) - `"safe"` (the default) or `"unsafe"`. Any other value is rejected. A safe migration suspends the listeners, closes client connections, takes snapshots and verifies every queue's message counts. An unsafe migration keeps clients connected, takes no snapshots and verifies no counts, and **accepts message loss**: messages that clients publish to or consume from a queue while it migrates can be lost. Stop the publishers and consumers of the queues first to lose none. A queue that fails does not stop an unsafe migration, which then ends `failed` (never `rollback_pending`), and no other migration can start until it is marked `rollback_skipped` (see [Unsafe Migration Failed](#error-handling)). `tolerance` cannot be given with `"unsafe"`. See [Unsafe mode](MIGRATION_GUIDE.md#unsafe-mode).

**Request:**
```bash
# Default vhost (/)
curl -u guest:guest -X POST http://localhost:15672/api/queue-migration/start

# Specific vhost - vhost MUST be in the URL path, not the body
curl -u guest:guest -X POST http://localhost:15672/api/queue-migration/start/my-vhost

# Vhost with special characters (e.g., /production/app)
curl -u guest:guest -X POST http://localhost:15672/api/queue-migration/start/%2Fproduction%2Fapp

# Skip unsuitable queues
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"skip_unsuitable_queues": true}' \
  http://localhost:15672/api/queue-migration/start/%2F

# Migrate only 10 queues, smallest first
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"batch_size": 10, "batch_order": "smallest_first"}' \
  http://localhost:15672/api/queue-migration/start/%2Fmy-vhost

# Migrate all remaining queues (batch_size=0 means "all")
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"batch_size": 0}' \
  http://localhost:15672/api/queue-migration/start/%2Fmy-vhost

# Migrate specific queues by name
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"queue_names": ["queue1", "queue2", "queue3"]}' \
  http://localhost:15672/api/queue-migration/start/%2Fmy-vhost

# Migrate specific queues (queue_names takes precedence over batch_size)
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"queue_names": ["queue1", "queue2"], "batch_size": 10}' \
  http://localhost:15672/api/queue-migration/start/%2Fmy-vhost

# Allow message count tolerance for queues with per-message TTL
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"tolerance": 10.0}' \
  http://localhost:15672/api/queue-migration/start/%2F

# Allow queues with a queue-level message TTL to migrate (forces tolerance to 100%)
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"allow_message_ttl": true}' \
  http://localhost:15672/api/queue-migration/start/%2F

# Migrate with clients connected, accepting message loss
curl -u guest:guest -X POST -H "Content-Type: application/json" \
  -d '{"mode": "unsafe"}' \
  http://localhost:15672/api/queue-migration/start

# Set the vhost default queue type to quorum after a successful migration
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"set_default_queue_type": "quorum"}' \
  http://localhost:15672/api/queue-migration/start/%2F
```

> [!CAUTION]
> Do not pass `"vhost"` in the JSON body - it will be ignored. The vhost is always read from the URL path.

The body is optional. An empty body means the defaults. Any other body must be a JSON object containing only the fields above (and `vhost`, which is ignored); otherwise the request fails with `400` before any check runs. This includes invalid JSON, a body that is an array or scalar, and an unknown field such as a misspelled `queue_name`. Before 2.1.0, invalid JSON and a body that wasn't an object were treated as empty, and unknown fields were ignored, so a misspelled `queue_name` migrated every eligible queue in the vhost.

**Response (200 OK):**
```json
{
  "migration_id": "g2gCbgYAALIy8poBdwxyYWJiaXRAbm9kZTE",
  "status": "started"
}
```

**Response Fields:**
- `migration_id` - Base64url-encoded unique migration identifier. Use this ID to track the migration via the status endpoint.
- `status` - Request status (`started`)

> [!NOTE]
> The migration runs asynchronously. Use the returned `migration_id` with the `/api/queue-migration/status/:migration_id` endpoint to monitor progress.
>
> The checks run once, before this response. A start while another migration is running, or while another start is being checked, is refused with `400` (see [Migration Already Running](#error-handling)). A start holds the migration lock from before its checks until its migration holds it, so no other migration can run in between, and `GET /api/queue-migration/status` reports `in_progress` while a start is being checked. The disk space and memory checks wait at most 30 seconds for each node they ask, and the disk space check asks every queue at once, apart from those that did not answer the suitability check in time, and waits at most 35 seconds for them all; a queue that does not report its size in time, or that cannot be asked because its process or node is gone, refuses the start, naming the queue (up to 20 of each kind, with a count of the rest). A queue deleted since the queues were listed counts as empty. A migration keeps the migration lock until it has fully finished, which can be minutes after its status shows `interrupted` or `rollback_pending`, or after a failed preparation (below), and is a moment after any other final state, so wait for `GET /api/queue-migration/status` to report `not_running` before starting another. After a failed preparation, while any node is still preparing, the plugin keeps the lock and waits up to 10 minutes more for those nodes, then up to a minute to clean up; a node that finishes later deletes its own snapshot (see [SNAPSHOTS.md](SNAPSHOTS.md)). If the migration cannot take the lock after all, which needs a node to join the cluster during the checks, the returned id is recorded as a `failed` migration with the error `Not started: another migration is in progress`. If that id already has a record, the start is refused with `400` instead.

**Error Responses:**

**400 Bad Request** - Validation failed or invalid parameters:

Invalid option value (any request body option that is present but has an invalid value is rejected; the option is not silently ignored):
```json
{
  "error": "bad_request",
  "reason": "Invalid value for option 'allow_message_ttl': must be a boolean"
}
```

Unknown option:
```json
{
  "error": "bad_request",
  "reason": "Unknown option(s): queue_name. Valid options: skip_unsuitable_queues, batch_size, batch_order, queue_names, tolerance, allow_message_ttl, set_default_queue_type, mode"
}
```

A body that isn't valid JSON gets the reason `Request body is not valid JSON`, and one that isn't a JSON object gets `Request body must be a JSON object`.

Shovel plugin not enabled:
```json
{
  "error": "bad_request",
  "reason": "rabbitmq_shovel plugin must be enabled for migration. Enable the plugin with: rabbitmq-plugins enable rabbitmq_shovel"
}
```

Unsuitable queues found (when skip mode not enabled):
```json
{
  "error": "bad_request",
  "reason": "Found 5 unsuitable queue(s). Run the compatibility check to see each queue's reasons, or start with skip_unsuitable_queues to skip them.",
  "problematic_queue_count": 5
}
```

Unsynchronized mirrors (when skip mode not enabled):
```json
{
  "error": "bad_request",
  "reason": "1 queue(s) have mirrors that are not synchronized. Wait for them to synchronize, synchronize them with 'rabbitmqctl sync_queue', or start with skip_unsuitable_queues to skip them.",
  "unsynchronized_queues": ["queue1"]
}
```

More queues than `max_queues_for_migration` (use `batch_size` or `queue_names`):
```json
{
  "error": "bad_request",
  "reason": "This migration would move 12000 queues, more than the limit of 10000 (max_queues_for_migration). Use batch_size or queue_names to migrate fewer queues per run.",
  "queue_count": 12000,
  "max_queues": 10000
}
```

Insufficient disk space:
```json
{
  "error": "bad_request",
  "reason": "Insufficient disk space for migration. Required: 5000MB, Available: 2000MB. Free up disk space before migration.",
  "required_free_mb": 5000,
  "available_for_migration_mb": 2000
}
```

Queue leaders imbalanced:
```json
{
  "error": "bad_request",
  "reason": "Queue leaders are not balanced across 3 cluster nodes (min: 10 queues, max: 40 queues per node, ratio: 4.00, threshold: 1.60). Rebalance queue leaders before migration to ensure optimal performance."
}
```

---

### Get Migration Status

Get overall migration status and list of all migrations.

**Endpoint:**
```
GET /api/queue-migration/status
```

**Request:**
```bash
curl -u guest:guest http://localhost:15672/api/queue-migration/status
```

**Response (200 OK):**
```json
{
  "status": "in_progress",
  "version": "1.2.1",
  "migrations": [
    {
      "id": "g2gCbgYAALIy8poBdwxyYWJiaXRAbm9kZTE",
      "display_id": "/ (2025-12-21 10:30:00) on rabbit@node1",
      "vhost": "/",
      "started_at": "2025-12-21 10:30:00",
      "completed_at": null,
      "total_queues": 10,
      "completed_queues": 5,
      "skipped_queues": 0,
      "progress_percentage": 50,
      "status": "in_progress",
      "skip_unsuitable_queues": false,
      "tolerance": 10.0,
      "error": null,
      "orphaned": false
    },
    {
      "id": "...",
      "display_id": "/ (2025-12-20 15:00:00) on rabbit@node1",
      "vhost": "/",
      "started_at": "2025-12-20 15:00:00",
      "completed_at": "2025-12-20 15:05:30",
      "total_queues": 20,
      "completed_queues": 20,
      "skipped_queues": 0,
      "progress_percentage": 100,
      "status": "completed",
      "skip_unsuitable_queues": false,
      "tolerance": null,
      "error": null,
      "orphaned": false
    }
  ]
}
```

**Response Fields:**
- `status` - Overall system status:
  - `not_running` - No active migration
  - `in_progress` - A migration is running, or a start is being checked

  The migration lock is tried with a start's retries, so a hold that ends within them is not counted, and this field agrees with `/check`'s `migration_not_running` check. While a migration is running, the request takes up to about 2 seconds to answer `in_progress`.
- `version` - The plugin's deployed version. For a tagged release this matches the release tag (e.g. `1.2.1`); untagged/dirty builds carry a commit/`+dirty` suffix.
- `migrations` - Array of migration records (most recent first)

**Migration Record Fields:**
- `id` - Base64url-encoded migration identifier
- `display_id` - Human-readable identifier with vhost, timestamp, and node
- `vhost` - Virtual host
- `started_at` - Start timestamp (YYYY-MM-DD HH:MM:SS format, UTC)
- `completed_at` - Completion timestamp (null if in progress)
- `total_queues` - Total queues to migrate
- `completed_queues` - Queues completed so far
- `skipped_queues` - Queues skipped
- `progress_percentage` - Progress (0-100)
- `status` - Migration status:
  - `pending` - Not started yet
  - `in_progress` - Currently migrating
  - `completed` - Successfully completed
  - `failed` - Migration failed
  - `interrupted` - Migration was interrupted
  - `rollback_pending` - Requires rollback. No other migration can start until it is marked `rollback_completed` or `rollback_skipped`
  - `rollback_completed` - Rollback completed
  - `rollback_skipped` - An administrator chose not to roll back, keeping the cluster as the migration left it
- `skip_unsuitable_queues` - Whether skip mode was enabled
- `tolerance` - Message count tolerance percentage (null if not set). A migration started with `allow_message_ttl: true` reports `tolerance` as `100.0`, since that option forces the tolerance. The `allow_message_ttl` option itself is not persisted and is not reported in status.
- `error` - Error details (null if no error)
- `mode` - `"safe"` or `"unsafe"`, the migration's `mode` option
- `orphaned` - As in [Get Detailed Migration Status](#get-detailed-migration-status): `true` when the migration's coordinator stopped, so it will not finish. The management UI shows such a migration as **Coordinator Stopped**

---

### Get Detailed Migration Status

Get detailed status for a specific migration including per-queue information.

**Endpoint:**
```
GET /api/queue-migration/status/:migration_id
```

**Parameters:**
- `:migration_id` - Base64url-encoded migration identifier (URL-encoded)

**Request:**
```bash
curl -u guest:guest \
  http://localhost:15672/api/queue-migration/status/g2gCbgYAALIy8poBdwxyYWJiaXRAbm9kZTE
```

**Response (200 OK):**
```json
{
  "migration": {
    "id": "g2gCbgYAALIy8poBdwxyYWJiaXRAbm9kZTE",
    "display_id": "/ (2025-12-21 10:30:00) on rabbit@node1",
    "vhost": "/",
    "started_at": "2025-12-21 10:30:00",
    "completed_at": null,
    "total_queues": 10,
    "completed_queues": 5,
    "skipped_queues": 0,
    "progress_percentage": 50,
    "status": "in_progress",
    "skip_unsuitable_queues": false,
    "tolerance": 10.0,
    "error": null,
    "snapshots": []
  },
  "queues": [
    {
      "resource": {
        "name": "my-queue",
        "vhost": "/"
      },
      "status": "completed",
      "started_at": "2025-12-21 10:30:05",
      "completed_at": "2025-12-21 10:30:15",
      "total_messages": 1000,
      "migrated_messages": 1000,
      "progress_percentage": 100,
      "error": null
    },
    {
      "resource": {
        "name": "another-queue",
        "vhost": "/"
      },
      "status": "in_progress",
      "started_at": "2025-12-21 10:30:20",
      "completed_at": null,
      "total_messages": 5000,
      "migrated_messages": 2500,
      "progress_percentage": 50,
      "error": null
    }
  ]
}
```

**Response Fields:**
- `migration` - Migration record (same as status list), with:
  - `orphaned` - `true` when the migration is `in_progress`, or `interrupted` without `completed_at`, while no migration is running and every cluster node is up and connected: its coordinator stopped, and it will not finish (see Coordinator Stopped in the troubleshooting guide). `false` otherwise, including while a node is down or partitioned
  - `snapshots` - The snapshots the migration's preparation took, recorded when its queue work starts, and listed as in [Get Rollback Pending Migration](#get-rollback-pending-migration). After a migration that ends `completed`, or `interrupted` with `completed_at` set, they are deleted unless `cleanup_snapshots_on_success` is `false`, but are still listed. A preparation that fails, or loses its coordinator, lists only the snapshots it kept, with `kept_after_preparation` (see [SNAPSHOTS.md](SNAPSHOTS.md))
- `queues` - Array of per-queue status records

**Queue Status Fields:**
- `resource` - Queue resource object:
  - `name` - Queue name
  - `vhost` - Virtual host
- `status` - Queue migration status:
  - `pending` - Not started yet
  - `in_progress` - Currently migrating
  - `completed` - Successfully migrated
  - `failed` - Migration failed
  - `skipped` - Skipped due to validation issues (when `skip_unsuitable_queues` is enabled), or not started before an interrupt (reason `interrupted`) or before the migration failed (reason `migration_failed`)
  - `rollback_completed` - Rollback completed
- `started_at` - Queue migration start timestamp
- `completed_at` - Queue migration completion timestamp (null if in progress)
- `total_messages` - Total messages in queue at start
- `migrated_messages` - Messages migrated so far. For a completed queue, the number verification counted in the quorum queue, which can be lower than `total_messages` when messages expired within `tolerance`
- `progress_percentage` - Queue progress (0-100)
- `error` - Error details (if status is `failed`) or the first skip reason (if status is `skipped`)
- `skip_reasons` - Every skip reason (only if status is `skipped`)

**Error Response (404 Not Found):**

Returned when the migration ID is invalid (cannot be decoded) or the migration does not exist.

```json
{
  "error": "Migration not found"
}
```

---

### Interrupt Migration

Interrupt a running migration. In-flight queue migrations finish; if they all succeed, the remaining queues are skipped.

**Endpoint:**
```
POST /api/queue-migration/interrupt/:migration_id
```

**Parameters:**
- `:migration_id` - Migration ID (URL-encoded)

**Request:**
```bash
curl -u guest:guest -X POST \
  http://localhost:15672/api/queue-migration/interrupt/g2gCbgYAALIy8poBdwxyYWJiaXRAbm9kZTE
```

**Success Response (200 OK):**
```json
{
  "interrupted": true,
  "migration_id": "g2gCbgYAALIy8poBdwxyYWJiaXRAbm9kZTE"
}
```

**Behavior:**
- Sets migration status to `interrupted`. Only an `in_progress` migration can be interrupted; interrupting one that is already `interrupted` changes nothing and returns `200`
- Workers check status before processing each queue
- Queues already being migrated finish; they can still fail
- If they all succeed, remaining queues are marked with status `skipped` (reason `interrupted`) and the migration completes with status `interrupted` and a partial queue count
- If every remaining queue was already being migrated and they all succeed, nothing is skipped and the migration ends `completed`
- In both of those cases, post-migration restore runs normally (listeners resumed, and snapshots cleaned up if `cleanup_snapshots_on_success` is `true`, the default)
- If a queue that was already being migrated fails, the migration ends `rollback_pending`, and the queues that had not started are marked `skipped` too: with reason `interrupted` if the interrupt reached them before the failure, and `migration_failed` if it came after. Listeners are resumed and the snapshots are kept

**Error Response (404 Not Found):**

Returned when the migration ID is invalid or the migration does not exist.

```json
{
  "error": "Migration not found"
}
```

**Error Response (409 Conflict):**

Returned when the migration is neither `in_progress` nor `interrupted`, for example because it completed or became `rollback_pending` before the request arrived. The migration is left unchanged.

```json
{
  "error": "conflict",
  "reason": "The migration is completed. Only a migration that is in_progress can be interrupted.",
  "migration_id": "g2gCbgYAALIy8poBdwxyYWJiaXRAbm9kZTE",
  "status": "completed"
}
```

---

### Check Compatibility

Check if queues are eligible for migration and validate system readiness.

**Endpoints:**
```
POST /api/queue-migration/check/:vhost
POST /api/queue-migration/check-all-vhosts
```

**Parameters:**
- `:vhost` - Virtual host name (URL-encoded). **Must be specified in the URL path.** `all` checks all vhosts, unless a vhost is named `all`.

To check every vhost, use `POST /api/queue-migration/check-all-vhosts`, a separate route with no `:vhost`.

> [!IMPORTANT]
> Unlike the start endpoint, `/check/:vhost` has no default vhost. Name the vhost in the URL path, or use `/check-all-vhosts`.

**Request Body (optional):**
```json
{
  "skip_unsuitable_queues": true,
  "allow_message_ttl": false
}
```

**Request Body Fields:**

The check endpoint accepts the **same** request body options as the start endpoints (`skip_unsuitable_queues`, `tolerance`, `batch_size`, `batch_order`, `queue_names`, `allow_message_ttl`, `set_default_queue_type`, `mode`) and validates them the same way (an invalid option value, an unknown option, or a body that isn't a JSON object returns `400`, see below). This is deliberate: a compatibility check passes or fails exactly as the actual migration would for the same options. Note that `set_default_queue_type` has no effect on a check, since a check does not modify the vhost. The options most relevant to a check are:

- `skip_unsuitable_queues` (optional, boolean) - When `true`, unsuitable queues are shown as informational and don't affect overall readiness. Defaults to `false`.
- `allow_message_ttl` (optional, boolean) - When `true`, queues with a queue-level message TTL are reported as suitable rather than unsuitable, matching how a migration started with the same option would treat them. Defaults to `false`.
- `queue_names` (optional, array) - Check only the named queues, as a start with the same option would migrate only those.
- `batch_size` (optional) - Counted against `max_queues_for_migration` in the `queue_count` check, as for a start.

The check runs the same checks as a start, over the same queues: durable, non-exclusive classic queues with an HA policy, limited to `queue_names` when given. Other queues in the vhost are not listed. With skip mode, the disk space and queue count checks leave out the queues a start would skip.

**Request:**
```bash
# Check the default vhost (/)
curl -u guest:guest -X POST \
  http://localhost:15672/api/queue-migration/check/%2F

# Check a specific vhost (e.g., /production/app)
curl -u guest:guest -X POST \
  http://localhost:15672/api/queue-migration/check/%2Fproduction%2Fapp

# Check all vhosts
curl -u guest:guest -X POST \
  http://localhost:15672/api/queue-migration/check-all-vhosts

# With skip mode enabled
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"skip_unsuitable_queues": true}' \
  http://localhost:15672/api/queue-migration/check/%2F

# Check as a message-TTL-allowing migration would (queues with x-message-ttl reported suitable)
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"allow_message_ttl": true}' \
  http://localhost:15672/api/queue-migration/check/%2F
```

**Response (200 OK) - single vhost:**
```json
{
  "vhost": "/",
  "skip_unsuitable_queues": false,
  "overall_ready": true,
  "queue_checks": {
    "summary": {
      "total_queues": 10,
      "unsuitable_queues": 0,
      "compatibility_percentage": 100,
      "compatible_queues": 10
    },
    "results": []
  },
  "system_checks": {
    "all_passed": true,
    "checks": [
      {
        "check_type": "migration_not_running",
        "status": "passed",
        "message": "No migration is running"
      },
      {
        "check_type": "shovel_plugin",
        "status": "passed",
        "message": "rabbitmq_shovel plugin is enabled, and its shovel supervisor is running on every node"
      },
      {
        "check_type": "khepri_disabled",
        "status": "passed",
        "message": "Khepri is disabled"
      },
      {
        "check_type": "no_rollback_pending",
        "status": "passed",
        "message": "No earlier migration is waiting for a rollback"
      },
      {
        "check_type": "relaxed_checks_setting",
        "status": "passed",
        "message": "Relaxed checks setting is enabled"
      },
      {
        "check_type": "leader_balance",
        "status": "passed",
        "message": "Queue leaders are balanced across cluster nodes"
      },
      {
        "check_type": "queue_synchronization",
        "status": "passed",
        "message": "All mirrored classic queues are fully synchronized"
      },
      {
        "check_type": "queue_suitability",
        "status": "passed",
        "message": "All queues are suitable for migration"
      },
      {
        "check_type": "disk_space",
        "status": "passed",
        "message": "Sufficient disk space available for migration"
      },
      {
        "check_type": "active_alarms",
        "status": "passed",
        "message": "No active alarms"
      },
      {
        "check_type": "memory_usage",
        "status": "passed",
        "message": "Memory usage is within acceptable limits"
      },
      {
        "check_type": "plugin_ready_on_all_nodes",
        "status": "passed",
        "message": "The queue migration plugin is ready on every node"
      },
      {
        "check_type": "cluster_partitions",
        "status": "passed",
        "message": "All cluster nodes are running, with no partitions"
      },
      {
        "check_type": "queue_count",
        "status": "passed",
        "message": "There are queues to migrate, within the limit for one migration"
      },
      {
        "check_type": "snapshot_not_in_progress",
        "status": "passed",
        "message": "No EBS snapshots in progress"
      },
      {
        "check_type": "snapshot_permitted",
        "status": "passed",
        "message": "Snapshots are permitted on every node"
      }
    ]
  }
}
```

**Response Fields:**
- `vhost` - Virtual host being checked
- `skip_unsuitable_queues` - Whether skip mode was requested
- `overall_ready` - Boolean indicating if migration can proceed
- `queue_checks` - Queue-level validation results
  - `summary` - Aggregate queue statistics
  - `results` - Array of individual queue issues (empty when all compatible). Each queue's `issues` are the reasons a start would refuse or skip it: each issue's `type` is `unsynchronized`, `unsuitable_overflow`, `queue_expires`, `message_ttl`, `quorum_length_limit`, `over_quorum_length_limit` or `name_too_long`, and its `reason` explains it
- `system_checks` - System-level validation results
  - `all_passed` - Boolean indicating all system checks passed
  - `checks` - Array of individual check results. Each `status` is `passed` or `failed`, or `not_applicable` for a check the options make irrelevant: with `"mode": "unsafe"` the snapshot checks are `not_applicable`, which counts as passed

**System Check Types:**

These are the checks a start runs, in the same order. A check of `all` vhosts runs the checks that do not depend on the vhost once and reports the same result for each vhost.

- `migration_not_running` - No migration is running and no other start is being checked; a start is refused with a 400 otherwise (see [Migration Already Running](#error-handling))
- `shovel_plugin` - rabbitmq_shovel plugin enabled, and its dynamic shovel supervisor running on every running node
- `khepri_disabled` - Khepri database disabled
- `no_rollback_pending` - No earlier migration, in any vhost, is `rollback_pending`, left unfinished by a coordinator that stopped, or still doing work after it was marked
- `relaxed_checks_setting` - Relaxed argument checks enabled
- `leader_balance` - Queue leaders balanced across nodes
- `queue_synchronization` - All mirrored queues synchronized
- `queue_suitability` - All queues suitable for migration
- `disk_space` - Sufficient disk space available
- `active_alarms` - No active memory or disk alarms
- `memory_usage` - Memory usage within configured threshold
- `plugin_ready_on_all_nodes` - The queue migration plugin is ready on every running node
- `cluster_partitions` - All cluster nodes running and booted, with no partitions
- `queue_count` - At least one queue to migrate, and no more than `max_queues_for_migration`
- `snapshot_not_in_progress` - In `ebs` mode, no EBS snapshot of any running node's data volume is in progress
- `snapshot_permitted` - In `ebs` mode, EC2 permits each node's snapshot (a DryRun request), and each node's data volume is found at `ebs_volume_device`

**Response (200 OK) - all vhosts (`/api/queue-migration/check-all-vhosts`):**
```json
{
  "vhost": "all",
  "vhost_results": [
    {
      "vhost": "/",
      "overall_ready": true,
      "skip_unsuitable_queues": false,
      "system_checks": { "..." : "..." },
      "queue_checks": { "..." : "..." }
    },
    {
      "vhost": "/production",
      "overall_ready": false,
      "skip_unsuitable_queues": false,
      "system_checks": { "..." : "..." },
      "queue_checks": { "..." : "..." }
    }
  ]
}
```

Each entry in `vhost_results` has the same shape as the single-vhost response.

`POST /api/queue-migration/check/all` also checks all vhosts, unless a vhost is named `all`: then it checks that vhost and returns the single-vhost response, whose `vhost` is also `all`. `check-all-vhosts` always checks all vhosts. Tell the two shapes apart by `vhost_results`, which only the all-vhosts response has.

---

### Get Rollback Pending Migration

Get the most recent migration in `rollback_pending` state.

**Endpoint:**
```
GET /api/queue-migration/rollback-pending
```

**Request:**
```bash
curl -u guest:guest http://localhost:15672/api/queue-migration/rollback-pending
```

**Response (200 OK):**
```json
{
  "id": "g2gCbgYAALIy8poBdwxyYWJiaXRAbm9kZTE",
  "display_id": "/ (2025-12-21 10:30:00) on rabbit@node1",
  "vhost": "/",
  "status": "rollback_pending",
  "started_at": "2025-12-21 10:30:00",
  "completed_at": "2025-12-21 10:35:00",
  "total_queues": 10,
  "completed_queues": 8,
  "progress_percentage": 80,
  "snapshots": [
    {
      "node": "rabbit@node1",
      "instance_id": "i-0abc1234567890001",
      "snapshot_id": "snap-0abc123",
      "volume_id": "vol-0def456"
    },
    {
      "node": "rabbit@node2",
      "instance_id": "i-0abc1234567890002",
      "snapshot_id": "snap-0ghi789",
      "volume_id": "vol-0jkl012"
    },
    {
      "node": "rabbit@node3",
      "instance_id": "i-0abc1234567890003",
      "snapshot_id": "snap-0mno345",
      "volume_id": "vol-0pqr678"
    }
  ]
}
```

**Response Fields:**
- Standard migration fields (id, vhost, status, etc.)
- `rollback_pending_count` - How many migrations are `rollback_pending`. This endpoint returns the most recent; while any of them is `rollback_pending`, no other migration can start
- `snapshots` - Array of snapshot information for rollback:
  - `node` - RabbitMQ node name
  - `instance_id` - EC2 instance ID; the host name for tar snapshots, empty with snapshot mode `none`, and `null` for migrations recorded by plugin 1.0.0 or 1.0.1, which did not store it
  - `snapshot_id` - EBS snapshot ID or tar file path
  - `volume_id` - EBS volume ID or tar file path
  - `kept_after_preparation` - `true` for a snapshot kept after a preparation that never reached queue work, because `cleanup_snapshots_on_success` is `false` or the snapshot could not be deleted. Such a snapshot is listed so that you can delete it by hand; it is not one to restore from. A snapshot listed this way because its node could not be reached may since have been deleted by that node. Absent for other snapshots

**Error Response (404 Not Found):**
```json
{
  "error": "No rollback pending migration found"
}
```

**Use Case:** This endpoint is used by automated rollback systems to retrieve snapshot information for restoring the cluster after a failed migration.

It returns only `rollback_pending` migrations. A migration whose coordinator stopped (`orphaned` in the status) is not returned, although it also refuses starts until it is marked.

---

## Status Codes

| Code | Meaning | Description |
|------|---------|-------------|
| 200 | OK | Request successful |
| 400 | Bad Request | Invalid parameters or validation failed |
| 401 | Unauthorized | Authentication failed, or the user lacks the tag the endpoint needs (see [Authentication](#authentication)) |
| 404 | Not Found | Resource not found (migration ID or vhost) |
| 405 | Method Not Allowed | The endpoint does not accept that method, for example `GET` on a `start` endpoint |
| 409 | Conflict | The migration's current status does not allow the requested change (an interrupt, or marking it `rollback_completed` or `rollback_skipped`), or a migration is running |
| 500 | Internal Server Error | Server error during processing |
| 503 | Service Unavailable | Plugin is still initialising, did not report its state in time (`unavailable`), or is in `failed` state. See [Plugin Initialization States](#plugin-initialization-states). |

## Migration ID Format

Migration IDs are base64url-encoded Erlang terms. Each ID encodes a 2-tuple of:

- **Timestamp** - milliseconds since the epoch (`erlang:system_time(millisecond)`). While the node runs, it never repeats on that node: when two migrations are started in the same millisecond, the later one gets the next millisecond, so the timestamp can run slightly ahead of the clock. If a start is given an ID that already belongs to a stored migration (possible only after a node restart with its clock set back), the start returns `400` and nothing runs; start the migration again.
- **Node name** - the Erlang node atom on which the migration was started (`node()`)

Source: `rqm_util:generate_migration_id/0` and `rqm_util:format_migration_id/1`.

**Example:**
```
g2gCbgYAALIy8poBdwxyYWJiaXRAbm9kZTE
```

**URL Encoding:** When using migration IDs in URLs, ensure proper URL encoding of special characters.

## Polling Recommendations

Poll the status endpoint every 5-10 seconds. Set your overall timeout from the queue count and message volume, and consider exponential backoff for long-running migrations.

**Example monitoring script:**
```bash
#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

if (( $# != 1 )) || [[ -z "$1" ]]
then
    echo "Usage: $0 <migration_id>" >&2
    exit 1
fi

declare -r url="http://localhost:15672/api/queue-migration/status/$1"
declare -ri interval=5
declare -ri timeout=3600
declare -i http_code
declare -i orphaned_polls=0
status=unknown

while true
do
    if (( SECONDS >= timeout ))
    then
        echo "Timed out after $timeout seconds, status: $status" >&2
        exit 1
    fi

    # -w appends the HTTP status on a line of its own, after the body. A
    # refused connection, as while a node restarts, is retried until the
    # deadline.
    if ! response=$(curl -sS -u guest:guest -w '\n%{http_code}' "$url")
    then
        echo 'Request failed, retrying' >&2
        sleep "$interval"
        continue
    fi
    http_code="${response##*$'\n'}"
    body="${response%$'\n'*}"

    # The plugin answers 503 while it is initializing or unavailable, for
    # example after a node restart, which is temporary. A failed plugin
    # needs an operator.
    if (( http_code == 503 ))
    then
        plugin_status=$(jq -r '.status' <<< "$body")
        if [[ "$plugin_status" == initializing ]] || [[ "$plugin_status" == unavailable ]]
        then
            echo "Plugin not ready: $plugin_status, retrying" >&2
            sleep "$interval"
            continue
        fi
        echo "Plugin $plugin_status: $body" >&2
        exit 1
    elif (( http_code != 200 ))
    then
        echo "Failed with HTTP $http_code: $body" >&2
        exit 1
    fi

    status=$(jq -r '.migration.status' <<< "$body")
    completed_at=$(jq -r '.migration.completed_at' <<< "$body")

    # An interrupted migration is still stopping until completed_at is set.
    if [[ "$status" == completed ]]
    then
        echo 'Migration completed successfully'
        exit 0
    elif [[ "$status" != pending ]] && [[ "$status" != in_progress ]] &&
        ! { [[ "$status" == interrupted ]] && [[ "$completed_at" == null ]]; }
    then
        echo "Migration did not complete: $status" >&2
        exit 1
    fi

    # A migration that is just finishing can be reported orphaned once, so
    # stop only when two polls in a row report it.
    if [[ "$(jq -r '.migration.orphaned' <<< "$body")" == true ]]
    then
        orphaned_polls=$((orphaned_polls + 1))
        if (( orphaned_polls >= 2 ))
        then
            echo "Migration will not finish: its coordinator stopped (status: $status)" >&2
            exit 1
        fi
    else
        orphaned_polls=0
    fi

    progress=$(jq -r '.migration.progress_percentage' <<< "$body")
    echo "Progress: $progress%"
    sleep "$interval"
done
```

The script retries a refused connection, and a `503` while the plugin is `initializing` or `unavailable`, until its deadline, since both are temporary while a node restarts. It stops on a `503` for a `failed` plugin, which needs an operator (see [Plugin Initialization States](#plugin-initialization-states)). It also stops early when two polls in a row report the migration `orphaned`: its coordinator stopped, so it will not finish. A migration that is just finishing can be reported `orphaned` by a single poll.

## Error Handling

### Error Scenarios

**Plugin Initialising or Init Failed:**

A `503 Service Unavailable` response from any endpoint carries a JSON body whose `status` field is `initializing`, `failed` or `unavailable`. See [Plugin Initialization States](#plugin-initialization-states) for the full body shape and recovery procedure.

**Migration Already Running:**
```json
{
  "error": "bad_request",
  "reason": "A migration is running, or another start is being checked. Wait for GET /api/queue-migration/status to report not_running before starting a migration."
}
```
**Action:** Wait for the current migration to complete, or for the start being checked to finish, or check its status.

**Rollback Pending:**
```json
{
  "error": "bad_request",
  "reason": "1 earlier migration(s) are rollback_pending: / (2025-12-21 10:30:00) on rabbit@node1 (id g2gCbgYAALIy8poBdwxyYWJiaXRAbm9kZTE). Before starting another migration, mark each one rollback_skipped to keep the cluster as it is, or, for one with snapshots and only if no migration has completed since it failed, restore the cluster from its snapshots and mark it rollback_completed. Restoring from a migration's snapshots undoes every later migration.",
  "rollback_pending_migration_ids": ["g2gCbgYAALIy8poBdwxyYWJiaXRAbm9kZTE"]
}
```
One or more earlier migrations, in any vhost, failed and are waiting for a rollback. `rollback_pending_migration_ids` lists every one, most recent first, and the reason names each by vhost, start time and node, so a record left from an earlier plugin version can be told from a fresh failure. The reason suggests a restore only for a migration that recorded snapshots (not one that ran in snapshot mode `none`), and marks the others `no snapshots`. `/check` reports the same as its `no_rollback_pending` check.

**Action:** For each migration listed, either mark it `rollback_skipped` to keep the cluster as it is, or, only if no migration has completed since it failed, restore the cluster from its snapshots and mark it `rollback_completed` (see [TROUBLESHOOTING.md](TROUBLESHOOTING.md#partial-migration-recovery)), then start again.

**Migration Stopped Without Finishing:**
```json
{
  "error": "bad_request",
  "reason": "1 earlier migration(s) did not finish, because their coordinator stopped: / (2025-12-21 10:30:00) on rabbit@node1 (id g2gCbgYAALIy8poBdwxyYWJiaXRAbm9kZTE). Other nodes may still be migrating the queues they were given. Before starting another migration, mark each one rollback_skipped to keep the cluster as it is, or, for one with snapshots and only if no migration has completed since it failed, restore the cluster from its snapshots and mark it rollback_completed. Restoring from a migration's snapshots undoes every later migration. See Coordinator Stopped in the plugin's troubleshooting guide for what to check after marking it.",
  "orphaned_migration_ids": ["g2gCbgYAALIy8poBdwxyYWJiaXRAbm9kZTE"]
}
```
An earlier migration's record is still `in_progress`, or `interrupted` without a completion time, but no migration is running and every cluster node is up: its coordinator stopped, for example because its node was restarted. Other nodes may still be migrating its queues, and its snapshots can still be restored, which would undo any later migration. This is reported only when no migration is `rollback_pending`. `/check` reports it as its `no_rollback_pending` check.

**Action:** As for Rollback Pending: mark each migration listed `rollback_skipped` (the management UI shows a **Keep Cluster As Is (Skip Rollback)** button on its details page), or restore and mark it `rollback_completed`, then start again.

**Unsafe Migration Failed:**
```json
{
  "error": "bad_request",
  "reason": "1 earlier unsafe migration(s) failed: / (2025-12-21 10:30:00) on rabbit@node1 (id g2gCbgYAALIy8poBdwxyYWJiaXRAbm9kZTE). A queue that failed can have messages both in it and in its temporary queue, named tmp_<timestamp>_<queue>, whose bindings were moved to the queue under its name, if there is one. Before starting another migration, wait for each one's queues to stop changing, check its failed queues, then mark it rollback_skipped.",
  "unsafe_failed_migration_ids": ["g2gCbgYAALIy8poBdwxyYWJiaXRAbm9kZTE"]
}
```
An earlier migration started with `"mode": "unsafe"` failed with a queue failed or unfinished. Such a queue's messages can be split between the queue and its temporary queue, which is kept so that no message is deleted. Its bindings are moved to the queue under the queue's name, if there is one, so that the temporary queue stops taking new messages; if there is none, it keeps them. This is reported only when no migration is `rollback_pending`, and `/check` reports it as its `no_rollback_pending` check.

**Action:** For each migration listed, look at its failed queues in `GET /api/queue-migration/status/:migration_id`. Move or consume what is left in each temporary queue, and delete it. Then mark the migration `rollback_skipped` (the management UI shows a button on its details page). A queue that fails after the mark, on a node still migrating when the migration ended, makes the migration `failed` again, so wait for its queues to stop changing first. An unsafe migration took no snapshots, so `rollback_completed` is refused with `409 Conflict`.

**Earlier Migration Work Still Going On:**
```json
{
  "error": "bad_request",
  "reason": "Work from an earlier migration whose coordinator stopped is still going on: migration tasks are still running on rabbit@node2; migration shovels are left: migration_orders_p1 in vhost /. Before starting another migration, wait for its queues' statuses to stop changing, and delete the migration shovels left for its queues. See Coordinator Stopped in the plugin's troubleshooting guide.",
  "nodes_with_migration_work": ["rabbit@node2"],
  "migration_shovels": [{"vhost": "/", "name": "migration_orders_p1"}]
}
```
An earlier migration's coordinator stopped and the migration has been marked, but its work is still going on. Either a node still has migration tasks queued or running, or a shovel parameter named `migration_<queue name>_p1` or `_p2` is left in some vhost. A later migration could reuse those shovels' names and queues. As with Migration Stopped Without Finishing, this is reported only while no migration is running and every cluster node is up, and `/check` reports it as its `no_rollback_pending` check.

**Action:** Do steps 2 and 3 of [Coordinator Stopped](TROUBLESHOOTING.md#3-coordinator-stopped), then start again.

**Validation Failed:**
```json
{
  "error": "bad_request",
  "reason": "rabbitmq_shovel plugin must be enabled for migration. Enable the plugin with: rabbitmq-plugins enable rabbitmq_shovel"
}
```
**Action:** Fix the validation issue and retry. Use the compatibility endpoint for detailed validation results.

**No Eligible Queues:**
```json
{
  "error": "bad_request",
  "reason": "No mirrored classic queues found in this vhost. Only durable, non-exclusive classic queues with an HA policy can be migrated.",
  "total_queues": 0,
  "unsuitable_queues": 0
}
```
**Action:** Verify queues are mirrored classic queues with HA policies applied.

**No Matching Queues** (with `queue_names`):
```json
{
  "error": "bad_request",
  "reason": "No queue in queue_names is a mirrored classic queue in this vhost.",
  "queue_names": ["queue1"]
}
```
**Action:** Check the queue names, and that the queues are mirrored classic queues.

**Unsuitable Named Queues** (with `queue_names` and `skip_unsuitable_queues`):
```json
{
  "error": "bad_request",
  "reason": "Every queue in queue_names is unsuitable for migration.",
  "queue_names": ["queue1"],
  "unsuitable_queues": 1,
  "not_found": []
}
```
When some named queues are unsuitable and the others are not mirrored classic queues in the vhost, the reason says so and `not_found` lists the others, each once.

**Action:** Run the compatibility check: each queue is unsuitable, or its mirrors are not synchronized. Check the names in `not_found`.

**Insufficient Disk Space:**
```json
{
  "error": "bad_request",
  "reason": "Insufficient disk space for migration. Required: 5000MB, Available: 2000MB. Free up disk space before migration.",
  "required_free_mb": 5000,
  "available_for_migration_mb": 2000
}
```
**Action:** Free up disk space or reduce queue message counts before migrating.

## Examples

For end-to-end request sequences (cautious, incremental, resume-after-interruption, and skip-and-fix), see [API Examples](API_EXAMPLES.md#common-workflows).

## See Also

- [README](../README.md) - Plugin overview and documentation map
- [test/integration/README](../test/integration/README.md) - Integration testing guide
