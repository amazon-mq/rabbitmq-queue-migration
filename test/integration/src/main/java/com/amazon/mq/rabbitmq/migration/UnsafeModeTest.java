package com.amazon.mq.rabbitmq.migration;

import com.amazon.mq.rabbitmq.AmqpEndpoint;
import com.amazon.mq.rabbitmq.ClusterTopology;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.rabbitmq.client.AMQP;
import com.rabbitmq.client.Channel;
import com.rabbitmq.client.Connection;
import com.rabbitmq.client.ConnectionFactory;
import com.rabbitmq.client.DefaultConsumer;
import com.rabbitmq.client.Envelope;
import com.rabbitmq.http.client.Client;
import com.rabbitmq.http.client.domain.QueueInfo;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.List;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Tests the {@code mode} migration option's {@code "unsafe"} value (#561).
 *
 * <ol>
 *   <li>An invalid {@code mode}, or {@code tolerance} with {@code "unsafe"}, is refused with 400.
 *   <li>{@code /check} with {@code "unsafe"} reports the snapshot checks {@code not_applicable}.
 *   <li>With every client stopped, an unsafe migration moves every queue to quorum and loses no
 *       message, each queue's status reports all its messages migrated, and a connection open
 *       before it starts is still open after it.
 *   <li>With clients running, an unsafe migration completes, every queue ends quorum, and every
 *       client stays connected throughout: a publisher to a queue through the default exchange, a
 *       publisher through the fanout exchange waiting for each publisher confirm, and a consumer
 *       declaring its queue again when it is cancelled. No confirm takes longer than {@link
 *       #CONFIRM_TIMEOUT}. Messages may be lost, so counts are not checked. Afterwards, each queue
 *       bound to the direct exchange still receives a mandatory message published there.
 *   <li>After each migration, {@code /check}'s {@code no_rollback_pending} passes: no migration
 *       shovel or work is left, so the next start is not refused.
 * </ol>
 */
public class UnsafeModeTest {

  private static final Logger logger = LoggerFactory.getLogger(UnsafeModeTest.class);

  private static final int QUEUE_COUNT = 10;
  private static final int MESSAGES_PER_QUEUE = 100;
  private static final int TOTAL_MESSAGES = QUEUE_COUNT * MESSAGES_PER_QUEUE;
  private static final Duration MIGRATION_TIMEOUT = Duration.ofMinutes(5);
  // A consumer cancelled by its queue's deletion declares it again after this.
  private static final long REDECLARE_DELAY_MS = 100;
  // The exchanges MigrationTestSetup declares. Every fifth queue is bound to the fanout exchange,
  // and every third to the direct exchange with routing key DIRECT_KEY_PREFIX and its index.
  private static final String FANOUT_EXCHANGE = "test.fanout";
  private static final String DIRECT_EXCHANGE = "test.direct";
  private static final String DIRECT_KEY_PREFIX = "direct.key.";
  // The longest a publisher confirm may take, migration or not.
  private static final Duration CONFIRM_TIMEOUT = Duration.ofSeconds(30);

  private static final ObjectMapper MAPPER = new ObjectMapper();

  public static void main(String[] args) {
    try {
      logger.info("Starting unsafe mode test");
      ClusterTopology topology = MigrationTestSetup.topologyFromArgs(args);
      TestConfiguration config = new TestConfiguration(topology);
      config.setQueueCount(QUEUE_COUNT);
      config.setTotalMessages(TOTAL_MESSAGES);
      QueueMigrationClient client = config.createMigrationClient();

      boolean passed = true;

      logger.info("=== Phase 1: Option validation ===");
      passed &= refused(client, "{\"mode\": \"yolo\"}", "Invalid value for option 'mode'");
      passed &=
          refused(
              client,
              "{\"mode\": \"unsafe\", \"tolerance\": 5}",
              "Invalid value for option 'tolerance'");

      logger.info("=== Phase 2: Setup, and /check in unsafe mode ===");
      CleanupEnvironment.performCleanup(config);
      MigrationTestSetup.execute(config);
      passed &= snapshotChecksNotApplicable(client);

      logger.info("=== Phase 3: Unsafe migration with every client stopped ===");
      passed &= migrateWithClientsStopped(config, client);

      logger.info("=== Phase 4: Unsafe migration with live clients ===");
      CleanupEnvironment.performCleanup(config);
      MigrationTestSetup.execute(config);
      passed &= migrateWithLiveClients(config, client);

      if (passed) {
        logger.info("✅ Unsafe mode test passed!");
      } else {
        logger.error("❌ Unsafe mode test failed");
        System.exit(1);
      }
    } catch (Exception e) {
      logger.error("Unsafe mode test failed with exception", e);
      System.exit(1);
    }
  }

  private static boolean refused(QueueMigrationClient client, String body, String reasonPrefix)
      throws Exception {
    HttpResponse<String> response = client.postRawBody("start", body);
    String reason = MAPPER.readTree(response.body()).path("reason").asText("");
    if (response.statusCode() == 400 && reason.startsWith(reasonPrefix)) {
      logger.info("✅ {} refused: {}", body, reason);
      return true;
    }
    logger.error(
        "❌ {}: expected 400 '{}...', got {} {}",
        body,
        reasonPrefix,
        response.statusCode(),
        response.body());
    return false;
  }

  private static boolean snapshotChecksNotApplicable(QueueMigrationClient client) throws Exception {
    HttpResponse<String> response = client.postRawBody("check", "{\"mode\": \"unsafe\"}");
    JsonNode body = MAPPER.readTree(response.body());
    int notApplicable = 0;
    for (JsonNode check : body.path("system_checks").path("checks")) {
      String type = check.path("check_type").asText();
      String status = check.path("status").asText();
      if (type.startsWith("snapshot_")) {
        if (!"not_applicable".equals(status)) {
          logger.error("❌ {} is {}, expected not_applicable", type, status);
          return false;
        }
        notApplicable++;
      }
    }
    if (response.statusCode() != 200
        || notApplicable != 2
        || !body.path("system_checks").path("all_passed").asBoolean(false)) {
      logger.error("❌ Unexpected /check response: {} {}", response.statusCode(), response.body());
      return false;
    }
    logger.info("✅ /check reports both snapshot checks not_applicable");
    return true;
  }

  private static boolean migrateWithClientsStopped(
      TestConfiguration config, QueueMigrationClient client) throws Exception {
    Client http = config.createHttpClient();
    long before =
        RabbitMQStatsUtils.waitForTestQueueStatsToStabilize(
            http, config.getVirtualHost(), config.getQueuePrefix(), "pre-migration");
    AmqpEndpoint endpoint = config.getAmqpEndpoint(0);
    ConnectionFactory factory = config.amqpConnectionFactory(endpoint, endpoint.getVirtualHost());
    try (Connection idle = factory.newConnection("unsafe-mode-idle")) {
      String migrationId = startUnsafe(client);
      QueueMigrationClient.MigrationDetailResponse finished =
          client.waitForMigrationComplete(migrationId, MIGRATION_TIMEOUT);
      boolean valid = completed(finished) && modeIsUnsafe(client, migrationId);
      valid &= progressRecorded(client, migrationId);
      valid &= allQuorum(config);
      valid &= nothingLeft(client);
      if (!idle.isOpen()) {
        logger.error("❌ The idle connection was closed during the migration");
        valid = false;
      }
      long after =
          RabbitMQStatsUtils.waitForTestQueueStatsToStabilize(
              http, config.getVirtualHost(), config.getQueuePrefix(), "post-migration");
      if (after != before) {
        logger.error("❌ {} messages before the migration, {} after", before, after);
        valid = false;
      } else {
        logger.info("✅ No message lost with every client stopped ({} messages)", after);
      }
      return valid;
    }
  }

  private static boolean migrateWithLiveClients(
      TestConfiguration config, QueueMigrationClient client) throws Exception {
    AmqpEndpoint endpoint = config.getAmqpEndpoint(0);
    ConnectionFactory factory = config.amqpConnectionFactory(endpoint, endpoint.getVirtualHost());
    String publishedQueue = config.getQueuePrefix() + 0;
    String consumedQueue = config.getQueuePrefix() + 1;
    AtomicBoolean running = new AtomicBoolean(true);
    AtomicLong published = new AtomicLong();
    AtomicLong consumed = new AtomicLong();
    AtomicLong cancelled = new AtomicLong();
    ConfirmCounts confirms = new ConfirmCounts();
    try (Connection publisherConnection = factory.newConnection("unsafe-mode-publisher");
        Connection confirmingConnection = factory.newConnection("unsafe-mode-confirming");
        Connection consumerConnection = factory.newConnection("unsafe-mode-consumer")) {
      Channel consumerChannel = consumerConnection.createChannel();
      consume(consumerChannel, consumedQueue, consumed, cancelled);
      Thread publisher =
          new Thread(
              () -> publish(publisherConnection, publishedQueue, running, published),
              "unsafe-mode-publisher");
      Thread confirming =
          new Thread(
              () -> publishConfirmed(confirmingConnection, running, confirms),
              "unsafe-mode-confirming");
      publisher.start();
      confirming.start();
      boolean valid;
      try {
        String migrationId = startUnsafe(client);
        QueueMigrationClient.MigrationDetailResponse finished =
            client.waitForMigrationComplete(migrationId, MIGRATION_TIMEOUT);
        valid = completed(finished) && modeIsUnsafe(client, migrationId);
      } finally {
        running.set(false);
        publisher.join(10_000);
        confirming.join(CONFIRM_TIMEOUT.toMillis() + 10_000);
      }
      valid &= allQuorum(config);
      valid &= nothingLeft(client);
      valid &= directBindingsRoute(consumerConnection);
      if (!publisherConnection.isOpen()
          || !confirmingConnection.isOpen()
          || !consumerConnection.isOpen()) {
        logger.error("❌ A client connection was closed during the migration");
        valid = false;
      }
      if (published.get() == 0 || consumed.get() == 0 || confirms.acked.get() == 0) {
        logger.error(
            "❌ Clients did no work: published {}, confirmed {}, consumed {}",
            published.get(),
            confirms.acked.get(),
            consumed.get());
        valid = false;
      }
      if (confirms.stalled.get()) {
        logger.error("❌ A publisher confirm took longer than {}", CONFIRM_TIMEOUT);
        valid = false;
      }
      logger.info(
          "Live clients: published {}, confirmed {} (nacked {}), consumed {}, consumer cancelled {}"
              + " time(s)",
          published.get(),
          confirms.acked.get(),
          confirms.nacked.get(),
          consumed.get(),
          cancelled.get());
      return valid;
    }
  }

  /** What the confirming publisher saw. */
  private static final class ConfirmCounts {
    final AtomicLong acked = new AtomicLong();
    final AtomicLong nacked = new AtomicLong();
    final AtomicBoolean stalled = new AtomicBoolean();
  }

  /**
   * Publishes through the fanout exchange, waiting for each message's publisher confirm. A nack is
   * counted, as unsafe mode may lose messages; a confirm that takes longer than {@link
   * #CONFIRM_TIMEOUT} stops the publisher and is reported as stalled.
   */
  private static void publishConfirmed(
      Connection connection, AtomicBoolean running, ConfirmCounts confirms) {
    byte[] body = "unsafe-confirmed".getBytes(StandardCharsets.UTF_8);
    try (Channel channel = connection.createChannel()) {
      channel.confirmSelect();
      while (running.get()) {
        channel.basicPublish(FANOUT_EXCHANGE, "", null, body);
        if (channel.waitForConfirms(CONFIRM_TIMEOUT.toMillis())) {
          confirms.acked.incrementAndGet();
        } else {
          confirms.nacked.incrementAndGet();
        }
        Thread.sleep(5);
      }
    } catch (TimeoutException e) {
      confirms.stalled.set(true);
      logger.error("Confirming publisher stalled: {}", e.getMessage());
    } catch (Exception e) {
      logger.error("Confirming publisher stopped: {}", e.getMessage());
    }
  }

  /**
   * Each queue bound to the direct exchange receives a mandatory message published there with its
   * routing key: the migration kept the binding on the queue under the original name.
   */
  private static boolean directBindingsRoute(Connection connection) throws Exception {
    AtomicLong returned = new AtomicLong();
    boolean valid = true;
    try (Channel channel = connection.createChannel()) {
      channel.addReturnListener(r -> returned.incrementAndGet());
      channel.confirmSelect();
      for (int i = 0; i < QUEUE_COUNT; i += 3) {
        long before = returned.get();
        channel.basicPublish(
            DIRECT_EXCHANGE,
            DIRECT_KEY_PREFIX + i,
            true,
            null,
            "routed".getBytes(StandardCharsets.UTF_8));
        // A return is delivered before the publish's confirm.
        channel.waitForConfirmsOrDie(CONFIRM_TIMEOUT.toMillis());
        if (returned.get() != before) {
          logger.error("❌ {}{} routes to no queue after the migration", DIRECT_KEY_PREFIX, i);
          valid = false;
        }
      }
    }
    if (valid) {
      logger.info("✅ Every direct exchange binding still routes");
    }
    return valid;
  }

  /** Consumes with automatic acknowledgement, declaring the queue again when it is cancelled. */
  private static void consume(
      Channel channel, String queue, AtomicLong consumed, AtomicLong cancelled) throws Exception {
    channel.basicConsume(
        queue,
        true,
        new DefaultConsumer(channel) {
          @Override
          public void handleDelivery(
              String consumerTag, Envelope envelope, AMQP.BasicProperties properties, byte[] body) {
            consumed.incrementAndGet();
          }

          @Override
          public void handleCancel(String consumerTag) {
            cancelled.incrementAndGet();
            // Not on the connection's dispatch thread, which must not block.
            new Thread(
                    () -> {
                      try {
                        Thread.sleep(REDECLARE_DELAY_MS);
                        channel.queueDeclare(queue, true, false, false, null);
                        consume(channel, queue, consumed, cancelled);
                      } catch (Exception e) {
                        logger.warn("Consumer could not resume on {}: {}", queue, e.getMessage());
                      }
                    },
                    "unsafe-mode-consumer-resume")
                .start();
          }
        });
  }

  private static void publish(
      Connection connection, String queue, AtomicBoolean running, AtomicLong published) {
    byte[] body = "unsafe".getBytes(StandardCharsets.UTF_8);
    try (Channel channel = connection.createChannel()) {
      while (running.get()) {
        channel.basicPublish("", queue, null, body);
        published.incrementAndGet();
        Thread.sleep(5);
      }
    } catch (Exception e) {
      logger.error("Publisher stopped: {}", e.getMessage());
    }
  }

  private static String startUnsafe(QueueMigrationClient client) throws Exception {
    HttpResponse<String> response = client.postRawBody("start", "{\"mode\": \"unsafe\"}");
    if (response.statusCode() != 200 && response.statusCode() != 202) {
      throw new RuntimeException(
          "Unsafe start refused: " + response.statusCode() + " " + response.body());
    }
    String migrationId = MAPPER.readTree(response.body()).path("migration_id").asText();
    logger.info("Unsafe migration started with ID: {}", migrationId);
    return migrationId;
  }

  private static boolean completed(QueueMigrationClient.MigrationDetailResponse finished) {
    if (finished.isCompleted() && finished.getCompletedQueues() == QUEUE_COUNT) {
      logger.info("✅ Migration completed, {} queues", QUEUE_COUNT);
      return true;
    }
    logger.error(
        "❌ Migration ended {} with {}/{} queues",
        finished.getStatus(),
        finished.getCompletedQueues(),
        finished.getTotalQueues());
    return false;
  }

  private static boolean modeIsUnsafe(QueueMigrationClient client, String migrationId)
      throws Exception {
    HttpResponse<String> response = client.getMigrationDetailsRaw(migrationId);
    String mode = MAPPER.readTree(response.body()).path("migration").path("mode").asText();
    if ("unsafe".equals(mode)) {
      return true;
    }
    logger.error("❌ The migration's status reports mode '{}'", mode);
    return false;
  }

  /**
   * With every client stopped, each queue's status reports every message it held as migrated, so a
   * completed queue does not show nothing moved.
   */
  private static boolean progressRecorded(QueueMigrationClient client, String migrationId)
      throws Exception {
    HttpResponse<String> response = client.getMigrationDetailsRaw(migrationId);
    boolean valid = true;
    for (JsonNode queue : MAPPER.readTree(response.body()).path("queues")) {
      long total = queue.path("total_messages").asLong(-1);
      long migrated = queue.path("migrated_messages").asLong(-1);
      if (migrated != total) {
        logger.error(
            "❌ {} reports {} of {} messages migrated",
            queue.path("resource").path("name").asText(),
            migrated,
            total);
        valid = false;
      }
    }
    if (valid) {
      logger.info("✅ Every queue reports all its messages migrated");
    }
    return valid;
  }

  /**
   * The {@code no_rollback_pending} check passes after the migration: it left no migration shovel
   * and no migration work on any node, so the next start is not refused.
   */
  private static boolean nothingLeft(QueueMigrationClient client) throws Exception {
    HttpResponse<String> response = client.postRawBody("check", "{\"mode\": \"unsafe\"}");
    for (JsonNode check : MAPPER.readTree(response.body()).path("system_checks").path("checks")) {
      if ("no_rollback_pending".equals(check.path("check_type").asText())) {
        if ("passed".equals(check.path("status").asText())) {
          logger.info("✅ No migration shovel or work is left");
          return true;
        }
        logger.error("❌ no_rollback_pending after the migration: {}", check);
        return false;
      }
    }
    logger.error("❌ No no_rollback_pending check in: {}", response.body());
    return false;
  }

  private static boolean allQuorum(TestConfiguration config) throws Exception {
    List<QueueInfo> queues = config.createHttpClient().getQueues(config.getVirtualHost());
    long quorum = 0;
    boolean valid = true;
    for (QueueInfo queue : queues) {
      String name = queue.getName();
      if (name.startsWith("tmp_")) {
        logger.error("❌ Temporary queue {} is left", name);
        valid = false;
      } else if (name.startsWith(config.getQueuePrefix())) {
        if ("quorum".equals(queue.getType())) {
          quorum++;
        } else {
          logger.error("❌ {} is {}", name, queue.getType());
          valid = false;
        }
      }
    }
    if (quorum != QUEUE_COUNT) {
      logger.error("❌ Expected {} quorum queues, got {}", QUEUE_COUNT, quorum);
      valid = false;
    }
    return valid;
  }
}
