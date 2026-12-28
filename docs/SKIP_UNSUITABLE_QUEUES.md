# Skip Unsuitable Queues Feature Guide

This guide explains the skip unsuitable queues feature, when to use it, and how to handle skipped queues.

---

## Overview

The skip unsuitable queues feature allows migrations to proceed by skipping queues that fail validation checks, rather than blocking the entire migration. This enables incremental migrations where you can migrate suitable queues immediately and address problematic queues separately.

---

## When to Use

### Recommended Scenarios

1. **Large deployments with mixed queue types**
   - Some queues have unsuitable configurations
   - Want to migrate the majority without fixing every issue first

2. **Incremental migration approach**
   - Migrate what's possible now
   - Fix problematic queues later
   - Migrate remaining queues in subsequent runs

3. **Testing migrations**
   - Want to see which queues would be skipped
   - Validate migration works for suitable queues
   - Identify issues before full migration

### When NOT to Use

1. **Small deployments** - Better to fix all issues first
2. **Critical queues** - If skipped queues are business-critical, fix them first
3. **Strict requirements** - If all queues must migrate together

---

## How to Enable

### Via HTTP API

```bash
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"skip_unsuitable_queues": true}' \
  http://localhost:15672/api/queue-migration/start
```

### Via Web UI

1. Navigate to Admin → Queue Migration
2. Check the "Skip unsuitable queues" checkbox
3. Click "Start Migration"

### Via Compatibility Check

```bash
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"skip_unsuitable_queues": true}' \
  http://localhost:15672/api/queue-migration/check/%2F
```

This shows which queues would be unsuitable without starting migration.

---

## Skip Reasons

Queues can be skipped for the following reasons.

The queue count limit (`max_queues_for_migration`) is not a skip
reason. It applies to the queues a run will migrate, after skipped
queues are left out, so skip mode cannot get past it. A run over the
limit fails with a 400 `too_many_queues` error. Use `batch_size` or
`queue_names` to migrate fewer queues per run.

### 1. `unsynchronized`

**Cause:** Classic mirrored queue has unsynchronized mirrors

**Impact:** Queue data may not be fully replicated

**Resolution:**
```bash
# Wait for synchronization
rabbitmqctl list_queues name synchronised_slave_pids

# Force sync (may impact performance)
rabbitmqctl sync_queue <queue_name>

# Then migrate in subsequent run
```

---

### 2. `unsuitable_overflow`

**Cause:** Queue has `overflow: reject-publish-dlx` argument

**Why Unsuitable:** This overflow policy is incompatible with quorum queues

**Resolution:**

**Option A:** Delete the queue and declare it again without `x-overflow=reject-publish-dlx`, for example with `x-overflow=drop-head` or `x-overflow=reject-publish`. A policy cannot clear this reason: the plugin checks the queue's declared `x-overflow` argument, and for a classic queue the declared argument wins over a policy's `overflow`. A new policy can also replace the queue's `ha-mode` policy, because only one policy applies to a queue; the queue then loses its mirrors and is left out of the migration as ineligible.

**Option B:** Accept that queue cannot be migrated to quorum type, and skip it

---

### 3. `queue_expires`

**Cause:** Queue has `x-expires` argument or `expires` policy

**Why Unsuitable:** The queue could expire and be deleted during the migration process, causing migration failure

**Resolution:**

**Option A:** Remove the expires setting
```bash
# If set via policy, remove or modify the policy:
rabbitmqctl clear_policy <policy_name>

# If set via queue argument, delete and recreate queue without x-expires
```

**Option B:** Drain the queue and let it expire naturally before migration

**Option C:** Accept that queue cannot be migrated (it will expire eventually anyway)

---

### 4. `message_ttl`

**Cause:** Queue has `x-message-ttl` argument or `message-ttl` policy

**Why Unsuitable:** Messages could expire during the migration process, causing message count mismatches that fail verification

**Resolution:**

**Option A:** Remove the TTL setting temporarily
```bash
# If set via policy, remove or modify the policy:
rabbitmqctl clear_policy <policy_name>

# If set via queue argument, delete and recreate queue without x-message-ttl
# Then migrate, then reapply TTL to the quorum queue
```

> [!WARNING]
> Removing the queue-level TTL clears the pre-check reason but does **not** un-expire messages already in the queue. A queue-level TTL stamps an absolute expiry onto each message when it is enqueued, and that stamp remains after the policy is cleared. If you clear the policy, re-run the pre-check (which now passes), and migrate immediately, the previously stamped messages still expire mid-migration and the queue fails with `message_count_mismatch`. After removing the TTL you must still drain or let the existing backlog expire before migrating (Option B), or use a `tolerance`. See [A removed queue-level TTL policy can leave expiring messages behind](MESSAGE_LOSS_AND_VERIFICATION.md#a-removed-queue-level-ttl-policy-can-leave-expiring-messages-behind).

**Option B:** Drain the queue before migration (let consumers process all messages)

**Option C:** Accept that queue cannot be migrated and handle separately

**Option D:** Migrate anyway with `allow_message_ttl`. Pass `{"allow_message_ttl": true}` in the start (or check) request body to treat `message_ttl` queues as suitable instead of blocking them. This is for callers who accept that any or all messages in these queues may expire during migration. It forces the message-count `tolerance` to 100% for the whole migration, disabling message-count verification for every queue in the run (see [Message Loss and Verification](MESSAGE_LOSS_AND_VERIFICATION.md)), and the migrated quorum queue keeps its `x-message-ttl`. In the management UI, check **Allow Message TTL**; it applies to both the compatibility check and the start.

```bash
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"allow_message_ttl": true}' \
  http://localhost:15672/api/queue-migration/start/%2F
```

> [!WARNING]
> **Per-message TTL is different and invisible to the plugin.** The `message_ttl` reason above is for a *queue-level* TTL, which the plugin can see. TTL set by publishers on individual messages (the `expiration` property) cannot be detected, and is the most common cause of a failed migration. See [Message Loss and Verification](MESSAGE_LOSS_AND_VERIFICATION.md) for details and how to handle it.

---

### 5. `quorum_length_limit`

**Cause:** A policy or operator policy would give the queue's quorum queue a `max-length` or `max-length-bytes` limit that the classic queue does not already have, at the same or a lower value. This happens with a policy that applies only to quorum queues (`apply-to: quorum_queues`). It also happens with a lower-priority policy that takes over once the queue's `ha-mode` policy, which does not apply to quorum queues, no longer does. The check looks at the quorum queue with the queue's own name and at the temporary one, `tmp_<timestamp>_<name>`, each with the policy RabbitMQ would give it. It does not depend on how many messages the queue holds.

**Why Unsuitable:** The quorum queue would enforce the limit during the migration. With the default overflow, `drop-head`, it drops the oldest messages beyond the limit, and with `reject-publish` it refuses them. The migration then fails verification and is left `rollback_pending`.

**Resolution:**

**Option A:** Change the policies, then check again. Either have the limit apply to the classic queue too, for example with a queue argument or the same limit in its `ha-mode` policy, or keep it from matching the quorum queue until the migration has finished.

**Option B:** Skip the queue, and migrate it once the policies allow it.

### 6. `over_quorum_length_limit`

**Cause:** The queue holds more messages than the `max-length` limit its quorum queue would get, or more message bytes than its `max-length-bytes` limit. The limit is the lower of the queue argument and the policy or operator policy, for the quorum queue with the queue's own name and for the temporary one. Unacknowledged messages count too: closing their connections returns them to the queue. A classic queue with `x-overflow=reject-publish` can hold more than its own limit, because it drops none of the messages that are requeued, or that a lower limit leaves beyond it.

**Why Unsuitable:** Whatever its overflow, the quorum queue drops or refuses the messages beyond its limit, so they would be lost.

A queue with a limit that does not report its count in time is not given this reason; the disk space check refuses the start for it instead, without asking it a second time.

The check runs again once the migration has closed client connections, when the counts no longer change. If a queue is then over its limit, or a queue with a limit does not report its count, the migration fails before any queue is migrated, in skip mode too, and its snapshots are deleted. The check covers every queue the migration could move, so with `batch_size` it can fail for a queue outside the run's batch. Start again: a queue over its limit is then unsuitable, or skipped in skip mode; a queue that still does not report its count refuses the start, in skip mode too, as above.

**Resolution:**

**Option A:** Consume messages until the queue holds no more than the limit, or raise the limit, then check again.

**Option B:** Skip the queue.

### 7. `name_too_long`

**Cause:** The queue's name is longer than 237 bytes.

**Why Unsuitable:** The migration moves the queue's messages through a temporary quorum queue named `tmp_<timestamp>_<name>`, which is 18 bytes longer than the queue's name. A shovel refuses a queue name longer than 255 bytes, so it could not move the queue's messages. An empty queue needs no shovel, but it is refused too: messages can be published to it before the migration closes client connections.

**Resolution:**

**Option A:** Declare the queue again with a shorter name, and move its clients to that name.

**Option B:** Skip the queue.

---

### 8. `interrupted`

**Cause:** Migration was manually interrupted

**Resolution:** start a new migration with the same vhost and options as the interrupted one, including `skip_unsuitable_queues`: without it, the start is refused while unsuitable queues remain. Already-completed queues are skipped automatically. Use the script in [Migration Interrupted](TROUBLESHOOTING.md#migration-interrupted), with `start_body` set to the interrupted migration's full request body; that section says how to recover its options from the broker log, and what a repeated `batch_size` does.

---

### 9. `migration_failed`

**Cause:** the migration failed before any work was done on the queue, so the queue is still the classic queue it was.

**Resolution:** a later migration migrates it like any other queue, once the failure is dealt with:

- If the migration is `rollback_pending`, recover its failed queues and mark it `rollback_skipped`, or restore the cluster from its snapshots and mark it `rollback_completed`. No migration can start until then. See [After Failed Migration](TROUBLESHOOTING.md#after-failed-migration).
- If it is `failed` because a node was lost, see [Node Lost During a Migration](TROUBLESHOOTING.md#node-lost-during-a-migration).

---

## Checking Skipped Queues

### Via HTTP API

```bash
curl -u guest:guest \
  http://localhost:15672/api/queue-migration/status/<migration_id>
```

Response includes:
```json
{
  "migration": {
    "status": "completed",
    "completed_queues": 45,
    "skipped_queues": 5,
    "total_queues": 50
  },
  "queues": [
    {
      "resource": {
        "name": "problem.queue.1",
        "vhost": "/"
      },
      "status": "skipped",
      "error": "unsuitable_overflow",
      "skip_reasons": ["unsuitable_overflow"]
    },
    {
      "resource": {
        "name": "problem.queue.2",
        "vhost": "/"
      },
      "status": "skipped",
      "error": "queue_expires",
      "skip_reasons": ["queue_expires", "message_ttl"]
    }
  ]
}
```

### Via Web UI

1. Navigate to Admin → Queue Migration
2. Click on migration ID in history table
3. View queue details table
4. Filter by status "skipped"
5. Check error column for skip reason

---

## Migrating Skipped Queues

After addressing the issues that caused queues to be skipped:

### Step 1: Fix the Issues

Address each skip reason as documented above.

### Step 2: Verify Fixes

```bash
# Check compatibility
curl -u guest:guest -X POST \
  http://localhost:15672/api/queue-migration/check/%2F

# Or with skip mode to see remaining unsuitable queues
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"skip_unsuitable_queues": true}' \
  http://localhost:15672/api/queue-migration/check/%2F
```

### Step 3: Start New Migration

Already-migrated queues are skipped automatically. Add `skip_unsuitable_queues` again if some issues remain unresolved:

```bash
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"skip_unsuitable_queues": true}' \
  http://localhost:15672/api/queue-migration/start
```

**Idempotency:** Already-migrated queues are automatically skipped, so you can safely run migration again.

---

## Best Practices

Always run the compatibility check in skip mode first. It reports which queues would be skipped, why, and how many would migrate successfully, without changing anything:

```bash
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"skip_unsuitable_queues": true}' \
  http://localhost:15672/api/queue-migration/check/%2F
```

If any business-critical queues would be skipped, fix those first and migrate them without skip mode so a silent skip cannot leave them behind. For large deployments, combine skip mode with batching to make incremental progress, reduce resource pressure, and give yourself room to fix issues between batches:

```bash
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{
    "skip_unsuitable_queues": true,
    "batch_size": 50,
    "batch_order": "smallest_first"
  }' \
  http://localhost:15672/api/queue-migration/start
```

After each run, review how many queues were skipped and why, and record which queues still need attention so a follow-up migration can pick them up once the underlying issues are addressed.

---

## Example Workflow

### Scenario: 1000-queue vhost with mixed configurations

#### Step 1: Initial Compatibility Check

```bash
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"skip_unsuitable_queues": true}' \
  http://localhost:15672/api/queue-migration/check/%2F
```

**Result:** 950 suitable, 50 unsuitable
- 30 unsynchronized
- 15 queue_expires
- 5 unsuitable_overflow

#### Step 2: First Migration (Suitable Queues)

```bash
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{
    "skip_unsuitable_queues": true,
    "batch_size": 100,
    "batch_order": "smallest_first"
  }' \
  http://localhost:15672/api/queue-migration/start
```

**Result:** 100 queues migrated, 900 remaining (850 suitable + 50 unsuitable)

#### Step 3: Continue Batch Migrations

Repeat until all suitable queues migrated (850 total).

#### Step 4: Address Unsuitable Queues

- Sync the 30 unsynchronized queues
- Remove `x-expires` argument or `expires` policy from the 15 queues flagged with `queue_expires`
- Redeclare the 5 queues flagged with `unsuitable_overflow` without `x-overflow=reject-publish-dlx`

#### Step 5: Final Migration

```bash
curl -u guest:guest -X POST \
  http://localhost:15672/api/queue-migration/start
```

**Result:** All 1000 queues now quorum type

---

## Limitations

### System-Level Checks Still Block

Skip mode only applies to queue-level checks. These system-level checks still block migration:

- Shovel plugin not enabled, or its shovel supervisor stopped on a node
- Khepri enabled (must be disabled for migration)
- `quorum_queue.property_equivalence.relaxed_checks_on_redeclaration` not enabled
- Insufficient disk space
- Cluster alarms active
- Memory pressure
- EC2 refusing the EBS snapshot dry run (`ebs` snapshot mode)
- A node's EBS data volume not found at `ebs_volume_device` (`ebs` snapshot mode)
- Network partitions
- Unbalanced queue leaders
- EBS snapshots in progress
- Queue migration plugin not `ready` on every running cluster node

**Reason:** These issues affect the entire migration process, not individual queues.

### Skipped Queues Require Attention

Skipped queues remain as classic queues and still need to be addressed:
- They don't automatically migrate later
- Issues must be fixed manually
- Subsequent migration required

---

## FAQ

**Q: Can I migrate only specific queues?**\
A: Yes - use the `queue_names` parameter:
```bash
curl -u guest:guest -X POST \
  -H 'Content-Type: application/json' \
  -d '{"queue_names": ["queue1", "queue2", "queue3"]}' \
  http://localhost:15672/api/queue-migration/start
```

**Q: What happens to messages in skipped queues?**\
A: Nothing - they remain in the classic queue unchanged.

**Q: Can I retry skipped queues automatically?**\
A: Not currently - you must fix issues and start a new migration.

**Q: Does skip mode affect performance?**\
A: No - skipped queues are filtered out early in the process.

**Q: Can I see which queues would be skipped before migrating?**\
A: Yes - use the compatibility check with `skip_unsuitable_queues=true`.

---

## Related Documentation

- **Message Loss and Verification:** MESSAGE_LOSS_AND_VERIFICATION.md (per-message TTL and tolerance)
- **HTTP API Reference:** HTTP_API.md
- **Troubleshooting Guide:** TROUBLESHOOTING.md
- **Integration Tests:** INTEGRATION_TESTING.md (see SkipUnsuitableTest)
