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

If a node's free disk space could not be read within 30 seconds, the refusal says `Unable to determine free disk space on one or more cluster nodes.` instead. That is not a shortage: check that every node is responsive, then start again. Likewise, a node whose memory usage could not be read refuses the start with `Memory usage could not be read on <n> node(s): <nodes>`, not as over the memory limit.

**Understanding Disk Space Requirements:**

Disk usage rises during migration because pre-migration snapshots, the new quorum queues created alongside the classic ones, and messages living in both source and destination during transfer all coexist until garbage collection reclaims the classic segments. The plugin calculates the space it requires as:

```
Required = (total_queue_data × multiplier) + buffer
```

`total_queue_data` is the sum of `message_bytes` for all migratable queues (if a queue does not report its size within 30 seconds, or cannot be asked because its process or node is gone, the check fails and names it, up to 20 queues of each kind; a queue deleted since it was listed counts as empty); `multiplier` is `disk_usage_peak_multiplier` (default 2.0, configurable); and `buffer` is `min_disk_space_buffer` (default 500MB, configurable). For example, 5GB of queue data needs `(5GB × 2.0) + 500MB = 10.5GB`. The 2x multiplier covers holding classic and quorum data at once, with margin from empirical testing.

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
find /var/log/rabbitmq -name '*.log.*' -mtime +7 -delete

# List the queues with no messages and no consumers, one vhost at a time
rabbitmqctl list_queues --quiet --no-table-headers -p <vhost> name messages consumers |
  awk -F '\t' '$2 == 0 && $3 == 0 { print $1 }'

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
  -H 'Content-Type: application/json' \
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
- `over_quorum_length_limit` - A queue holds more messages, or more message bytes, than its quorum queue's length limit, so the quorum queue would drop or refuse the rest. See [`over_quorum_length_limit`](SKIP_UNSUITABLE_QUEUES.md#6-over_quorum_length_limit).
- `name_too_long` - A queue's name is longer than 237 bytes, so the migration's temporary name for it would be longer than a shovel accepts. See [`name_too_long`](SKIP_UNSUITABLE_QUEUES.md#7-name_too_long).
- `unsynchronized` - A mirrored classic queue is not fully synchronized across its replicas.

**Solutions:**

**Option A:** Use skip mode to skip individual unsuitable queues (the migration proceeds with the suitable ones):

```bash
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"skip_unsuitable_queues": true}' \
  http://localhost:15672/api/queue-migration/start
```

**Option B:** For `unsuitable_overflow` specifically, change the queue's overflow behavior before migration. Quorum queues support `drop-head` and `reject-publish`. Delete the queue and declare it again with a supported value, or skip it. A policy cannot clear this reason; see [`unsuitable_overflow`](SKIP_UNSUITABLE_QUEUES.md#2-unsuitable_overflow).

---

#### 6. Too Many Queues

**Error term:** `{too_many_queues, #{queue_count => N, max_queues => Max}}`

**Cause:** The run would migrate more queues than `queue_migration.max_queues_for_migration` allows (default 10000). The count covers only the queues this run will migrate: skipped queues are left out, `queue_names` limits it to the named queues, and `batch_size` caps it. Skip mode does not help, because the limit applies to the run, not to any one queue.

**Solution:** Migrate in batches, or name the queues:

```bash
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"batch_size": 5000, "batch_order": "smallest_first"}' \
  http://localhost:15672/api/queue-migration/start
```

`/check` reports the same limit as the `queue_count` system check.

---

#### 7. Plugin Not Ready On Some Nodes

**Error:** `plugin_not_ready_on_nodes`

**Cause:** The pre-migration validation chain checks every running cluster node, once with the other checks and again after the snapshot checks, and refuses to start the migration unless all nodes confirm the queue-migration plugin is `ready`. A node will be flagged here when its `rqm_init_state` reports `initializing` or `failed`, or when an `erpc:call` to that node returns an error such as `{erpc, timeout}` or `{erpc, noconnection}`.

The error term lists the affected nodes and what each reported, e.g.:

```erlang
{plugin_not_ready_on_nodes,
 [{'rabbit@ip-10-0-1-20', failed},
  {'rabbit@ip-10-0-1-210', {rpc_error, timeout}}]}
```

**Solution:**

For nodes reporting `initializing`, wait up to about 10 minutes after the broker started for the plugin's table-setup retry budget to run out (see [While `initializing`](#while-initializing)) and try again.

For nodes reporting `failed`, recover by running on each affected node:

```bash
rabbitmq-plugins disable rabbitmq_queue_migration
rabbitmq-plugins enable rabbitmq_queue_migration
```

For nodes reporting `{rpc_error, _}`, investigate cluster connectivity and node health before retrying. Errors of this shape commonly indicate a partial network partition or an overloaded node. One that contains `noproc` usually means the plugin failed to start on that node at broker boot: see [After `failed`](#after-failed).

The node that checks the others reports itself `failed` when its own plugin failed to start at broker boot (see [After `failed`](#after-failed)), and `unavailable` when its plugin did not answer, briefly, because a setup attempt was running.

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

**Cause:** In `ebs` snapshot mode, before it starts a migration, each node looks up its data volume with `DescribeVolumes` and sends its `CreateSnapshot` request, tags included, with `DryRun` set, and EC2 refused one of the two on the nodes listed. The credentials need `ec2:DescribeVolumes` to find the volume. Since 2.0.0 the plugin tags its snapshots, so the AWS credentials the plugin uses, normally the EC2 instance role, need `ec2:CreateTags` as well as `ec2:CreateSnapshot`; a role set up for 1.x lacks `ec2:CreateTags`. A tag-scoped policy can also refuse a node whose data volume lacks the tag the policy requires.

**Solution:** Add the permissions shown in [EC2 Setup](EC2_SETUP.md#step-3-attach-permissions-policy), or tag the listed nodes' data volumes as the policy requires, then start the migration again. The broker log on each listed node has EC2's full error. Nothing was disconnected: the check runs before migration preparation.

---

### No AWS Credentials

**Error:** `No AWS credentials could be loaded on N node(s)`

**Cause:** In `ebs` snapshot mode, the plugin signs its EC2 requests with the AWS credentials `rabbitmq_aws` finds: environment variables, the AWS configuration files, or the EC2 instance role through the instance metadata service. None were found on the nodes listed, after more than one attempt, so the snapshot request could not be sent either.

**Solution:** Attach an instance profile whose role has the permissions in [EC2 Setup](EC2_SETUP.md), or check that the nodes can reach the instance metadata service, then start the migration again. Nothing was disconnected: the check runs before migration preparation.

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

**Symptom:** Every request to `/api/queue-migration/*` returns `503 Service Unavailable` with a JSON body whose `status` field is `initializing`, `unavailable` or `failed`.

**Why this happens:** Starting in plugin version 1.1.0, the plugin's Mnesia table setup runs asynchronously after the broker starts so that table-setup failures cannot abort broker boot. Until the tables are ready, and, from 2.2.0, the [one-time fix of records left by an earlier version](MIGRATION_GUIDE.md#one-time-fix-of-records-left-by-an-earlier-version) has run, the plugin's HTTP routes return 503. See [HTTP API: Plugin Initialization States](HTTP_API.md#plugin-initialization-states) for the response contract.

#### While `initializing`

The plugin is still attempting to create and load its Mnesia tables, or, once they are loaded, to run the one-time fix of records left by an earlier version. The retry budget is 10 attempts. An attempt that waits for the plugin's tables waits up to `mnesia_table_loading_retry_timeout` (30 seconds by default), and the next attempt starts 30 seconds after one fails, so the plugin can stay `initializing` for about 10 minutes before it reports `failed`. No operator action is needed; subsequent requests will succeed once the plugin transitions to `ready`.

The most common reasons for the plugin to spend time in `initializing`:

1. **Cluster recovery from a full cluster reboot.** When peer nodes are not yet up, `rabbit_table:wait/1` blocks until peer Mnesia replicas come online. As nodes come up one at a time, the plugin's tables on this node become reachable and the plugin transitions to `ready`.
2. **Slow disc IO during peer Mnesia replication.** Large Mnesia datasets take longer to load.
3. **First start of 2.2.0 or later while a node is down or the cluster is partitioned.** The table that records the one-time fix of records left by an earlier version is created only while every cluster node is running and connected. Each attempt logs `{marker_table_not_created, Reason}` until then.

#### While `unavailable`

The plugin did not report its state within 5 seconds, usually because a setup attempt is running. Retry the request; it is answered once the attempt ends, with `initializing`, `failed` or a normal response.

#### After `failed`

The plugin exhausted its retry budget without completing a setup attempt (loading its tables, then running the one-time fix of records left by an earlier version), or failed to start at all. Common causes:

1. **The broker is using Khepri instead of Mnesia.** This plugin is incompatible with Khepri. Confirm the metadata store with `rabbitmq-diagnostics status` and check the `Metadata Store` field. If the broker is on Khepri, the plugin should be disabled.
2. **Peer Mnesia replicas are permanently unreachable.** A node was forgotten from the cluster but its hostname remains in this node's Mnesia schema, or DNS for cluster peers is broken. Investigate cluster membership with `rabbitmqctl cluster_status`. If a node that held the plugin's tables cannot come back, see [A node holding the plugin's tables cannot come back](#a-node-holding-the-plugins-tables-cannot-come-back).
3. **Mnesia schema is in an inconsistent state.** Examine the broker logs around the plugin start time for `[warning] rqm: schema setup attempt N/10 failed: ...` entries. The error term is the exact `rabbit_table:create/2` or `rabbit_table:wait/1` failure, or `{earlier_version_fix_failed, Reason}` when the tables were ready but the [one-time fix of records left by an earlier version](MIGRATION_GUIDE.md#one-time-fix-of-records-left-by-an-earlier-version) failed. Once the attempts run out, the plugin logs `` [error] rqm: schema setup failed after 10 attempts; plugin entering `failed` state. Last error: ... `` with the last attempt's error.
4. **The plugin failed to start at broker boot.** The body has `attempts` and `max_attempts` both 1, and `error` points to the broker log. The broker keeps running, and its log has an `[error] rqm: the plugin failed to start and is unavailable` entry, preceded by the error that caused it (`rqm: rqm_sup:start_link/0 returned ...` or `rqm: application start raised ...`). On that node, `rabbitmqctl eval 'rqm_init_state:status().'` fails with `noproc`. (On `rabbitmq-plugins enable` on a running broker, a failed start makes the command fail with `could_not_start` instead.)

**Recovery:** Once the underlying issue is resolved (peer replicas are reachable, schema is consistent, etc.), retry initialisation by running:

```bash
rabbitmq-plugins disable rabbitmq_queue_migration
rabbitmq-plugins enable rabbitmq_queue_migration
```

on each broker node. The plugin restarts its state machine from `initializing` and runs the same retry loop.

#### A node holding the plugin's tables cannot come back

Every node in the cluster holds a copy of the plugin's three tables: `queue_migration`, `queue_migration_status` and `queue_migration_meta`. A disc node holds a disc copy; a RAM node holds a copy in memory only, which is empty after it restarts. When the cluster is restarted, or restored from snapshots, without one of its nodes, `rabbitmqctl force_boot` lets RabbitMQ load its own tables but not the plugin's. The plugin waits for the missing node, stays `initializing`, then reports `failed`. Until it reports `ready`, no migration can be marked, and until its tables are loaded, `rabbitmqctl forget_cluster_node` cannot remove the lost node either: it fails with `{failed_to_remove_node, <node>, {no_exists, <table>}}`.

Force-loading makes one node's copy of the tables the copy every surviving node uses, so run it on the surviving disc node that stopped last. Never run it on a RAM node: its copy is empty after a restart, and force-loading it would make every node lose every migration record. Any change that only the lost node recorded is gone, and so is any change another node recorded after the one you force-load on stopped. Do it only once you know the lost node will not come back.

1. On the surviving disc node that stopped last, force-load the plugin's tables. Each one reports `yes`. After a restore from snapshots taken by a plugin version before 2.2.0, `queue_migration_meta` reports `{error,{no_exists,queue_migration_meta}}` instead, because it does not exist yet; the plugin creates it in step 3.
   ```bash
   rabbitmqctl eval '[{T, mnesia:force_load_table(T)} || T <- [queue_migration, queue_migration_status, queue_migration_meta]].'
   ```
2. On the same node, remove the lost node from the cluster. The plugin creates a missing `queue_migration_meta` only while every cluster node is running, and while the lost node is still a member, the pre-migration checks fail with "Some cluster nodes are down. Ensure all cluster nodes are running before migration."

   `forget_cluster_node` also deletes every classic queue whose leader is the lost node, with its messages and bindings, even one with mirrors on the surviving nodes: it promotes a mirror only on a node that is not running. That includes each classic queue the lost node led while the other nodes stopped. First list them in each vhost: they show as `down`, with a pid on the lost node. Record what applications need to declare them again afterwards, including their arguments and bindings:
   ```bash
   rabbitmqctl list_queues --quiet --no-table-headers -p <vhost> name state pid | awk -F '\t' '$2 == "down"'
   ```
   Then forget the lost node:
   ```bash
   rabbitmqctl forget_cluster_node <lost_node>
   ```
3. On each surviving node, restart the plugin, then check that `rabbitmqctl eval 'rqm_init_state:status().'` prints `ready`:
   ```bash
   rabbitmq-plugins disable rabbitmq_queue_migration
   rabbitmq-plugins enable rabbitmq_queue_migration
   ```
4. If you restored the cluster from this migration's snapshots, mark it `rollback_completed`, as in step 4 of [After Failed Migration](#after-failed-migration). Otherwise do not: nothing was rolled back. Follow the recovery for how the migration ended instead: [Recovering a Failed Queue](#recovering-a-failed-queue) for one left `rollback_pending`, or [Node Lost During a Migration](#node-lost-during-a-migration) for one that ended `failed`.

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

**Cause:** A race condition in `mirrored_supervisor:child/2` causes a `badmatch` exception when the same shovel is deleted twice at once, for example by the shovel plugin's periodic cleanup on two nodes. A single crash stops the node's dynamic shovel supervisor, and RabbitMQ does not restart it, so no new shovel can be created on that node.

**Note:** This is fixed by [rabbitmq/rabbitmq-server#15229](https://github.com/rabbitmq/rabbitmq-server/pull/15229), released in RabbitMQ 4.1.8 and 4.2.3. No RabbitMQ 3.13.x release includes it; see [Resolution Paths](OSS_313_KNOWN_ISSUES.md#resolution-paths) for the change to apply to your own build. Amazon MQ for RabbitMQ includes this fix.

**Solution:** The plugin retries creating each shovel (up to 10 attempts, and a second round of up to 10 if the new shovel does not start), so the first line alone is not a failure. The second line is final: that queue is marked failed and the migration ends `rollback_pending`. Then:

1. Wait until `GET /api/queue-migration/status` reports `not_running`. Other queues can still be migrating on that node, and restarting the shovel plugin before then interrupts their shovels.
2. Restart the shovel plugin on the node that logged the failure:
   ```bash
   rabbitmq-plugins disable rabbitmq_shovel
   rabbitmq-plugins enable rabbitmq_shovel rabbitmq_shovel_management
   ```
   Disabling `rabbitmq_shovel` also disables `rabbitmq_shovel_management`, which depends on it, so enable both again. It also stops every other shovel on that node, including ones that are not part of the migration, until the plugin is enabled again.
3. Follow [Rollback and Recovery](#rollback-and-recovery) for the failed queue before starting another migration.

#### 2. Worker Process Crashed

**Log Message:** `rqm: exception in queue '<name>' in vhost '<vhost>' (migration <start time in ms>): ...` or `rqm: worker for queue '<name>' in vhost '<vhost>' (migration <start time in ms>) exited without reporting: ...`

The first line is also logged for handled queue failures; the reason after it identifies the cause, and failures such as `message_count_mismatch` are covered under [Queue Migration Failed](#queue-migration-failed).

**Solution:** The queue is marked failed and the migration ends `rollback_pending`, so interrupting it changes nothing. Check the logs for the reason, then follow [Rollback and Recovery](#rollback-and-recovery). Report the issue if it reproduces.

#### 3. Coordinator Stopped

**Symptom:** The migration shows `in_progress` (or `interrupted`, without a completion time), but `GET /api/queue-migration/status` reports `not_running`, and a new start is refused because the migration did not finish.

**Cause:** The node coordinating the migration was restarted or crashed while it ran, so its record was never finished. The other nodes may still be migrating the queues they were given, and the lost node's shovels can be restarted on another node, so its queues can keep changing after it stopped.

The migration is reported this way only while every cluster node is running and connected. During a partition its coordinator may still be running on the other side.

If the coordinator stopped during preparation, before any queue work started, nothing can be rolled back to its snapshots. What happens to them depends on how it stopped:

- If only the coordinator process ended and its node kept running, each node deletes the snapshot it took, as [SNAPSHOTS.md](SNAPSHOTS.md) describes, and the migration's details list the ones that were kept, with `kept_after_preparation`.
- If the coordinator's node restarted or crashed, the other nodes lost their connection to it, so each keeps its snapshot and logs a warning naming it. When the coordinator's node starts again, before the plugin reports ready, it deletes the snapshot it took, as [SNAPSHOTS.md](SNAPSHOTS.md) describes. If it keeps it, because the setting keeps it, the delete fails, or the snapshot mode changed since the snapshot was taken, it lists it in the migration's details, with `kept_after_preparation`. If it cannot tell whether to delete it, it keeps it and logs a warning naming it. To find a snapshot that was only logged: in `ebs` mode it is tagged `rabbitmq-queue-migration:purpose=pre-migration`. In `tar` mode it is the archive under `/tmp/rabbitmq_migration_snapshots/` on that node, in a directory named for the time it was taken.

Don't restore from any of these. Delete the kept ones by hand once the migration is marked.

Records left this way by a plugin version before 2.2.0 are marked `failed` the first time 2.2.0 or later starts, and do not refuse a start; see [One-time fix of records left by an earlier version](MIGRATION_GUIDE.md#one-time-fix-of-records-left-by-an-earlier-version). Such a record needs no status change, but can still be marked `rollback_completed` after a restore, or `rollback_skipped`, since the plugin does not know whether it was rolled back. For each of its queues still `in_progress` or `failed`, do steps 2 to 4 below, skipping step 1, and in step 4 use steps 1 to 3 of [Recovering a Failed Queue](#recovering-a-failed-queue); marking it is optional.

**Solution:** Do these steps in this order. Don't move or delete any `tmp_` queue before step 4: a shovel may still be moving messages into it.

1. Mark the migration `rollback_skipped` (the **Keep Cluster As Is (Skip Rollback)** button on its details page), so the queues not yet started are skipped. After a restore from its snapshots, mark it `rollback_completed` instead, and stop here.
2. Wait until its queues' statuses stop changing on its details page. If a queue fails meanwhile, the migration becomes `rollback_pending`; mark it `rollback_skipped` again.
3. Check `GET /api/shovels` for shovels named `migration_<queue name>_p1` or `_p2`, and delete any left for its queues.

   A start is refused until steps 2 and 3 are done: while any node still has migration tasks queued or running, or any vhost has a shovel parameter named this way.
4. Check each queue still `in_progress` or `failed` as for [Partial Migration Recovery](#partial-migration-recovery), and recover any messages left in its temporary queue (`tmp_<timestamp>_<queue name>`).

#### 4. Network Issues

**Symptom:** Shovels created but no message transfer

**Solution:** Check network connectivity between the cluster nodes, including the inter-node (distribution) ports, and review firewall rules. Migration shovels use direct connections inside the broker (`amqp:///<URL-encoded vhost>`, for example `amqp:///%2F`), not the AMQP port. The plugin suspends every listener except the management HTTP API's and the clustering listener for the whole migration, so closed AMQP (5672), Prometheus (15692), Web MQTT and Web STOMP ports are expected while a migration runs.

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

**Solution:** See [Message Loss and Verification](MESSAGE_LOSS_AND_VERIFICATION.md#the-message_count_mismatch-error) for how to read the numbers, confirm the cause, recover the failed queue and its `tmp_<timestamp>_<queue name>` queue, and then, if the queue failed in phase one, re-run with an appropriate `tolerance` (or drain the queue first). Before re-running, mark the failed migration `rollback_skipped` (see [Recovering a Failed Queue](#recovering-a-failed-queue)). A re-run does not recover the failed queue for you, and `tolerance` applies to every queue in the run. Do not raise the tolerance to force a migration through when you cannot explain the missing messages.

#### 2. Shovel Transfer Failed

**Cause:** Shovel encountered error during message transfer

**Solution:** A shovel failure sets the migration to `rollback_pending`. The plugin does not roll back automatically, so recovery follows the manual path below. Check the shovel logs for the specific error, then see [Rollback and Recovery](#rollback-and-recovery).

#### 3. Quorum Queue Declaration Failed

**Error term:** an `exit` raised while RabbitMQ starts the new quorum queue, for example:

```
{exit, {exception, {{noproc, {gen_batch_server, call, [ra_log_meta, {store, ...
```

Other quorum queue start-up failures reach the plugin the same way, for example a `function_clause` in `rabbit_quorum_queue`.

**Cause:** RabbitMQ could not start the Ra servers of the temporary quorum queue (phase one), or of the final quorum queue (phase two, or an empty queue's only step). A `noproc` on `ra_log_meta` means the Ra log processes (the WAL, the segment writer and `ra_log_meta`) of one of the queue's nodes were restarting at that moment, usually after one of them crashed. That node is not necessarily the one that logged the failure: check the broker logs of every node for what crashed first. The same restart can also show as a `shutdown` of the `ra_log_meta` call instead of a `noproc`.

One known cause is a race in Ra, the library behind quorum queues: the segment writer can crash with `{badmatch,{error,enoent}}` in `ra_log_segment_writer:handle_cast/2`, on a `truncate_segments` message, apparently when a quorum queue is deleted while the segment writer still has work queued for its log, and the Ra log processes on that node restart. A migration makes this more likely than normal use, because each node deletes temporary quorum queues while it declares quorum queues for other queues, but it remains rare. Ra 2.16.0 fixes it ([rabbitmq/ra#484](https://github.com/rabbitmq/ra/pull/484)); RabbitMQ 4.1.0, which ships Ra 2.16.8, is the first RabbitMQ release with the fix, and RabbitMQ 3.13 ships an earlier Ra. The plugin does not avoid the race: a quorum queue has members on several nodes (three by default, so every node of a three-node cluster), so it would have to stop declarations across the cluster during each delete (#158).

On RabbitMQ 3.13.7 a failure of this kind skips RabbitMQ's own clean-up, so the queue record is left behind, and the Ra servers already started on other nodes can be too. The plugin does not retry the declaration: a retry would find that record and move messages into a quorum queue that may not work. The queue is marked failed and the migration ends `rollback_pending`.

**Solution:** First make sure the Ra log processes are running again on every node: the broker logs show no further WAL or segment writer crashes, and on each node every name in

```bash
rabbitmqctl -n <node> eval '[{N, whereis(N)} || N <- [ra_log_wal, ra_log_segment_writer, ra_log_meta]].'
```

shows a pid, not `undefined`. Then delete the half-declared queue, before you follow [Recovering a Failed Queue](#recovering-a-failed-queue):

- **Phase one:** the half-declared queue is the temporary queue, `tmp_<timestamp>_<queue name>`, and the classic queue still exists.
- **Phase two:** the half-declared queue is the quorum queue under the original name, and the temporary queue holds the messages. Do not move messages into it.
- **Empty queue:** the half-declared queue is the quorum queue under the original name, and there is no temporary queue: an empty queue's classic queue is deleted before its quorum queue is declared. Its bindings were never added, so recreate them from a definitions export made before the migration.

The plugin declares the queue before it adds any binding or starts any shovel, so it is normally empty. Once the migration's listeners have resumed, a publisher using the default exchange can still route messages to a queue under the original name, so check its message count first (`rabbitmqctl list_queues -p <vhost> name type messages`), and move out any messages it holds. Delete it with `rabbitmqctl delete_queue -p <vhost> <queue name>`. This should also stop the queue's Ra servers on its other nodes; confirm it with

```bash
rabbitmqctl -n <node> eval '[N || {N, _} <- ra_directory:list_registered(quorum_queues)].'
```

on every node: no name in the list may end in `_<queue name>`. Remove any that is left on its node, using the name exactly as listed:

```bash
rabbitmqctl -n <node> eval "ra:force_delete_server(quorum_queues, {'<listed name>', node()})."
```

Then follow [Recovering a Failed Queue](#recovering-a-failed-queue): after a phase-two or empty-queue failure no queue is left under the original name.

---

### Node Lost During a Migration

**Symptom:** The migration is `failed` with the error "Node <node> was lost during the migration", or "The migration's dispatch on node <node> failed (<reason>)", and some of its queues are `failed` with "Node <node> was lost during the migration".

**Cause:** After the migration handed out its queues, one of these happened:

- A node went down, was partitioned from the coordinating node, or stopped its plugin or broker app (for example with `rabbitmqctl stop_app`).
- The migration's worker pool was not running on a node.
- Handing out a node's queues failed on that node. The node is still running. The error names the reason, and that node's log has the details.

A node lost after its own queues had finished still fails the migration. This is by design: the coordinator can't tell what the node had left to do.

**What the plugin does:**

- It stops the migration at once. It does not wait for the other nodes: queues they had not started yet are not migrated, and are marked `skipped` with reason `migration_failed`.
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

### Unsafe Migration Failed

**Symptom:** A start is refused with "earlier unsafe migration(s) failed", and `unsafe_failed_migration_ids` lists them. The migration, started with `"mode": "unsafe"`, is `failed`, and some of its queues are `failed`. The broker log has an `rqm: unsafe queue failed | migration_id <id> | queue <queue>` error for each.

**Cause:** A phase of the queue's migration ended with messages left in its source that no client accounts for, or the queue failed for another reason, such as its time budget running out. The migration went on with its other queues.

**What the plugin does:**

- It keeps the queue's source, so no message is deleted. If the first phase failed, the source is the classic queue; if the second failed, it is the temporary queue, and a queue under the original name may exist too, quorum or one a client declared.
- It keeps the temporary queue, `tmp_<timestamp>_<queue>`, with the messages already moved to it. It moves its bindings to the queue under the original name, if there is one, so that new messages reach that queue instead; if there is none, the temporary queue keeps them.
- It ends the migration `failed`, never `rollback_pending`. It took no snapshots, so it cannot be rolled back.

**What to do:**

1. Wait until the migration's queues stop changing: a node still migrating when the migration ended can finish or fail a queue later. A queue that fails after the migration is marked makes it `failed` again.
2. For each failed queue in `GET /api/queue-migration/status/:migration_id`, look at the queue under its original name and at its `tmp_` queue: their types and message counts.
3. Move or consume the messages left in the `tmp_` queue (for example with a shovel to the queue under the original name), then delete it. If the queue under the original name is still classic, it can be migrated again once the migration is marked.
4. Mark the migration `rollback_skipped`: `POST /api/queue-migration/status/:migration_id` with `{"status": "rollback_skipped"}`, or the button on its details page in the management UI. `rollback_completed` is refused with `409 Conflict`.

---

### Migration Interrupted

**Symptom:** Migration status shows "interrupted"

**Cause:** User manually interrupted migration via the interrupt endpoint

**What Happens:**
- Queues actively migrating finish; they can still fail
- Queues not yet started are marked "skipped" with reason "interrupted" when the migration ends `interrupted`. If a queue that was in flight fails instead, the migration ends `rollback_pending`, and the queues that had not started are marked "skipped" too: with reason "interrupted" if the interrupt reached them before the failure, and "migration_failed" if it came after
- Original classic queues remain for queues that were not started
- Completed queues remain as quorum queues

**Recovery:** start a new migration with the same vhost and request body as the interrupted one; idempotency skips the queues already migrated. The script below does that. It reads the vhost from the migration record, and it starts nothing unless the migration really ended `interrupted`. Set:

- `migration_id`: the `id` the start returned, also listed by `GET /api/queue-migration/status`.
- `start_body`: the interrupted migration's request body, or `'{}'` if it was started without one. The status API keeps only its `skip_unsuitable_queues` and `tolerance`; a `tolerance` of `100.0` can also mean it ran with `allow_message_ttl: true`. Every option it ran with is in the INFO log line `rqm: starting migration <start time in ms> for vhost <vhost> with options: ...`, written on the node named in `display_id` at the time shown in `started_at`. The values there are Erlang terms. To turn them into JSON, write atoms such as `smallest_first` and binaries such as `<<"quorum">>` as strings, `[<<"a">>]` as `["a"]`, and leave out any option logged as `undefined`: never send `null`, which is refused with `400`.

Two things to expect from the new start:

- **With `batch_size`, the same body migrates a new batch.** It picks up to `batch_size` of the queues still to migrate, in `batch_order`, not the rest of the interrupted batch. To migrate exactly the queues the interrupt skipped, send them as `queue_names` instead (with no `batch_size`). This lists them:

  ```bash
  curl -sS --fail -u guest:guest http://localhost:15672/api/queue-migration/status/<migration_id> |
    jq -c '[.queues[] | select(any((.skip_reasons // [])[]; . == "interrupted")) | .resource.name]'
  ```
- **It must pass the leader balance check.** When 10 or more queues remain, the start checks that their leaders are balanced across the nodes, and the queues an interrupt leaves behind often are not. A start refused with `400` and `Queue leaders are not balanced` needs the leaders re-balanced:
  1. Confirm every mirror is synchronized first (`rabbitmqctl list_queues -p <vhost> name slave_pids synchronised_slave_pids`). A leader moved onto an unsynchronized mirror loses the messages that mirror lacks.
  2. Re-balance with an anchored pattern that matches the decoded vhost name, for example `rabbitmq-queues rebalance classic --vhost-pattern '^/$'`. An unanchored `'/'` matches every vhost whose name contains a slash.
  3. The moved queues come back with unsynchronized mirrors, which the start refuses (or skips, with `skip_unsuitable_queues`). Run `rabbitmqctl sync_queue -p <vhost> <queue>` on each moved queue that holds messages (see [Unsynchronized Mirrored Queues](#4-unsynchronized-mirrored-queues)), then run the script again.

  One re-balance may still not satisfy the check, which needs the most leaders on a node to be at most 1.6 times the fewest. A re-balance aims only for an even share per node, so 10 leaders split 5/4/1 become 4/4/2, and the start can still be refused.

```bash
#!/usr/bin/env bash
# Requires bash, curl and jq. Run it as a script (bash resume.sh), not pasted
# into an interactive shell: it exits on the first error.
set -o errexit
set -o nounset
set -o pipefail

# Set these first.
declare -r migration_id=''   # the interrupted migration's id
declare -r start_body=''     # its request body, for example '{"batch_size": 50}'; '{}' if it had none
declare -r auth='guest:guest'
declare -r api_url='http://localhost:15672/api/queue-migration'
declare -ri wait_minutes=60  # longer than max_migration_duration_ms, 45 minutes by default

if [[ -z "$migration_id" ]]
then
    echo 'set migration_id' >&2
    exit 1
fi

if [[ -z "$start_body" ]]
then
    echo 'set start_body' >&2
    exit 1
fi

if ! jq -e 'type == "object"' <<< "$start_body" > /dev/null 2>&1
then
    echo 'start_body is not a JSON object' >&2
    exit 1
fi

out=$(mktemp)
readonly out
trap 'rm -f "$out"' EXIT

# Calls the API and prints the response body. On a connection error, or an
# HTTP status of 400 or more, it prints the error to stderr and fails. The
# explicit checks matter because errexit does not apply inside the command
# substitutions this is called from. Works with any curl version.
api() {
    local -i code
    code=$(curl -sS -o "$out" -w '%{http_code}' -u "$auth" "$@") || return

    if (( code >= 400 ))
    then
        echo "HTTP $code: $(< "$out")" >&2
        return 1
    fi

    cat "$out"
}

# Fail at once on a wrong id.
api "$api_url/status/$migration_id" > /dev/null

# Wait until the overall status reports "not_running". An interrupted
# migration holds the migration lock until it has fully finished, and a start
# before then is refused with 400.
declare -ri deadline=$((SECONDS + wait_minutes * 60))
while true
do
    overall=$(api "$api_url/status" | jq -r .status)
    echo "overall status: $overall"
    if [[ "$overall" == not_running ]]
    then
        break
    fi

    if (( SECONDS >= deadline ))
    then
        echo "A migration is still running after $wait_minutes minutes: run this again later" >&2
        exit 1
    fi

    sleep 5
done

details=$(api "$api_url/status/$migration_id")
status=$(jq -r .migration.status <<< "$details")
completed_at=$(jq -r .migration.completed_at <<< "$details")
error=$(jq -c .migration.error <<< "$details")
display_id=$(jq -r .migration.display_id <<< "$details")
vhost=$(jq -r '.migration.vhost | @uri' <<< "$details")   # %2F for "/"
declare -i skipped_by_interrupt
skipped_by_interrupt=$(jq \
    '[.queues[] | select(any((.skip_reasons // [])[]; . == "interrupted"))] | length' \
    <<< "$details")
readonly details status completed_at error display_id vhost skipped_by_interrupt

case "$status" in
    interrupted)
        if [[ "$completed_at" == null ]]
        then
            echo "Migration $display_id stopped without finishing. Check the logs of the" \
                "node named in it, that the listeners are back, and its snapshots" >&2
            exit 1
        fi

        # A migration that ends interrupted has an error-free record and at least
        # one queue skipped by the interrupt.
        if [[ "$error" != null ]] || (( skipped_by_interrupt == 0 ))
        then
            echo "Migration $display_id reads interrupted but did not end that way" \
                "(error: $error). Check how it ended before starting again" >&2
            exit 1
        fi

        echo "Resuming $display_id with $start_body"
        api -X POST -H 'Content-Type: application/json' -d "$start_body" "$api_url/start/$vhost"
        echo
        ;;
    completed)
        echo 'Migration completed: every remaining queue was already in flight, so nothing from it is left to resume'
        ;;
    rollback_pending)
        echo 'Migration ended rollback_pending: recover each failed queue first (see Rollback and Recovery)' >&2
        exit 1
        ;;
    failed)
        echo "Migration failed (error: $error): see Migration Failures" >&2
        exit 1
        ;;
    *)
        echo "Unexpected status '$status' for migration $migration_id" >&2
        exit 1
        ;;
esac
```


If the migration ended `rollback_pending` instead, see [Rollback and Recovery](#rollback-and-recovery); if it ended `failed`, see [Migration Failures](#migration-failures).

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
  -H 'Content-Type: application/json' \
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
  -H 'Content-Type: application/json' \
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
- Migration status set to `rollback_pending`. It stays there until you mark it `rollback_completed` (after a restore) or `rollback_skipped` (after recovering in place), and until then no other migration can start and `GET /api/queue-migration/rollback-pending` keeps returning it with its snapshot list
- Failed queue marked with error details
- A failed queue's migration shovels are normally deleted, but one can be left behind (see [Recovering a Failed Queue](#recovering-a-failed-queue)). The cleanup can finish shortly after the status changes, and the migration keeps its lock until it has (wait for `not_running`). A clear that takes longer than 10 minutes for a phase is left to finish on its own, so the lock can be released while one still runs; check `GET /api/shovels` before recovering the queue
- Listeners are resumed when the migration ends, so clients reconnect and carry on. The snapshots are kept
- Queues that completed are quorum queues. A failed queue is left part-way

**Current State:**
- Automatic rollback is not implemented in this plugin
- Manual intervention required: either restore from snapshots, or recover each failed queue in place. Decide quickly, because clients are back

**Restore from snapshots:**

A restore returns the cluster to the moment this migration run started, after it closed client connections. Know what that undoes before you choose it:

- **Only this run.** A run that ends `completed` or `interrupted` deletes its snapshots unless `cleanup_snapshots_on_success` is `false`, so queues migrated by earlier runs, such as earlier batches, stay quorum queues. With `snapshot_mode = none` there are no snapshots at all.
- **Everything clients did since.** The listeners resumed when the migration ended, so a restore redelivers every message consumed since the run started and loses every message published since, in every vhost. If you may restore, stop clients as soon as the migration ends `rollback_pending`.

1. **Stop RabbitMQ on all nodes**
2. **Restore from snapshots** (EBS or tar - see [Snapshots Guide](SNAPSHOTS.md))
3. **Restart RabbitMQ cluster**
4. **Mark the migration rolled back.** The restored record reads `in_progress`, as it did when the snapshots were taken. If the snapshots were taken by a plugin version before 2.2.0 and the cluster now runs 2.2.0 or later, it reads `failed` instead once the plugin reports `ready`: the [one-time fix](MIGRATION_GUIDE.md#one-time-fix-of-records-left-by-an-earlier-version) runs again on the restored cluster before that. Mark it `rollback_completed` all the same; that works whether it reads `in_progress` or `failed`. Until a `rollback_pending` migration is marked, no other migration can start (see [HTTP API](HTTP_API.md#authentication) for the user it needs):
   ```bash
   curl -u guest:guest -X POST -H 'Content-Type: application/json' \
     -d '{"status":"rollback_completed"}' \
     http://localhost:15672/api/queue-migration/status/<migration_id>
   ```
   Or, on a cluster node, mark it with `rabbitmqctl eval`, which returns `{ok,changed}`. The plugin must report `ready` (`rabbitmqctl eval 'rqm_init_state:status().'`); if it reports `failed`, or the call fails with `noproc` because the plugin failed to start, see [Plugin Initialization](#plugin-initialization). If a node holding the plugin's tables cannot come back, see [A node holding the plugin's tables cannot come back](#a-node-holding-the-plugins-tables-cannot-come-back).
   ```bash
   rabbitmqctl eval 'rqm:mark_rollback_completed(<<"<migration_id>">>).'
   ```
   Note the migration id before the restore: afterwards no migration reads `rollback_pending`, so it can't be looked up that way. For tooling that makes this call, see the notes after `rqm:mark_rollback_completed/1` in [the HTTP API guide](HTTP_API.md#authentication).
5. **Fix the issue that caused failure**
6. **Start new migration when ready**

**When to prefer a snapshot restore:**
- Several queues failed, or you cannot tell how a queue was left
- A failed queue's message order matters, and you cannot stop its clients while you recover it
- Clients were stopped as soon as the migration failed, so a restore loses nothing they did

Neither path is free of duplicates once clients have reconnected: recovering a queue in place can leave duplicates in it, and a restore redelivers what was consumed.

**Note:** Automatic rollback is a feature of Amazon MQ for RabbitMQ and is not planned for this open-source plugin. For tar snapshot restoration, see `priv/tools/restore_snapshot_test.sh` as a starting point.

---

### Recovering a Failed Queue

Recover every failed queue before you start another migration: a re-run never touches a failed queue's temporary quorum queue, `tmp_<timestamp>_<queue name>`. In the API paths below, percent-encode the vhost and every name, for example `%2F` for `/`.

**Find out how the queue was left.** The plugin logs its phases only at debug level, so look at which queues exist, with `rabbitmqctl list_queues -p <vhost> name type messages_ready messages_unacknowledged`, and at the name of any leftover shovel (`_p1` is phase one, `_p2` phase two):

- **The classic queue still exists:** it failed in phase one, moving its messages to the temporary queue.
- **A quorum queue exists under the original name:** it failed in phase two, moving the messages from the temporary queue to the final queue.
- **No queue exists under the original name:** the final quorum queue could not be declared, and the queue's error contains `Cannot declare quorum`. Either an empty queue's classic queue was already deleted, or phase two failed to declare the final queue.

Then:

1. **Make sure no migration shovel is left, for every failed queue.** List `GET /api/parameters/shovel/<vhost>` and look for `migration_<queue name>_p1` or `migration_<queue name>_p2`. Delete one with `DELETE /api/parameters/shovel/<vhost>/<shovel name>`, for example `DELETE /api/parameters/shovel/%2F/migration_orders_p1`. If `rabbitmq_shovel_management` is enabled, also check `GET /api/shovels/<vhost>`: it is the only place a shovel that is still running without its parameter shows up, and the `DELETE` cannot stop that one. Stop it by restarting the shovel plugin, as in [Shovel Creation Failed](#1-shovel-creation-failed). Do not go on while a shovel is left: a `_p1` shovel keeps moving messages from the classic queue into the temporary queue, and once that queue is deleted the shovel discards them as unroutable.
2. **Save, then remove, the temporary queue's bindings.** Save them first (`GET /api/queues/<vhost>/<temporary queue name>/bindings`), because you need them if no queue is left under the original name. They are copies of the original queue's bindings (not its default-exchange routing), so while they exist the temporary queue receives a copy of every message routed through them.
3. **Then, depending on how the queue was left:**
   - **Classic queue exists (phase one).** Every message in the temporary queue must go back to the classic queue: the ones moved before the failure, and any a leftover `_p1` shovel moved later. Some can be duplicates of messages routed to both queues after the listeners resumed. Move them all back, for example with a shovel, then delete the temporary queue. Their order is not kept: these messages were the head of the queue, and they land behind any published since. If order matters, stop the queue's clients, move the classic queue's remaining messages to the end of the temporary queue, then move everything back; or restore from snapshots. A re-run migrates the classic queue again.
   - **Quorum queue under the original name exists (phase two).** The temporary queue can still hold messages that never reached the final queue: all of them if the shovel never started, the rest if it stopped part-way, and those it had checked out, which return when the shovel is deleted. Check its total count (ready plus unacknowledged) once step 1 is done. Move anything left into the quorum queue, accepting that some can be duplicates, and only then delete the temporary queue. A re-run skips the queue, because it is now a quorum queue.
   - **No queue under the original name.** Declare it as a quorum queue with the original queue's arguments, `x-queue-type` set to `quorum` and the classic-only ones left out (see [Automatic Argument Conversion](MIGRATION_GUIDE.md#automatic-argument-conversion)). Take the arguments from a definitions export made before the migration: the API does not return the plugin's stored copy. Recreate its bindings from those saved in step 2, or from the export if there is no temporary queue. Then move any messages in the temporary queue into it, and delete the temporary queue.
4. **Close the migration record.** Once every failed queue is recovered, mark the migration `rollback_skipped`, either with the **Keep Cluster As Is (Skip Rollback)** button on its details page in the management UI, or with the HTTP API. Until then no other migration can start.
   ```bash
   curl -u guest:guest -X POST -H 'Content-Type: application/json' \
     -d '{"status": "rollback_skipped"}' \
     http://localhost:15672/api/queue-migration/status/<migration_id>
   ```
   Its snapshots must not be used afterwards: restoring from them would undo the next migration. They are not deleted automatically, and `GET /api/queue-migration/rollback-pending` no longer lists them. Delete them once you are sure you will not restore from them: in `ebs` mode they are tagged `rabbitmq-queue-migration:purpose=pre-migration` (see [Snapshots](SNAPSHOTS.md)); in `tar` mode they are the archives the migration's details list.

---

### Partial Migration Recovery

**Scenario:** Some queues migrated successfully, some failed

**Status:** Migration shows mix of "completed" and "failed" queues

**Recovery:**

**Option 1: Keep successful migrations, continue with remaining queues**

If only a few queues failed:
1. Investigate the failure cause (check error field in queue status)
2. Recover each failed queue and mark the migration `rollback_skipped` (see [Recovering a Failed Queue](#recovering-a-failed-queue))
3. Fix the underlying issue
4. Start a new migration - idempotency ensures already-migrated queues are skipped

**Note:** A queue left as a classic queue is migrated again. A queue that is now a quorum queue, including one you declared, is not retried.

**Note:** If a queue of the skipped migration still fails afterwards, which can only happen when the migration's coordinating node died without finishing it, the migration goes back to `rollback_pending` and must be marked again.

**Option 2: Roll back this migration run**

Restore from snapshots, which undoes only this run, along with everything clients did since it started (see [Restore from snapshots](#rollback-and-recovery) above):
1. Stop RabbitMQ on all nodes
2. Restore from snapshots (EBS or tar)
3. Restart RabbitMQ cluster
4. Mark the migration `rollback_completed`

> [!CAUTION]
> Recover a failed queue in place only once you know how it was left and have confirmed that no migration shovel remains. Otherwise, restore from snapshots, knowing what a restore undoes.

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
