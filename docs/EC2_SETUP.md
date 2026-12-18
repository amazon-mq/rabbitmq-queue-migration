<!-- vim:tw=125:
-->
# EC2 IAM Setup for RabbitMQ Queue Migration Plugin

This document describes how to configure IAM permissions for EC2 instances running RabbitMQ to enable the
`rabbitmq_queue_migration` plugin to create EBS snapshots during queue migration operations.

## Overview

The RabbitMQ queue migration plugin requires EC2 API access to:
- Query attached EBS volumes (`ec2:DescribeVolumes`)
- Create snapshots of those volumes (`ec2:CreateSnapshot`)
- Check snapshot status (`ec2:DescribeSnapshots`)
- Delete snapshots after successful migration, and after a failed migration preparation (`ec2:DeleteSnapshot`)
- Tag snapshots as they are created (`ec2:CreateTags`)

> [!IMPORTANT]
> **Upgrading from 1.x:** starting with 2.0.0, the plugin tags every snapshot it creates, and EC2 refuses a tagged `CreateSnapshot` request from a role without `ec2:CreateTags`. A role set up for 1.x, which did not need that permission, cannot run a migration until you add the `ec2:CreateTags` statement shown in [Step 3](#step-3-attach-permissions-policy). Add it before upgrading. Before a migration starts, the plugin sends each node's `CreateSnapshot` request with `DryRun` set, and refuses to start, before any client is disconnected, if EC2 answers `UnauthorizedOperation` to it, or to the node's `DescribeVolumes`, on any node.

When running on EC2 instances, the `rabbitmq_aws` SDK automatically retrieves temporary credentials (including session tokens) from the
EC2 instance metadata service. This requires an IAM instance profile to be attached to each RabbitMQ node.

## Prerequisites

- 3-node RabbitMQ cluster running on EC2 instances
- Instances tagged with identifiable names (e.g., `Name=RabbitMQ-Node-1`)
- AWS CLI configured with appropriate permissions to create IAM roles and modify EC2 instances
- Authenticated AWS session (`aws sts get-caller-identity` should succeed)

## Setup Steps

### Step 1: Identify Your RabbitMQ Instances

List your RabbitMQ instances by tag to get their instance IDs:

```bash
aws ec2 describe-instances \
  --region us-east-1 \
  --filters 'Name=tag:Name,Values=RabbitMQ-Node-*' \
            'Name=instance-state-name,Values=running' \
  --query 'Reservations[].Instances[].[InstanceId,Tags[?Key==`Name`].Value|[0],State.Name]' \
  --output table
```

**Note:** Adjust the tag filter (`Name=tag:Name,Values=...`) to match your instance naming convention.

### Step 2: Create IAM Role

Create an IAM role that EC2 instances can assume:

```bash
aws iam create-role \
  --role-name RabbitMQ-EC2-Snapshot-Role \
  --description 'IAM role for RabbitMQ instances to create and manage EBS snapshots during queue migration' \
  --assume-role-policy-document '{
    "Version": "2012-10-17",
    "Statement": [{
      "Effect": "Allow",
      "Principal": {"Service": "ec2.amazonaws.com"},
      "Action": "sts:AssumeRole"
    }]
  }'
```

**Note:** Role names can be customized to match your naming conventions.

### Step 3: Attach Permissions Policy

Create an inline policy granting EC2 snapshot permissions:

```bash
aws iam put-role-policy \
  --role-name RabbitMQ-EC2-Snapshot-Role \
  --policy-name EC2-Snapshot-Policy \
  --policy-document '{
    "Version": "2012-10-17",
    "Statement": [{
      "Effect": "Allow",
      "Action": [
        "ec2:DescribeVolumes",
        "ec2:CreateSnapshot",
        "ec2:DescribeSnapshots",
        "ec2:DeleteSnapshot"
      ],
      "Resource": "*"
    }, {
      "Effect": "Allow",
      "Action": "ec2:CreateTags",
      "Resource": "*",
      "Condition": {"StringEquals": {"ec2:CreateAction": "CreateSnapshot"}}
    }]
  }'
```

**Security Note:** This policy grants permissions to all resources (`"Resource": "*"`). In production, scope it to one cluster using the tags the plugin puts on its snapshots. Each snapshot carries the data volume's tags plus `rabbitmq-queue-migration:purpose=pre-migration`, so a tag that identifies the cluster on its data volumes, `Name=my-cluster` in this example, identifies its snapshots too:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": ["ec2:DescribeVolumes", "ec2:DescribeSnapshots"],
    "Resource": "*"
  }, {
    "Effect": "Allow",
    "Action": "ec2:CreateSnapshot",
    "Resource": "arn:aws:ec2:*:*:volume/*",
    "Condition": {"StringEquals": {"aws:ResourceTag/Name": "my-cluster"}}
  }, {
    "Effect": "Allow",
    "Action": "ec2:CreateSnapshot",
    "Resource": "arn:aws:ec2:*::snapshot/*",
    "Condition": {"StringEquals": {"aws:RequestTag/Name": "my-cluster"}}
  }, {
    "Effect": "Allow",
    "Action": "ec2:CreateTags",
    "Resource": "arn:aws:ec2:*::snapshot/*",
    "Condition": {"StringEquals": {"ec2:CreateAction": "CreateSnapshot"}}
  }, {
    "Effect": "Allow",
    "Action": "ec2:DeleteSnapshot",
    "Resource": "arn:aws:ec2:*::snapshot/*",
    "Condition": {"StringEquals": {
      "aws:ResourceTag/Name": "my-cluster",
      "aws:ResourceTag/rabbitmq-queue-migration:purpose": "pre-migration"
    }}
  }]
}
```

The ARNs use the `aws` partition; in other partitions, such as `aws-cn` or `aws-us-gov`, replace `arn:aws:` accordingly. `CreateSnapshot` is authorized against both the source volume and the new snapshot, hence the two statements: the first allows snapshotting only this cluster's volumes, the second requires the new snapshot to carry the cluster's tag. The `DeleteSnapshot` statement lets the plugin delete only this cluster's migration snapshots. `DescribeVolumes` and `DescribeSnapshots` do not support resource-level permissions, so they stay on `"Resource": "*"`. Scope by a tag you set yourself: the plugin does not copy `aws:` tags, such as `aws:cloudformation:stack-name`, because EC2 does not accept them in a request, so a policy that requires one on the new snapshot refuses every migration.

### Step 4: Create Instance Profile

Create an instance profile to attach the role to EC2 instances:

```bash
aws iam create-instance-profile \
  --instance-profile-name RabbitMQ-EC2-Snapshot-InstanceProfile
```

Add the role to the instance profile:

```bash
aws iam add-role-to-instance-profile \
  --role-name RabbitMQ-EC2-Snapshot-Role \
  --instance-profile-name RabbitMQ-EC2-Snapshot-InstanceProfile
```

### Step 5: Attach Instance Profile to EC2 Instances

#### Case A: Instances Without Existing Instance Profiles

If your instances don't have an instance profile attached, associate the new profile directly:

```bash
# For each RabbitMQ instance
aws ec2 associate-iam-instance-profile \
  --region us-east-1 \
  --instance-id i-0736c9abba774b7a0 \
  --iam-instance-profile Name=RabbitMQ-EC2-Snapshot-InstanceProfile
```

Repeat for all 3 nodes, replacing the instance ID each time.

#### Case B: Instances With Existing Instance Profiles

If your instances already have an instance profile (e.g., for SSM access), you need to replace it.

First, get the current association IDs:

```bash
aws ec2 describe-iam-instance-profile-associations \
  --region us-east-1 \
  --filters 'Name=instance-id,Values=i-0736c9abba774b7a0,i-060a61b730577617f,i-005e054feac585e82'
```

Then replace each association:

```bash
# For each instance, use its association ID
aws ec2 replace-iam-instance-profile-association \
  --region us-east-1 \
  --association-id iip-assoc-03c37db4054d79661 \
  --iam-instance-profile Name=RabbitMQ-EC2-Snapshot-InstanceProfile
```

**Note:** If you need to preserve existing permissions (e.g., SSM access), you should add those permissions to the
`RabbitMQ-EC2-Snapshot-Role` instead of replacing the profile. Alternatively, attach multiple managed policies to the role.

### Step 6: Verify Setup

Verify that all instances have the correct instance profile:

```bash
aws ec2 describe-iam-instance-profile-associations \
  --region us-east-1 \
  --filters 'Name=instance-id,Values=i-0736c9abba774b7a0,i-060a61b730577617f,i-005e054feac585e82' \
  --query 'IamInstanceProfileAssociations[].[InstanceId,IamInstanceProfile.Arn,State]' \
  --output table
```

Expected output should show all instances with `RabbitMQ-EC2-Snapshot-InstanceProfile` in "associated" state.

## Testing and Verification

### Test from EC2 Instance

SSH into one of your RabbitMQ nodes and test the EC2 API access:

```bash
# Test describe-volumes (should succeed without explicit credentials)
aws ec2 describe-volumes \
  --region us-east-1 \
  --filters "Name=attachment.instance-id,Values=$(ec2-metadata --instance-id | cut -d ' ' -f 2)"

# Verify credentials are being retrieved from instance metadata (IMDSv2)
token=$(curl --fail -X PUT 'http://169.254.169.254/latest/api/token' -H 'X-aws-ec2-metadata-token-ttl-seconds: 21600')

# List available roles
curl -H "X-aws-ec2-metadata-token: $token" -s http://169.254.169.254/latest/meta-data/iam/security-credentials/

# Get credentials for the role
role_name=$(curl --fail -H "X-aws-ec2-metadata-token: $token" -s http://169.254.169.254/latest/meta-data/iam/security-credentials/)
curl -H "X-aws-ec2-metadata-token: $token" -s "http://169.254.169.254/latest/meta-data/iam/security-credentials/$role_name"
```

The last command should return temporary credentials including:
- `AccessKeyId` (starts with `ASIA` for temporary credentials)
- `SecretAccessKey`
- `Token` (session token)
- `Expiration` (credentials auto-refresh before expiring)

**Note:** These commands use IMDSv2 (Instance Metadata Service Version 2), which requires a session token for security. Your
instances are configured with `HttpTokens: required`, which enforces IMDSv2.

### Test Snapshot Creation

Create a test snapshot to verify full permissions. The plugin always tags its snapshots, so tag the test snapshot the same way; an untagged request does not exercise `ec2:CreateTags`. Replace `my-cluster` with the value of the data volume's `Name` tag:

```bash
# Get the volume ID of the RabbitMQ data volume
volume_id=$(aws ec2 describe-volumes \
  --region us-east-1 \
  --filters "Name=attachment.instance-id,Values=$(ec2-metadata --instance-id | cut -d ' ' -f 2)" \
            'Name=attachment.device,Values=/dev/sdh' \
  --query 'Volumes[0].VolumeId' \
  --output text)

# Create a test snapshot, tagged as the plugin tags its snapshots
aws ec2 create-snapshot \
  --region us-east-1 \
  --volume-id "$volume_id" \
  --description 'Test snapshot for RabbitMQ queue migration' \
  --tag-specifications 'ResourceType=snapshot,Tags=[{Key=Name,Value=my-cluster},{Key=rabbitmq-queue-migration:purpose,Value=pre-migration}]'
```

If successful, you'll receive a snapshot ID. Clean up the test snapshot:

```bash
aws ec2 delete-snapshot --region us-east-1 --snapshot-id snap-xxxxxxxxxxxxx
```

## Troubleshooting

### Error: "AWS was not able to validate the provided access credentials"

**Cause:** Instance profile not attached or credentials not yet available.

**Solution:**
1. Verify instance profile is attached (see Step 6)
2. Wait 30-60 seconds after attaching profile for credentials to propagate
3. Check instance metadata service is accessible:
   ```bash
   curl -s http://169.254.169.254/latest/meta-data/iam/info
   ```

### Error: "UnauthorizedOperation: You are not authorized to perform this operation"

**Cause:** IAM policy missing required permissions.

**Solution:**
1. Verify the policy is attached to the role:
   ```bash
   aws iam get-role-policy \
     --role-name RabbitMQ-EC2-Snapshot-Role \
     --policy-name EC2-Snapshot-Policy
   ```
2. Check the policy document includes all required actions. If the error comes from snapshot creation, check for `ec2:CreateTags` in particular: EC2 returns the same error whether `ec2:CreateSnapshot` or `ec2:CreateTags` was refused.
3. Ensure no deny policies are overriding the permissions

### Error: "An error occurred (IncorrectState) when calling the AssociateIamInstanceProfile operation"

**Cause:** Instance already has an instance profile attached.

**Solution:** Use `replace-iam-instance-profile-association` instead (see Case B in Step 5).

### Credentials Not Refreshing

**Cause:** Instance metadata service (IMDS) connectivity issues.

**Solution:**
1. Verify IMDSv2 is configured correctly:
   ```bash
   aws ec2 describe-instances \
     --instance-ids i-xxxxxxxxxxxxx \
     --query 'Reservations[0].Instances[0].MetadataOptions'
   ```
2. Ensure `HttpTokens` is set to `required` and `HttpEndpoint` is `enabled`
3. Check security groups allow outbound traffic to 169.254.169.254

### Testing Without Session Token Fails

**Cause:** Temporary credentials require session token.

**Explanation:** When using IAM roles on EC2, the AWS SDK retrieves temporary credentials that include:
- Access Key ID (starts with `ASIA`)
- Secret Access Key
- Session Token

All three values are required. The AWS SDK handles this automatically, but if you're manually setting environment variables, you must include `AWS_SESSION_TOKEN`.

## How the Plugin Uses These Permissions

The `rabbitmq_queue_migration` plugin performs the following operations during migration:

1. **Query Volumes**: Calls `ec2:DescribeVolumes` to find EBS volumes attached to the instance
2. **Create Snapshots**: Calls `ec2:CreateSnapshot` to create crash-consistent snapshots before migration, after first sending the same request with `DryRun` during pre-migration validation
3. **Monitor Progress**: Calls `ec2:DescribeSnapshots` to check snapshot completion status
4. **Cleanup Snapshots**: Calls `ec2:DeleteSnapshot` to remove snapshots after successful migration, and after a failed migration preparation (when `cleanup_snapshots_on_success` is enabled)

Snapshots are created with a `Description` of the form `RabbitMQ migration snapshot <timestamp> on <node>`. Each snapshot is tagged in the same `CreateSnapshot` request, which is why `ec2:CreateTags` is required: it gets a copy of the data volume's tags (except reserved `aws:` keys), plus `rabbitmq-queue-migration:purpose=pre-migration`.

The plugin uses the AWS SDK's default credential provider chain, which automatically:
- Queries the EC2 instance metadata service at `http://169.254.169.254/latest/meta-data/iam/security-credentials/`
- Retrieves temporary credentials (access key, secret key, session token)
- Refreshes credentials automatically before expiration
- Handles all authentication transparently

No explicit credential configuration is needed in RabbitMQ or the plugin.

## Additional Considerations

### Multi-Region Deployments

If your RabbitMQ cluster spans multiple regions, ensure the IAM role has permissions in all relevant regions. The policy
shown above uses `"Resource": "*"` which applies globally, but you may want to add region-specific conditions.

### Snapshot Retention

By default, the plugin automatically deletes snapshots after successful migration, and after a failed migration
preparation (`queue_migration.cleanup_snapshots_on_success = true`). This behavior can be disabled by setting the configuration option to
`false` if you want to retain snapshots for audit or rollback purposes. If cleanup is disabled, consider implementing a
lifecycle policy or cleanup script to manage snapshot retention and costs.

### Cost Implications

EBS snapshots incur storage costs. Monitor snapshot usage:

```bash
aws ec2 describe-snapshots \
  --owner-ids self \
  --query 'Snapshots[?starts_with(Description, `RabbitMQ migration snapshot`)].[SnapshotId,VolumeSize,StartTime,Description]' \
  --output table
```

## Summary

After completing these steps, your RabbitMQ EC2 instances will have the necessary IAM permissions to:
- Query attached EBS volumes
- Create and tag snapshots during queue migration
- Monitor snapshot status and delete snapshots after migration completes, or after its preparation fails

The `rabbitmq_aws` library used by this plugin will automatically retrieve temporary credentials from the instance metadata
service, including the required session token, without any explicit configuration.
