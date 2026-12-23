package com.amazon.mq.rabbitmq.migration;

import com.amazon.mq.rabbitmq.AmqpEndpoint;
import com.amazon.mq.rabbitmq.ClusterTopology;
import com.rabbitmq.client.AMQP;
import com.rabbitmq.client.Channel;
import com.rabbitmq.client.Connection;
import com.rabbitmq.client.ConnectionFactory;
import com.rabbitmq.http.client.Client;
import com.rabbitmq.http.client.domain.QueueInfo;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.List;
import java.util.Map;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Tests the {@code allow_message_ttl} migration option.
 *
 * <p>Creates a set of mirrored classic queues where a subset carries a queue-level message TTL
 * ({@code x-message-ttl}), and validates the deterministic behavior of the option:
 *
 * <ol>
 *   <li>Without the flag, migration fails because the TTL queues are unsuitable ({@code
 *       message_ttl}).
 *   <li>With {@code allow_message_ttl=true}, migration succeeds and every queue becomes quorum.
 *   <li>The migrated quorum queues retain their {@code x-message-ttl} argument.
 *   <li>A queue whose messages expire during the migration completes with {@code migrated_messages}
 *       below {@code total_messages} (#163), and every other queue with the two equal.
 * </ol>
 *
 * <p>The queue-level TTL is long, so no message expires on its own. The expiry is made
 * deterministic instead: after the setup, messages with a short per-message TTL are published
 * behind one TTL queue's messages and left to expire before the migration starts. A classic queue
 * drops expired messages only once they reach its head, so they are still counted when the queue's
 * migration starts, and dropped when the shovel reaches them.
 */
public class AllowMessageTtlTest {

  private static final Logger logger = LoggerFactory.getLogger(AllowMessageTtlTest.class);

  private static final int QUEUE_COUNT = 10;
  private static final int MESSAGES_PER_QUEUE = 200;
  private static final int TOTAL_MESSAGES = QUEUE_COUNT * MESSAGES_PER_QUEUE;
  // RabbitMQSetup applies x-message-ttl to every 5th queue when TTL is enabled.
  private static final int EXPECTED_TTL_QUEUE_COUNT = QUEUE_COUNT / 5;
  // Long TTL so nothing expires during migration (keeps this test deterministic).
  private static final long TTL_MILLISECONDS = 3_600_000L; // 1 hour
  // A TTL queue, given messages that expire before the migration starts.
  private static final int EXPIRY_QUEUE_INDEX = 0;
  private static final int EXPIRING_MESSAGES = 50;
  private static final String EXPIRING_MESSAGE_TTL = "1000";

  public static void main(String[] args) {
    try {
      logger.info("Starting allow_message_ttl test");

      // Build the cluster topology from shared connection args (supports
      // --load-balancer, --username, --password, --vhost).
      ClusterTopology topology = MigrationTestSetup.topologyFromArgs(args);
      TestConfiguration config = new TestConfiguration(topology);
      config.setQueueCount(QUEUE_COUNT);
      config.setTotalMessages(TOTAL_MESSAGES);
      config.setEnableTTL(true);
      config.setTtlMilliseconds(TTL_MILLISECONDS);

      // Phase 0: Cleanup
      logger.info("=== Phase 0: Cleanup ===");
      CleanupEnvironment.performCleanup(config);

      // Phase 1: Setup (a subset of queues will carry x-message-ttl)
      logger.info(
          "=== Phase 1: Setup ({} queues, ~{} with message TTL) ===",
          QUEUE_COUNT,
          EXPECTED_TTL_QUEUE_COUNT);
      MigrationTestSetup.execute(config);

      QueueMigrationClient client = config.createMigrationClient();

      // Phase 2: Attempt migration without the flag (should fail on message_ttl)
      logger.info("=== Phase 2: Attempt migration without allow_message_ttl ===");
      if (!attemptMigrationWithoutFlag(client)) {
        logger.error("❌ Migration should have failed without allow_message_ttl");
        System.exit(1);
      }

      String expiryQueue = config.getQueuePrefix() + EXPIRY_QUEUE_INDEX;
      publishExpiringMessages(config, expiryQueue);

      // Phase 3: Migrate with the flag (should succeed)
      logger.info("=== Phase 3: Migrate with allow_message_ttl=true ===");
      String migrationId = startMigrationWithFlag(client);
      if (migrationId == null) {
        logger.error("❌ Failed to start migration with allow_message_ttl");
        System.exit(1);
      }

      // Phase 4: Wait for completion
      logger.info("=== Phase 4: Wait for migration to complete ===");
      QueueMigrationClient.MigrationDetailResponse finished =
          client.waitForMigrationComplete(migrationId, Duration.ofMinutes(2));
      if (finished.isFailed()) {
        logger.error("Migration failed: {}", finished.getStatus());
        throw new RuntimeException("Migration failed");
      }
      if (finished.isCompleted()) {
        logger.info("Migration completed successfully");
      }

      // Phase 5: Validate results
      logger.info("=== Phase 5: Validate results ===");
      boolean counted = validateMessageCounts(finished, expiryQueue);
      if (validateResults(config) && counted) {
        logger.info("✅ allow_message_ttl test passed!");
      } else {
        logger.error("❌ allow_message_ttl test failed");
        System.exit(1);
      }

    } catch (Exception e) {
      logger.error("allow_message_ttl test failed with exception", e);
      System.exit(1);
    }
  }

  private static boolean attemptMigrationWithoutFlag(QueueMigrationClient client) {
    try {
      client.startMigration(false);
      logger.error("Migration started without allow_message_ttl - this should have failed");
      return false;
    } catch (Exception e) {
      String errorMsg = e.getMessage();
      if (errorMsg != null
          && (errorMsg.contains("unsuitable") || errorMsg.contains("validation error"))) {
        logger.info("✅ Migration correctly failed without the flag: {}", errorMsg);
        return true;
      }
      logger.error("Migration failed but with unexpected error: {}", errorMsg);
      return false;
    }
  }

  private static String startMigrationWithFlag(QueueMigrationClient client) throws Exception {
    // skipUnsuitableQueues=false, no batching, allowMessageTtl=true
    QueueMigrationClient.MigrationResponse response =
        client.startMigration(false, null, null, true);
    String migrationId = response.getMigrationId();
    if (migrationId != null) {
      logger.info("Migration started with ID: {}", migrationId);
    }
    return migrationId;
  }

  /**
   * Publishes messages with a short per-message TTL behind the queue's messages, and waits for them
   * to expire.
   */
  private static void publishExpiringMessages(TestConfiguration config, String queue)
      throws Exception {
    AmqpEndpoint endpoint = config.getAmqpEndpoint(0);
    ConnectionFactory factory = new ConnectionFactory();
    factory.setHost(endpoint.getHostname());
    factory.setPort(endpoint.getPort());
    factory.setUsername(endpoint.getUsername());
    factory.setPassword(endpoint.getPassword());
    factory.setVirtualHost(endpoint.getVirtualHost());
    if (config.isLoadBalancerMode()) {
      factory.useSslProtocol(config.getSslContext());
    }
    AMQP.BasicProperties properties =
        new AMQP.BasicProperties.Builder().deliveryMode(2).expiration(EXPIRING_MESSAGE_TTL).build();
    byte[] body = "expiring".getBytes(StandardCharsets.UTF_8);
    try (Connection connection = factory.newConnection("allow-message-ttl-test");
        Channel channel = connection.createChannel()) {
      channel.confirmSelect();
      for (int i = 0; i < EXPIRING_MESSAGES; i++) {
        channel.basicPublish("", queue, properties, body);
      }
      channel.waitForConfirmsOrDie(30_000);
    }
    Thread.sleep(3 * Long.parseLong(EXPIRING_MESSAGE_TTL));
    logger.info(
        "Published {} messages with a {} ms TTL to {}, now expired",
        EXPIRING_MESSAGES,
        EXPIRING_MESSAGE_TTL,
        queue);
  }

  /**
   * The expiry queue must report fewer migrated messages than it had when its migration started,
   * and every other queue the same number.
   */
  private static boolean validateMessageCounts(
      QueueMigrationClient.MigrationDetailResponse details, String expiryQueue) {
    boolean valid = true;
    boolean expiryQueueSeen = false;
    for (QueueMigrationClient.QueueMigrationStatus qs : details.getQueueStatuses()) {
      long total = qs.getTotalMessages();
      long migrated = qs.getMigratedMessages();
      boolean expected;
      if (expiryQueue.equals(qs.getQueueName())) {
        expiryQueueSeen = true;
        expected = qs.isCompleted() && migrated >= 0 && migrated < total;
      } else {
        expected = qs.isCompleted() && total >= 0 && migrated == total;
      }
      if (!expected) {
        logger.error(
            "❌ {}: status {}, total_messages {}, migrated_messages {}",
            qs.getQueueName(),
            qs.getStatus(),
            total,
            migrated);
        valid = false;
      } else if (expiryQueue.equals(qs.getQueueName())) {
        logger.info(
            "✅ {}: migrated_messages {} below total_messages {}", expiryQueue, migrated, total);
      }
    }
    if (!expiryQueueSeen) {
      logger.error("❌ No status for {}", expiryQueue);
      valid = false;
    }
    return valid;
  }

  private static boolean validateResults(TestConfiguration config) throws Exception {
    boolean valid = true;

    Client httpClient = config.createHttpClient();
    List<QueueInfo> queues = httpClient.getQueues("/");
    String queuePrefix = config.getQueuePrefix();

    int quorumCount = 0;
    int classicCount = 0;
    int ttlRetainedCount = 0;

    for (QueueInfo queue : queues) {
      if (!queue.getName().startsWith(queuePrefix)) {
        continue;
      }
      if ("quorum".equals(queue.getType())) {
        quorumCount++;
      } else if ("classic".equals(queue.getType())) {
        classicCount++;
      }

      Map<String, Object> arguments = queue.getArguments();
      if (arguments != null && arguments.containsKey("x-message-ttl")) {
        ttlRetainedCount++;
      }
    }

    logger.info(
        "Queue types: {} quorum, {} classic; {} retain x-message-ttl",
        quorumCount,
        classicCount,
        ttlRetainedCount);

    // All test queues should now be quorum (none blocked, none left classic).
    if (quorumCount != QUEUE_COUNT) {
      logger.error("❌ Expected {} quorum queues, got {}", QUEUE_COUNT, quorumCount);
      valid = false;
    } else {
      logger.info("✅ All {} queues migrated to quorum", QUEUE_COUNT);
    }

    if (classicCount != 0) {
      logger.error("❌ Expected 0 classic queues remaining, got {}", classicCount);
      valid = false;
    } else {
      logger.info("✅ No classic queues remain");
    }

    // The TTL-carrying queues should still have x-message-ttl after migration.
    if (ttlRetainedCount != EXPECTED_TTL_QUEUE_COUNT) {
      logger.error(
          "❌ Expected {} migrated queues to retain x-message-ttl, got {}",
          EXPECTED_TTL_QUEUE_COUNT,
          ttlRetainedCount);
      valid = false;
    } else {
      logger.info("✅ Migrated queues retained x-message-ttl ({} queues)", ttlRetainedCount);
    }

    return valid;
  }
}
