# Changelog

## [2.1.1](https://github.com/amazon-mq/rabbitmq-queue-migration/tree/2.1.1) (2026-12-16)

[Full Changelog](https://github.com/amazon-mq/rabbitmq-queue-migration/compare/2.1.0...2.1.1)

**Closed issues:**

- Shovel creation retries never start the shovel after a failed start [\#223](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/223)
- Queue worker: a failed shovel stop leaks the cluster-wide shovel lock and stalls the migration [\#211](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/211)
- Repeated batches can drift out of leader balance [\#188](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/188)
- /check lists queues with unsynchronized mirrors as compatible [\#182](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/182)
- Queue worker: child exit signals and unrelated messages are not handled [\#168](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/168)
- Status API returns 500 when a migrated queue name is not valid UTF-8 [\#131](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/131)
- Status API returns 500 for migration records from 1.0.0 and 1.0.1 [\#129](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/129)
- `ok = handle_migration_exception(...)` fails to match when rollback is pending [\#127](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/127)
- Non-Latin-1 names break or garble `/check`, per-queue errors and 400 reasons [\#126](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/126)
- `POST /start` validates twice and ignores the second result [\#123](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/123)
- Handle transport errors and classify EC2 error codes in `rqm_ebs` [\#122](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/122)
- Snapshots from nodes that succeeded are orphaned when migration preparation fails [\#121](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/121)

**Merged pull requests:**

- Clear a shovel's parameter before retrying a failed start [\#224](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/224) ([lukebakken](https://github.com/lukebakken))
- Pin meck to v1.2.1 [\#222](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/222) ([lukebakken](https://github.com/lukebakken))
- Start and stop shovels in a short-lived process [\#221](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/221) ([lukebakken](https://github.com/lukebakken))
- Validate a migration start once, and refuse it while one is running [\#209](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/209) ([lukebakken](https://github.com/lukebakken))
- List queues with unsynchronized mirrors in /check's per-queue results [\#208](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/208) ([lukebakken](https://github.com/lukebakken))
- Keep queue leaders balanced across repeated batches [\#207](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/207) ([lukebakken](https://github.com/lukebakken))
- Report a queue whose migration child is killed, and bound the wait [\#206](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/206) ([lukebakken](https://github.com/lukebakken))
- Clean up the snapshots taken when migration preparation fails [\#205](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/205) ([lukebakken](https://github.com/lukebakken))
- Decode migration IDs from request URLs with binary\_to\_term safe [\#204](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/204) ([lukebakken](https://github.com/lukebakken))
- Escape check messages and migration names in the management UI [\#203](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/203) ([lukebakken](https://github.com/lukebakken))
- Handle EC2 transport errors and error codes in rqm\_ebs [\#202](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/202) ([lukebakken](https://github.com/lukebakken))
- Keep non-Latin-1 queue names intact in /check and queue errors [\#201](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/201) ([lukebakken](https://github.com/lukebakken))
- Format snapshots stored without an instance ID [\#200](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/200) ([lukebakken](https://github.com/lukebakken))
- Convert queue names that are not valid UTF-8 in status JSON [\#199](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/199) ([lukebakken](https://github.com/lukebakken))
- Return `ok` after recording a rollback-pending migration's error [\#198](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/198) ([lukebakken](https://github.com/lukebakken))

## [2.1.0](https://github.com/amazon-mq/rabbitmq-queue-migration/tree/2.1.0) (2026-12-11)

[Full Changelog](https://github.com/amazon-mq/rabbitmq-queue-migration/compare/2.0.0...2.1.0)

**Closed issues:**

- A batch run can close connections and then migrate no queues [\#185](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/185)
- A failed queue's status record resets its migrated count to 0 [\#180](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/180)
- A malformed or misspelled start body starts a migration of the whole vhost [\#179](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/179)
- Concurrent updates to the migration record can undo rollback\_pending [\#178](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/178)
- A failed queue's status record loses its original arguments and bindings [\#172](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/172)
- Compute the queues a run migrates in one place [\#165](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/165)
- Integration tests do not treat rollback\_pending as terminal [\#164](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/164)
- Completed queue records report every message as migrated [\#163](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/163)
- Some start errors return raw Erlang terms [\#162](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/162)
- A crashed queue worker hangs the migration [\#161](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/161)
- Unsynchronized queues give a raw Erlang term in the 400 [\#153](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/153)
- Shovel start check misreads the starting status and duplicates messages [\#150](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/150)
- Unclear 400 when every queue in queue\_names is unsuitable [\#149](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/149)
- Pre-migration checks use different queue sets than the migration [\#148](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/148)
- Skipped queue status keeps only the last skip reason [\#147](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/147)
- Unsuitable-queue errors count issues instead of queues [\#146](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/146)
- Skipping unsuitable queues miscounts eligible queues [\#144](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/144)
- Per-queue worker timeout crashes with case\_clause and hangs the migration with listeners suspended [\#143](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/143)
- Docs: management HTTP API stays available during a migration [\#142](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/142)
- Management UI: expose allow\_message\_ttl and set\_default\_queue\_type [\#141](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/141)
- `InterruptionTest` fails on hosts with 16 or more schedulers [\#137](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/137)

**Merged pull requests:**

- rabbitmq-queue-migration 2.1.0 [\#197](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/197) ([lukebakken](https://github.com/lukebakken))
- Bring AGENTS.md up to date with 2.1.0 [\#195](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/195) ([lukebakken](https://github.com/lukebakken))
- Offer allow\_message\_ttl and set\_default\_queue\_type in the UI [\#194](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/194) ([lukebakken](https://github.com/lukebakken))
- Document that the HTTP API stays available during a migration [\#193](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/193) ([lukebakken](https://github.com/lukebakken))
- Correct comments and a log message that misdescribe the code [\#192](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/192) ([lukebakken](https://github.com/lukebakken))
- Keep a failed queue's measured migrated count [\#190](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/190) ([lukebakken](https://github.com/lukebakken))
- Update the migration record in a transaction [\#189](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/189) ([lukebakken](https://github.com/lukebakken))
- Reject request bodies that can't be used [\#187](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/187) ([lukebakken](https://github.com/lukebakken))
- Cap each node's batch share at the queues it leads [\#186](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/186) ([lukebakken](https://github.com/lukebakken))
- Fix docs that no longer match the code [\#184](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/184) ([lukebakken](https://github.com/lukebakken))
- Give every validation failure a readable reason [\#177](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/177) ([lukebakken](https://github.com/lukebakken))
- Share one terminal-status rule across the integration tests [\#175](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/175) ([lukebakken](https://github.com/lukebakken))
- Keep a failed queue's original arguments and bindings [\#174](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/174) ([lukebakken](https://github.com/lukebakken))
- Keep the measured migrated count when a queue completes [\#173](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/173) ([lukebakken](https://github.com/lukebakken))
- Make /check agree with a migration start [\#171](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/171) ([lukebakken](https://github.com/lukebakken))
- Select the queues a run migrates in one place [\#170](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/170) ([lukebakken](https://github.com/lukebakken))
- Report every queue worker's result to the gatherer exactly once [\#169](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/169) ([lukebakken](https://github.com/lukebakken))
- Apply max\_queues\_for\_migration to the run, not to each queue [\#167](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/167) ([lukebakken](https://github.com/lukebakken))
- Check only the queues a migration would move [\#160](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/160) ([lukebakken](https://github.com/lukebakken))
- Upload the full broker logs when integration tests fail [\#159](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/159) ([lukebakken](https://github.com/lukebakken))
- List every skip reason of a skipped queue [\#157](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/157) ([lukebakken](https://github.com/lukebakken))
- Report unsynchronized queues with a readable 400 [\#156](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/156) ([lukebakken](https://github.com/lukebakken))
- Report unsuitable named queues with a readable 400 [\#155](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/155) ([lukebakken](https://github.com/lukebakken))
- Count distinct queues in unsuitable-queue errors [\#154](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/154) ([lukebakken](https://github.com/lukebakken))
- Pin the worker pool size of the integration test brokers [\#152](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/152) ([lukebakken](https://github.com/lukebakken))
- Accept a starting shovel in the start check [\#151](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/151) ([lukebakken](https://github.com/lukebakken))
- Count unsuitable queues by name when skipping them [\#145](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/145) ([lukebakken](https://github.com/lukebakken))

## [2.0.0](https://github.com/amazon-mq/rabbitmq-queue-migration/tree/2.0.0) (2026-11-20)

[Full Changelog](https://github.com/amazon-mq/rabbitmq-queue-migration/compare/1.2.1...2.0.0)

**Closed issues:**

- Monitoring-tag users can start and interrupt migrations [\#125](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/125)
- Tag migration EBS snapshots for out-of-band discoverability [\#103](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/103)

**Merged pull requests:**

- rabbitmq-queue-migration 2.0.0 [\#138](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/138) ([lukebakken](https://github.com/lukebakken))
- Require the administrator tag to start, interrupt or change a migration [\#133](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/133) ([lukebakken](https://github.com/lukebakken))
- Publish an existing draft release from `release.sh publish` [\#132](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/132) ([lukebakken](https://github.com/lukebakken))
- Tag migration snapshots with the data volume's tags [\#118](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/118) ([laperlej](https://github.com/laperlej))
- Refresh credentials before deleting EBS snapshots [\#117](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/117) ([sunfinite](https://github.com/sunfinite))
- Surface the message-TTL footgun across the docs [\#107](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/107) ([lukebakken](https://github.com/lukebakken))
- Document removed queue-level TTL as a hidden message-loss cause [\#106](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/106) ([lukebakken](https://github.com/lukebakken))
- Add plugin version indicator to the management UI [\#104](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/104) ([karanaizen](https://github.com/karanaizen))
- Reorganize documentation by operator journey and consolidate message-loss guidance [\#102](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/102) ([lukebakken](https://github.com/lukebakken))
- Support `--load-balancer` in every integration test entry point [\#101](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/101) ([lukebakken](https://github.com/lukebakken))

## [1.2.1](https://github.com/amazon-mq/rabbitmq-queue-migration/tree/1.2.1) (2026-07-13)

[Full Changelog](https://github.com/amazon-mq/rabbitmq-queue-migration/compare/1.2.0...1.2.1)

**Closed issues:**

- Migration tables not replicated: disc\_copies live on a single node [\#96](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/96)

**Merged pull requests:**

- rabbitmq-queue-migration 1.2.1 [\#99](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/99) ([lukebakken](https://github.com/lukebakken))
- Add `release.sh` to automate the release process [\#98](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/98) ([lukebakken](https://github.com/lukebakken))
- Replicate migration tables as `disc_copies` on all cluster nodes [\#97](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/97) ([lukebakken](https://github.com/lukebakken))

## [1.2.0](https://github.com/amazon-mq/rabbitmq-queue-migration/tree/1.2.0) (2026-07-13)

[Full Changelog](https://github.com/amazon-mq/rabbitmq-queue-migration/compare/1.1.0...1.2.0)

**Closed issues:**

- EndToEndMigrationTest message-count validation ignores tolerance and allow\_message\_ttl [\#84](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/84)
- Misleading 'shovel status format unexpected' debug log on every migration [\#83](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/83)
- Spurious per-node WARNING for queue\_names not hosted locally during successful migration [\#82](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/82)
- Add opt-in option to migrate queues with a queue-level message TTL [\#80](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/80)
- Add opt-in flag to set the vhost default queue type to `quorum` after migration [\#79](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/79)
- Document how policy applicability changes when migrating classic queues to quorum queues [\#78](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/78)
- Document post-migration queue redeclaration behavior for clients that omit `x-queue-type` [\#77](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/77)

**Merged pull requests:**

- rabbitmq-queue-migration 1.2.0 [\#95](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/95) ([lukebakken](https://github.com/lukebakken))
- Document how policy applicability changes after migration [\#92](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/92) ([lukebakken](https://github.com/lukebakken))
- Document client redeclaration behavior after migration [\#91](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/91) ([lukebakken](https://github.com/lukebakken))
- Fix per-node warning noise and misleading shovel status log [\#90](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/90) ([lukebakken](https://github.com/lukebakken))
- Make e2e message-count validation aware of `allow_message_ttl` [\#89](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/89) ([lukebakken](https://github.com/lukebakken))
- Add `set_default_queue_type` migration option [\#86](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/86) ([lukebakken](https://github.com/lukebakken))
- Add `allow_message_ttl` migration option [\#85](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/85) ([lukebakken](https://github.com/lukebakken))

## [1.1.0](https://github.com/amazon-mq/rabbitmq-queue-migration/tree/1.1.0) (2026-06-08)

[Full Changelog](https://github.com/amazon-mq/rabbitmq-queue-migration/compare/1.0.6...1.1.0)

**Closed issues:**

- Review all documentation for technical correctness [\#71](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/71)
- Make plugin table init asynchronous; never abort RabbitMQ broker boot [\#69](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/69)
- Do not start plugin in Khepri environments. [\#60](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/60)

**Merged pull requests:**

- rabbitmq-queue-migration 1.1.0 [\#73](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/73) ([lukebakken](https://github.com/lukebakken))
- Review all documentation for technical correctness [\#72](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/72) ([lukebakken](https://github.com/lukebakken))
- Make plugin table init asynchronous; never abort RabbitMQ broker boot [\#70](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/70) ([lukebakken](https://github.com/lukebakken))

## [1.0.6](https://github.com/amazon-mq/rabbitmq-queue-migration/tree/1.0.6) (2026-05-19)

[Full Changelog](https://github.com/amazon-mq/rabbitmq-queue-migration/compare/1.0.5...1.0.6)

**Closed issues:**

- Do not set default queue type to `quorum` at the end of a migration [\#63](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/63)
- Use `PROJECT_VERSION` [\#61](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/61)

**Merged pull requests:**

- docs: Add prominent Mnesia-only compatibility notice [\#59](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/59) ([sauravonwww](https://github.com/sauravonwww))
- Document OSS RabbitMQ 3.13.7 known issues [\#57](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/57) ([lukebakken](https://github.com/lukebakken))
- rabbitmq-queue-migration 1.0.6 [\#65](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/65) ([lukebakken](https://github.com/lukebakken))
- Do not set default queue type after migration [\#64](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/64) ([lukebakken](https://github.com/lukebakken))
- Use `PROJECT_VERSION` [\#62](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/62) ([lukebakken](https://github.com/lukebakken))

## [1.0.5](https://github.com/amazon-mq/rabbitmq-queue-migration/tree/1.0.5) (2026-04-02)

[Full Changelog](https://github.com/amazon-mq/rabbitmq-queue-migration/compare/1.0.4...1.0.5)

**Merged pull requests:**

- Validate vhost binding is valid UTF-8 before processing [\#51](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/51) ([lukebakken](https://github.com/lukebakken))
- Fix documentation accuracy across all docs [\#49](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/49) ([lukebakken](https://github.com/lukebakken))

## [1.0.4](https://github.com/amazon-mq/rabbitmq-queue-migration/tree/1.0.4) (2026-03-19)

[Full Changelog](https://github.com/amazon-mq/rabbitmq-queue-migration/compare/1.0.3...1.0.4)

**Closed issues:**

- 1.0.4 [\#42](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/42)
- Check free disk space on all cluster members [\#44](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/44)
- Check alarm statuses in "Check Compatibility" [\#43](https://github.com/amazon-mq/rabbitmq-queue-migration/issues/43)

**Merged pull requests:**

- Fix several issues in compatibility check [\#45](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/45) ([lukebakken](https://github.com/lukebakken))

## [1.0.3](https://github.com/amazon-mq/rabbitmq-queue-migration/tree/1.0.3) (2026-03-10)

[Full Changelog](https://github.com/amazon-mq/rabbitmq-queue-migration/compare/1.0.2...1.0.3)

**Merged pull requests:**

- Handle 3-tuple EBS snapshot state in `cleanup_node_snapshots` [\#37](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/37) ([lukebakken](https://github.com/lukebakken))

## [1.0.2](https://github.com/amazon-mq/rabbitmq-queue-migration/tree/1.0.2) (2026-02-28)

[Full Changelog](https://github.com/amazon-mq/rabbitmq-queue-migration/compare/1.0.1...1.0.2)

**Merged pull requests:**

- Preserve rollback\_pending status in migration exception handler [\#32](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/32) ([lukebakken](https://github.com/lukebakken))

## [1.0.1](https://github.com/amazon-mq/rabbitmq-queue-migration/tree/1.0.1) (2026-02-09)

[Full Changelog](https://github.com/amazon-mq/rabbitmq-queue-migration/compare/1.0.0...1.0.1)

**Merged pull requests:**

- Add load balancer support for RabbitMQ cluster connections [\#26](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/26) ([lukebakken](https://github.com/lukebakken))
- Query quorum queue leader directly for message counts [\#27](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/27) ([lukebakken](https://github.com/lukebakken))

## [1.0.0](https://github.com/amazon-mq/rabbitmq-queue-migration/tree/1.0.0) (2026-01-26)

[Full Changelog](https://github.com/amazon-mq/rabbitmq-queue-migration/compare/29adee4f7e44b10295bbad651c97d071b559eec5...1.0.0)

**Merged pull requests:**

- Fix all dialyzer warnings [\#19](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/19) ([lukebakken](https://github.com/lukebakken))
- Add message count tolerance for per-message TTL queues [\#18](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/18) ([lukebakken](https://github.com/lukebakken))
- Align test/integration with migration-test-setup features [\#17](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/17) ([lukebakken](https://github.com/lukebakken))
- Reorganize and improve documentation [\#16](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/16) ([lukebakken](https://github.com/lukebakken))
- Add timestamp-based unique prefixes for temporary queues [\#15](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/15) ([lukebakken](https://github.com/lukebakken))
- Add empty queue migration integration test [\#14](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/14) ([lukebakken](https://github.com/lukebakken))
- Add batch migration integration test and fix batch\_size bug [\#13](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/13) ([lukebakken](https://github.com/lukebakken))
- Fix migration skipped queue count bug and add skip unsuitable queues integration test [\#12](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/12) ([lukebakken](https://github.com/lukebakken))
- Add migration interruption integration test [\#5](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/5) ([lukebakken](https://github.com/lukebakken))
- Standardize terminology: replace "incompatible" with "unsuitable" [\#4](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/4) ([lukebakken](https://github.com/lukebakken))
- Add integration tests and documentation for 1.0.0 release [\#3](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/3) ([lukebakken](https://github.com/lukebakken))
- Update GH actions refs [\#2](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/2) ([lukebakken](https://github.com/lukebakken))
- Updates for rollback [\#1](https://github.com/amazon-mq/rabbitmq-queue-migration/pull/1) ([lukebakken](https://github.com/lukebakken))
