package com.amazon.mq.rabbitmq.migration;

import com.amazon.mq.rabbitmq.AmqpEndpoint;
import com.amazon.mq.rabbitmq.ClusterTopology;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.rabbitmq.client.Channel;
import com.rabbitmq.client.Connection;
import com.rabbitmq.client.ConnectionFactory;
import com.rabbitmq.client.MessageProperties;
import com.rabbitmq.http.client.Client;
import com.rabbitmq.http.client.domain.PolicyInfo;
import com.rabbitmq.http.client.domain.QueueInfo;
import com.rabbitmq.http.client.domain.UserPermissions;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Map;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * The pre-migration checks must cover only the queues the migration would move: non-exclusive
 * mirrored classic queues, and only the named ones when {@code queue_names} is given.
 *
 * <ul>
 *   <li>A non-mirrored queue with {@code x-message-ttl}, an unsuitable mirrored queue and an
 *       unsynchronized mirrored queue, all outside {@code queue_names}, must not block a migration
 *       started without {@code skip_unsuitable_queues}.
 *   <li>With {@code skip_unsuitable_queues}, those queues must not get skipped records.
 *   <li>A vhost whose only queues are exclusive or transient must get a 400 before any client
 *       connection is closed.
 *   <li>The compatibility check must agree with each start: ready when the start succeeds, not
 *       ready when it returns 400, listing only the queues the migration would move.
 * </ul>
 */
public class MigrationScopeTest {

  private static final Logger logger = LoggerFactory.getLogger(MigrationScopeTest.class);

  private static final int SUITABLE_QUEUE_COUNT = 10;
  // No "ha-all" in the name, so the setup's HA policy does not mirror it.
  private static final String NON_MIRRORED_QUEUE = "test.scope.plain.ttl";
  private static final String EXPIRES_QUEUE = "test.scope.ha-all.expires";
  private static final String UNSYNCHRONIZED_QUEUE = "test.scope.unsync";
  private static final String UNSYNC_POLICY = "test-scope-unsync-policy";
  private static final String EXCLUSIVE_VHOST = "test-scope-exclusive";
  private static final String EXCLUSIVE_QUEUE = "test.scope.ha-all.exclusive";
  private static final String TRANSIENT_QUEUE = "test.scope.ha-all.transient";
  private static final String CHECK_VHOST = "test-scope-check";
  private static final String CHECK_PLAIN_QUEUE = "test.scope.plain";
  private static final String CHECK_EXPIRES_QUEUE = "test.scope.ha-all.expires";

  public static void main(String[] args) {
    TestConfiguration config = null;
    boolean passed = false;
    try {
      ClusterTopology topology = MigrationTestSetup.topologyFromArgs(args);
      config = new TestConfiguration(topology);
      config.setQueueCount(SUITABLE_QUEUE_COUNT);
      config.setTotalMessages(100);

      logger.info("=== Phase 0: Cleanup ===");
      CleanupEnvironment.performCleanup(config);

      logger.info("=== Phase 1: Setup ===");
      MigrationTestSetup.execute(config);
      declareOutOfScopeQueues(config);

      QueueMigrationClient client = config.createMigrationClient();

      logger.info("=== Phase 2: Migrate one named queue without skip_unsuitable_queues ===");
      assertStillUnsynchronized(config);
      String queue0 = config.getQueuePrefix() + "0";
      boolean checkWithoutSkip = checkAgrees(client, false, List.of(queue0), true, 1);
      boolean withoutSkip = migratesOnlyNamedQueue(client, queue0, false);

      logger.info("=== Phase 3: Migrate one named queue with skip_unsuitable_queues ===");
      String queue1 = config.getQueuePrefix() + "1";
      boolean checkWithSkip = checkAgrees(client, true, List.of(queue1), true, 1);
      boolean withSkip = migratesOnlyNamedQueue(client, queue1, true);

      logger.info("=== Phase 4: Vhost with only an exclusive and a transient queue ===");
      boolean exclusive = rejectsExclusiveOnlyVhost(config);

      logger.info("=== Phase 5: The check agrees with a start that skips every queue ===");
      boolean allSkipped = checkAgreesWhenEveryQueueIsSkipped(config);

      passed =
          checkWithoutSkip && withoutSkip && checkWithSkip && withSkip && exclusive && allSkipped;
    } catch (Exception e) {
      logger.error("❌ Migration scope test failed", e);
    } finally {
      deletePolicy(config);
      deleteVhosts(config);
    }
    if (passed) {
      logger.info("✅ Migration scope test passed!");
    } else {
      logger.error("❌ Migration scope test failed");
      System.exit(1);
    }
  }

  private static void declareOutOfScopeQueues(TestConfiguration config) throws Exception {
    String vhost = config.getAmqpEndpoint(0).getVirtualHost();

    // Nodes 1 and 2: the setup leaves node 0 with one more leader than each of them.
    config
        .createHttpClient(1)
        .declareQueue(
            vhost,
            NON_MIRRORED_QUEUE,
            new QueueInfo(
                true, false, false, Map.of("x-queue-type", "classic", "x-message-ttl", 60_000)));
    config
        .createHttpClient(2)
        .declareQueue(
            vhost,
            EXPIRES_QUEUE,
            new QueueInfo(
                true, false, false, Map.of("x-queue-type", "classic", "x-expires", 3_600_000)));
    logger.info("Declared {} and {}", NON_MIRRORED_QUEUE, EXPIRES_QUEUE);

    declareUnsynchronizedQueue(config, vhost);
  }

  /**
   * Publishes to a queue before mirroring it with {@code ha-sync-mode: manual}, so its new mirrors
   * stay unsynchronized.
   */
  private static void declareUnsynchronizedQueue(TestConfiguration config, String vhost)
      throws Exception {
    try (Connection connection = connect(config, 1, vhost, "migration-scope-test");
        Channel channel = connection.createChannel()) {
      channel.queueDeclare(
          UNSYNCHRONIZED_QUEUE, true, false, false, Map.of("x-queue-type", "classic"));
      channel.confirmSelect();
      byte[] body = "message".getBytes(StandardCharsets.UTF_8);
      for (int i = 0; i < 100; i++) {
        channel.basicPublish("", UNSYNCHRONIZED_QUEUE, MessageProperties.PERSISTENT_BASIC, body);
      }
      channel.waitForConfirmsOrDie(30_000);
    }

    PolicyInfo policy = new PolicyInfo();
    policy.setVhost(vhost);
    policy.setName(UNSYNC_POLICY);
    policy.setPattern("^test\\.scope\\.unsync$");
    policy.setApplyTo("queues");
    policy.setPriority(2);
    policy.setDefinition(Map.of("ha-mode", "all", "ha-sync-mode", "manual"));
    Client httpClient = config.createHttpClient();
    httpClient.declarePolicy(vhost, UNSYNC_POLICY, policy);

    // A queue with no mirrors yet counts as synchronized, so wait for the policy to add them.
    long deadline = System.currentTimeMillis() + 30_000;
    while (System.currentTimeMillis() < deadline) {
      QueueInfo queue = httpClient.getQueue(vhost, UNSYNCHRONIZED_QUEUE);
      List<String> mirrors = queue == null ? null : queue.getMirrorNodes();
      List<String> synchronised = queue == null ? null : queue.getSynchronisedMirrorNodes();
      int synchronisedCount = synchronised == null ? 0 : synchronised.size();
      if (mirrors != null && !mirrors.isEmpty() && synchronisedCount < mirrors.size()) {
        logger.info(
            "{} has mirrors {}, synchronised {}", UNSYNCHRONIZED_QUEUE, mirrors, synchronised);
        // Lets the ha-all policy mirror the other new, empty queue.
        Thread.sleep(5000);
        return;
      }
      Thread.sleep(500);
    }
    throw new RuntimeException(
        "Timeout waiting for unsynchronized mirrors of " + UNSYNCHRONIZED_QUEUE);
  }

  /** Without this, a queue whose mirrors had synchronized would not test the sync check's scope. */
  private static void assertStillUnsynchronized(TestConfiguration config) throws Exception {
    QueueInfo queue =
        config
            .createHttpClient()
            .getQueue(config.getAmqpEndpoint(0).getVirtualHost(), UNSYNCHRONIZED_QUEUE);
    List<String> mirrors = queue == null ? null : queue.getMirrorNodes();
    List<String> synchronised = queue == null ? null : queue.getSynchronisedMirrorNodes();
    int synchronisedCount = synchronised == null ? 0 : synchronised.size();
    if (mirrors == null || mirrors.isEmpty() || synchronisedCount >= mirrors.size()) {
      throw new RuntimeException(
          UNSYNCHRONIZED_QUEUE + " is no longer unsynchronized: mirrors " + mirrors);
    }
  }

  /** The migration must start, migrate only the named queue and skip nothing. */
  private static boolean migratesOnlyNamedQueue(
      QueueMigrationClient client, String queueName, boolean skipUnsuitable) throws Exception {
    String migrationId;
    try {
      migrationId =
          client
              .startMigration(skipUnsuitable, null, null, false, List.of(queueName))
              .getMigrationId();
    } catch (IOException e) {
      logger.error("❌ Migration of {} rejected: {}", queueName, e.getMessage());
      return false;
    }
    if (migrationId == null) {
      throw new RuntimeException("Failed to get migration ID from start response");
    }
    QueueMigrationClient.MigrationDetailResponse details =
        waitForMigrationComplete(client, migrationId);

    boolean valid = true;
    if (!details.isCompleted()) {
      logger.error("❌ Expected status 'completed', got '{}'", details.getStatus());
      valid = false;
    }
    if (details.getSkippedQueues() != 0) {
      logger.error("❌ Expected skipped_queues 0, got {}", details.getSkippedQueues());
      valid = false;
    }
    for (QueueMigrationClient.QueueMigrationStatus qs : details.getQueueStatuses()) {
      if (!queueName.equals(qs.getQueueName()) || !qs.isCompleted()) {
        logger.error(
            "❌ Unexpected queue status: {} {} {}",
            qs.getQueueName(),
            qs.getStatus(),
            qs.getSkipReasons());
        valid = false;
      }
    }
    if (details.getQueueStatuses().size() != 1) {
      logger.error("❌ Expected 1 queue status, got {}", details.getQueueStatuses().size());
      valid = false;
    }
    if (valid) {
      logger.info(
          "✅ Migrated only {} (skip_unsuitable_queues={})", queueName, skipUnsuitable);
    }
    return valid;
  }

  /**
   * An exclusive queue and a transient queue match the HA policy but the migration never moves
   * them, so the start must fail with no eligible queues and leave client connections open.
   */
  private static boolean rejectsExclusiveOnlyVhost(TestConfiguration config) throws Exception {
    Client httpClient = config.createHttpClient();
    String user = config.getAmqpEndpoint(0).getUsername();
    httpClient.createVhost(EXCLUSIVE_VHOST);
    httpClient.updatePermissions(EXCLUSIVE_VHOST, user, new UserPermissions(".*", ".*", ".*"));
    PolicyInfo policy = new PolicyInfo();
    policy.setVhost(EXCLUSIVE_VHOST);
    policy.setName("test-ha-policy");
    policy.setPattern("ha-all");
    policy.setApplyTo("queues");
    policy.setPriority(1);
    policy.setDefinition(Map.of("ha-mode", "all"));
    httpClient.declarePolicy(EXCLUSIVE_VHOST, policy.getName(), policy);

    try (Connection connection = connect(config, 0, EXCLUSIVE_VHOST, "migration-scope-exclusive");
        Channel channel = connection.createChannel()) {
      channel.queueDeclare(EXCLUSIVE_QUEUE, false, true, false, Map.of("x-queue-type", "classic"));
      channel.queueDeclare(TRANSIENT_QUEUE, false, false, false, Map.of("x-queue-type", "classic"));
      Thread.sleep(2000);

      QueueMigrationClient client =
          new QueueMigrationClient(
              config.getHttpHost(),
              config.getHttpPort(),
              user,
              config.getAmqpEndpoint(0).getPassword(),
              EXCLUSIVE_VHOST,
              config.getSslContext());
      boolean checked = checkAgrees(client, false, null, false, 0);
      boolean rejected;
      try {
        client.startMigration(false);
        logger.error("❌ Migration started in a vhost with only exclusive and transient queues");
        rejected = false;
      } catch (IOException e) {
        rejected = noEligibleQueues(e.getMessage());
      }
      if (!connection.isOpen()) {
        logger.error("❌ The exclusive queue's connection was closed");
        return false;
      }
      return checked && rejected;
    }
  }

  /**
   * A non-mirrored queue and a mirrored queue with x-expires. With skip_unsuitable_queues the start
   * has nothing to migrate, with or without queue_names, so the check must not report ready.
   */
  private static boolean checkAgreesWhenEveryQueueIsSkipped(TestConfiguration config)
      throws Exception {
    Client httpClient = config.createHttpClient();
    String user = config.getAmqpEndpoint(0).getUsername();
    httpClient.createVhost(CHECK_VHOST);
    httpClient.updatePermissions(CHECK_VHOST, user, new UserPermissions(".*", ".*", ".*"));
    PolicyInfo policy = new PolicyInfo();
    policy.setVhost(CHECK_VHOST);
    policy.setName("test-ha-policy");
    policy.setPattern("ha-all");
    policy.setApplyTo("queues");
    policy.setPriority(1);
    policy.setDefinition(Map.of("ha-mode", "all"));
    httpClient.declarePolicy(CHECK_VHOST, policy.getName(), policy);
    httpClient.declareQueue(
        CHECK_VHOST, CHECK_PLAIN_QUEUE, new QueueInfo(true, false, false, Map.of()));
    httpClient.declareQueue(
        CHECK_VHOST,
        CHECK_EXPIRES_QUEUE,
        new QueueInfo(true, false, false, Map.of("x-expires", 3_600_000)));
    Thread.sleep(2000);

    QueueMigrationClient client =
        new QueueMigrationClient(
            config.getHttpHost(),
            config.getHttpPort(),
            user,
            config.getAmqpEndpoint(0).getPassword(),
            CHECK_VHOST,
            config.getSslContext());
    boolean valid = checkAgrees(client, true, null, false, 1);
    valid &= startRejected(client, null);
    valid &= checkAgrees(client, true, List.of(CHECK_EXPIRES_QUEUE), false, 1);
    valid &= startRejected(client, List.of(CHECK_EXPIRES_QUEUE));
    return valid;
  }

  private static boolean startRejected(QueueMigrationClient client, List<String> queueNames)
      throws Exception {
    try {
      client.startMigration(true, null, null, false, queueNames);
      logger.error("❌ Migration started with every queue skipped (queue_names={})", queueNames);
      return false;
    } catch (IOException e) {
      String message = e.getMessage();
      if (message == null || !message.contains("Status: 400")) {
        logger.error("❌ Expected a 400 (queue_names={}), got: {}", queueNames, message);
        return false;
      }
      logger.info("✅ Migration rejected (queue_names={}): {}", queueNames, message);
      return true;
    }
  }

  /**
   * The check must report the readiness the start will show, and list only the queues the migration
   * would move.
   */
  private static boolean checkAgrees(
      QueueMigrationClient client,
      boolean skipUnsuitable,
      List<String> queueNames,
      boolean expectReady,
      int expectedQueues)
      throws Exception {
    JsonNode check = client.checkMigration(skipUnsuitable, queueNames);
    boolean ready = check.path("overall_ready").asBoolean();
    int total = check.path("queue_checks").path("summary").path("total_queues").asInt(-1);
    if (ready != expectReady || total != expectedQueues) {
      logger.error(
          "❌ Check (skip={}, queue_names={}): expected overall_ready {} and {} queue(s), got: {}",
          skipUnsuitable,
          queueNames,
          expectReady,
          expectedQueues,
          check);
      return false;
    }
    logger.info(
        "✅ Check (skip={}, queue_names={}): overall_ready {}, {} queue(s)",
        skipUnsuitable,
        queueNames,
        ready,
        total);
    return true;
  }

  private static boolean noEligibleQueues(String message) throws Exception {
    int bodyStart = message == null ? -1 : message.indexOf("Body: ");
    if (bodyStart >= 0) {
      JsonNode body = new ObjectMapper().readTree(message.substring(bodyStart + 6));
      if (body.path("total_queues").asInt(-1) == 0) {
        logger.info("✅ Migration rejected: {}", message);
        return true;
      }
    }
    logger.error("❌ Expected a 400 with total_queues 0, got: {}", message);
    return false;
  }

  private static Connection connect(
      TestConfiguration config, int node, String vhost, String connectionName) throws Exception {
    AmqpEndpoint endpoint = config.getAmqpEndpoint(node);
    ConnectionFactory factory = new ConnectionFactory();
    factory.setHost(endpoint.getHostname());
    factory.setPort(endpoint.getPort());
    factory.setUsername(endpoint.getUsername());
    factory.setPassword(endpoint.getPassword());
    factory.setVirtualHost(vhost);
    if (config.isLoadBalancerMode()) {
      factory.useSslProtocol(config.getSslContext());
    }
    return factory.newConnection(connectionName);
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

  private static void deleteVhosts(TestConfiguration config) {
    if (config == null) {
      return;
    }
    for (String vhost : List.of(EXCLUSIVE_VHOST, CHECK_VHOST)) {
      try {
        config.createHttpClient().deleteVhost(vhost);
      } catch (Exception e) {
        logger.warn("Failed to delete vhost {}: {}", vhost, e.getMessage());
      }
    }
  }

  private static void deletePolicy(TestConfiguration config) {
    if (config == null) {
      return;
    }
    try {
      config
          .createHttpClient()
          .deletePolicy(config.getAmqpEndpoint(0).getVirtualHost(), UNSYNC_POLICY);
    } catch (Exception e) {
      logger.warn("Failed to delete policy {}: {}", UNSYNC_POLICY, e.getMessage());
    }
  }
}
