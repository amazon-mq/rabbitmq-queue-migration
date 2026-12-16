# Troubleshooting Guide - RabbitMQ Queue Migration Plugin

This guide covers potential issues, error messages, and solutions when using the RabbitMQ Queue Migration Plugin.

---

## Table of Contents

1. [Pre-Migration Issues](#pre-migration-issues)
2. [Plugin Initialization](#plugin-initialization)
3. [Migration Failures](#migration-failures)
4. [Post-Migration Issues](#post-migration-issues)
5. [Performance Issues](#performance-issues)
6. [Rollback and Recovery](#rollback-and-recovery)

---

> [!NOTE]
> Users running open-source RabbitMQ 3.13.7 should also review [OSS 3.13.7 Known Issues](OSS_313_KNOWN_ISSUES.md) for upstream issues that affect migration and that this plugin cannot prevent.

---

## Pre-Migration Issues

### Compatibility Check Fails

**Symptom:** Compatibility check returns errors before migration can start

**Possible Causes and Solutions:**

#### 1. Shovel Plugin Not Enabled

**Error:** `shovel_plugin_not_enabled`

**Solution:**
```bash
rabbitmq-plugins enable rabbitmq_shovel
rabbitmq-plugins enable rabbitmq_shovel_management
```

Verify plugins are enabled:
```bash
rabbitmq-plugins list | grep shovel
```

---

#### 2. Insufficient Disk Space

**Error:** `insufficient_disk_space`

**Cause:** Not enough free disk space for snapshots and message transfer

**Understanding Disk Space Requirements:**

Disk usage rises during migration because pre-migration snapshots, the new quorum queues created alongside the classic ones, and messages living in both source and destination during transfer all coexist until garbage collection reclaims the classic segments. The plugin calculates the space it requires as:

```
Required = (total_queue_data × multiplier) + buffer
```

`total_queue_data` is the sum of `message_bytes` for all migratable queues (if a queue does not report its size within 30 seconds, or cannot be asked because its process or node is gone, the check fails and names it); `multiplier` is `disk_usage_peak_multiplier` (default 2.0, configurable); and `buffer` is `min_disk_space_buffer` (default 500MB, configurable). For example, 5GB of queue data needs `(5GB × 2.0) + 500MB = 10.5GB`. The 2x multiplier covers holding classic and quorum data at once, with margin from empirical testing.

Actual peak usage can reach roughly 3-4x when quorum-queue write amplification (Raft log overhead), delayed source cleanup, filesystem fragmentation, and concurrent migrations compound.

**Solution:**

**Check current disk usage:**
```bash
# On each node
df -h /var/lib/rabbitmq

# Check queue data size
du -sh /var/lib/rabbitmq/mnesia/rabbit@*/queues
```

**Free up space:**
```bash
# Remove old log files
find /var/log/rabbitmq -name "*.log.*" -mtime +7 -delete

# Check for unused queues
rabbitmqctl list_queues name messages consumers | grep " 0 0$"

# Increase disk capacity if needed
```

**Adjust worker pool** to reduce concurrent disk usage:
```erlang
% In rabbitmq.conf
queue_migration.worker_pool_max = 8  % Reduce from default 32
```

---

#### 3. Cluster Alarms Active

**Error:** `alarms_active`

**Cause:** Memory or disk alarms are triggered

**Solution:**
```bash
# Check cluster alarms (RabbitMQ 3.13 has no `list_alarms` subcommand;
# alarm state appears under the "Alarms" header in the status output)
rabbitmqctl status | grep -A 2 'Alarms'

# Clear memory alarm (if safe)
rabbitmqctl set_vm_memory_high_watermark 0.6

# Clear disk alarm (after freeing space)
rabbitmqctl set_disk_free_limit 2GB
```

---

#### 4. Unsynchronized Mirrored Queues

**Error:** `unsynchronized_queues`

**Cause:** Classic mirrored queues have unsynchronized mirrors

**Solution:**

**Option A:** Wait for synchronization
```bash
# Check sync status
rabbitmqctl list_queues name slave_pids synchronised_slave_pids

# Force sync (may impact performance)
rabbitmqctl sync_queue <queue_name>
```

**Option B:** Use skip mode
```bash
curl -u guest:guest -X POST \
  -H "Content-Type: application/json" \
  -d '{"skip_unsuitable_queues": true}' \
  http://localhost:15672/api/queue-migration/start
```

Unsynchronized queues will be skipped and can be migrated later after synchronization.

---

#### 5. Unsuitable Queues

**Error term:** `{unsuitable_queues, Details}` (returned from the validation chain in `rqm:start/1` and `rqm:validate_migration/1`)

**Cause:** One or more queues the migration would move have characteristics that prevent migration. The `Details` map contains a `problematic_queues` list, where each entry has a `reason` field. Common reasons:

- `unsuitable_overflow` - A queue uses `x-overflow=reject-publish-dlx`, which is not supported in quorum queues. Quorum queues support `drop-head` and `reject-publish` only.
- `queue_expires` - A queue has an `x-expires` argument or `expires` policy, so the queue itself could expire during migration.
- `message_ttl` - A queue has a queue-level `x-message-ttl` argument or `message-ttl` policy. **Deleting the policy to clear this reason does not make the queue safe to migrate:** the expiry it already stamped onto buffered messages survives removal and still causes `message_count_mismatch`. Migrate with `allow_message_ttl`, set a `tolerance`, or drain first. See [`message_ttl`](SKIP_UNSUITABLE_QUEUES.md#4-message_ttl) and [A removed queue-level TTL policy can leave expiring messages behind](MESSAGE_LOSS_AND_VERIFICATION.md#a-removed-queue-level-ttl-policy-can-leave-expiring-messages-behind).
- `unsynchronized` - A mirrored classic queue is not fully synchronized across its replicas.

**Solutions:**

**Option A:** Use skip mode to skip individual unsuitable queues (the migration proceeds with the suitable ones):

```bash
curl -u guest:guest -X POST \
  -H "Content-Type: application/json" \
  -d '{"skip_unsuitable_queues": true}' \
  http://localhost:15672/api/queue-migration/start
```

**Option B:** For `unsuitable_overflow` specifically, change the queue's overflow behavior before migration. Quorum queues support `drop-head` and `reject-publish`. Either redeclare the queue with the supported value, or set a policy that overrides `x-overflow`.

---

#### 6. Too Many Queues

**Error term:** `{too_many_queues, #{queue_count => N, max_queues => Max}}`

**Cause:** The run would migrate more queues than `queue_migration.max_queues_for_migration` allows (default 10000). The count covers only the queues this run will migrate: skipped queues are left out, `queue_names` limits it to the named queues, and `batch_size` caps it. Skip mode does not help, because the limit applies to the run, not to any one queue.

**Solution:** Migrate in batches, or name the queues:

```bash
curl -u guest:guest -X POST \
  -H "Content-Type: application/json" \
  -d '{"batch_size": 5000, "batch_order": "smallest_first"}' \
  http://localhost:15672/api/queue-migration/start
```

`/check` reports the same limit as the `queue_count` system check.

---

#### 7. Plugin Not Ready On Some Nodes

**Error:** `plugin_not_ready_on_nodes`

**Cause:** The pre-migration validation chain checks every running cluster node and refuses to start the migration unless all nodes confirm the queue-migration plugin is `ready`. A node will be flagged here when its `rqm_init_state` reports `initializing` or `failed`, or when an `erpc:call` to that node returns an error such as `{erpc, timeout}` or `{erpc, noconnection}`.

The error term lists the affected nodes and what each reported, e.g.:

```erlang
{plugin_not_ready_on_nodes,
 [{'rabbit@ip-10-0-1-20', failed},
  {'rabbit@ip-10-0-1-210', {rpc_error, timeout}}]}
```

**Solution:**

For nodes reporting `initializing`, wait up to 5 minutes for the plugin's table-setup retry budget to complete and try again.

For nodes reporting `failed`, recover by running on each affected node:

```bash
rabbitmq-plugins disable rabbitmq_queue_migration
rabbitmq-plugins enable rabbitmq_queue_migration
```

For nodes reporting `{rpc_error, _}`, investigate cluster connectivity and node health before retrying. Errors of this shape commonly indicate a partial network partition or an overloaded node.

See [Plugin Initialization](#plugin-initialization) for the full lifecycle of `initializing` and `failed` states.

---

#### 8. Shovel Supervisor Not Running

**Error:** `shovel_supervisor_not_running`

The rabbitmq_shovel plugin's dynamic shovel supervisor has stopped on the nodes listed as `stopped`, or those listed as `no answer` did not reply in time. On RabbitMQ 3.13, a shovel supervisor crash (see [Known Issues on Open-Source RabbitMQ 3.13.7](OSS_313_KNOWN_ISSUES.md)) can stop it on a node for good. No shovel can start there afterwards, so every non-empty queue that node leads would fail to migrate.

**Solution:** restart the shovel plugin on each node listed (run on that node, or pass `-n <node>`):
```bash
rabbitmq-plugins disable rabbitmq_shovel
rabbitmq-plugins enable rabbitmq_shovel
# if it was enabled before:
rabbitmq-plugins enable rabbitmq_shovel_management
```
This leaves queues alone. If the plugin does not come back, restart RabbitMQ on that node (`rabbitmqctl stop_app`, then `rabbitmqctl start_app`). Restarting RabbitMQ restarts the node's queue mirrors, which may then need to synchronize before the next start.

---

### EC2 Refused the EBS Snapshot Dry Run

**Error:** `EC2 refused the EBS snapshot dry run (UnauthorizedOperation) on N node(s)`

**Cause:** In `ebs` snapshot mode, the plugin sends each node's `CreateSnapshot` request, tags included, with `DryRun` set before it starts a migration, and EC2 refused it on the nodes listed. Since 2.0.0 the plugin tags its snapshots, so the AWS credentials the plugin uses, normally the EC2 instance role, need `ec2:CreateTags` as well as `ec2:CreateSnapshot`; a role set up for 1.x lacks `ec2:CreateTags`. A tag-scoped policy can also refuse a node whose data volume lacks the tag the policy requires.

**Solution:** Add the permissions shown in [EC2 Setup](EC2_SETUP.md#step-3-attach-permissions-policy), or tag the listed nodes' data volumes as the policy requires, then start the migration again. The broker log on each listed node has EC2's full error. Nothing was disconnected: the check runs before migration preparation.

---

### EBS Data Volume Not Found

**Error:** `The EBS data volume to snapshot was not found on N node(s)`

**Cause:** In `ebs` snapshot mode, each node looks up its RabbitMQ data volume with `DescribeVolumes` before a migration starts. EC2 listed the instance's volumes, but none, or more than one, has the device set in `queue_migration.ebs_volume_device`, so the real snapshot would fail too. The reason is shown for each listed node:

- `no attached EBS volume has device ...`: the setting does not match the device name EC2 reports for the data volume's attachment. EC2 reports the name the volume was attached with, such as `/dev/sdh`, not the NVMe name the operating system shows, such as `/dev/nvme1n1`.
- `N attached EBS volumes have device ...`: more than one attached volume reports that device name. The plugin snapshots exactly one volume.

**Solution:** Set `queue_migration.ebs_volume_device` in `rabbitmq.conf` on the listed nodes to the device name that `aws ec2 describe-volumes --filters Name=attachment.instance-id,Values=<instance-id>` shows for the data volume, or use another [snapshot mode](SNAPSHOTS.md). The setting is read from `rabbitmq.conf` when the node starts, so restart each changed node, then start the migration again. Nothing was disconnected: the check runs before migration preparation.

Other volume discovery failures, such as no instance ID from the instance metadata service or no volumes listed at all, can be transient. They are logged as warnings and do not block a start.

---

### Network Partition Detected

**Error:** `partitions_detected`

**Cause:** RabbitMQ has detected a network partition between cluster nodes.

**Solution:**

```bash
# Check partition state
rabbitmqctl cluster_status
```

How to recover depends on your cluster's `cluster_partition_handling` strategy and which side of the partition you trust. See the [RabbitMQ partitions documentation](https://www.rabbitmq.com/docs/partitions) for resolution procedures appropriate to each strategy. **Do not attempt migration during partition** - resolve the partition first.

---

## Plugin Initialization

### Plugin returns 503 from every endpoint

**Symptom:** Every request to `/api/queue-migration/*` returns `503 Service Unavailable` with a JSON body whose `status` field is `initializing` or `failed`.

**Why this happens:** Starting in plugin version 1.1.0, the plugin's Mnesia table setup runs asynchronously after the broker starts so that table-setup failures cannot abort broker boot. Until the tables are ready, the plugin's HTTP routes return 503. See [HTTP API: Plugin Initialization States](HTTP_API.md#plugin-initialization-states) for the response contract.

#### While `initializing`

The plugin is still attempting to create and load its Mnesia tables. The retry budget is 10 attempts of 30 seconds each, totalling 5 minutes. No operator action is needed; subsequent requests will succeed once the plugin transitions to `ready`.

The most common reasons for the plugin to spend time in `initializing`:

1. **Cluster recovery from a full cluster reboot.** When peer nodes are not yet up, `rabbit_table:wait/1` blocks until peer Mnesia replicas come online. As nodes come up one at a time, the plugin's tables on this node become reachable and the plugin transitions to `ready`.
2. **Slow disc IO during peer Mnesia replication.** Large Mnesia datasets take longer to load.

#### After `failed`

The plugin exhausted its retry budget without ever loading its tables. Common causes:

1. **The broker is using Khepri instead of Mnesia.** This plugin is incompatible with Khepri. Confirm the metadata store with `rabbitmq-diagnostics status` and check the `Metadata Store` field. If the broker is on Khepri, the plugin should be disabled.
2. **Peer Mnesia replicas are permanently unreachable.** A node was forgotten from the cluster but its hostname remains in this node's Mnesia schema, or DNS for cluster peers is broken. Investigate cluster membership with `rabbitmqctl cluster_status`.
3. **Mnesia schema is in an inconsistent state.** Examine the broker logs around the plugin start time for `[error] rqm: schema setup attempt N/10 failed: ...` entries. The error term is the exact `rabbit_table:create/2` or `rabbit_table:wait/1` failure.

**Recovery:** Once the underlying issue is resolved (peer replicas are reachable, schema is consistent, etc.), retry initialisation by running:

```bash
rabbitmq-plugins disable rabbitmq_queue_migration
rabbitmq-plugins enable rabbitmq_queue_migration
```

on each broker node. The plugin restarts its state machine from `initializing` and runs the same retry loop.

---

## Migration Failures

### Migration Stuck "In Progress"

**Symptom:** Migration shows "in_progress" but no queues completing

**Diagnosis:**
```bash
# Check migration status
curl -u guest:guest \
  http://localhost:15672/api/queue-migration/status/<migration_id>

# Check broker logs
tail -f /var/log/rabbitmq/rabbit@<node>.log | grep rqm

# Check shovel status
curl -u guest:guest http://localhost:15672/api/shovels
```

**Possible Causes:**

#### 1. Shovel Creation Failed

**Log Messages:**
- `rqm: exception creating shovel <name>: <reason>, retrying (N attempts left)`
- `rqm: failed to create shovel <name> after all retries`

**Cause:** A race condition in `mirrored_supervisor:child/2` causes a `badmatch` exception during shovel cleanup. If this occurs frequently enough, the shovel supervisor exceeds its restart intensity and stops, preventing new shovels from being created.

**Note:** This is fixed in RabbitMQ 4.1.x and later via [rabbitmq/rabbitmq-server#15229](https://github.com/rabbitmq/rabbitmq-server/pull/15229). On RabbitMQ 3.13.x this fix must be backported manually. Amazon MQ for RabbitMQ includes this fix.

**Solution:** Plugin has automatic retry (10 attempts). If still failing:
```bash
# Restart shovel plugin
rabbitmq-plugins disable rabbitmq_shovel
rabbitmq-plugins enable rabbitmq_shovel
```

#### 2. Worker Process Crashed

**Log Message:** `rqm: exception in queue '<name>' in vhost '<vhost>' (migration <start time in ms>): ...` or `rqm: worker for queue '<name>' in vhost '<vhost>' (migration <start time in ms>) exited without reporting: ...`

The first line is also logged for handled queue failures; the reason after it identifies the cause, and failures such as `message_count_mismatch` are covered under [Queue Migration Failed](#queue-migration-failed).

**Solution:** The queue is marked failed and the migration ends `rollback_pending`, so interrupting it changes nothing. Check the logs for the reason, then follow [Rollback and Recovery](#rollback-and-recovery). Report the issue if it reproduces.

#### 3. Coordinator Stopped

**Symptom:** The migration shows `in_progress` (or `interrupted`, without a completion time), but `GET /api/queue-migration/status` reports `not_running`, and a new start is refused because the migration did not finish.

**Cause:** The node coordinating the migration was restarted or crashed while it ran, so its record was never finished. The other nodes may still be migrating the queues they were given, and the lost node's shovels can be restarted on another node, so its queues can keep changing after it stopped.

The migration is reported this way only while every cluster node is running and connected. During a partition its coordinator may still be running on the other side.

**Solution:** Do these steps in this order. Don't move or delete any `tmp_` queue before step 4: a shovel may still be moving messages into it.

1. Mark the migration `rollback_skipped` (the **Keep Cluster As Is (Skip Rollback)** button on its details page), so the queues not yet started are skipped. After a restore from its snapshots, mark it `rollback_completed` instead, and stop here.
2. Wait until its queues' statuses stop changing on its details page. If a queue fails meanwhile, the migration becomes `rollback_pending`; mark it `rollback_skipped` again.
3. Check `GET /api/shovels` for shovels named `migration_<queue name>_p1` or `_p2`, and delete any left for its queues.
4. Check each queue still `in_progress` or `failed` as for [Partial Migration Recovery](#partial-migration-recovery), and recover any messages left in its temporary queue (`tmp_<timestamp>_<queue name>`).

#### 4. Network Issues

**Symptom:** Shovels created but no message transfer

**Solution:** Check network connectivity between the cluster nodes, including the inter-node (distribution) ports, and review firewall rules. Migration shovels use direct connections inside the broker (`amqp:///<URL-encoded vhost>`, for example `amqp:///%2F`), not the AMQP port. The plugin suspends every listener except the HTTP(S) and clustering listeners for the whole migration, so a closed AMQP port 5672 is expected while a migration runs.

---

### Queue Migration Failed

**Status:** `failed` in queue status

**Cause:** Individual queue migration encountered an error

**Diagnosis:**
```bash
# Get queue details
curl -u guest:guest \
  http://localhost:15672/api/queue-migration/status/<migration_id>

# Check error field for specific queue
```

**Possible Failure Reasons:**

#### 1. Message Count Mismatch

**Error term:** `{message_count_mismatch, Expected, Actual, Diff}`

**Log line:**
```
[error] rqm: message count under-delivery exceeds tolerance (0.0%) - Expected: 9118, Actual: 2137, Diff: 6981
```

**Status text:** `message count mismatch (expected: 9118, actual: 2137, diff: 6981)`

**Cause:** The destination queue ended up with fewer (or more) messages than the source, by more than the configured tolerance. On a large under-delivery the usual culprit is message expiry from a TTL, most often on a dead-letter or `_error` queue. This has two forms: publisher-set per-message TTL (the `expiration` property), and a queue-level TTL whose stamped expiry survives even after you delete the `message-ttl` policy or `x-message-ttl` argument. If you cleared a TTL policy before migrating and the check then passed, this is very likely your cause: see [A removed queue-level TTL policy can leave expiring messages behind](MESSAGE_LOSS_AND_VERIFICATION.md#a-removed-queue-level-ttl-policy-can-leave-expiring-messages-behind).

**Solution:** See [Message Loss and Verification](MESSAGE_LOSS_AND_VERIFICATION.md#the-message_count_mismatch-error) for how to read the numbers, confirm the cause, and re-run with an appropriate `tolerance` (or drain the queue first). Before re-running, mark the failed `rollback_pending` migration `rollback_skipped` (see [Partial Migration Recovery](#partial-migration-recovery)). Do not raise the tolerance to force a migration through when you cannot explain the missing messages.

#### 2. Shovel Transfer Failed

**Cause:** Shovel encountered error during message transfer

**Solution:** A shovel failure sets the migration to `rollback_pending`. The plugin does not roll back automatically, so recovery follows the manual path below. Check the shovel logs for the specific error, then see [Rollback and Recovery](#rollback-and-recovery).

---

### Node Lost During a Migration

**Symptom:** The migration is `failed` with the error "Node <node> was lost during the migration", or "The migration's dispatch on node <node> failed (<reason>)", and some of its queues are `failed` with "Node <node> was lost during the migration".

**Cause:** After the migration handed out its queues, one of these happened:

- A node went down, was partitioned from the coordinating node, or stopped its plugin or broker app (for example with `rabbitmqctl stop_app`).
- The migration's worker pool was not running on a node.
- Handing out a node's queues failed on that node. The node is still running. The error names the reason, and that node's log has the details.

A node lost after its own queues had finished still fails the migration. This is by design: the coordinator can't tell what the node had left to do.

**What the plugin does:**

- It stops the migration at once. It does not wait for the other nodes: queues they had not started yet are not migrated.
- It ends the migration `failed`. Every node of the migration that is not connected by then is taken as lost too.
- It marks each lost node's unfinished queues failed. These are the queues the node reported taking. If the node was lost before it reported them, they are the unfinished queues it leads. A queue that ended meanwhile keeps its status.
- It clears the migration shovels of the queues it marked failed. It then releases the migration lock.
- It keeps the snapshots taken in preparation. The migration's status lists them.
- Each node resumes its listeners once its own migration work has ended.

**What to check before starting again:**

1. **Shovels.** A `migration_<queue>_p1` or `migration_<queue>_p2` shovel that remains for a queue marked failed does not end by itself, so delete it rather than wait for it: `DELETE /api/parameters/shovel/<vhost>/<name>`, with the vhost and name percent-encoded (`/` is `%2F`).
2. **Queues on the other nodes.** Queues those nodes were already migrating may still finish after the migration is marked `failed`. Wait until their `migration_*` shovels are gone (`GET /api/shovels`), then check every queue in the vhost: its type, its message count, and whether a `tmp_` queue is left over.
3. **The lost node.** Bring it back and confirm that the cluster has no partition. After a partition, Mnesia stays partitioned until a node restarts, so restart the node that was cut off. Records written on its side during the partition may not reach the other nodes. Read the migration's status again after the restart.
4. **Recovery.** Fix each queue the migration left half done, or restore from the kept snapshots (see [Rollback and Recovery](#rollback-and-recovery)).

---

### Migration Interrupted

**Symptom:** Migration status shows "interrupted"

**Cause:** User manually interrupted migration via the interrupt endpoint

**What Happens:**
- Queues actively migrating complete normally
- Queues not yet started are marked "skipped" with reason "interrupted"
- Original classic queues remain for skipped queues
- Completed queues remain as quorum queues

**Recovery:**
```bash
# Repeat until the overall status reports "not_running". An interrupted
# migration holds the migration lock until it has fully finished, and a start
# before then is refused with 400.
curl -u guest:guest \
  http://localhost:15672/api/queue-migration/status

# Do not continue if the migration ended "rollback_pending": a queue that was
# in flight can still fail after an interrupt. See Rollback and Recovery below.
curl -u guest:guest \
  http://localhost:15672/api/queue-migration/status/<migration_id>

# Start new migration for remaining queues
# Idempotency ensures already-migrated queues are skipped
curl -u guest:guest -X POST \
  http://localhost:15672/api/queue-migration/start
```

If the migration ended `rollback_pending` instead, see [Rollback and Recovery](#rollback-and-recovery).

---

## Post-Migration Issues

### Queue Attributes (DLX, max-length) No Longer In Effect

**Symptom:** After a successful migration, attributes such as `dead-letter-exchange`, `max-length`, or `message-ttl` that were in effect on a queue via a policy are no longer applied to the migrated (now quorum) queue. The queue's effective policy is empty or missing attributes it had as a classic queue.

**Cause:** RabbitMQ matches policies to queues by both pattern and queue type, and a policy applies all-or-nothing. A policy scoped `apply-to: classic_queues` stops matching once the queue is quorum. A policy scoped `apply-to: queues` (or `quorum_queues`) that contains even one attribute quorum queues do not support (for example `ha-mode`) becomes inapplicable in full, dropping its supported attributes too.

**Resolution:** Define quorum-compatible policies scoped `apply-to: quorum_queues` (or `apply-to: queues`) containing only attributes supported by quorum queues, and remove classic-only attributes such as HA settings. See [Policy Applicability After Migration](MIGRATION_GUIDE.md#policy-applicability-after-migration) in the Migration Guide for the full behavior, the list of unsupported attributes, and effective-policy examples.

### Queue Redeclaration Fails With 406 PRECONDITION_FAILED

**Symptom:** After a successful migration, a client fails to redeclare a migrated queue with:

```
406 PRECONDITION_FAILED - inequivalent arg 'x-queue-type' for queue '<name>' in vhost '<vhost>': received none but current is the value 'quorum' of type 'longstr'
```

The connection and channel open normally; only the queue declaration fails.

**Cause:** The queue is now `quorum`, but the client declares it without an explicit `x-queue-type` and the virtual host has no default queue type set, so the declaration carries no type and fails the equivalence check against the existing `quorum` queue.

**Resolution:** Set the virtual host default queue type to `quorum` (via the `set_default_queue_type` migration option, `rabbitmqctl update_vhost_metadata`, or the management HTTP API). See [Client Redeclaration After Migration](MIGRATION_GUIDE.md#client-redeclaration-after-migration) in the Migration Guide for the full behavior matrix and recommendations.

---

## Performance Issues

### Migration Taking Longer Than Expected

**Symptom:** Migration duration is longer than desired

**Solution:**

Use batch migration to control migration scope:
```bash
curl -u guest:guest -X POST \
  -H "Content-Type: application/json" \
  -d '{"batch_size": 50, "batch_order": "smallest_first"}' \
  http://localhost:15672/api/queue-migration/start
```

Batching lets you migrate in smaller increments, spread the work across multiple maintenance windows, and reduce resource pressure on the cluster.

---

### High Memory Usage

**Symptom:** Memory alarms triggered during migration

**Solution:**

Migrate in smaller batches to reduce concurrent resource usage:
```bash
curl -u guest:guest -X POST \
  -H "Content-Type: application/json" \
  -d '{"batch_size": 10}' \
  http://localhost:15672/api/queue-migration/start
```

If memory alarms persist, increase the memory limit:
```erlang
% In rabbitmq.conf
vm_memory_high_watermark.relative = 0.6
```

---

### High Disk I/O

**Symptom:** Slow migration with high disk wait times

**Cause:** Quorum queues writing to disk, snapshots being created

**Recommendations:** Use SSD storage with sufficient I/O capacity, migrate during low-traffic periods, and use batch migration to reduce concurrent disk operations.

---

## Rollback and Recovery

**Note:** Migration failures requiring rollback are rare. The plugin's comprehensive pre-migration validation prevents most issues before migration starts.

### After Failed Migration

**Scenario:** Migration failed with status `rollback_pending` (rare edge case)

**What Happens:**
- Migration status set to `rollback_pending`
- Failed queue marked with error details
- Shovels cleaned up automatically; the cleanup can finish shortly after the status changes, and the migration keeps its lock until it has (wait for `not_running`)
- Destination quorum queues remain (not automatically deleted)
- Classic queues remain with original data

**Current State:**
- Automatic rollback is not implemented in this plugin
- Manual intervention required to clean up

**Manual Recovery:**

Since automatic rollback is not implemented in this plugin, the safest recovery method is to restore from snapshots:

1. **Stop RabbitMQ on all nodes**
2. **Restore from snapshots** (EBS or tar - see [Snapshots Guide](SNAPSHOTS.md))
3. **Restart RabbitMQ cluster**
4. **Mark the migration `rollback_completed`** with `POST /api/queue-migration/status/<migration_id>` and the body `{"status": "rollback_completed"}` (see [HTTP API](HTTP_API.md#authentication)). Until a `rollback_pending` migration is marked, no other migration can start
5. **Fix the issue that caused failure**
6. **Start new migration when ready**

**Why snapshot restore is recommended:**
- Migration state is complex (some queues completed, some failed at different phases)
- Failed queues may have temporary queues with `tmp_<timestamp>_` prefix
- Classic queues may have been deleted during phase 1
- Manual cleanup is error-prone and risks data loss

**Note:** Automatic rollback is a feature of Amazon MQ for RabbitMQ and is not planned for this open-source plugin. For tar snapshot restoration, see `priv/tools/restore_snapshot_test.sh` as a starting point.

---

### Partial Migration Recovery

**Scenario:** Some queues migrated successfully, some failed

**Status:** Migration shows mix of "completed" and "failed" queues

**Recovery:**

**Option 1: Keep successful migrations, continue with remaining queues**

If only a few queues failed:
1. Investigate the failure cause (check error field in queue status)
2. Fix the underlying issue
3. Mark the failed migration `rollback_skipped`, either with the **Keep Cluster As Is (Skip Rollback)** button on its details page in the management UI, or with the HTTP API:
   ```bash
   curl -u guest:guest -X POST -H "Content-Type: application/json" \
     -d '{"status": "rollback_skipped"}' \
     http://localhost:15672/api/queue-migration/status/<migration_id>
   ```
   While a migration is `rollback_pending`, no other migration can start. Skipping the rollback means its snapshots must not be used afterwards: restoring from them would undo the next migration.
4. Start a new migration - idempotency ensures already-migrated queues are skipped

**Note:** A new migration does not recover the failed queues. A queue that failed may be left in an inconsistent state: its messages may be in a temporary quorum queue named `tmp_<timestamp>_<queue name>`, and its classic queue may already be deleted, in which case no later migration selects it. Check each failed queue in the migration's details, and move any messages left in its temporary queue back by hand (for example with a shovel) before deleting the temporary queue.

**Note:** A skipped migration's snapshots are not deleted automatically, and `GET /api/queue-migration/rollback-pending` no longer lists them. Delete them once you are sure you will not restore from them: in `ebs` mode they are tagged `rabbitmq-queue-migration:purpose=pre-migration` (see [Snapshots](SNAPSHOTS.md)); in `tar` mode they are the archives the migration's details list.

**Note:** If a queue of the skipped migration still fails afterwards, which can only happen when the migration's coordinating node died without finishing it, the migration goes back to `rollback_pending` and must be marked again.

**Option 2: Full rollback to pre-migration state**

Restore from snapshots (only reliable method):
1. Stop RabbitMQ on all nodes
2. Restore from snapshots (EBS or tar)
3. Restart RabbitMQ cluster

> [!CAUTION]
> Manual cleanup of failed queues is not recommended due to complex migration state.

---

## Getting Help

### Enable Debug Logging

```erlang
% In rabbitmq.conf
log.console.level = debug
```

Or dynamically:
```bash
rabbitmqctl set_log_level debug
```

**Note:** Debug logging is very verbose. Use only for troubleshooting.

---

### Collect Diagnostic Information

When reporting issues, include:

1. **Migration Status:**
```bash
curl -u guest:guest \
  http://localhost:15672/api/queue-migration/status/<migration_id>
```

2. **Broker Logs:**
```bash
tail -1000 /var/log/rabbitmq/rabbit@<node>.log | grep rqm
```

3. **Cluster Status:**
```bash
rabbitmqctl cluster_status
rabbitmqctl status | grep -A 2 'Alarms'
```

4. **Queue Information:**
```bash
rabbitmqctl list_queues name type messages
```

5. **Shovel Status:**
```bash
curl -u guest:guest http://localhost:15672/api/shovels
```

6. **Configuration:**
```bash
rabbitmqctl environment | grep queue_migration
```

---

## Additional Resources

- **HTTP API Documentation:** HTTP_API.md
- **Architecture Details:** ../AGENTS.md
- **EC2 Setup Guide:** EC2_SETUP.md
- **Integration Testing:** INTEGRATION_TESTING.md
