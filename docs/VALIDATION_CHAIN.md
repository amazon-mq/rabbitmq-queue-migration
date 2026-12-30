# Validation Chain Documentation

## CRITICAL: Read This Before Modifying Validation Logic

The validation chain is complex and error-prone. Multiple bugs have been introduced by not understanding its structure. This document explains how it works and how to modify it safely.

## Current Validation Chain Structure

The validation chain is implemented as a series of recursive function calls. Each validation step calls the next step on success.

### Chain Order (Both Modes)

1. `shovel_plugin` - Check rabbitmq_shovel plugin enabled, and its dynamic shovel supervisor running on every running node
2. `khepri_disabled` - Check Khepri database disabled
3. `no_rollback_pending` - Check no earlier migration, in any vhost, is `rollback_pending`, or left `in_progress` while no migration is running (#246). Restoring the cluster from that migration's snapshots would undo a later migration, so it must first be marked `rollback_completed` or `rollback_skipped`. When none is, a start is also refused with `unsafe_failed` while an earlier unsafe migration is `failed` with a queue `failed` or `in_progress`, until it is marked `rollback_skipped` (#561). Once it is marked, a start is also refused while its work is still going on, with `earlier_migration_work`: while any node has migration tasks queued or running, or any vhost has a migration shovel parameter (`migration_<queue>_p1` or `_p2`), since a later migration could reuse their names and queues (#293). It reads the plugin's tables, so while the plugin on the checking node is not `ready` it fails with `plugin_not_ready_on_nodes` for that node instead (#387)
4. `relaxed_checks_setting` - Check quorum queue relaxed checks enabled
5. `balanced_queue_leaders` - Check queue leaders balanced across nodes
6. `queue_synchronization` - Check all mirrors synchronized
7. `queue_suitability` - Check queues suitable for migration (message count, size, arguments)
8. `disk_space` - Check sufficient disk space available
9. `active_alarms` - Check no active alarms
10. `memory_usage` - Check memory usage within limits
11. `plugin_ready_on_all_nodes` - Check rabbitmq_queue_migration plugin reports `ready` on every running node
12. `cluster_partitions` - Check no cluster partitions
13. `eligible_queue_count` - Check at least one queue eligible for migration
14. `snapshot_not_in_progress` - In `ebs` mode, check on every running node that no EBS snapshot of the node's data volume is in progress (#227). A remote node whose check does not answer within 30 seconds is logged and passes; a node whose data volume is not found (logged as a warning), or whose `DescribeSnapshots` fails, passes as before. A `DescribeSnapshots` that EC2 refuses with `UnauthorizedOperation` is not retried, and no request or retry starts that could not end within 25 seconds, inside the 30-second wait, so that a check no longer waited for stops sending requests (#326). It sends a `DescribeVolumes` and a `DescribeSnapshots` from every node, so it runs with `snapshot_permitted`, after the cheaper steps (#235)
15. `snapshot_permitted` - In `ebs` mode, send each running node's `CreateSnapshot` request, tags included, with `DryRun` set, and fail if EC2 answers `UnauthorizedOperation` to it, or to the node's `DescribeVolumes`, on any node, if a node has no AWS credentials, or if EC2 lists a node's volumes and none, or more than one, has the `ebs_volume_device` device, which the real snapshot would hit again. A refusal is reported first, then missing credentials, then a missing volume; the others are logged. Any other outcome is logged and passes. It runs last because it sends EC2 requests from every node, which count against the account's request rates, so a start that a cheaper step refuses does not send them (#124). An unsafe migration takes no snapshots, so it skips both snapshot steps: `eligible_queue_count` goes straight to the end of the chain, and the re-checks after it still run (#561)

### Queue Scope

Steps 5-8 and 13 check only the queues the migration would move:
durable, non-exclusive classic queues with an HA policy, limited to
`queue_names` when given. `rqm_checks_queue_set:migration_queues/2` returns this
set. Each migration worker selects with the same function,
`rqm_checks_queue_set:select_migration_queues/3`, over the queues led from its
node, and logs the reason for each queue it leaves out.
Other queues in the vhost never block a migration and never get
`skipped` records.

The checks and the workers also share how a run narrows that set:
`rqm_checks_queue_set:exclude_skipped/2` removes skipped queues, and
`rqm_checks_queue_set:batch_limit/2` applies `batch_size` unless `queue_names` is
given.

### Terminal Behavior (Steps 13 to 15)

The `eligible_queue_count` check is ONLY called by `cluster_partitions`, near the end of the chain, and on success its handler runs `snapshot_not_in_progress` and then the last step, `snapshot_permitted`. The chain never starts a migration, in either mode:

- Returns `{ok, Nodes, Opts}` if eligible queues exist, the snapshot dry run passes, and `cluster_partitions` and `plugin_ready_on_all_nodes`, run again after the dry run, still find every node up and its plugin ready (#386), with the validated options (including the `unsuitable_queues` found)
- Returns `{error, no_eligible_queues}` if none; with `queue_names`, `{error, no_matching_queues}` if no named queue exists, or `{error, unsuitable_named_queues}` if every named queue is unsuitable
- Returns `{error, too_many_queues}` if the run would migrate more than `max_queues_for_migration` queues
- Returns `{error, {snapshot_in_progress, _}}` if a node's data volume has a snapshot in progress
- Returns `{error, {snapshot_not_permitted_on_nodes, _}}` or `{error, {data_volume_not_found_on_nodes, _}}` if the snapshot dry run fails

The callers decide what to do with the result:

- `rqm:validate_migration/1` (`validation_only` mode) returns `ok`.
- `rqm:start/1` (`migration` mode) takes the migration lock, refusing with `{error, in_progress}` while a migration or a start holds it, then runs the chain and the migration with the validated options in the calling process, holding the lock throughout (#245).
- `rqm_start:validate_and_start/1` (`migration` mode), used by `POST /start`, takes the migration lock, refusing with `{error, in_progress}` while a migration or another start holds it, then runs the chain once, returns the new migration id and starts the migration in the background with the validated options. It keeps the lock until the migration holds it, so no other migration can make the checks stale. If the migration cannot take the lock after all, a failed migration is recorded under that id (#123).

The mode only decides whether `check_eligible_queue_count` warns about `queue_names` that match no queue: it warns in `migration` mode only, so `/check` does not.

### Code Flow

The chain is in `rqm_validation`.

```erlang
% Entry point
pre_migration_validation(shovel_plugin, Opts) ->
    handle_check_shovel_plugin(rqm_checks_cluster:check_shovel_plugin(), Opts).

% Each handler calls next step on success
handle_check_shovel_plugin(ok, Opts) ->
    pre_migration_validation(khepri_disabled, Opts).

% ... chain continues through all steps ...

% Terminal step
handle_check_cluster_partitions({ok, Nodes}, Opts) ->
    handle_check_eligible_queue_count(rqm_checks_queue_set:check_eligible_queue_count(Opts), Nodes).

handle_check_eligible_queue_count({ok, Opts}, Nodes) ->
    handle_check_snapshot_not_in_progress(
        rqm_checks_cluster:check_snapshot_not_in_progress(), Nodes, Opts
    );
handle_check_eligible_queue_count({error, _} = Error, _Nodes) ->
    Error.

handle_check_snapshot_not_in_progress(ok, Nodes, Opts) ->
    handle_check_snapshot_permitted(
        rqm_checks_cluster:check_snapshot_permitted_on_all_nodes(), Nodes, Opts
    );
handle_check_snapshot_not_in_progress({error, _} = Error, _Nodes, _Opts) ->
    Error.

% Terminal result, the same in both modes. The snapshot checks can take up
% to 30 s each, so cluster_partitions runs again, then plugin_ready_on_all_nodes
% (#386), and the nodes are returned.
handle_check_snapshot_permitted(ok, _Nodes, Opts) ->
    handle_recheck_cluster_partitions(rqm_checks_cluster:check_cluster_partitions(), Opts);
handle_check_snapshot_permitted({error, _} = Error, _Nodes, _Opts) ->
    Error.
```

## Common Mistakes and How to Avoid Them

### Mistake 1: Creating Infinite Loops

**What happened:** Added `eligible_queue_count` as a regular validation step in the middle of the chain. Since `cluster_partitions` also calls `eligible_queue_count`, this created a loop:

```
cluster_partitions -> eligible_queue_count -> queue_suitability -> ... -> cluster_partitions
```

**How to avoid:**
- `eligible_queue_count` is SPECIAL - it's only called at the end by `cluster_partitions`
- Never add it as a regular `pre_migration_validation` clause
- Never call it from any handler except `handle_check_cluster_partitions`

### Mistake 2: Starting Migration in Validation Mode

**What happened:** Removed the mode check from `handle_check_eligible_queue_count`, causing validation to start actual migrations.

**How to avoid:**
- The chain no longer starts migrations: the last step, `snapshot_permitted`, returns `{ok, Nodes, Opts}` in both modes, and only `rqm:start/1` and `rqm_start:validate_and_start/1` start one
- Do not start a migration from inside the chain

### Mistake 3: Breaking the Chain

**What happened:** Handler returned wrong type or called wrong next step, breaking the chain flow.

**How to avoid:**
- Each handler must call `pre_migration_validation(next_step, Opts)` on success
- Handlers return `{error, ...}` on failure
- The chain is linear except for the terminal steps

## Modifying the Validation Chain

### Adding a New Check (Non-Terminal)
1. Add the check function to `rqm_checks`, or to `rqm_checks_cluster` for a check of the cluster or node state
1. Add check function to `rqm_checks` module
2. Add a `pre_migration_validation(your_check, Opts)` clause to `rqm_validation`
3. Add a `handle_check_your_check` function there
4. Insert into chain by modifying the PREVIOUS step's handler to call your check
5. Your handler calls the NEXT step on success
6. Add the check's result, in the same position, to `rqm_checks:check_system_migration_readiness/2`, so `/check` runs it too. Put its failure message in `rqm_checks_format:format_validation_error/1` and use that in the start endpoint's 400, so both give the same reason.

**Example: Adding a check between `disk_space` and `active_alarms`:**

```erlang
% Add clause
pre_migration_validation(your_new_check, Opts) ->
    handle_check_your_new_check(rqm_checks:check_your_new_check(Opts), Opts).

% Add handler
handle_check_your_new_check(ok, Opts) ->
    pre_migration_validation(active_alarms, Opts);
handle_check_your_new_check({error, Reason}, _Opts) ->
    {error, Reason}.

% Modify previous step
handle_check_disk_space({ok, sufficient}, Opts) ->
    pre_migration_validation(your_new_check, Opts);  % Changed from active_alarms
```

### Modifying the Terminal Checks

**DO NOT** add `eligible_queue_count` to the middle of the chain. It's only called by `cluster_partitions`, and its handler runs `snapshot_not_in_progress`, then `snapshot_permitted`, the last step.

If you need to modify eligible queue logic:
1. Modify `rqm_checks_queue_set:check_eligible_queue_count/1`
2. Modify `handle_check_eligible_queue_count/2` if needed
3. DO NOT add `pre_migration_validation(eligible_queue_count, ...)` clause

## Proposed Refactor

The current pattern is error-prone. A better approach:

### List-Based Validation Chain

> **This sketch is incomplete.** It shows the shape of the chain, not a drop-in replacement. Implemented as written, it would change behavior in three ways, so a refactor must carry these over from the current `handle_check_*` functions:
>
> - **Skip mode:** the `queue_sync` and `queue_suitability` funs return `{error, ...}` for bad queues, which ends the chain. The current handlers add those queues with `opts_add_unsuitable_queues/2` and carry on when `skip_unsuitable_queues` is set.
> - **Error translation and logging:** the current handlers translate `{error, disabled}`, `{error, {imbalanced, _}}` and `{error, {unsynchronized_queues, _}}` into the forms `rqm_mgmt` reports, and log these failures. Untranslated, `disabled` and `{imbalanced, _}` would lose their specific messages, and `rqm_mgmt`'s `unsynchronized_queues` clause would try to encode the list of `#unsuitable_queue{}` records as JSON and fail, so a start would get a `500`.
> - **`allow_message_ttl`:** the `queue_suitability` fun passes only `queue_names`, so queues with a queue-level message TTL would be reported unsuitable even when the option is set.

```erlang
validation_checks() ->
    [
        {shovel_plugin, fun rqm_checks_cluster:check_shovel_plugin/0},
        {khepri_disabled, fun rqm_checks_cluster:check_khepri_disabled/0},
        {no_rollback_pending, fun(Opts) ->
            rqm_checks_unresolved:check_no_rollback_pending(Opts#migration_opts.lock_held) end},
        {relaxed_checks, fun rqm_checks_cluster:check_relaxed_checks_setting/0},
        {leader_balance, fun(Opts) ->
            rqm_checks_queue_set:check_leader_balance(Opts#migration_opts.vhost,
                                                      Opts#migration_opts.queue_names) end},
        {queue_sync, fun(Opts) ->
            rqm_checks_suitability:check_queue_synchronization(Opts#migration_opts.vhost,
                                                               Opts#migration_opts.queue_names) end},
        {queue_suitability, fun(Opts) ->
            rqm_checks_suitability:check_queue_suitability(
                Opts#migration_opts.vhost,
                #{queue_names => Opts#migration_opts.queue_names}) end},
        {disk_space, fun(Opts) ->
            rqm_checks_resources:check_disk_space(Opts#migration_opts.vhost,
                                                  Opts#migration_opts.queue_names,
                                                  Opts#migration_opts.unsuitable_queues) end},
        {active_alarms, fun rqm_checks_resources:check_active_alarms/0},
        {memory_usage, fun rqm_checks_resources:check_memory_usage/0},
        {plugin_ready, fun rqm_checks_plugin:check_plugin_ready_on_all_nodes/0},
        {cluster_partitions, fun rqm_checks_cluster:check_cluster_partitions/0},
        {eligible_queue_count, fun rqm_checks_queue_set:check_eligible_queue_count/1},
        {snapshot, fun rqm_checks_cluster:check_snapshot_not_in_progress/0},
        {snapshot_permitted, fun rqm_checks_cluster:check_snapshot_permitted_on_all_nodes/0}
    ].

run_validation_chain(Opts) ->
    run_validation_chain(validation_checks(), Opts, []).

run_validation_chain([], Opts, Nodes) ->
    {ok, Nodes, Opts};
run_validation_chain([{CheckName, CheckFun} | Rest], Opts, Nodes) ->
    case apply_check(CheckFun, Opts) of
        ok ->
            run_validation_chain(Rest, Opts, Nodes);
        {ok, ClusterNodes} when CheckName =:= cluster_partitions ->
            % Terminal: cluster_partitions returns nodes, proceed to final check.
            % This clause must come before the other {ok, _} clauses.
            run_validation_chain(Rest, Opts, ClusterNodes);
        {ok, #migration_opts{} = UpdatedOpts} ->
            run_validation_chain(Rest, UpdatedOpts, Nodes);
        {ok, _Detail} ->
            % A passing check that returns a detail, such as {ok, enabled}
            run_validation_chain(Rest, Opts, Nodes);
        {error, _} = Error ->
            Error
    end.

% The chain only validates: it returns {ok, Nodes, Opts} and the caller
% (rqm:start/1, rqm:validate_migration/1 or rqm_start:validate_and_start/1)
% decides whether to start the migration.
```

### Benefits of Refactor

1. **Clear ordering** - All checks listed in one place
2. **No manual chaining** - Can't forget to call next step
3. **Can't create loops** - Linear list prevents cycles
4. **Easy to modify** - Add/remove/reorder checks in the list
5. **Testable** - Can test chain execution independently

### Implementation Plan

1. Create new module `rqm_validation_chain.erl`
2. Implement list-based chain execution
3. Keep old chain as fallback during transition
4. Add feature flag to switch between old/new
5. Test thoroughly with both implementations
6. Remove old chain once new one is proven stable

## Rules for Future Modifications

1. **NEVER add `eligible_queue_count` to the middle of the chain**
2. **NEVER start a migration from inside the chain**
3. **DRAW the chain on paper before modifying**
4. **TEST both validation and migration modes after changes**
5. **When in doubt, ask before implementing**

## Testing Checklist

After modifying the validation chain, test:

- [ ] Validation mode returns ok without starting migration
- [ ] `rqm:start/1` and `rqm_start:validate_and_start/1` start the migration after validation
- [ ] Each check can fail and stop the chain
- [ ] skip_unsuitable_queues updates Opts correctly
- [ ] No infinite loops (validation completes in reasonable time)
- [ ] No crashes or exceptions

## Historical Bugs

### Bug 1: Infinite Loop (2026-01-16)
- **Cause:** Added `eligible_queue_count` as regular validation step
- **Symptom:** Validation hung, never returned
- **Fix:** Remove from middle of chain, only call from `cluster_partitions`

### Bug 2: Migration Started in Validation Mode (2026-01-16)
- **Cause:** Removed mode check from `handle_check_eligible_queue_count`
- **Symptom:** Validation started actual migration, hung at 100%
- **Fix:** Add mode check to return ok in validation_only mode

**Detailed explanation of Bug 2:**

1. Java client calls start API with 30-second timeout
2. API runs validation (validation_only mode) to check if migration is safe
3. Validation reaches the end and calls `eligible_queue_count` check
4. BUG: `eligible_queue_count` starts a migration even though we're in validation mode
5. Migration spawns and begins running in the background
6. But the validation never returns - it's stuck waiting for this wrongly-started migration
7. Java client times out after 30 seconds because the API never responds
8. Meanwhile, the migration keeps running and completes all queues (10/10 or 20/20)
9. But the migration is in the wrong context - started by validation, not normal flow
10. The migration process exits or hangs without finalizing the status
11. Status stays "in_progress" forever because finalization code never runs

**Why it hung:** The migration was started in validation mode context, which doesn't have proper setup to finalize. Like starting a car in neutral - engine runs but you don't go anywhere.

**The fix:** Check mode before starting migration. Validation mode returns ok, migration mode starts migration.
