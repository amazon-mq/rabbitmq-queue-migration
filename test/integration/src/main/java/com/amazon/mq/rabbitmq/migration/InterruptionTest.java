package com.amazon.mq.rabbitmq.migration;

import com.amazon.mq.rabbitmq.ClusterTopology;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.rabbitmq.http.client.Client;
import com.rabbitmq.http.client.domain.QueueInfo;
import com.rabbitmq.http.client.domain.UserPermissions;
import java.net.http.HttpResponse;
import java.time.Duration;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Tests migration interruption functionality. Starts a migration, interrupts after a threshold of
 * completed queues, and validates the interrupted state.
 */
public class InterruptionTest {

  private static final Logger logger = LoggerFactory.getLogger(InterruptionTest.class);
  private static final ObjectMapper MAPPER = new ObjectMapper();

  private static final int QUEUE_COUNT = 50;
  private static final int TOTAL_MESSAGES = 10000;
  private static final int INTERRUPT_AFTER_QUEUES = 1;
  private static final String MONITORING_USER = "rqm-interrupt-monitoring";
  private static final int SMALL_SIZE = 4096; // 4K
  private static final int MEDIUM_SIZE = 8192; // 8K
  private static final int LARGE_SIZE = 16384; // 16K

  public static void main(String[] args) {
    try {
      logger.info("Starting migration interruption test");

      // Build the cluster topology from shared connection args (supports
      // --load-balancer, --username, --password, --vhost).
      ClusterTopology topology = MigrationTestSetup.topologyFromArgs(args);
      TestConfiguration config = new TestConfiguration(topology);
      config.setQueueCount(QUEUE_COUNT);
      config.setTotalMessages(TOTAL_MESSAGES);
      config.setSmallMessageSize(SMALL_SIZE);
      config.setMediumMessageSize(MEDIUM_SIZE);
      config.setLargeMessageSize(LARGE_SIZE);
      config.setSmallMessagePercent(90);
      config.setMediumMessagePercent(5);
      config.setLargeMessagePercent(5);
      config.setMigrationTimeout(600);

      // Phase 0: Cleanup
      logger.info("=== Phase 0: Cleanup ===");
      CleanupEnvironment.performCleanup(config);

      // Phase 1: Setup
      logger.info("=== Phase 1: Setup ({} queues, {} messages) ===", QUEUE_COUNT, TOTAL_MESSAGES);
      MigrationTestSetup.execute(config);

      // Phase 2: Collect pre-migration stats. Publishing has finished, so once the stats stop
      // changing they hold each queue's count.
      logger.info("=== Phase 2: Pre-migration statistics ===");
      Map<String, Long> preMigrationCounts = collectStableMessageCounts(config);
      logger.info("Pre-migration: {} queues", preMigrationCounts.size());

      // Phase 3: Start migration and interrupt
      logger.info(
          "=== Phase 3: Start migration and interrupt after {} queues ===", INTERRUPT_AFTER_QUEUES);
      QueueMigrationClient client = config.createMigrationClient();

      QueueMigrationClient.MigrationResponse startResponse = client.startMigration();
      String migrationId = startResponse.getMigrationId();
      if (migrationId == null) {
        logger.error("❌ Failed to get migration ID from start response");
        System.exit(1);
      }
      logger.info("Migration started with ID: {}", migrationId);

      if (!waitAndInterrupt(client, migrationId, INTERRUPT_AFTER_QUEUES)) {
        logger.error("❌ Failed to interrupt migration");
        System.exit(1);
      }

      // Phase 4: Wait for migration to finish after interrupt
      logger.info("=== Phase 4: Wait for migration to complete ===");
      waitForMigrationComplete(client, migrationId);

      // Phase 5: Validate results
      logger.info("=== Phase 5: Validate interruption results ===");
      boolean valid = validateInterruption(client, config, migrationId, preMigrationCounts);

      // Phase 6: Status changes allowed only from the expected state
      logger.info("=== Phase 6: Repeat interrupt, then mark the migration rolled back ===");
      valid &= checkStatusTransitions(config, client, migrationId);

      if (valid) {
        logger.info("✅ Interruption test passed!");
      } else {
        logger.error("❌ Interruption test failed");
        System.exit(1);
      }

    } catch (Exception e) {
      logger.error("Interruption test failed with exception", e);
      System.exit(1);
    }
  }

  /**
   * An interrupt of an interrupted migration changes nothing and succeeds. Once no migration is
   * running, the interrupted migration can be marked rollback_completed, as after a restore from
   * its snapshots; a repeat reports nothing updated, and it can no longer be interrupted. Before
   * that, a monitoring user's rollback_completed is refused and leaves the migration interrupted.
   */
  private static boolean checkStatusTransitions(
      TestConfiguration config, QueueMigrationClient client, String migrationId) throws Exception {
    boolean valid = true;
    String markRolledBack = "{\"status\":\"rollback_completed\"}";

    HttpResponse<String> repeat = client.postMigrationRaw("interrupt", migrationId, null);
    valid &= expect(repeat, 200, "repeated interrupt");

    long deadline = System.currentTimeMillis() + 120_000;
    while (!"not_running".equals(client.getMigrationStatus().getOverallStatus())) {
      if (System.currentTimeMillis() > deadline) {
        logger.error("❌ Migration lock still held two minutes after the migration finished");
        return false;
      }
      Thread.sleep(1000);
    }

    // The same request an administrator sends next, from a user who may not send it.
    valid &= checkRefusedStatusUpdate(config, client, migrationId, markRolledBack);

    HttpResponse<String> marked = client.postMigrationRaw("status", migrationId, markRolledBack);
    valid &= expect(marked, 200, "rollback_completed for an interrupted migration");
    valid &= expectField(marked, "updated", "true");
    HttpResponse<String> markedAgain =
        client.postMigrationRaw("status", migrationId, markRolledBack);
    valid &= expect(markedAgain, 200, "repeated rollback_completed");
    valid &= expectField(markedAgain, "updated", "false");
    String stored = client.getMigrationDetails(migrationId).getStatus();
    if (!"rollback_completed".equals(stored)) {
      logger.error("❌ Expected stored status rollback_completed, got {}", stored);
      valid = false;
    }

    HttpResponse<String> refused = client.postMigrationRaw("interrupt", migrationId, null);
    valid &= expect(refused, 409, "interrupt of a rolled-back migration");
    valid &= expectField(refused, "status", "rollback_completed");
    HttpResponse<String> notSkipped =
        client.postMigrationRaw("status", migrationId, "{\"status\":\"rollback_skipped\"}");
    valid &= expect(notSkipped, 409, "rollback_skipped for a rolled-back migration");
    valid &= expectField(notSkipped, "status", "rollback_completed");
    return valid;
  }

  private static boolean checkRefusedStatusUpdate(
      TestConfiguration config, QueueMigrationClient client, String migrationId, String body)
      throws Exception {
    String before = storedStatus(client, migrationId);
    Client admin = config.createHttpClient();
    String password = "rqm-interrupt-" + UUID.randomUUID();
    try {
      admin.createUser(MONITORING_USER, password.toCharArray(), List.of("monitoring"));
      admin.updatePermissions(
          config.getVirtualHost(), MONITORING_USER, new UserPermissions(".*", ".*", ".*"));
      QueueMigrationClient monitoring =
          new QueueMigrationClient(
              config.getHttpHost(),
              config.getHttpPort(),
              MONITORING_USER,
              password,
              config.getVirtualHost(),
              config.getSslContext());
      HttpResponse<String> refused = monitoring.postMigrationRaw("status", migrationId, body);
      boolean valid = expect(refused, 401, "rollback_completed from a monitoring user");
      valid &= expectField(refused, "reason", "Not administrator user");
      String after = storedStatus(client, migrationId);
      if (!before.equals(after)) {
        logger.error(
            "❌ A refused rollback_completed changed the status from {} to {}", before, after);
        valid = false;
      }
      return valid;
    } finally {
      try {
        admin.deleteUser(MONITORING_USER);
      } catch (Exception e) {
        // Best effort: the user may not have been created.
        logger.warn("Could not delete user {}: {}", MONITORING_USER, e.getMessage());
      }
    }
  }

  private static String storedStatus(QueueMigrationClient client, String migrationId)
      throws Exception {
    QueueMigrationClient.MigrationDetailResponse details = client.getMigrationDetails(migrationId);
    if (details == null) {
      throw new IllegalStateException("migration " + migrationId + " not found");
    }
    return details.getStatus();
  }

  private static boolean expect(HttpResponse<String> response, int status, String what) {
    if (response.statusCode() != status) {
      logger.error(
          "❌ {}: expected {}, got {} {}", what, status, response.statusCode(), response.body());
      return false;
    }
    logger.info("✅ {}: {}", what, status);
    return true;
  }

  private static boolean expectField(HttpResponse<String> response, String field, String value)
      throws Exception {
    String actual = MAPPER.readTree(response.body()).path(field).asText();
    if (!value.equals(actual)) {
      logger.error("❌ Expected {} = {} in {}", field, value, response.body());
      return false;
    }
    return true;
  }

  /**
   * Each test queue's message count, once two readings six seconds apart agree. The stats are
   * emitted every five seconds, so agreeing readings are current.
   *
   * @throws IllegalStateException if the counts are still changing after a minute
   */
  private static Map<String, Long> collectStableMessageCounts(TestConfiguration config)
      throws Exception {
    Map<String, Long> previous = collectMessageCounts(config);
    for (int attempt = 1; attempt <= 10; attempt++) {
      Thread.sleep(6000);
      Map<String, Long> counts = collectMessageCounts(config);
      if (!counts.isEmpty() && counts.equals(previous)) {
        logger.info(
            "Message counts settled after {} seconds: {} messages",
            attempt * 6,
            counts.values().stream().mapToLong(Long::longValue).sum());
        return counts;
      }
      previous = counts;
    }
    throw new IllegalStateException("Test queue message counts did not settle within 60 seconds");
  }

  private static Map<String, Long> collectMessageCounts(TestConfiguration config) throws Exception {
    Client httpClient = config.createHttpClient();
    List<QueueInfo> queues = httpClient.getQueues(config.getVirtualHost());

    Map<String, Long> counts = new HashMap<>();
    for (QueueInfo queue : queues) {
      if (queue.getName().startsWith(config.getQueuePrefix())) {
        counts.put(queue.getName(), queue.getMessagesReady());
      }
    }
    return counts;
  }

  private static boolean waitAndInterrupt(
      QueueMigrationClient client, String migrationId, int threshold) throws Exception {
    logger.info("Waiting for {} queues to complete before interrupting...", threshold);

    long startTime = System.currentTimeMillis();
    long timeout = 300_000; // 5 minutes

    while (System.currentTimeMillis() - startTime < timeout) {
      QueueMigrationClient.MigrationDetailResponse details =
          client.getMigrationDetails(migrationId);

      // Migration record may not exist yet (async creation), retry
      if (details == null) {
        logger.info("Migration not found yet (404), retrying...");
        Thread.sleep(2000);
        continue;
      }

      // Count completed queues from queue details if migration record not yet updated
      int completedCount = details.getCompletedQueues();
      if (completedCount == 0 && !details.getQueueStatuses().isEmpty()) {
        completedCount =
            (int)
                details.getQueueStatuses().stream()
                    .filter(q -> "completed".equals(q.getStatus()))
                    .count();
        logger.info(
            "Counted {} completed queues from {} queue details",
            completedCount,
            details.getQueueStatuses().size());
      }

      logger.info(
          "Migration status: {}, completed: {}/{} queues",
          details.getStatus(),
          completedCount,
          details.getTotalQueues());

      if (details.isFailed()) {
        logger.error("Migration failed: {}", details.getStatus());
        return false;
      }

      if (details.isTerminal()) {
        logger.error(
            "Migration finished before we could interrupt (completed {} queues)", completedCount);
        return false;
      }

      if (completedCount >= threshold) {
        // While the migration runs, its rollback can be neither skipped nor marked completed.
        HttpResponse<String> whileRunning =
            client.postMigrationRaw("status", migrationId, "{\"status\":\"rollback_skipped\"}");
        if (whileRunning.statusCode() != 409) {
          logger.error(
              "❌ rollback_skipped while running: expected 409, got {} {}",
              whileRunning.statusCode(),
              whileRunning.body());
          return false;
        }
        logger.info("Threshold reached: {} queues completed, interrupting...", completedCount);
        client.interruptMigration(migrationId);
        return true;
      }
      Thread.sleep(2000);
    }

    logger.error("Timeout waiting for migration to reach threshold");
    return false;
  }

  private static void waitForMigrationComplete(QueueMigrationClient client, String migrationId)
      throws Exception {
    logger.info("Waiting for migration to finish after interrupt...");

    QueueMigrationClient.MigrationDetailResponse details =
        client.waitForMigrationComplete(migrationId, Duration.ofMinutes(2));
    logger.info("Migration finished with status: {}", details.getStatus());

    // Wait for all queue statuses to be finalized
    // Poll until completed + skipped = total
    long finalizeStart = System.currentTimeMillis();
    long finalizeTimeout = 30_000; // 30 seconds

    while (System.currentTimeMillis() - finalizeStart < finalizeTimeout) {
      details = client.getMigrationDetails(migrationId);
      if (details == null) break;

      int skippedCount =
          (int)
              details.getQueueStatuses().stream()
                  .filter(q -> "skipped".equals(q.getStatus()))
                  .count();
      int accountedFor = details.getCompletedQueues() + skippedCount;

      logger.info(
          "Waiting for queue statuses to finalize: {} completed + {} skipped = {} of {} total",
          details.getCompletedQueues(),
          skippedCount,
          accountedFor,
          details.getTotalQueues());

      if (accountedFor == details.getTotalQueues()) {
        logger.info(
            "All queue statuses finalized: {} completed + {} skipped = {} total",
            details.getCompletedQueues(),
            skippedCount,
            details.getTotalQueues());
        return;
      }

      Thread.sleep(2000);
    }

    logger.warn("Timeout waiting for queue statuses to finalize, proceeding anyway");
  }

  private static boolean validateInterruption(
      QueueMigrationClient client,
      TestConfiguration config,
      String migrationId,
      Map<String, Long> preMigrationCounts)
      throws Exception {
    boolean valid = true;

    // Get detailed migration status
    QueueMigrationClient.MigrationDetailResponse details = client.getMigrationDetails(migrationId);

    if (details == null) {
      logger.error("❌ Migration {} not found", migrationId);
      return false;
    }

    // Validate overall status is interrupted
    if (!details.isInterrupted()) {
      logger.error("❌ Expected status 'interrupted', got '{}'", details.getStatus());
      valid = false;
    } else {
      logger.info("✅ Migration status is 'interrupted'");
    }

    // Count completed and skipped queues
    int completedCount = 0;
    int skippedCount = 0;
    int skippedWithInterruptReason = 0;

    for (QueueMigrationClient.QueueMigrationStatus qs : details.getQueueStatuses()) {
      if (qs.isCompleted()) {
        completedCount++;
      } else if (qs.isSkipped()) {
        skippedCount++;
        if ("interrupted".equals(qs.getReason())) {
          skippedWithInterruptReason++;
        }
      }
    }

    logger.info("Queue status breakdown: {} completed, {} skipped", completedCount, skippedCount);

    // Validate we have both completed and skipped queues
    if (completedCount < INTERRUPT_AFTER_QUEUES) {
      logger.error(
          "❌ Expected at least {} completed queues, got {}",
          INTERRUPT_AFTER_QUEUES,
          completedCount);
      valid = false;
    } else {
      logger.info("✅ At least {} queues completed", INTERRUPT_AFTER_QUEUES);
    }

    if (skippedCount == 0) {
      logger.error("❌ Expected some skipped queues, got none");
      valid = false;
    } else {
      logger.info("✅ {} queues were skipped", skippedCount);
    }

    // Validate skipped queues have reason "interrupted"
    if (skippedWithInterruptReason != skippedCount) {
      logger.error(
          "❌ Expected all skipped queues to have reason 'interrupted', got {}/{}",
          skippedWithInterruptReason,
          skippedCount);
      valid = false;
    } else {
      logger.info("✅ All skipped queues have reason 'interrupted'");
    }

    // Validate queue types in RabbitMQ
    Client httpClient = config.createHttpClient();
    List<QueueInfo> queues = httpClient.getQueues("/");

    int quorumCount = 0;
    int classicCount = 0;

    for (QueueInfo queue : queues) {
      if (queue.getName().startsWith("test.queue.")) {
        if ("quorum".equals(queue.getType())) {
          quorumCount++;
        } else if ("classic".equals(queue.getType())) {
          classicCount++;
        }
      }
    }

    logger.info("Queue types: {} quorum, {} classic", quorumCount, classicCount);

    // Validate total queue count
    int totalQueues = quorumCount + classicCount;
    if (totalQueues != QUEUE_COUNT) {
      logger.error(
          "❌ Total queue count ({}) doesn't match expected ({})", totalQueues, QUEUE_COUNT);
      valid = false;
    } else {
      logger.info("✅ Total queue count matches expected");
    }

    // Validate completed + skipped = total (accounting for race condition)
    if (completedCount + skippedCount != QUEUE_COUNT) {
      logger.error(
          "❌ Completed ({}) + skipped ({}) doesn't equal total ({})",
          completedCount,
          skippedCount,
          QUEUE_COUNT);
      valid = false;
    } else {
      logger.info("✅ Completed + skipped equals total queues");
    }

    valid &=
        validateCompletedQueueCounts(
            httpClient, config.getVirtualHost(), details, preMigrationCounts);

    return valid;
  }

  /**
   * Each completed queue must hold the messages it had before the migration, and its status must
   * report that count as both total and migrated. Nothing publishes or consumes after the setup, so
   * the quorum queue's count only lags in the stats, and is polled until it matches.
   */
  private static boolean validateCompletedQueueCounts(
      Client httpClient,
      String vhost,
      QueueMigrationClient.MigrationDetailResponse details,
      Map<String, Long> preMigrationCounts)
      throws Exception {
    boolean valid = true;
    int checked = 0;
    for (QueueMigrationClient.QueueMigrationStatus qs : details.getQueueStatuses()) {
      if (!qs.isCompleted()) {
        continue;
      }
      checked++;
      String name = qs.getQueueName();
      Long expected = preMigrationCounts.get(name);
      if (expected == null) {
        logger.error("❌ No pre-migration count for completed queue {}", name);
        valid = false;
        continue;
      }
      if (qs.getTotalMessages() != expected || qs.getMigratedMessages() != expected) {
        logger.error(
            "❌ {}: expected total and migrated messages {}, got total {} and migrated {}",
            name,
            expected,
            qs.getTotalMessages(),
            qs.getMigratedMessages());
        valid = false;
      }
      long actual = waitForMessageCount(httpClient, vhost, name, expected);
      if (actual != expected) {
        logger.error(
            "❌ {}: expected {} messages after migration, found {}", name, expected, actual);
        valid = false;
      }
    }
    if (valid) {
      logger.info("✅ Message counts preserved for {} completed queues", checked);
    }
    return valid;
  }

  private static long waitForMessageCount(
      Client httpClient, String vhost, String queueName, long expected) throws Exception {
    long deadline = System.currentTimeMillis() + 30_000;
    while (true) {
      QueueInfo queue = httpClient.getQueue(vhost, queueName);
      long count = queue == null ? -1 : queue.getMessagesReady();
      if (count == expected || System.currentTimeMillis() > deadline) {
        return count;
      }
      Thread.sleep(1000);
    }
  }
}
