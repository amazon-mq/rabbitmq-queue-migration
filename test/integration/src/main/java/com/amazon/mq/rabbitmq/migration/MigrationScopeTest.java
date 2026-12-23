package com.amazon.mq.rabbitmq.migration;

import com.amazon.mq.rabbitmq.AmqpEndpoint;
import com.amazon.mq.rabbitmq.ClusterTopology;
import com.fasterxml.jackson.databind.JsonNode;
import com.rabbitmq.client.Channel;
import com.rabbitmq.client.Connection;
import com.rabbitmq.client.ConnectionFactory;
import com.rabbitmq.client.MessageProperties;
import com.rabbitmq.http.client.Client;
import com.rabbitmq.http.client.domain.PolicyInfo;
import com.rabbitmq.http.client.domain.QueueInfo;
import com.rabbitmq.http.client.domain.UserPermissions;
import java.io.IOException;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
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
 *   <li>A non-mirrored queue with {@code x-message-ttl} must not count among the unsuitable queues
 *       that refuse a start without {@code skip_unsuitable_queues} or {@code queue_names}.
 *   <li>With {@code --max-queues-for-migration=N}, which must match the cluster's {@code
 *       max_queues_for_migration}, a start over the limit must get a 400 naming the count and the
 *       limit, which {@code skip_unsuitable_queues} cannot get under and {@code batch_size} and
 *       {@code queue_names} can.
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
  private static final String CHECK_PLAIN_TTL_QUEUE = "test.scope.plain.ttl";
  private static final String CHECK_EXPIRES_QUEUE = "test.scope.ha-all.expires";
  private static final String BATCH_VHOST = "test-scope-batch";
  private static final String BATCH_QUEUE_PREFIX = "test.scope.ha-all.batch.";
  private static final int BATCH_QUEUE_COUNT = 3;
  private static final String MAX_QUEUES_ARG = "--max-queues-for-migration=";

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

      logger.info("=== Phase 6: A batch whose queues are all led by one node ===");
      boolean batchFollowsLeaders = batchFollowsLeaders(config);

      logger.info("=== Phase 7: Malformed request bodies are rejected ===");
      boolean malformed = rejectsMalformedBodies(config, client);

      logger.info("=== Phase 8: The limit on the number of queues per migration ===");
      boolean limit = enforcesQueueLimit(config, client, maxQueuesFromArgs(args));

      passed =
          checkWithoutSkip
              && withoutSkip
              && checkWithSkip
              && withSkip
              && exclusive
              && allSkipped
              && batchFollowsLeaders
              && malformed
              && limit;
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
        client.waitForMigrationComplete(migrationId, Duration.ofMinutes(2));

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
      logger.info("✅ Migrated only {} (skip_unsuitable_queues={})", queueName, skipUnsuitable);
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
        rejected = noEligibleQueues(e);
      }
      if (!connection.isOpen()) {
        logger.error("❌ The exclusive queue's connection was closed");
        return false;
      }
      return checked && rejected;
    }
  }

  /**
   * Two non-mirrored queues, one with x-message-ttl, and a mirrored queue with x-expires. With
   * skip_unsuitable_queues the start has nothing to migrate, with or without queue_names, so the
   * check must not report ready. Without either, the start is refused for the mirrored queue alone
   * (#148 case 1).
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
        CHECK_PLAIN_TTL_QUEUE,
        new QueueInfo(true, false, false, Map.of("x-message-ttl", 60_000)));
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
    valid &=
        startRejected(
            client,
            true,
            null,
            "All mirrored classic queues in this vhost are unsuitable for migration.",
            Map.of("total_queues", "1", "unsuitable_queues", "1"));
    valid &= checkAgrees(client, true, List.of(CHECK_EXPIRES_QUEUE), false, 1);
    valid &=
        startRejected(
            client,
            true,
            List.of(CHECK_EXPIRES_QUEUE),
            "Every queue in queue_names is unsuitable for migration.",
            Map.of("unsuitable_queues", "1", "not_found", "[]"));
    valid &= checkAgrees(client, false, null, false, 1);
    valid &=
        startRejected(
            client,
            false,
            null,
            "Found 1 unsuitable queue(s). Run the compatibility check to see each queue's reasons,"
                + " or start with skip_unsuitable_queues to skip them.",
            Map.of("problematic_queue_count", "1"));
    return valid;
  }

  /**
   * The start must return a 400 with this reason, and each of these fields in its body, compared as
   * JSON text.
   */
  private static boolean startRejected(
      QueueMigrationClient client,
      boolean skipUnsuitable,
      List<String> queueNames,
      String reason,
      Map<String, String> fields)
      throws Exception {
    try {
      client.startMigration(skipUnsuitable, null, null, false, queueNames);
      logger.error("❌ Migration started (skip={}, queue_names={})", skipUnsuitable, queueNames);
      return false;
    } catch (IOException e) {
      return rejectedWith(
          e, "skip=" + skipUnsuitable + ", queue_names=" + queueNames, reason, fields);
    }
  }

  private static boolean rejectedWith(
      IOException e, String what, String reason, Map<String, String> fields) {
    JsonNode body =
        e instanceof MigrationApiException api && api.getStatusCode() == 400 ? api.getBody() : null;
    boolean valid = body != null && reason.equals(body.path("reason").asText());
    for (Map.Entry<String, String> field : fields.entrySet()) {
      valid &= body != null && field.getValue().equals(body.path(field.getKey()).toString());
    }
    if (!valid) {
      logger.error(
          "❌ Expected a 400 ({}) with reason \"{}\" and {}, got: {}",
          what,
          reason,
          fields,
          e.getMessage());
      return false;
    }
    logger.info("✅ Migration rejected ({}): {}", what, body);
    return true;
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

  private static boolean noEligibleQueues(IOException e) {
    JsonNode body = e instanceof MigrationApiException api ? api.getBody() : null;
    if (body != null && body.path("total_queues").asInt(-1) == 0) {
      logger.info("✅ Migration rejected: {}", e.getMessage());
      return true;
    }
    logger.error("❌ Expected a 400 with total_queues 0, got: {}", e.getMessage());
    return false;
  }

  /**
   * Every queue in the vhost is led by the last node, which does not receive the HTTP request. A
   * run with batch_size 1 must still migrate exactly one queue (#185).
   */
  private static boolean batchFollowsLeaders(TestConfiguration config) throws Exception {
    int leaderNode = config.getNodeCount() - 1;
    if (leaderNode == 0) {
      logger.info("Skipping: the cluster has a single node");
      return true;
    }
    Client httpClient = config.createHttpClient();
    String user = config.getAmqpEndpoint(0).getUsername();
    httpClient.createVhost(BATCH_VHOST);
    httpClient.updatePermissions(BATCH_VHOST, user, new UserPermissions(".*", ".*", ".*"));
    PolicyInfo policy = new PolicyInfo();
    policy.setVhost(BATCH_VHOST);
    policy.setName("test-ha-policy");
    policy.setPattern("ha-all");
    policy.setApplyTo("queues");
    policy.setPriority(1);
    policy.setDefinition(Map.of("ha-mode", "all"));
    httpClient.declarePolicy(BATCH_VHOST, policy.getName(), policy);

    try (Connection connection = connect(config, leaderNode, BATCH_VHOST, "migration-scope-batch");
        Channel channel = connection.createChannel()) {
      for (int i = 0; i < BATCH_QUEUE_COUNT; i++) {
        String queue = BATCH_QUEUE_PREFIX + i;
        channel.queueDeclare(
            queue,
            true,
            false,
            false,
            Map.of("x-queue-type", "classic", "x-queue-master-locator", "client-local"));
        for (int m = 0; m < 5; m++) {
          channel.basicPublish("", queue, null, ("message " + m).getBytes());
        }
      }
    }
    Thread.sleep(2000);

    Set<String> leaders = new HashSet<>();
    for (QueueInfo queue : httpClient.getQueues(BATCH_VHOST)) {
      leaders.add(queue.getNode());
    }
    logger.info("Queue leaders in {}: {}", BATCH_VHOST, leaders);

    QueueMigrationClient client =
        new QueueMigrationClient(
            config.getHttpHost(),
            config.getHttpPort(),
            user,
            config.getAmqpEndpoint(0).getPassword(),
            BATCH_VHOST,
            config.getSslContext());
    String migrationId;
    try {
      migrationId = client.startMigration(false, 1, null, false, null).getMigrationId();
    } catch (IOException e) {
      logger.error("❌ Batch migration rejected: {}", e.getMessage());
      return false;
    }
    QueueMigrationClient.MigrationDetailResponse details =
        client.waitForMigrationComplete(migrationId, Duration.ofMinutes(2));

    boolean valid = true;
    if (!details.isCompleted()) {
      logger.error("❌ Expected status 'completed', got '{}'", details.getStatus());
      valid = false;
    }
    if (details.getTotalQueues() != 1 || details.getCompletedQueues() != 1) {
      logger.error(
          "❌ Expected 1 of 1 queues migrated, got {} of {}",
          details.getCompletedQueues(),
          details.getTotalQueues());
      valid = false;
    }
    long quorum =
        httpClient.getQueues(BATCH_VHOST).stream()
            .filter(q -> "quorum".equals(q.getType()))
            .count();
    if (quorum != 1) {
      logger.error("❌ Expected 1 quorum queue in {}, found {}", BATCH_VHOST, quorum);
      valid = false;
    }
    if (valid) {
      logger.info("✅ batch_size 1 migrated one queue led by {}", leaders);
    }
    return valid;
  }

  private static Integer maxQueuesFromArgs(String[] args) {
    for (String arg : args) {
      if (arg.startsWith(MAX_QUEUES_ARG)) {
        return Integer.parseInt(arg.substring(MAX_QUEUES_ARG.length()));
      }
    }
    return null;
  }

  /**
   * The queues left from the earlier phases are more than the limit, so a start with
   * skip_unsuitable_queues must be refused with the count and the limit (#148 case 4). The check
   * with a batch_size within the limit must pass its queue_count check, and starts with that
   * batch_size or as many queue_names must each migrate that many queues.
   */
  private static boolean enforcesQueueLimit(
      TestConfiguration config, QueueMigrationClient client, Integer maxQueues) throws Exception {
    if (maxQueues == null) {
      logger.info("Skipping: {}N not given", MAX_QUEUES_ARG);
      return true;
    }
    List<String> classic = classicSuitableQueues(config);
    // Room for a batch_size run and a queue_names run, each within the limit.
    if (maxQueues < 1 || classic.size() < 2 * maxQueues) {
      logger.error(
          "❌ {} suitable queues left, too few for the test with a limit of {}",
          classic.size(),
          maxQueues);
      return false;
    }

    boolean valid;
    try {
      client.startMigration(true, null, null, false, null);
      logger.error(
          "❌ Migration of {} queues started over a limit of {}", classic.size(), maxQueues);
      return false;
    } catch (IOException e) {
      valid =
          rejectedWith(
              e,
              "skip=true over the limit",
              "This migration would move "
                  + classic.size()
                  + " queues, more than the limit of "
                  + maxQueues
                  + " (max_queues_for_migration). Use batch_size or queue_names to migrate"
                  + " fewer queues per run.",
              Map.of(
                  "queue_count",
                  String.valueOf(classic.size()),
                  "max_queues",
                  String.valueOf(maxQueues)));
    }

    valid &= queueCountCheckPasses(client, maxQueues);
    String batchMigration =
        client.startMigration(true, maxQueues, null, false, null).getMigrationId();
    valid &= migratesQueues(client, batchMigration, maxQueues, "batch_size " + maxQueues);
    // Named after the batch run, which may take any of the queues.
    List<String> named = classicSuitableQueues(config).subList(0, maxQueues);
    String namedMigration = client.startMigration(false, null, null, false, named).getMigrationId();
    valid &= migratesQueues(client, namedMigration, maxQueues, "queue_names " + named);
    return valid;
  }

  /** The suitable queues the setup declared that are still classic. */
  private static List<String> classicSuitableQueues(TestConfiguration config) {
    Client httpClient = config.createHttpClient();
    String vhost = config.getAmqpEndpoint(0).getVirtualHost();
    List<String> classic = new ArrayList<>();
    for (int i = 0; i < SUITABLE_QUEUE_COUNT; i++) {
      String name = config.getQueuePrefix() + i;
      QueueInfo queue = httpClient.getQueue(vhost, name);
      if (queue != null && "classic".equals(queue.getType())) {
        classic.add(name);
      }
    }
    return classic;
  }

  /** One check with a batch_size within the limit: its queue_count check must pass. */
  private static boolean queueCountCheckPasses(QueueMigrationClient client, int batchSize)
      throws Exception {
    JsonNode check = client.checkMigration(true, batchSize, null);
    for (JsonNode c : check.path("system_checks").path("checks")) {
      if ("queue_count".equals(c.path("check_type").asText())) {
        if ("passed".equals(c.path("status").asText())) {
          logger.info("✅ Check with batch_size {}: queue_count passed", batchSize);
          return true;
        }
        logger.error("❌ Check with batch_size {}: queue_count {}", batchSize, c);
        return false;
      }
    }
    logger.error("❌ Check with batch_size {} has no queue_count check: {}", batchSize, check);
    return false;
  }

  private static boolean migratesQueues(
      QueueMigrationClient client, String migrationId, int expected, String what) throws Exception {
    QueueMigrationClient.MigrationDetailResponse details =
        client.waitForMigrationComplete(migrationId, Duration.ofMinutes(2));
    if (!details.isCompleted()
        || details.getTotalQueues() != expected
        || details.getCompletedQueues() != expected) {
      logger.error(
          "❌ {}: expected {} of {} queues migrated, got status {} and {} of {}",
          what,
          expected,
          expected,
          details.getStatus(),
          details.getCompletedQueues(),
          details.getTotalQueues());
      return false;
    }
    logger.info("✅ {}: migrated {} queues", what, expected);
    return true;
  }

  /**
   * A body the plugin can't use must return 400 from start and check, never fall back to the
   * defaults, which would migrate every eligible queue in the vhost (#179).
   */
  private static boolean rejectsMalformedBodies(
      TestConfiguration config, QueueMigrationClient client) throws Exception {
    Client httpClient = config.createHttpClient();
    String vhost = config.getAmqpEndpoint(0).getVirtualHost();
    long quorumBefore = countQuorumQueues(httpClient, vhost);
    String queue2 = config.getQueuePrefix() + "2";
    List<String> bodies =
        List.of(
            "{\"queue_names\": [\"" + queue2 + "\"]",
            "[\"" + queue2 + "\"]",
            "{\"queue_name\": [\"" + queue2 + "\"]}",
            "{\"queue_names\": [1]}");
    boolean valid = true;
    for (String endpoint : List.of("check", "start")) {
      for (String body : bodies) {
        HttpResponse<String> response = client.postRawBody(endpoint, body);
        if (response.statusCode() != 400) {
          logger.error(
              "❌ {} with body {} returned {}: {}",
              endpoint,
              body,
              response.statusCode(),
              response.body());
          valid = false;
        }
      }
    }
    long quorumAfter = countQuorumQueues(httpClient, vhost);
    if (quorumAfter != quorumBefore) {
      logger.error("❌ Quorum queues went from {} to {}", quorumBefore, quorumAfter);
      valid = false;
    }
    if (valid) {
      logger.info("✅ Malformed bodies were rejected with 400 and nothing migrated");
    }
    return valid;
  }

  private static long countQuorumQueues(Client httpClient, String vhost) {
    return httpClient.getQueues(vhost).stream().filter(q -> "quorum".equals(q.getType())).count();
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

  private static void deleteVhosts(TestConfiguration config) {
    if (config == null) {
      return;
    }
    for (String vhost : List.of(EXCLUSIVE_VHOST, CHECK_VHOST, BATCH_VHOST)) {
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
