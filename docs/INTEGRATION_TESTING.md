# RabbitMQ Queue Migration Plugin - Integration Testing

End-to-end integration testing for the `rabbitmq_queue_migration` plugin.

## Overview

The integration test suite validates the complete migration workflow by creating a 3-node RabbitMQ cluster in Docker, populating it with test data, triggering migration, and validating results.

## Prerequisites

- Docker and Docker Compose
- Java 11+ and Maven
- Make
- `/etc/hosts` entries for cluster hostname resolution

## Quick Start

### 1. Add Hostname Aliases

The test discovers cluster topology from RabbitMQ, which reports internal Docker hostnames (rmq0, rmq1, rmq2). Add aliases to resolve these to localhost:

```bash
echo '127.0.0.1 rmq0' | sudo tee -a /etc/hosts
echo '127.0.0.1 rmq1' | sudo tee -a /etc/hosts
echo '127.0.0.1 rmq2' | sudo tee -a /etc/hosts
```

### 2. Run Integration Tests

```bash
make --file integration-test.mk integration-test
```

This will:
1. Build the plugin as an ez file
2. Create custom Docker images with the plugin
3. Start a 3-node RabbitMQ cluster
4. Run eleven end-to-end test scenarios against that cluster:
   - `end-to-end` - default migration (10 queues, 1000 messages)
   - `interrupt-test` - interrupting a migration mid-flight and resuming
   - `skip-unsuitable-test` - migration with `skip_unsuitable_queues=true`
   - `skip-multi-issue-test` - skipping queues that each have more than one issue
   - `unsynchronized-queue-test` - the error for a queue with unsynchronized mirrors
   - `migration-scope-test` - queues the migration would not move do not block it or get skipped records
   - `batch-test` - batch migration
   - `empty-queue-test` - migration of zero-message queues (fast path)
   - `already-quorum-test` - migration when destination type is already quorum
   - `allow-message-ttl-test` - migration of queues with a queue-level message TTL, using `allow_message_ttl`
   - `authorization-test` - which user tags can call each HTTP API endpoint
5. Validate each scenario's success
6. Stop the cluster

**Duration:** ~10-15 minutes for the full twelve-run suite; the
`end-to-end` scenario alone is ~2-3 minutes.

## What Gets Tested

The `integration-test` target runs eleven scenarios against the same
3-node Docker cluster: `end-to-end`, `interrupt-test`,
`skip-unsuitable-test`, `skip-multi-issue-test`,
`unsynchronized-queue-test`, `migration-scope-test`, `batch-test`,
`empty-queue-test`, `already-quorum-test`, `allow-message-ttl-test` and
`authorization-test`. It then runs `end-to-end` once more, smaller, in a
vhost whose name contains a space (`integration-vhost-with-space`). The phase breakdown below describes the
`end-to-end` scenario, which is the most thorough; the other
scenarios reuse most of the same setup and validation but with
narrower payloads or specific options.

### Test Phases (`end-to-end`)

**Phase 0: Cleanup**
- Removes previous test artifacts (queues, exchanges, policies)

**Phase 1: Setup**
- Creates 10 mirrored classic queues with HA policy
- Creates 8 exchanges (topic, direct, fanout, headers)
- Creates 68 bindings with complex routing patterns
- Publishes 1000 messages with mixed sizes

**Phase 2: Pre-Migration Statistics**
- Collects baseline metrics (queue counts, message counts, bindings)

**Phase 3: Migration Trigger**
- Starts migration via `POST /api/queue-migration/start`
- Waits for migration to start (120s timeout)

**Phase 4: Progress Monitoring**
- Polls migration status every 5 seconds
- Logs progress percentage and queue completion
- Enforces 5-minute timeout

**Phase 5: Validation**
- Verifies all queues converted to quorum type
- Validates message counts match pre-migration
- Confirms bindings preserved
- Checks cluster health

### Expected Output

```
=== Phase 0: Cleaning up previous test artifacts ===
Cleanup complete

=== Phase 1: Setting up test environment ===
Creating 10 queues...
Creating 8 exchanges...
Creating 68 bindings...
Publishing 1000 messages...
Setup complete in 5165 ms

=== Phase 2: Collecting pre-migration statistics ===
Pre-migration: 10 classic queues, 1000 total messages

=== Phase 3: Triggering queue migration ===
Migration started: <base64-encoded-migration-id>

=== Phase 4: Monitoring migration progress ===
[00:00:05] Migration in progress: 20% (2/10 queues)
[00:00:10] Migration in progress: 50% (5/10 queues)
[00:00:15] Migration in progress: 80% (8/10 queues)
[00:00:18] Migration completed: 100% (10/10 queues)

=== Phase 5: Validating migration results ===
✅ All queues converted to quorum type
✅ Message counts match (1000 messages)
✅ Bindings preserved (68 bindings)
✅ Cluster health: OK
✅ Complete end-to-end migration test finished successfully!
```

## Cluster Configuration

### Docker Compose Setup

The test uses a 3-node RabbitMQ cluster with unique ports per node:

| Node | AMQP Port | Management Port | Hostname |
|------|-----------|-----------------|----------|
| rmq0 | 5672 | 15672 | rmq0 |
| rmq1 | 5673 | 15673 | rmq1 |
| rmq2 | 5674 | 15674 | rmq2 |

**Key Design:** Each node listens on unique ports both inside and outside the container, allowing the Java test to discover and connect to all nodes via localhost with proper port mapping.

### RabbitMQ Image

The nodes run the `rabbitmq:3.13.7-management` image with one change: the
`mirrored_supervisor` module is rebuilt from `test/integration/docker/mirrored_supervisor.erl.src`,
the 3.13.7 source with the fix for rabbitmq/rabbitmq-server#15229 applied. Without it, a
shovel supervisor crash can fail a test at random; see
[Known Issues on Open-Source RabbitMQ 3.13.7](OSS_313_KNOWN_ISSUES.md). `make start-cluster`
copies the file into each node's build directory.

### RabbitMQ Configuration

All nodes use identical configuration:

```ini
quorum_queue.property_equivalence.relaxed_checks_on_redeclaration = true
queue_migration.snapshot_mode = none
cluster_formation.peer_discovery_backend = rabbit_peer_discovery_classic_config
cluster_formation.classic_config.nodes.1 = rabbit@rmq0
cluster_formation.classic_config.nodes.2 = rabbit@rmq1
cluster_formation.classic_config.nodes.3 = rabbit@rmq2
loopback_users = none
```

Node-specific port configuration:
- **rmq0:** `listeners.tcp.default = 5672`, `management.tcp.port = 15672`
- **rmq1:** `listeners.tcp.default = 5673`, `management.tcp.port = 15673`
- **rmq2:** `listeners.tcp.default = 5674`, `management.tcp.port = 15674`

### Enabled Plugins

```erlang
[rabbitmq_management,rabbitmq_queue_migration,rabbitmq_shovel].
```

## Manual Testing

These commands are run from the plugin's root directory.

### Start Cluster Only

Build the plugin, copy it to the Docker build directory, then start the
cluster:

```bash
make DIST_AS_EZS=true dist
make --file integration-test.mk rabbitmq-queue-migration-plugin
make --directory test/integration start-cluster
```

The copy step copies the most recently built `plugins/rabbitmq_queue_migration-*.ez`
every time, so a rebuilt plugin is always picked up. With no archive in `plugins/`,
it keeps the `test/integration/docker/rabbitmq_queue_migration.ez` already there.

### Run Test Against Existing Cluster

Build the test jar, then run a scenario in a subshell so that your shell
stays in the root directory:

```bash
make --directory test/integration package
(
  cd test/integration &&
    java -jar target/migration-test-setup-1.0.0.jar end-to-end \
      --queue-count=10 \
      --total-messages=1000 \
      --migration-timeout=300 \
      --set-default-queue-type=quorum \
      --hostname=localhost \
      --port=15672
)
```

### Stop Cluster

```bash
make --directory test/integration stop-cluster
```

## Test Configuration Options

The integration test supports various configurations. See [test/integration/README](../test/integration/README.md) for complete options including:

- Queue count (10-65,536)
- Message volume and sizes
- Exchange and binding counts
- Migration timeout
- Message distribution percentages

## Troubleshooting

### Hostname Resolution Fails

```
ERROR: rmq0: Temporary failure in name resolution
```

**Solution:** Add `/etc/hosts` entries for rmq0, rmq1, rmq2

### Port Already in Use

```
Error: bind: address already in use
```

**Solution:** Stop any existing RabbitMQ instances or Docker containers using ports 5672-5674 or 15672-15674

### Plugin Not Found

```
HTTP 404 Not Found: /api/queue-migration/start
```

**Solution:** Verify plugin was built and copied to Docker images. Check `docker/rmq*/` directories for `rabbitmq_queue_migration.ez`

### Docker Compose Fails

```
Error: no configuration file provided
```

**Solution:** Ensure you're running from the correct directory or using the full path to docker-compose.yml

## Reproducing message expiry during migration (manual)

The `allow_message_ttl` automated tests cover the deterministic behaviors (a `message_ttl` queue is blocked without the flag and migrates with it, the migrated queue retains `x-message-ttl`, the option forces `tolerance` to 100%, and invalid option values are rejected). `allow-message-ttl-test` also checks one queue whose messages expire: it publishes messages with a short per-message TTL behind that queue's messages and lets them expire before the migration starts. A classic queue drops expired messages only once they reach its head, so the queue's `total_messages` still counts them, and its `migrated_messages` is lower. The test does **not** make messages expire inside the migration window itself, because that is timing-dependent and would produce a flaky test.

That path has been verified manually using the integration harness. To reproduce it, publish many messages with a per-message TTL short enough that a portion expires during the publish-plus-migration window:

```bash
java -jar target/migration-test-setup-1.0.0.jar end-to-end \
  --total-messages=15000 \
  --enable-ttl --ttl-hours=1 \
  --per-message-ttl-percent=50 --per-message-ttl=8 \
  --allow-message-ttl \
  --migration-timeout=300
```

With a per-message TTL of ~8 seconds against a publish window of ~15-20 seconds, roughly half the messages expire before verification. The migration still completes, and the broker logs show the forced tolerance accepting the difference:

```
[warning] rqm: message count under-delivery within tolerance (100.0%) - Expected: 1500, Actual: 772, Diff: 728
```

Note: the integration harness's own end-to-end validation currently asserts exact message preservation and so reports a failure for this intentionally lossy run even though the plugin behaved correctly. Making that validation tolerance-aware and `allow_message_ttl`-aware is tracked separately.

For the operator-facing explanation of per-message TTL and message-count tolerance, see [Message Loss and Verification](MESSAGE_LOSS_AND_VERIFICATION.md).

## CI/CD Integration

The integration tests run automatically in GitHub Actions:
- On every push to main
- On every pull request
- Nightly at 16:00 UTC

See `.github/workflows/build-test.yaml` for the complete workflow.

## Performance

### Small Test (Default)
- **Configuration:** 10 queues, 1000 messages
- **Duration:** 2-3 minutes
- **Use Case:** Quick validation, CI/CD

### Custom Configurations

Modify `test/integration/Makefile` or run the JAR directly with custom parameters for different test scenarios.

## See Also

- [README](../README.md) - Plugin overview and documentation map
- [test/integration/README](../test/integration/README.md) - Detailed test suite documentation
- [HTTP_API](HTTP_API.md) - Complete API reference
