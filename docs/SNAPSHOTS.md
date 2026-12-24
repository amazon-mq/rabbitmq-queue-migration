# Snapshot Support

This guide explains the snapshot functionality in the RabbitMQ Queue Migration Plugin, including the three supported modes and their configuration.

---

## Overview

The plugin creates snapshots before migration to enable rollback in case of failure. Snapshots capture the RabbitMQ data directory state, allowing recovery if migration encounters issues.

Three snapshot modes are supported:
- **EBS Mode** (default) - AWS EBS snapshots for production
- **Tar Mode** - Tar archives for development/testing
- **None Mode** - Disabled (snapshots handled externally or not needed)

---

## Tar Mode (Development/Testing)

Creates tar.gz archives of the RabbitMQ data directory. Use this mode for development and testing environments where EBS snapshots are not available.

### Configuration

**Using `rabbitmq.conf`:**
```ini
queue_migration.snapshot_mode = tar
```

**Using `advanced.config`:**
```erlang
{rabbitmq_queue_migration, [
  {snapshot_mode, tar}
]}
```

### Snapshot Location

Snapshots are stored in:
```
/tmp/rabbitmq_migration_snapshots/{ISO8601_timestamp}/{node_name}.tar.gz
```

**Example:**
```
/tmp/rabbitmq_migration_snapshots/2025-12-21T17:30:00Z/rabbit@node1.tar.gz
```

### Cleanup

Controlled by `cleanup_snapshots_on_success` setting (default: `true`).

When enabled, tar archives are automatically deleted after successful migration. They are also deleted when a node reports that its migration preparation failed, since the migration never starts: the archives of the nodes that have already prepared are deleted at once, and those of the nodes still preparing once they have all finished, or after 10 minutes. A node also deletes its own archive when the migration fails, or its coordinator stops, before any queue work starts, including a node that finishes preparing later than that. A archive that is kept, because the setting is `false` or the deletion fails, is listed in the migration's status with `kept_after_preparation` (see [HTTP API](HTTP_API.md#get-rollback-pending-migration)), and is not one to restore from. A node that lost its connection to the coordinator during preparation, as every node does when the coordinator's node crashes, keeps its archive, and logs a warning naming it, since it cannot tell whether queue work started meanwhile. It still deletes it if the migration's cleanup or coordinator later says that none did. A node that restarted, such as a coordinator's node that crashed, handles its own archive when it starts again, before the plugin reports ready: it deletes it if the migration lists no snapshots to restore from and its coordinator has ended, and otherwise keeps it, listing it in the migration's status or logging a warning naming it; see Coordinator Stopped in [TROUBLESHOOTING.md](TROUBLESHOOTING.md). When disabled, archives remain for manual cleanup or audit purposes.

Whatever this setting says, a partial archive left by a failed `tar` command is deleted, since it is no usable snapshot.

---

## EBS Mode (Production - Default)

Creates AWS EBS snapshots using the EC2 API. This is the default mode for production deployments running on AWS EC2.

### Configuration

**Using `rabbitmq.conf` (optional, these are defaults):**
```ini
queue_migration.snapshot_mode = ebs
queue_migration.ebs_volume_device = /dev/sdh
```

**Using `advanced.config`:**
```erlang
{rabbitmq_queue_migration, [
  {snapshot_mode, ebs},
  {ebs_volume_device, "/dev/sdh"}
]}
```

### Requirements

1. **EBS Volume**
   - RabbitMQ data directory must be on an EBS volume
   - Volume must be attached at the configured device path (default: `/dev/sdh`)

2. **IAM Permissions**
   - `ec2:CreateSnapshot` - Create EBS snapshots
   - `ec2:DescribeVolumes` - Query attached volumes
   - `ec2:DescribeSnapshots` - Check snapshot status
   - `ec2:DeleteSnapshot` - Delete snapshots after successful migration, and after a failed migration preparation
   - `ec2:CreateTags` - Tag snapshots on creation

   `ec2:CreateTags` is new in 2.0.0. A role set up for 1.x needs it added before upgrading; see [Upgrading from 1.x](EC2_SETUP.md#overview).

3. **AWS Credentials**
   - EC2 instance role (recommended)
   - Credentials automatically retrieved from instance metadata service

### Snapshot Naming

EBS snapshots are created with descriptive names:
```
Description: "RabbitMQ migration snapshot {ISO8601_timestamp} on {node_name}"
```

**Example:**
```
Description: "RabbitMQ migration snapshot 2025-12-21T17:30:00Z on rabbit@node1"
```

### Cleanup

Controlled by `cleanup_snapshots_on_success` setting (default: `true`).

When enabled, EBS snapshots are automatically deleted after successful migration. They are also deleted when a node reports that its migration preparation failed, since the migration never starts: deletion of the snapshots of the nodes that have already prepared is requested at once, and of those of the nodes still preparing once they have all finished, or after 10 minutes. A node also deletes its own snapshot when the migration fails, or its coordinator stops, before any queue work starts, including a node that finishes preparing later than that. A snapshot that is kept, because the setting is `false` or the deletion fails, is listed in the migration's status with `kept_after_preparation` (see [HTTP API](HTTP_API.md#get-rollback-pending-migration)), and is not one to restore from. A node that lost its connection to the coordinator during preparation, as every node does when the coordinator's node crashes, keeps its snapshot, and logs a warning naming it, since it cannot tell whether queue work started meanwhile. It still deletes it if the migration's cleanup or coordinator later says that none did. A node that restarted, such as a coordinator's node that crashed, handles its own snapshot when it starts again, before the plugin reports ready: it deletes it if the migration lists no snapshots to restore from and its coordinator has ended, and otherwise keeps it, listing it in the migration's status or logging a warning naming it; see Coordinator Stopped in [TROUBLESHOOTING.md](TROUBLESHOOTING.md). EC2 removes a snapshot that is still being created once it completes. When disabled, snapshots remain in your AWS account for manual management.

**Cost Consideration:** EBS snapshots incur storage costs. If cleanup is disabled, implement a lifecycle policy or cleanup script to manage retention and costs.

### IAM Setup

See [EC2_SETUP](EC2_SETUP.md) for detailed IAM role configuration and setup instructions.

---

## None Mode (Disabled)

Disables snapshot creation entirely. Use this mode when:
- Snapshots are handled externally
- Rollback capability is not needed
- Testing in environments without snapshot support

### Configuration

**Using `rabbitmq.conf`:**
```ini
queue_migration.snapshot_mode = none
```

**Using `advanced.config`:**
```erlang
{rabbitmq_queue_migration, [
  {snapshot_mode, none}
]}
```

> [!WARNING]
> Without snapshots, rollback after migration failure requires manual intervention and may result in data loss.

---

## Snapshot Cleanup Configuration

### `cleanup_snapshots_on_success`

**Type:** Boolean\
**Default:** true\
**Description:** Whether to delete snapshots after successful migration, and after a failed migration preparation

**Using `rabbitmq.conf`:**
```ini
queue_migration.cleanup_snapshots_on_success = false
```

**Using `advanced.config`:**
```erlang
{rabbitmq_queue_migration, [
  {cleanup_snapshots_on_success, false}
]}
```

**When to Disable:**
- Audit requirements mandate snapshot retention
- Want to keep snapshots for additional safety
- Testing rollback procedures

**When Disabled:**
- Tar mode: Archives remain in `/tmp/rabbitmq_migration_snapshots/`
- EBS mode: Snapshots remain in AWS account (incurs storage costs)
- Manual cleanup required

**After a failed migration:** snapshots are kept whatever this setting, for a rollback. A migration marked `rollback_skipped` keeps them too: nothing deletes them later. Delete them by hand once you will not restore from them. They are listed in `GET /api/queue-migration/status/:migration_id`, and EBS snapshots carry the tag `rabbitmq-queue-migration:purpose=pre-migration` (see [EC2 Setup](EC2_SETUP.md)). Restoring from them after a later migration would undo that migration.

---

## Related Documentation

- **EC2 IAM Setup:** [EC2_SETUP](EC2_SETUP.md)
- **Configuration Reference:** [CONFIGURATION](CONFIGURATION.md)
- **Troubleshooting:** [TROUBLESHOOTING](TROUBLESHOOTING.md)
