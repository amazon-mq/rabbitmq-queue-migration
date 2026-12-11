package com.amazon.mq.rabbitmq.migration;

import com.amazon.mq.rabbitmq.ClusterTopology;
import com.rabbitmq.http.client.Client;
import com.rabbitmq.http.client.domain.QueueInfo;
import java.io.IOException;
import java.util.List;
import java.util.Map;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Skips unsuitable queues that each have more than one issue. Two queues with both {@code
 * x-expires} and {@code x-message-ttl} yield four issue records, more than the one suitable queue
 * named in {@code queue_names} with them, so that queue must still migrate and each skipped queue
 * must count once.
 * Without {@code skip_unsuitable_queues}, the 400 must also count each queue once, and naming only
 * an unsuitable queue must say that it is unsuitable.
 */
public class SkipMultiIssueTest {

  private static final Logger logger = LoggerFactory.getLogger(SkipMultiIssueTest.class);

  // The test setup creates at least 10 queues; the migration names one of them and the two
  // unsuitable queues.
  private static final int SUITABLE_QUEUE_COUNT = 10;
  private static final int MIGRATED_QUEUE_COUNT = 1;
  private static final int UNSUITABLE_QUEUE_COUNT = 2;
  private static final String UNSUITABLE_QUEUE_PREFIX = "test.multi.issue.ha-all.";

  public static void main(String[] args) {
    try {
      ClusterTopology topology = MigrationTestSetup.topologyFromArgs(args);
      TestConfiguration config = new TestConfiguration(topology);
      config.setQueueCount(SUITABLE_QUEUE_COUNT);
      config.setTotalMessages(100);

      logger.info("=== Phase 0: Cleanup ===");
      CleanupEnvironment.performCleanup(config);

      logger.info("=== Phase 1: Setup ===");
      MigrationTestSetup.execute(config);
      declareMultiIssueQueues(config);

      QueueMigrationClient client = config.createMigrationClient();

      logger.info("=== Phase 2: Start without skip_unsuitable_queues ===");
      if (!rejectedWithQueueCount(client)) {
        logger.error("❌ Skip multi-issue queues test failed");
        System.exit(1);
      }

      logger.info("=== Phase 3: Name only an unsuitable queue ===");
      if (!rejectedAsUnsuitable(client)) {
        logger.error("❌ Skip multi-issue queues test failed");
        System.exit(1);
      }

      logger.info("=== Phase 4: Migrate one queue with skip_unsuitable_queues ===");
      List<String> queueNames =
          List.of(
              config.getQueuePrefix() + "0",
              UNSUITABLE_QUEUE_PREFIX + "0",
              UNSUITABLE_QUEUE_PREFIX + "1");
      String migrationId =
          client.startMigration(true, null, null, false, queueNames).getMigrationId();
      if (migrationId == null) {
        throw new RuntimeException("Failed to get migration ID from start response");
      }

      logger.info("=== Phase 5: Validate ===");
      QueueMigrationClient.MigrationDetailResponse details =
          waitForMigrationComplete(client, migrationId);
      if (validate(details)) {
        logger.info("✅ Skip multi-issue queues test passed!");
      } else {
        logger.error("❌ Skip multi-issue queues test failed");
        System.exit(1);
      }
    } catch (Exception e) {
      logger.error("❌ Skip multi-issue queues test failed", e);
      System.exit(1);
    }
  }

  /** The 400 must count each unsuitable queue once, not once per issue. */
  private static boolean rejectedWithQueueCount(QueueMigrationClient client) throws Exception {
    try {
      client.startMigration(false);
      logger.error("❌ Migration started without skip_unsuitable_queues");
      return false;
    } catch (IOException e) {
      String expected = "\"problematic_queue_count\":" + UNSUITABLE_QUEUE_COUNT;
      if (e.getMessage() != null && e.getMessage().contains(expected)) {
        logger.info("✅ Migration rejected: {}", e.getMessage());
        return true;
      }
      logger.error("❌ Expected {} in the error, got: {}", expected, e.getMessage());
      return false;
    }
  }

  /** Naming only unsuitable queues must say so, not that the names matched nothing. */
  private static boolean rejectedAsUnsuitable(QueueMigrationClient client) throws Exception {
    List<String> queueNames = List.of(UNSUITABLE_QUEUE_PREFIX + "0");
    try {
      client.startMigration(true, null, null, false, queueNames);
      logger.error("❌ Migration started with only an unsuitable queue named");
      return false;
    } catch (IOException e) {
      String expected = "Every queue in queue_names is unsuitable for migration";
      if (e.getMessage() != null && e.getMessage().contains(expected)) {
        logger.info("✅ Migration rejected: {}", e.getMessage());
        return true;
      }
      logger.error("❌ Expected '{}' in the error, got: {}", expected, e.getMessage());
      return false;
    }
  }

  private static void declareMultiIssueQueues(TestConfiguration config) throws Exception {
    String vhost = config.getAmqpEndpoint(0).getVirtualHost();
    Map<String, Object> arguments =
        Map.of("x-queue-type", "classic", "x-expires", 3_600_000, "x-message-ttl", 3_600_000);
    for (int i = 0; i < UNSUITABLE_QUEUE_COUNT; i++) {
      String name = UNSUITABLE_QUEUE_PREFIX + i;
      // Nodes 1 and 2: the setup leaves node 0 with one more leader than each of them.
      Client httpClient = config.createHttpClient(i + 1);
      httpClient.declareQueue(vhost, name, new QueueInfo(true, false, false, arguments));
      logger.info("Declared queue {} with arguments {}", name, arguments);
    }
    // Lets the ha-all policy mirror the new, empty queues.
    Thread.sleep(5000);
  }

  private static QueueMigrationClient.MigrationDetailResponse waitForMigrationComplete(
      QueueMigrationClient client, String migrationId) throws Exception {
    long deadline = System.currentTimeMillis() + 120_000;
    while (System.currentTimeMillis() < deadline) {
      QueueMigrationClient.MigrationDetailResponse details =
          client.getMigrationDetails(migrationId);
      if (details != null && (details.isCompleted() || details.isFailed())) {
        return details;
      }
      Thread.sleep(2000);
    }
    throw new RuntimeException("Timeout waiting for migration to complete");
  }

  private static boolean validate(QueueMigrationClient.MigrationDetailResponse details) {
    int completed = 0;
    int skipped = 0;
    int skippedWithBothReasons = 0;
    for (QueueMigrationClient.QueueMigrationStatus qs : details.getQueueStatuses()) {
      if (qs.isCompleted()) {
        completed++;
      } else if (qs.isSkipped()) {
        skipped++;
        if (qs.getSkipReasons().containsAll(List.of("queue_expires", "message_ttl"))) {
          skippedWithBothReasons++;
        } else {
          logger.error("❌ {} skip_reasons: {}", qs.getQueueName(), qs.getSkipReasons());
        }
      }
    }
    logger.info(
        "Migration {}: {} completed, {} skipped queue statuses, skipped_queues={}",
        details.getStatus(),
        completed,
        skipped,
        details.getSkippedQueues());

    boolean valid = true;
    if (!details.isCompleted()) {
      logger.error("❌ Expected status 'completed', got '{}'", details.getStatus());
      valid = false;
    }
    if (completed != MIGRATED_QUEUE_COUNT) {
      logger.error("❌ Expected {} completed queues, got {}", MIGRATED_QUEUE_COUNT, completed);
      valid = false;
    }
    if (skipped != UNSUITABLE_QUEUE_COUNT) {
      logger.error(
          "❌ Expected {} skipped queue statuses, got {}", UNSUITABLE_QUEUE_COUNT, skipped);
      valid = false;
    }
    if (skippedWithBothReasons != UNSUITABLE_QUEUE_COUNT) {
      logger.error(
          "❌ Expected {} skipped queues with both reasons, got {}",
          UNSUITABLE_QUEUE_COUNT,
          skippedWithBothReasons);
      valid = false;
    }
    if (details.getSkippedQueues() != UNSUITABLE_QUEUE_COUNT) {
      logger.error(
          "❌ Expected skipped_queues {}, got {}",
          UNSUITABLE_QUEUE_COUNT,
          details.getSkippedQueues());
      valid = false;
    }
    return valid;
  }
}
