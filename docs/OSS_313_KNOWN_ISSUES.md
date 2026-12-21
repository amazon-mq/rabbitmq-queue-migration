# Known Issues on Open-Source RabbitMQ 3.13.7

This document describes upstream issues that affect migrations performed by this
plugin when running on open-source RabbitMQ 3.13.7 (the final release in the
3.13.x series).

---

## Overview

This plugin targets RabbitMQ 3.13.x because mirrored classic queues (the
subject of migration) are deprecated in 3.13.x and removed in 4.0; 3.13.x
is the final series in which they can be migrated. During development and
testing of the plugin, three upstream RabbitMQ issues were observed to occur
more frequently under migration workloads. The fixes for these issues are not
present in any open-source 3.13.x release.

---

## Affected Issues

The following upstream issues can affect migrations on open-source RabbitMQ
3.13.7:

- [rabbitmq/rabbitmq-server#13758](https://github.com/rabbitmq/rabbitmq-server/issues/13758)
- [rabbitmq/rabbitmq-server#14181](https://github.com/rabbitmq/rabbitmq-server/discussions/14181)
- [rabbitmq/rabbitmq-server#15229](https://github.com/rabbitmq/rabbitmq-server/pull/15229)

All three affect classic queues and the shovel subsystem, both of which are
exercised heavily during migration.

---

## Mitigations

There are no effective mitigations available within the plugin or its
configuration, with two exceptions. When a shovel start or stop fails because
of rabbitmq/rabbitmq-server#15229, the shovel plugin can leave behind a lock
that every dynamic shovel in the cluster shares. The plugin makes these calls in a
short-lived process, so such a lock is released at once instead of stalling
every other queue's shovel.

The same issue can crash the dynamic shovel supervisor on a node. When it
does, RabbitMQ does not restart that supervisor, and no shovel can start on
that node again until the shovel plugin, or RabbitMQ, is restarted there. A migration that is
running when this happens fails the queues that node leads and ends
`rollback_pending`; the shovels it had running there are restarted on
another node by the shovel plugin and can deliver some messages twice. The
pre-migration check refuses a start while any node's shovel supervisor is
stopped, so the next migration is not started only to fail; see
[Troubleshooting](TROUBLESHOOTING.md#8-shovel-supervisor-not-running) for how
to restart it.

---

## Quorum Queue Start-Up Failures

Separately from the issues above, RabbitMQ can fail to start a new quorum
queue's Ra servers, for example while a node's Ra log processes restart
after a crash. On 3.13.7 such a failure skips RabbitMQ's own clean-up and
leaves a half-declared quorum queue behind. The plugin does not retry the
declaration, because a retry would reuse that queue: the queue is marked
failed and the migration ends `rollback_pending`. This can happen to empty
queues too, whose classic queue is already deleted by then. See
[Quorum Queue Declaration Failed](TROUBLESHOOTING.md#3-quorum-queue-declaration-failed)
for how to recover.

---

## Operational Best Practices

Migrating empty queues will prevent these issues entirely, and is also the
fastest way to complete migration. Migrating shorter queues reduces the
likelihood of encountering these issues. Where possible, drain queues before
migration, or schedule migration for a time when queue depth is low.

---

## Resolution Paths

- **Amazon MQ for RabbitMQ** broker builds on the 3.13 series include
  backports of the fixes for these issues.
- Operators with the necessary Erlang and RabbitMQ build expertise may
  backport the upstream fixes to their own 3.13.7 build.

The fix for rabbitmq/rabbitmq-server#15229 is a single change to
`mirrored_supervisor:child/2` in `deps/rabbit/src/mirrored_supervisor.erl`:
it returns `undefined` for a child that is already gone, which `check_stop/3`
already treats as a deleted child, instead of raising `badmatch`.

```diff
 child(Sup, Id) ->
-    [Pid] = [Pid || {Id1, Pid, _, _} <- ?SUPERVISOR:which_children(Sup),
-                    Id1 =:= Id],
-    Pid.
+    case [Pid || {Id1, Pid, _, _} <- ?SUPERVISOR:which_children(Sup),
+                 Id1 =:= Id] of
+        [Pid] -> Pid;
+        [] -> undefined
+    end.
```

The module has no include files, so it can be compiled with `erlc` alone and
the resulting `mirrored_supervisor.beam` used in place of the one in the
`rabbit` application's `ebin` directory on every node, followed by a restart
of each node. The plugin's integration tests run on 3.13.7 with this change
applied in this way; see `test/integration/docker`.

---

## Related Documentation

- [Migration Guide](MIGRATION_GUIDE.md)
- [Troubleshooting Guide](TROUBLESHOOTING.md)
