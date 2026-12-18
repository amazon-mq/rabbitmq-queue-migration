# API Examples - RabbitMQ Queue Migration Plugin

This is a task-oriented companion to the [HTTP API Reference](HTTP_API.md). It shows how to call and combine the endpoints; for full request and response schemas, field definitions, status codes, and error bodies, see the reference. For the end-to-end operator path, see [Running a Migration](RUNNING_A_MIGRATION.md).

All examples use `guest:guest` and the default vhost (`/`, URL-encoded `%2F`). The vhost always goes in the URL path, URL-encoded, never in the request body.

---

## Table of Contents

1. [Compatibility Check](#compatibility-check)
2. [Starting a Migration](#starting-a-migration)
3. [Checking Status](#checking-status)
4. [Interrupting a Migration](#interrupting-a-migration)
5. [Common Workflows](#common-workflows)
6. [Error Responses](#error-responses)

---

## Compatibility Check

Check whether a vhost is ready for migration without changing anything. For the full response shape (system checks and per-queue results), see [Check Compatibility](HTTP_API.md#check-compatibility).

```bash
# Default vhost
curl -u guest:guest -X POST http://localhost:15672/api/queue-migration/check/%2F

# Specific vhost
curl -u guest:guest -X POST http://localhost:15672/api/queue-migration/check/%2Fproduction

# Skip mode: also report which queues would be skipped and why
curl -u guest:guest -X POST \
  -H "Content-Type: application/json" \
  -d '{"skip_unsuitable_queues": true}' \
  http://localhost:15672/api/queue-migration/check/%2F
```

Skip reasons in the response (`unsynchronized`, `unsuitable_overflow`, `queue_expires`, `message_ttl`) are documented in [Skip Unsuitable Queues](SKIP_UNSUITABLE_QUEUES.md). A migration's status can also show `interrupted`, for the queues an interrupt left unmigrated; `/check` never reports it.

---

## Starting a Migration

Every option goes in the JSON body and is optional; see [Start Migration](HTTP_API.md#start-migration) for the full field list and the response shape. The response returns a `migration_id` used to monitor progress.

```bash
# Migrate all eligible queues in the default vhost
curl -u guest:guest -X POST http://localhost:15672/api/queue-migration/start

# Specific vhost (vhost in the URL path, not the body)
curl -u guest:guest -X POST http://localhost:15672/api/queue-migration/start/%2Fproduction

# Skip unsuitable queues and migrate the rest
curl -u guest:guest -X POST \
  -H "Content-Type: application/json" \
  -d '{"skip_unsuitable_queues": true}' \
  http://localhost:15672/api/queue-migration/start

# Batch: migrate 50 queues, smallest first on each node (use "largest_first" to reverse).
# See batch_order in HTTP_API.md: the order applies per node, not vhost-wide.
curl -u guest:guest -X POST \
  -H "Content-Type: application/json" \
  -d '{"batch_size": 50, "batch_order": "smallest_first"}' \
  http://localhost:15672/api/queue-migration/start

# Specific queues by name (takes precedence over batch_size and batch_order)
curl -u guest:guest -X POST \
  -H "Content-Type: application/json" \
  -d '{"queue_names": ["queue1", "queue2", "queue3"]}' \
  http://localhost:15672/api/queue-migration/start

# Allow a per-queue message count tolerance (useful with per-message TTL)
curl -u guest:guest -X POST \
  -H "Content-Type: application/json" \
  -d '{"tolerance": 10.0}' \
  http://localhost:15672/api/queue-migration/start

# Allow queues with a queue-level TTL to migrate (forces tolerance to 100%)
curl -u guest:guest -X POST \
  -H "Content-Type: application/json" \
  -d '{"allow_message_ttl": true}' \
  http://localhost:15672/api/queue-migration/start
```

Tolerance is a per-queue percentage; see [Message Loss and Verification](MESSAGE_LOSS_AND_VERIFICATION.md) for how it works, the over- and under-delivery defaults, and per-message TTL. Use `allow_message_ttl` for queues with a queue-level TTL; deleting the TTL policy to pass the compatibility check instead does **not** work, because the stamped expiry survives removal (see [A removed queue-level TTL policy can leave expiring messages behind](MESSAGE_LOSS_AND_VERIFICATION.md#a-removed-queue-level-ttl-policy-can-leave-expiring-messages-behind)).

---

## Checking Status

List all migrations, or get per-queue detail for one. For the full response bodies, field definitions, and status values, see [Get Migration Status](HTTP_API.md#get-migration-status) and [Get Detailed Migration Status](HTTP_API.md#get-detailed-migration-status).

```bash
# All migrations, most recent first
curl -u guest:guest http://localhost:15672/api/queue-migration/status

# One migration, with per-queue detail
curl -u guest:guest \
  http://localhost:15672/api/queue-migration/status/<migration_id>
```

---

## Interrupting a Migration

Stop a running migration gracefully. In-flight queues finish; queues not yet started are marked `skipped` with reason `interrupted`, and the migration ends with status `interrupted`. See [Interrupt Migration](HTTP_API.md#interrupt-migration).

```bash
curl -u guest:guest -X POST \
  http://localhost:15672/api/queue-migration/interrupt/<migration_id>
```

---

## Common Workflows

### Workflow 1: Cautious Migration

Test with a small batch, then migrate the rest:

```bash
# Step 1: Check compatibility
curl -u guest:guest -X POST \
  -H "Content-Type: application/json" \
  -d '{"skip_unsuitable_queues": true}' \
  http://localhost:15672/api/queue-migration/check/%2F

# Step 2: Migrate 10 queues as a test, smallest first on each node (see batch_order in HTTP_API.md)
curl -u guest:guest -X POST \
  -H "Content-Type: application/json" \
  -d '{"skip_unsuitable_queues": true, "batch_size": 10, "batch_order": "smallest_first"}' \
  http://localhost:15672/api/queue-migration/start

# Step 3: Monitor and verify
curl -u guest:guest \
  http://localhost:15672/api/queue-migration/status/<migration_id>

# Step 4: If successful, migrate the rest
curl -u guest:guest -X POST \
  -H "Content-Type: application/json" \
  -d '{"skip_unsuitable_queues": true}' \
  http://localhost:15672/api/queue-migration/start
```

### Workflow 2: Incremental Migration

Migrate a fixed number of queues per maintenance window. Migration is idempotent, so already-migrated queues are skipped automatically:

```bash
curl -u guest:guest -X POST \
  -H "Content-Type: application/json" \
  -d '{"batch_size": 100, "batch_order": "smallest_first"}' \
  http://localhost:15672/api/queue-migration/start
```

Repeat until all queues are migrated. If a batch fails and ends `rollback_pending`, mark it `rollback_skipped` (or, after a restore from its snapshots, `rollback_completed`) before the next batch: no migration can start while one is `rollback_pending`. See [Partial Migration Recovery](TROUBLESHOOTING.md#partial-migration-recovery).

### Workflow 3: Resume After Interruption

Wait for the interrupted migration to finish, check how it ended, then start a new migration; idempotency ensures completed queues are skipped:

```bash
# Step 1: Wait until the overall status reports "not_running". An interrupted
# migration holds the migration lock until it has fully finished, and a start
# before then is refused with 400.
curl -u guest:guest \
  http://localhost:15672/api/queue-migration/status

# Step 2: Check what was completed. Continue only if the migration ended
# "interrupted": a queue that was in flight can still fail, which leaves the
# migration "rollback_pending" (see TROUBLESHOOTING.md, Rollback and Recovery).
curl -u guest:guest \
  http://localhost:15672/api/queue-migration/status/<migration_id>

# Step 3: Start a new migration to pick up the rest
curl -u guest:guest -X POST \
  http://localhost:15672/api/queue-migration/start
```

An interrupted migration does not block the next one. If a queue failed before the interrupt took effect, the migration ends `rollback_pending` instead; mark it `rollback_skipped` before Step 2:

```bash
curl -u guest:guest -X POST -H "Content-Type: application/json" \
  -d '{"status": "rollback_skipped"}' \
  http://localhost:15672/api/queue-migration/status/<migration_id>
```

### Workflow 4: Skip and Fix

Migrate the suitable queues now, then fix and migrate the rest. See [Skip Unsuitable Queues](SKIP_UNSUITABLE_QUEUES.md) for the full walkthrough.

```bash
# Step 1: Migrate with skip mode
curl -u guest:guest -X POST \
  -H "Content-Type: application/json" \
  -d '{"skip_unsuitable_queues": true}' \
  http://localhost:15672/api/queue-migration/start

# Step 2: Check which queues were skipped, and why
curl -u guest:guest \
  http://localhost:15672/api/queue-migration/status/<migration_id>

# Step 3: Fix the skipped queues (sync, change policies, reduce count, etc.)

# Step 4: Migrate the remaining queues
curl -u guest:guest -X POST \
  http://localhost:15672/api/queue-migration/start
```

---

## Error Responses

Error bodies (400 validation failures, 404 not found, and the 503 plugin-initialization states) are documented in [Error Handling](HTTP_API.md#error-handling) and [Plugin Initialization States](HTTP_API.md#plugin-initialization-states).

---

## Related Documentation

- [HTTP API Reference](HTTP_API.md) - full request/response schemas and field definitions
- [Running a Migration](RUNNING_A_MIGRATION.md) - the end-to-end operator path
- [Skip Unsuitable Queues](SKIP_UNSUITABLE_QUEUES.md) - the skip feature and every skip reason
- [Troubleshooting](TROUBLESHOOTING.md) - errors, diagnostics, recovery
- [Configuration](CONFIGURATION.md) - configuration parameters and defaults
