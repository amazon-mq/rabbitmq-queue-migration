# Running a Migration

This is the end-to-end operator path for running a migration: check readiness, start, monitor, and (if needed) interrupt. It covers every `start` option in one place. For how the migration works internally and what makes a queue eligible, see the [Migration Guide](MIGRATION_GUIDE.md); for the full request and response schemas, see the [HTTP API Reference](HTTP_API.md).

All examples use the default vhost (`/`, URL-encoded `%2F`) and `guest:guest`. The vhost is always taken from the URL path, never the request body.

Checking readiness and monitoring need a user with the `monitoring` tag; starting and interrupting a migration need the `administrator` tag (`guest` has it). In the management UI, users without the `administrator` tag can watch migrations and check compatibility, but do not see the Start and Interrupt controls or the options only a start uses. See [Authentication](HTTP_API.md#authentication).

---

## Before you start

Two things bite operators most often. Read these before your first run:

- **Migration stops the broker accepting client connections, broker-wide.** Every listener except the management HTTP API's and inter-node clustering is suspended for the whole broker, not just the vhost being migrated: AMQP, MQTT and STOMP, and also Prometheus, Web MQTT and Web STOMP. They are restored when the migration ends. [Connection Handling](MIGRATION_GUIDE.md#connection-handling-during-migration) says which existing connections are closed. Plan a maintenance window.
- **The HTTP API stays available, and the plugin does not block calls on the migrating queues.** Until the migration finishes, do not declare, delete, purge, get from, publish to, or change bindings on queues in the migrating vhost, pause any automation that does, and stop shovels and federation links that use those queues. Any of these can lose messages or fail the migration. See [The HTTP API stays available](MIGRATION_GUIDE.md#the-http-api-stays-available).
- **Message TTL can cause a `message_count_mismatch` failure, and it is the most common cause of a failed migration.** Two forms bite operators. Publisher-set per-message TTL (the `expiration` property, common on dead-letter and `_error` queues) is invisible to the plugin. A queue-level TTL (`x-message-ttl` argument or `message-ttl` policy) is caught by the readiness check, but **deleting the policy to clear that check does not fix it**: the expiry was already stamped onto every buffered message at enqueue time and survives removal, so the backlog keeps expiring mid-migration. In both cases, decide up front whether to migrate with `allow_message_ttl`, set a `tolerance`, or drain the queue first. See [Message Loss and Verification](MESSAGE_LOSS_AND_VERIFICATION.md).
- **Finish any plugin upgrade on every node first.** Running a migration while nodes run different `rabbitmq_queue_migration` versions is not supported, and the readiness check does not detect it. Never upgrade the plugin while a migration is running or a rollback is pending; see [Upgrading the Plugin](MIGRATION_GUIDE.md#upgrading-the-plugin).
- **Do not restart broker nodes while a migration is in progress.** Restarting a node, a full cluster reboot, or a maintenance-window restart mid-migration is not supported; recovery from the resulting partial state generally requires a snapshot restore. Only restart when no migration is in flight.

---

## Step 1: Check readiness

The compatibility check runs the pre-migration validations without changing anything, and reports how many queues are eligible and lists the unsuitable ones with their reasons. In `ebs` snapshot mode this includes the EBS snapshot dry run, so each check sends a `DescribeVolumes` and a `CreateSnapshot` dry run from every running node, besides each node's `DescribeVolumes` and `DescribeSnapshots` for the snapshot-in-progress check:

```bash
curl -u guest:guest -X POST http://localhost:15672/api/queue-migration/check/%2F
```

Add `skip_unsuitable_queues` to see what a skip-mode migration would migrate versus skip:

```bash
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"skip_unsuitable_queues": true}' \
  http://localhost:15672/api/queue-migration/check/%2F
```

Resolve any system-level blockers (disk space, alarms, partitions, unbalanced leaders, plugin not `ready` on all nodes) before starting; these always block and cannot be skipped. See [TROUBLESHOOTING](TROUBLESHOOTING.md#pre-migration-issues).

> [!WARNING]
> If the check reports a queue as unsuitable with the `message_ttl` reason, **do not simply delete the TTL policy and re-run the check.** A queue-level TTL stamps an absolute expiry onto each message when it is enqueued, and that stamp survives removal of the policy. The re-run check will pass because the queue-level TTL is gone, but the already-stamped messages still expire mid-migration and the queue fails with `message_count_mismatch`. The plugin does not roll back: the migration ends `rollback_pending` and needs manual recovery (see [Rollback and Recovery](TROUBLESHOOTING.md#rollback-and-recovery)). Instead, migrate with `allow_message_ttl` (see the option in [Step 2](#step-2-start-the-migration)), set a `tolerance` sized to the expected loss, or drain the queue (or let its backlog expire) before migrating. See [A removed queue-level TTL policy can leave expiring messages behind](MESSAGE_LOSS_AND_VERIFICATION.md#a-removed-queue-level-ttl-policy-can-leave-expiring-messages-behind).

---

## Step 2: Start the migration

The simplest run migrates all eligible queues on the vhost:

```bash
curl -u guest:guest -X POST http://localhost:15672/api/queue-migration/start
```

For any other vhost, put it in the URL path (URL-encoded); it cannot go in the body:

```bash
# Migrate vhost "/production"
curl -u guest:guest -X POST http://localhost:15672/api/queue-migration/start/%2Fproduction
```

The response returns a `migration_id` used to monitor progress:

```json
{
  "migration_id": "g2gCbgYAALIy8poBdwxyYWJiaXRAbm9kZTE",
  "status": "started"
}
```

### Start options

All options go in the JSON request body and are optional. Any option that is present but has an invalid value is rejected with HTTP 400, never silently ignored.

| Option | Type | Default | Purpose |
|--------|------|---------|---------|
| `skip_unsuitable_queues` | boolean | `false` | Skip queues that fail queue-level checks instead of blocking the whole migration. See [SKIP_UNSUITABLE_QUEUES](SKIP_UNSUITABLE_QUEUES.md). |
| `batch_size` | integer or `"all"` | `all` | Migrate at most this many queues this run. `0` or `"all"` means all eligible. Ignored if `queue_names` is set. |
| `batch_order` | string | `"smallest_first"` | Selection order for batching: `"smallest_first"` or `"largest_first"`. Each node applies it to the queues it leads, within its share of the batch, not to the whole vhost; to keep queue leaders balanced, the batch can be concentrated on fewer nodes. See [`batch_order`](HTTP_API.md). Ignored if `queue_names` is set. |
| `queue_names` | array of strings | (unset) | Migrate only these queues. Takes precedence over `batch_size`/`batch_order`. Non-existent or ineligible names are logged and skipped; if none are eligible, the request fails with `400`. |
| `tolerance` | number 0.0-100.0 | (config defaults) | Per-queue message-count tolerance, applied to both under- and over-delivery. See [Message Loss and Verification](MESSAGE_LOSS_AND_VERIFICATION.md#the-tolerance-migration-option). |
| `allow_message_ttl` | boolean | `false` | Allow queues with a queue-level TTL to migrate. Forces `tolerance` to 100% for the entire run. See the `message_ttl` reason in [SKIP_UNSUITABLE_QUEUES](SKIP_UNSUITABLE_QUEUES.md). |
| `set_default_queue_type` | string | (unset) | After a successful migration, set the vhost default queue type to `"quorum"` or `"classic"`. See [Client Redeclaration](MIGRATION_GUIDE.md#client-redeclaration-after-migration). |

### Common invocations

Skip unsuitable queues and migrate the rest:

```bash
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"skip_unsuitable_queues": true}' \
  http://localhost:15672/api/queue-migration/start/%2F
```

Migrate in batches (useful for large vhosts), smallest queues first:

```bash
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"batch_size": 10, "batch_order": "smallest_first"}' \
  http://localhost:15672/api/queue-migration/start/%2Fmy-vhost
```

Migrate specific queues by name:

```bash
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"queue_names": ["orders", "payments", "notifications"]}' \
  http://localhost:15672/api/queue-migration/start/%2Fproduction
```

Set a tolerance for queues whose publishers use per-message TTL, and set the vhost default so clients that omit `x-queue-type` keep working after migration:

```bash
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"tolerance": 10.0, "set_default_queue_type": "quorum"}' \
  http://localhost:15672/api/queue-migration/start/%2F
```

---

## Step 3: Monitor progress

List all migrations (most recent first):

```bash
curl -u guest:guest http://localhost:15672/api/queue-migration/status
```

Get per-queue detail for one migration:

```bash
curl -u guest:guest \
  http://localhost:15672/api/queue-migration/status/<migration_id>
```

A migration ends in one of: `completed`, `interrupted`, `failed`, or `rollback_pending`. For `failed`/`rollback_pending`, see [Migration Failures](TROUBLESHOOTING.md#migration-failures). The full status schema and all status values are in the [HTTP API Reference](HTTP_API.md#get-migration-status).

---

## Step 4: Interrupt (optional)

Gracefully stop a running migration:

```bash
curl -u guest:guest -X POST \
  http://localhost:15672/api/queue-migration/interrupt/<migration_id>
```

Queues actively migrating finish. If they all succeed, queues not yet started are marked `skipped` with reason `interrupted`, and the migration ends with status `interrupted`.

Before starting another migration, wait for `GET /api/queue-migration/status` to report `not_running`: an interrupted migration holds the migration lock until it has fully finished, and a start before then is refused with `400`. Then check how the migration ended. It is usually `interrupted`, but a queue that was in flight can still fail, which leaves the migration `rollback_pending` (see [Rollback and Recovery](TROUBLESHOOTING.md#rollback-and-recovery)), and if every remaining queue was already in flight the migration can end `completed`.

---

## Re-running and idempotency

Migration is idempotent: already-migrated (quorum) queues are filtered out, so you can safely start a new migration to pick up queues that were skipped or interrupted on a previous run, after addressing whatever blocked them. A queue that failed needs recovering first: a re-run does not touch its `tmp_<timestamp>_<queue name>` queue (see [Recovering a Failed Queue](TROUBLESHOOTING.md#recovering-a-failed-queue)). Then mark the failed migration `rollback_skipped` (or, if you restored the cluster from its snapshots, `rollback_completed`): no migration can start while one is `rollback_pending`. See [Recovering a Failed Queue](TROUBLESHOOTING.md#recovering-a-failed-queue). This is the normal way to work through a large vhost incrementally or to retry after fixing an issue.

---

## Related documentation

- [Migration Guide](MIGRATION_GUIDE.md) - how migration works, eligibility, argument conversion
- [Skip Unsuitable Queues](SKIP_UNSUITABLE_QUEUES.md) - the skip feature and every skip reason
- [Message Loss and Verification](MESSAGE_LOSS_AND_VERIFICATION.md) - tolerance, per-message TTL, `message_count_mismatch`
- [HTTP API Reference](HTTP_API.md) - full request/response schemas
- [Troubleshooting](TROUBLESHOOTING.md) - errors, diagnostics, recovery
