# Migration Guide

This guide explains how the RabbitMQ Queue Migration Plugin works, including the migration process, validation checks, and queue eligibility requirements.

---

## Table of Contents

1. [Pre-Migration Validation](#pre-migration-validation)
2. [Two-Phase Migration Process](#two-phase-migration-process)
3. [Connection Handling](#connection-handling-during-migration)
   - [Unsafe mode](#unsafe-mode)
4. [Queue Eligibility](#queue-eligibility)
5. [Automatic Argument Conversion](#automatic-argument-conversion)
6. [Policy Applicability After Migration](#policy-applicability-after-migration)
7. [Client Redeclaration After Migration](#client-redeclaration-after-migration)
8. [Upgrading the Plugin](#upgrading-the-plugin)

---

> [!NOTE]
> If you are running open-source RabbitMQ 3.13.7, see [OSS 3.13.7 Known Issues](OSS_313_KNOWN_ISSUES.md) for upstream issues that can affect migration.

---

## Pre-Migration Validation

The plugin performs comprehensive checks before starting migration to ensure safety and success. System-level checks always block migration if they fail. Queue-level checks apply per queue and can be skipped with the `skip_unsuitable_queues` option.

### System-Level Checks

These checks apply to the cluster as a whole and always block migration if they fail:

| Check | What it verifies |
|-------|------------------|
| No Migration Running | No migration is running and no other start is being checked. A start is refused with a 400 otherwise. |
| Plugin Requirements | `rabbitmq_shovel` is enabled and its dynamic shovel supervisor is running on every running node, Khepri is disabled (not compatible with classic queue migration), and `rabbitmq_queue_migration` reports `ready` on every running cluster node (its async init must have finished on each node before migration can proceed). |
| No Rollback Pending | No earlier migration, in any vhost, is `rollback_pending`, or left unfinished because its coordinator stopped. Restoring from that migration's snapshots would undo a later migration, so mark it `rollback_skipped` or, after a restore, `rollback_completed` first; see [Partial Migration Recovery](TROUBLESHOOTING.md#partial-migration-recovery). |
| Configuration | `quorum_queue.property_equivalence.relaxed_checks_on_redeclaration` is enabled, which is required for queue redeclaration during migration. |
| Queue Leader Balance | Queue leaders are balanced across cluster nodes, so no single node is overloaded during migration. |
| Disk Space | Enough free space exists on all nodes for the estimated migration footprint; see [TROUBLESHOOTING](TROUBLESHOOTING.md) for the calculation. |
| System Health | No active memory or disk alarms, and memory usage is below threshold. |
| Snapshot Availability | No EBS snapshot of any running node's data volume is in progress, avoiding snapshot conflicts. A node that cannot be checked does not block. |
| Snapshot Permissions | In `ebs` snapshot mode, EC2 does not refuse any node's `DescribeVolumes`, or a `DryRun` of its `CreateSnapshot` request, tags included, with `UnauthorizedOperation`, and every node's data volume is found at `ebs_volume_device`. Other dry-run failures, such as throttling, are logged and do not block. The compatibility check runs it too, so each check and each start sends a `DescribeVolumes` and a `CreateSnapshot` dry run from every running node. |
| Cluster Health | No network partitions exist and all cluster nodes are running. |

All nodes must run the same `rabbitmq_queue_migration` version. Migrations in a mixed-version cluster, such as partway through a rolling upgrade, are not supported, and these checks do not detect a version mismatch. Finish the upgrade on every node before starting a migration.

### Queue-Level Checks

These checks apply per queue and can be skipped with the `skip_unsuitable_queues` option:

| Check | What it verifies |
|-------|------------------|
| Queue Synchronization | All mirrors of the classic queue are fully synchronized. Unsynchronized queues can be skipped and migrated later. |
| Queue Suitability | The queue has no unsuitable arguments (see [Automatic Argument Conversion](#automatic-argument-conversion)). Unsuitable queues can be skipped and fixed later. |

When `skip_unsuitable_queues` is enabled, queues that fail a queue-level check are marked "skipped" and remain classic queues while migration proceeds with the suitable ones. Skipped queues can be migrated in a later run once their issues are fixed. See [SKIP_UNSUITABLE_QUEUES](SKIP_UNSUITABLE_QUEUES.md) for the complete guide to skip mode.

---

## Two-Phase Migration Process

The plugin uses a two-phase approach to safely migrate queues while preserving messages and bindings.

### Phase 1: Classic → Temporary Quorum

The plugin creates a temporary quorum queue named `tmp_<timestamp>_<original_name>`, where the timestamp comes from the migration ID and guarantees the name cannot collide with a user queue. It copies all of the classic queue's bindings to the temporary queue to preserve routing, then uses a shovel to transfer messages one by one with confirmations, tracking and reporting progress. Once the transfer succeeds, the original classic queue is deleted, freeing its disk space and its name.

### Phase 2: Temporary → Final Quorum

The plugin creates the final quorum queue under the original queue name, which is now free because the classic queue was deleted in phase 1. It copies the bindings from the temporary queue so routing remains intact, shovels the messages across while verifying the counts match expectations, and deletes the temporary queue once the transfer succeeds. The migration is then complete.

### Fast Path for Empty Queues

A queue with zero messages skips the two-phase process entirely: the plugin deletes the classic queue, declares the final quorum queue under the same name, and adds the bindings back. If that declare fails, no queue is left under the original name (see [Recovering a Failed Queue](TROUBLESHOOTING.md#recovering-a-failed-queue)). With no messages to transfer, this is significantly faster.

---

## Connection Handling During Migration

When a migration starts, the plugin suspends every listener except the management HTTP API's (and inter-node clustering), and closes existing client connections of every protocol: AMQP 0-9-1, AMQP 1.0, MQTT and Web MQTT, STOMP and Web STOMP, and RabbitMQ Stream. It closes any connection that appears while it waits, and waits until none has been seen for a second, or for about ten seconds, then logs an error if some are still open. It then closes, without a protocol close, any connection still on the suspended client listeners, such as a client still authenticating when the wait ended. MQTT clients are closed as for maintenance mode, so their Will messages are published. The suspended listeners include AMQP, MQTT and STOMP, and also the HTTP-based Prometheus, Web MQTT and Web STOMP listeners. This is broker-wide, not limited to the vhost being migrated: every vhost is affected. Suspending listeners keeps publishers and consumers off the migrating queues so that message counts stay accurate. The HTTP API stays available throughout so you can monitor progress.

**MQTT 5 delayed Wills are a known limitation.** For an MQTT 5 client that set a Will Delay Interval and a session expiry above 0, closing the connection doesn't publish the Will at once. RabbitMQ holds it in a durable queue named `mqtt-will-<client id>` and publishes it when the delay ends, which can be while the migration runs. A delayed Will that routes to a queue being migrated could be counted twice or lost, or make that queue's migration fail with a message count mismatch. If a mirroring policy matches the `mqtt-will-*` queue, that queue can be migrated too. If your MQTT 5 clients use delayed Wills, disconnect them before starting a migration, or make sure their Will topics don't route to the queues being migrated. Wills without a delay, including every MQTT 3.1.1 Will, are published while the migration is still preparing, so they are not affected.

When the migration ends, all listeners are restored automatically and clients can reconnect. Messages and bindings are preserved; the only change is that the migrated queues are now quorum queues.

If the migration fails, each node resumes its own listeners once its own migration work has ended, so a node still preparing or still migrating queues stays closed to clients until it is done. If a node is lost during the migration, see [Node Lost During a Migration](TROUBLESHOOTING.md#node-lost-during-a-migration).

If the node coordinating the migration stops before the migration ends, each other node resumes its own listeners once the queues already given to it have finished migrating. A node that loses its connection to the coordinator keeps its listeners suspended while the coordinator may still be running; it resumes them only if the coordinator turns out to have stopped, or stays out of reach for five minutes. A node that is being drained keeps its listeners suspended. The migration itself is left unfinished; see [Troubleshooting](TROUBLESHOOTING.md).

Because the broker stops accepting connections from every client except the management HTTP API, plan a maintenance window. Clients with automatic reconnection will recover on their own once listeners are restored, but test that behavior before running a production migration.

### The HTTP API stays available

The management HTTP API, and tools built on it, keep working during a migration, and the plugin does not block calls that affect the migrating queues. A queue with messages is migrated by copying its bindings to a temporary quorum queue, shovelling its messages there, deleting the classic queue, declaring the quorum queue under the original name and shovelling the messages back. An empty queue is deleted and redeclared directly. HTTP API calls on a queue in the migrating vhost can break this:

- **Declaring a queue** while its classic queue has been deleted and the quorum queue does not exist yet creates a queue the migration did not expect. The queue can end up still classic.
- **Publishing** can lose messages. A publish while no queue of that name exists is not routed (the API reports `"routed": false`). A publish that reaches the classic queue just before it is deleted is reported as routed and then lost.
- **Getting messages with `ack_requeue_false`, purging or deleting** a migrating queue changes its message count, so the migration's count verification fails and the migration needs a rollback.
- **Binding changes** made after the migration copied a queue's bindings are not carried over to the quorum queue.
- **Shovels and federation links** that connect inside the broker rather than through a listener are not stopped by the migration. That includes existing ones, so they can keep moving messages into or out of the migrating queues.

Until the migration finishes, do not declare, delete, purge, get from, publish to, or change bindings on queues in the migrating vhost through the HTTP API. Pause any automation that does, and stop shovels and federation links that use those queues.

### Unsafe mode

A migration started with `"mode": "unsafe"` (see [HTTP_API.md](HTTP_API.md#start-migration)) keeps every listener open and every client connected, and so needs no maintenance window. In exchange, **it accepts message loss.** It loses no messages only if the publishers and consumers of the queues being migrated are stopped before it starts; coordinating them is left to the application's owners. While clients keep running, the cautions above apply to them too: a message published while a queue's name has no queue is not routed, one published to a queue just before it is deleted is lost, and a consumer's unacknowledged messages on a deleted queue are lost.

An unsafe migration differs from a safe one in these ways:

- It suspends no listeners and closes no connections.
- It takes no snapshots, so it can never be rolled back: the snapshot checks are reported `not_applicable`.
- It verifies no message counts, and `tolerance` cannot be given with it. Each phase's shovel moves as many messages as its source holds when it starts, then deletes itself. A phase whose source stops shrinking for 10 seconds (live publishers can keep it from shrinking even while the shovel runs), or that runs out of time, goes on to delete its source if the source is empty, or if a client was seen publishing to it or consuming from it, which accounts for what is left. Otherwise the queue fails and its source is kept.
- In the second phase, the temporary queue's bindings are removed as soon as the queue under the queue's name has them, so publishers stop routing to the temporary queue before it is deleted. On RabbitMQ 3.13, a channel's first publish to a quorum queue that is being deleted closes the client's connection with an internal error.
- If a client declares the queue's name again while it migrates, as a quorum queue the migration uses that queue; as a classic queue the migration deletes it and declares the quorum queue. If the client declares it again a third time, the migration keeps the client's queue, gives it the queue's bindings, and fails the queue.
- A failed queue does not stop the migration. Its temporary queue, `tmp_<timestamp>_<queue>`, is kept with any messages it holds. Its bindings are moved to the queue under the queue's name, if there is one, so that new messages reach that queue instead; if there is none, the temporary queue keeps them. The migration ends `failed`, never `rollback_pending`, and no other migration can start until it is marked `rollback_skipped`, after you have checked each failed queue and its temporary queue. See [Unsafe Migration Failed](TROUBLESHOOTING.md#unsafe-migration-failed).

---

## Queue Eligibility

A queue is eligible for migration only if it meets all of these criteria:

| Criterion | Requirement |
|-----------|-------------|
| Queue type | Must be a classic queue (`rabbit_classic_queue`). Existing quorum queues are filtered out automatically, which keeps migration idempotent. |
| HA policy | Must have a high-availability policy applied so the queue is mirrored across cluster nodes. Non-mirrored classic queues are not eligible. |
| Not exclusive | Must not be exclusive, because exclusive queues are tied to the lifetime of a specific connection. |
| Durable | Must be durable, because quorum queues are always durable. Transient queues are not eligible. |

### Checking Eligibility

Use the compatibility check endpoint:

```bash
curl -u guest:guest -X POST \
  http://localhost:15672/api/queue-migration/check/%2F
```

This returns counts of the vhost's mirrored classic queues (narrowed by `queue_names` if given, but not by `batch_size` or skipping) and of how many of them are compatible, lists only the unsuitable queues with their reasons, and returns the system check results.

---

## Automatic Argument Conversion

The plugin automatically converts or removes queue arguments during migration to ensure compatibility with quorum queues.

### Argument Conversion Table

| Classic Queue Argument | Quorum Queue Equivalent | Action |
|------------------------|-------------------------|--------|
| `x-queue-type: classic` | `x-queue-type: quorum` | Converted |
| `x-max-priority` | *removed* | Not supported in quorum queues |
| `x-queue-mode` | *removed* | Lazy mode doesn't apply to quorum queues |
| `x-queue-master-locator` | *removed* | Classic queue specific |
| `x-queue-version` | *removed* | Classic queue specific |

### Unsuitable Arguments

Three queue arguments have no safe quorum-queue equivalent, so a queue that uses any of them is marked unsuitable. In every case you can either fix the queue before migration or use `skip_unsuitable_queues` mode to migrate the rest now and come back to it later.

| Argument | Why it is unsuitable | What to do |
|----------|----------------------|------------|
| `x-overflow: reject-publish-dlx` | Quorum queues support only `drop-head` and `reject-publish` overflow, and `reject-publish` provides no dead lettering, so this policy cannot be replicated. | Delete the queue and declare it again without `x-overflow=reject-publish-dlx` (and rethink dead lettering) before migration, or skip the queue. A policy cannot clear this reason; see [`unsuitable_overflow`](SKIP_UNSUITABLE_QUEUES.md#2-unsuitable_overflow). |
| `x-message-ttl` (queue-level TTL) | Messages can expire during the migration window, and expired messages fail the source-vs-destination count check. | Migrate with `allow_message_ttl`, which forces `tolerance` to 100% migration-wide and keeps `x-message-ttl` on the quorum queue (see [HTTP_API](HTTP_API.md)); set a `tolerance` sized to the expected loss; or skip the queue. Removing the policy alone is **not** sufficient: the expiry it already stamped onto buffered messages survives removal and still expires mid-migration, so drain or let the backlog expire first. See [Message Loss and Verification](MESSAGE_LOSS_AND_VERIFICATION.md#a-removed-queue-level-ttl-policy-can-leave-expiring-messages-behind). |
| `x-expires` (queue expiry) | The queue itself can expire and be deleted mid-migration, failing the migration for that queue. | Remove the `x-expires` argument or `expires` policy, or skip the queue. |

A queue whose name is longer than 237 bytes is unsuitable too, whatever its arguments, even if it is empty: see [`name_too_long`](SKIP_UNSUITABLE_QUEUES.md#7-name_too_long).

> [!NOTE]
> A *queue-level* TTL (the `x-message-ttl` row above) is detected and blocked only while the policy or argument is still applied. Two related cases stay invisible to the plugin: TTL set by publishers on individual messages (the `expiration` property), and the absolute expiry a queue-level TTL already stamped onto buffered messages, which survives removal of the policy. Both are common causes of a failed migration; see [Message Loss and Verification](MESSAGE_LOSS_AND_VERIFICATION.md).

### Preserved Arguments

Arguments that are compatible with quorum queues are preserved:
- `x-max-length` - Maximum queue length
- `x-max-length-bytes` - Maximum queue size in bytes
- `x-overflow: drop-head` - Drop oldest messages when limit reached
- `x-overflow: reject-publish` - Reject new messages when limit reached (no DLX)

---

## Policy Applicability After Migration

The migration plugin does not create, modify, or delete policies; it only reads them. However, a queue's *effective* policy can change after migration, because RabbitMQ matches policies to queues by both pattern and queue type, and a policy applies all-or-nothing. As a result, attributes such as `dead-letter-exchange` or `max-length` that were in effect on a classic queue may silently stop applying once the queue is quorum.

Two behaviors combine to cause this.

### Type Scoping

A policy's `apply-to` scope is matched against the queue's type:

- `apply-to: classic_queues` matches only classic queues. The moment a queue becomes `quorum`, it no longer matches, and any attributes defined only in that policy stop applying. The policy itself is unchanged; the queue simply no longer matches it.
- `apply-to: queues` matches all queue types, including quorum, so it continues to apply after migration (subject to the all-or-none rule below).
- `apply-to: quorum_queues` matches only quorum queues.

### All-or-None Applicability

A policy is applicable to a queue only if *every* attribute in its definition is supported by that queue's type (see `rabbit_queue_type:is_policy_applicable/2`). If a policy that otherwise matches a quorum queue, including an `apply-to: queues` policy, contains even one attribute that quorum queues do not support, the entire policy becomes inapplicable, and all of its attributes, including supported ones like `dead-letter-exchange`, are dropped from the queue's effective policy.

Quorum queues do not support these policy attributes:

`max-priority`, `queue-mode`, `single-active-consumer`, `ha-mode`, `ha-params`, `ha-sync-mode`, `ha-promote-on-shutdown`, `ha-promote-on-failure`, `queue-master-locator`, `max-age`, `stream-max-segment-size-bytes`, `initial-cluster-size`.

So a policy that worked for a classic queue may apply nothing at all to the same queue once it is quorum: a `classic_queues`-scoped policy no longer matches by type, and a `queues`-scoped (or `quorum_queues`-scoped) policy that contains even one unsupported attribute, such as an HA attribute, is rejected in full.

### Effective Policy Examples

The following shows the effective policy on a queue named `orders` after it has been migrated to quorum, for policies that all match the queue by pattern:

| Policy definition | `apply-to` | Effective on the migrated (quorum) queue |
|-------------------|------------|-------------------------------------------|
| `{"max-length": 1000}` | `classic_queues` | Not applied (no longer matches by type) |
| `{"max-length": 1000}` | `queues` | Applied: `max-length` in effect |
| `{"max-length": 1000, "ha-mode": "all"}` | `queues` | Not applied: the unsupported `ha-mode` drops the whole policy, including `max-length` |
| `{"max-length": 1000}` | `quorum_queues` | Applied: `max-length` in effect |

### Recommendation

To keep attributes such as `dead-letter-exchange` and `max-length` in effect on quorum queues, define quorum-compatible policies scoped `apply-to: quorum_queues` (or `apply-to: queues`) that contain only attributes supported by quorum queues. Remove HA and other classic-only attributes from any policy that must continue to apply after migration.

Manage these policies in the same place they are defined today (for example application code or infrastructure as code), so they remain the source of truth and do not drift. The plugin deliberately does not generate a companion policy at migration time, because a generated policy cannot stay in sync with externally managed ones.

---

## Client Redeclaration After Migration

After a classic queue is migrated, it keeps its name but its type is now `quorum`, and it carries `x-queue-type: quorum` in its arguments. When a client redeclares that queue, RabbitMQ applies its queue equivalence checks, comparing the arguments the client sends against the arguments of the existing queue. The outcome depends on what the client sends for `x-queue-type`.

### Clients That Omit `x-queue-type`

A client that declares queues **without** an explicit `x-queue-type` argument relies on the virtual host's default queue type. What happens after migration depends on whether a vhost default queue type is set:

- **No vhost default queue type:** the declaration carries no type, and RabbitMQ rejects it because the requested (absent) type is not equivalent to the existing `quorum` type. The redeclaration fails with:

  ```
  406 PRECONDITION_FAILED - inequivalent arg 'x-queue-type' for queue '<name>' in vhost '<vhost>': received none but current is the value 'quorum' of type 'longstr'
  ```

- **Vhost default queue type set to `quorum`:** the broker injects `x-queue-type: quorum` into the declaration, which matches the existing queue, and the redeclaration succeeds.

The connection and channel open successfully in both cases; the failure, when it occurs, is on the queue redeclaration, not on connect.

**Recommendation:** set the virtual host default queue type to `quorum` as part of the migration workflow so that clients which omit `x-queue-type` continue to work after migration. The start endpoint accepts a `set_default_queue_type` option that does this for you when the migration completes successfully; see [HTTP_API](HTTP_API.md). You can also set it independently with `rabbitmqctl update_vhost_metadata` or the management HTTP API.

### Clients That Declare `x-queue-type: classic`

A client that explicitly redeclares the migrated queue as `x-queue-type: classic` is covered by the `quorum_queue.property_equivalence.relaxed_checks_on_redeclaration` setting, which the plugin requires to be enabled before migration (see [Pre-Migration Validation](#pre-migration-validation)). With that setting enabled, redeclaring a migrated queue as `classic` succeeds instead of failing the equivalence check.

Note that this relaxed setting applies only when a client explicitly declares `classic`. It does **not** cover clients that omit `x-queue-type` entirely; those are governed by the vhost default queue type as described above.

### Behavior Summary

For a migrated queue (now `quorum`), redeclaration behaves as follows:

| Client sends | No vhost default | Vhost default `quorum` |
|--------------|------------------|------------------------|
| no `x-queue-type` | `406 PRECONDITION_FAILED` | succeeds |
| `x-queue-type: quorum` | succeeds | succeeds |
| `x-queue-type: classic` | succeeds (relaxed checks) | succeeds (relaxed checks) |

---

## Upgrading the Plugin

**Never upgrade the plugin while a migration is running or while a rollback (a restore from snapshots) is pending.** The one-time fix described below relies on this: when the upgraded plugin first starts, no migration may be in progress, every migration's queue statuses must have stopped changing, and no `migration_<queue name>_p1` or `_p2` shovel may be left. Before an upgrade:

- Wait until `GET /api/queue-migration/status` reports `not_running`.
- If a migration is left `in_progress`, or `interrupted` without a completion time, work through [Coordinator Stopped](TROUBLESHOOTING.md#3-coordinator-stopped) steps 2 to 4 first. On versions before 2.2.0, `not_running` only means that no coordinator holds the migration lock: workers on other nodes may still be migrating that migration's queues after its coordinator stopped. Do not upgrade until its queue statuses have stopped changing and no `migration_<queue name>_p1` or `_p2` shovel is left for its queues. A version before 2.2.0 cannot mark such a record `rollback_skipped`; the upgrade marks it `failed` (see below).
- For each `rollback_pending` migration you restore from its snapshots, do the restore and mark it `rollback_completed` before the upgrade (see [Partial Migration Recovery](TROUBLESHOOTING.md#partial-migration-recovery)). A `rollback_pending` migration you keep as it is is marked `rollback_skipped` after the upgrade: versions before 2.2.0 cannot set `rollback_skipped`, and it refuses starts until it is marked.

Do not upgrade while the cluster is partitioned or a node is down. Then upgrade every node before starting another migration; migrations in a mixed-version cluster are not supported.

Downgrading the plugin is never supported. Once a version has started on a cluster, do not go back to an earlier one.

### One-time fix of records left by an earlier version

Starting with 2.2.0, a start is refused while any migration record is `in_progress`, or `interrupted` without a completion time, and no migration is running (see [Coordinator Stopped](TROUBLESHOOTING.md#3-coordinator-stopped)). Earlier versions do not refuse a start for such a record, so a cluster upgraded from one can hold records that version never finished, for example the record restored from a migration's own snapshots after a rollback, or one whose coordinator stopped.

So the first time 2.2.0 or later starts on a cluster, the plugin marks each of those records `failed` before it reports itself ready on any node. The plugin cannot tell whether the cluster was restored from such a migration's snapshots, so it does not mark it `rollback_completed` or `rollback_skipped`. It records in its own Mnesia table, on every node, that the fix has run, and does not run it again, on any node, after a restart or a plugin disable and enable (only a restore from snapshots taken before 2.2.0, which do not hold that record, makes it run again; see below): a record left `in_progress` after that has really lost its coordinator, and keeps refusing starts. The fix runs once on a fresh install too, finding nothing to change. Because downgrades are not supported, the record that the fix has run stays in place, apart from such a restore.

A record the fix changed is `failed`, its completion time is when the fix ran, and its `error` starts with:

```
Left in_progress by an earlier plugin version, which did not finish it. Marked failed by the one-time fix when version 2.2.0 started on this cluster.
```

(`Left interrupted ...` for an `interrupted` record.) Any error the record already had follows, after `Earlier error:`. Its per-queue records are not changed. The broker log has a `rqm: marked failed N migration(s) left unfinished by an earlier plugin version` warning listing the migration IDs.

A record the fix moved to `failed` needs no status change: `failed` is a normal end state and does not refuse a start. Unlike any other `failed` migration, it can still be marked: `rollback_completed` after a restore from its snapshots, or `rollback_skipped` to record that the cluster is kept as it is. The plugin does not know whether it was rolled back, so it leaves that to you. Its details page in the management UI shows a **Keep Cluster As Is (Skip Rollback)** button, and the status detail has `"failed_by_earlier_version_fix": true`. Check each of its queues still `in_progress` or `failed` with steps 2 to 4 of [Coordinator Stopped](TROUBLESHOOTING.md#3-coordinator-stopped), skipping step 1. In step 4, recover a queue with steps 1 to 3 of [Recovering a Failed Queue](TROUBLESHOOTING.md#recovering-a-failed-queue); marking the migration is optional.

Restoring the cluster from snapshots taken by a version before 2.2.0 brings back that migration's record `in_progress`, and no record that the fix has run. The fix then runs again on the restored cluster and marks the record `failed`; mark it `rollback_completed` as usual.

`rollback_pending` records are not changed: each one still needs an operator to decide whether to restore the cluster from its snapshots, and refuses starts until it is marked.

The plugin creates the table holding that record only while every cluster node is running and connected, so that two sides of a partition cannot each create it; until then each setup attempt fails with `{marker_table_not_created, Reason}` and is retried. If the fix fails, for example because a table is not available, the plugin logs it as a failed setup attempt (`{earlier_version_fix_failed, ...}`), stays `initializing` and retries, then reports `failed` like any other setup failure (see [Plugin Initialization](TROUBLESHOOTING.md#plugin-initialization)). The broker keeps running.

---

## Related Documentation

- **API Reference:** [HTTP_API](HTTP_API.md)
- **API Examples:** [API_EXAMPLES](API_EXAMPLES.md)
- **Skip Unsuitable Queues:** [SKIP_UNSUITABLE_QUEUES](SKIP_UNSUITABLE_QUEUES.md)
- **Troubleshooting:** [TROUBLESHOOTING](TROUBLESHOOTING.md)
- **Configuration:** [CONFIGURATION](CONFIGURATION.md)
