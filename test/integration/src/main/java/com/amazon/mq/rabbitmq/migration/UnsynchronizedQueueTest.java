package com.amazon.mq.rabbitmq.migration;

import com.amazon.mq.rabbitmq.AmqpEndpoint;
import com.amazon.mq.rabbitmq.ClusterTopology;
import com.rabbitmq.client.Channel;
import com.rabbitmq.client.Connection;
import com.rabbitmq.client.ConnectionFactory;
import com.rabbitmq.client.MessageProperties;
import com.rabbitmq.http.client.Client;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.rabbitmq.http.client.domain.PolicyInfo;
import com.rabbitmq.http.client.domain.QueueInfo;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Map;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Starts a migration without {@code skip_unsuitable_queues} while a mirrored queue has
 * unsynchronized mirrors. The 400 must give a readable reason and list the queue by name.
 */
public class UnsynchronizedQueueTest {

  private static final Logger logger = LoggerFactory.getLogger(UnsynchronizedQueueTest.class);

  private static final String UNSYNCHRONIZED_QUEUE = "test.unsync.queue";
  private static final String POLICY_NAME = "test-unsync-policy";
  private static final int MESSAGE_COUNT = 100;

  public static void main(String[] args) {
    TestConfiguration config = null;
    boolean passed = false;
    try {
      ClusterTopology topology = MigrationTestSetup.topologyFromArgs(args);
      config = new TestConfiguration(topology);
      config.setTotalMessages(100);

      logger.info("=== Phase 0: Cleanup ===");
      CleanupEnvironment.performCleanup(config);

      logger.info("=== Phase 1: Setup ===");
      MigrationTestSetup.execute(config);
      declareUnsynchronizedQueue(config);

      logger.info("=== Phase 2: Start without skip_unsuitable_queues ===");
      passed = rejectedWithQueueName(config.createMigrationClient());
    } catch (Exception e) {
      logger.error("❌ Unsynchronized queue test failed", e);
    } finally {
      deletePolicy(config);
    }
    if (passed) {
      logger.info("✅ Unsynchronized queue test passed!");
    } else {
      logger.error("❌ Unsynchronized queue test failed");
      System.exit(1);
    }
  }

  /**
   * Publishes to a queue before mirroring it with {@code ha-sync-mode: manual}, so its new mirrors
   * stay unsynchronized.
   */
  private static void declareUnsynchronizedQueue(TestConfiguration config) throws Exception {
    // Node 1: the setup leaves node 0 with one more leader than each other node.
    AmqpEndpoint endpoint = config.getAmqpEndpoint(1);
    ConnectionFactory factory = new ConnectionFactory();
    factory.setHost(endpoint.getHostname());
    factory.setPort(endpoint.getPort());
    factory.setUsername(endpoint.getUsername());
    factory.setPassword(endpoint.getPassword());
    factory.setVirtualHost(endpoint.getVirtualHost());
    if (config.isLoadBalancerMode()) {
      factory.useSslProtocol(config.getSslContext());
    }
    try (Connection connection = factory.newConnection("unsynchronized-queue-test");
        Channel channel = connection.createChannel()) {
      channel.queueDeclare(
          UNSYNCHRONIZED_QUEUE, true, false, false, Map.of("x-queue-type", "classic"));
      channel.confirmSelect();
      byte[] body = "message".getBytes(StandardCharsets.UTF_8);
      for (int i = 0; i < MESSAGE_COUNT; i++) {
        channel.basicPublish("", UNSYNCHRONIZED_QUEUE, MessageProperties.PERSISTENT_BASIC, body);
      }
      channel.waitForConfirmsOrDie(30_000);
    }

    PolicyInfo policy = new PolicyInfo();
    policy.setVhost(endpoint.getVirtualHost());
    policy.setName(POLICY_NAME);
    policy.setPattern("^test\\.unsync\\.");
    policy.setApplyTo("queues");
    policy.setPriority(2);
    policy.setDefinition(Map.of("ha-mode", "all", "ha-sync-mode", "manual"));
    config.createHttpClient().declarePolicy(endpoint.getVirtualHost(), POLICY_NAME, policy);
    logger.info(
        "Declared {} with {} messages and manual mirror sync", UNSYNCHRONIZED_QUEUE, MESSAGE_COUNT);
    awaitUnsynchronizedMirrors(config.createHttpClient(), endpoint.getVirtualHost());
  }

  /** A queue with no mirrors yet counts as synchronized, so wait for the policy to add them. */
  private static void awaitUnsynchronizedMirrors(Client httpClient, String vhost) throws Exception {
    long deadline = System.currentTimeMillis() + 30_000;
    while (System.currentTimeMillis() < deadline) {
      QueueInfo queue = httpClient.getQueue(vhost, UNSYNCHRONIZED_QUEUE);
      List<String> mirrors = queue == null ? null : queue.getMirrorNodes();
      List<String> synchronised = queue == null ? null : queue.getSynchronisedMirrorNodes();
      int synchronisedCount = synchronised == null ? 0 : synchronised.size();
      if (mirrors != null && !mirrors.isEmpty() && synchronisedCount < mirrors.size()) {
        logger.info(
            "{} has mirrors {}, synchronised {}", UNSYNCHRONIZED_QUEUE, mirrors, synchronised);
        return;
      }
      Thread.sleep(500);
    }
    throw new RuntimeException(
        "Timeout waiting for unsynchronized mirrors of " + UNSYNCHRONIZED_QUEUE);
  }

  private static boolean rejectedWithQueueName(QueueMigrationClient client) throws Exception {
    try {
      client.startMigration(false);
      logger.error("❌ Migration started with an unsynchronized queue");
      return false;
    } catch (IOException e) {
      String message = e.getMessage();
      int bodyStart = message == null ? -1 : message.indexOf("Body: ");
      if (bodyStart >= 0) {
        JsonNode body = new ObjectMapper().readTree(message.substring(bodyStart + 6));
        JsonNode queues = body.path("unsynchronized_queues");
        boolean listed = false;
        for (JsonNode queue : queues) {
          listed |= UNSYNCHRONIZED_QUEUE.equals(queue.asText());
        }
        if (listed && !body.path("reason").asText().startsWith("Migration validation failed")) {
          logger.info("✅ Migration rejected: {}", message);
          return true;
        }
      }
      logger.error(
          "❌ Expected {} in unsynchronized_queues and a readable reason, got: {}",
          UNSYNCHRONIZED_QUEUE,
          message);
      return false;
    }
  }

  private static void deletePolicy(TestConfiguration config) {
    if (config == null) {
      return;
    }
    try {
      Client httpClient = config.createHttpClient();
      httpClient.deletePolicy(config.getAmqpEndpoint(0).getVirtualHost(), POLICY_NAME);
    } catch (Exception e) {
      logger.warn("Failed to delete policy {}: {}", POLICY_NAME, e.getMessage());
    }
  }
}
