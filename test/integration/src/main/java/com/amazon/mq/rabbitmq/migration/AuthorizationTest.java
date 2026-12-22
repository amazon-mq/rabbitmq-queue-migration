package com.amazon.mq.rabbitmq.migration;

import com.amazon.mq.rabbitmq.ClusterTopology;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.rabbitmq.http.client.Client;
import com.rabbitmq.http.client.domain.UserPermissions;
import java.net.URI;
import java.net.URLEncoder;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Base64;
import java.util.List;
import java.util.UUID;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Checks which users can call each queue migration HTTP endpoint. Reading migration status and
 * running the compatibility check need the monitoring tag; starting, interrupting and changing a
 * migration need the administrator tag.
 *
 * <p>Every refusal is checked against the 401 reason the management plugin sends, so a 503 (plugin
 * not ready) or a 400 (validation) cannot pass for one, and every refused route is shown to be
 * reachable by getting a response other than 401 as an administrator.
 */
public class AuthorizationTest {
  private static final Logger logger = LoggerFactory.getLogger(AuthorizationTest.class);

  private static final String MONITORING_USER = "rqm-auth-monitoring";
  private static final String MANAGEMENT_USER = "rqm-auth-management";
  private static final String NO_TAGS_USER = "rqm-auth-no-tags";
  private static final String PASSWORD = "rqm-auth-" + UUID.randomUUID();
  // A vhost with no queues: an administrator's start reaches validation and is refused with 400,
  // so the start route can be shown reachable without starting a migration.
  private static final String EMPTY_VHOST = "rqm-auth-empty";
  private static final String ROLLBACK_PENDING = "/queue-migration/rollback-pending";
  private static final String NOT_ADMIN = "Not administrator user";
  private static final String NOT_MONITOR = "Not monitor user";
  // A user with no tags is refused before any route-specific check.
  private static final String NOT_MANAGEMENT = "Not management user";

  private static final ObjectMapper mapper = new ObjectMapper();
  private static final List<String> failures = new ArrayList<>();

  private static HttpClient.Builder httpBuilder;
  private static String apiBase;
  private static String adminUser;
  private static String adminPassword;

  public static void main(String[] args) {
    Client admin = null;
    boolean passed = false;
    try {
      ClusterTopology topology = MigrationTestSetup.topologyFromArgs(args);
      TestConfiguration config = new TestConfiguration(topology);
      config.setQueueCount(10);
      config.setTotalMessages(0);

      String scheme = topology.isLoadBalancerMode() ? "https" : "http";
      apiBase = scheme + "://" + config.getHttpHost() + ":" + config.getHttpPort() + "/api";
      adminUser = topology.getUsername();
      adminPassword = topology.getPassword();
      HttpClient.Builder builder =
          HttpClient.newBuilder()
              .version(HttpClient.Version.HTTP_1_1)
              .connectTimeout(Duration.ofSeconds(10));
      if (topology.getSslContext() != null) {
        builder.sslContext(topology.getSslContext());
      }
      httpBuilder = builder;

      logger.info("=== Phase 0: Cleanup ===");
      CleanupEnvironment.performCleanup(config);

      logger.info("=== Phase 1: Setup (10 empty queues, test users) ===");
      MigrationTestSetup.execute(config);
      admin = config.createHttpClient();
      String vhost = config.getVirtualHost();
      createUser(admin, vhost, MONITORING_USER, List.of("monitoring"));
      createUser(admin, vhost, MANAGEMENT_USER, List.of("management"));
      createUser(admin, vhost, NO_TAGS_USER, List.of());
      admin.createVhost(EMPTY_VHOST);

      logger.info("=== Phase 2: A refused start changes nothing ===");
      int migrationsBefore = migrationCount();
      String startPath = "/queue-migration/start/" + enc(vhost);
      expectRefused(MONITORING_USER, "POST", startPath, "{}", NOT_ADMIN);
      // A start that got through writes its migration record before it prepares the nodes,
      // so the record count catches every leaked start and listeners need no check of their own.
      // A start replies before its migration writes that record, so wait before counting.
      Thread.sleep(3000);
      check(migrationCount() == migrationsBefore, "a refused start created a migration record");

      logger.info("=== Phase 3: Start a migration as administrator ===");
      Response started = send(adminUser, adminPassword, "POST", startPath, "{}");
      String migrationId = mapper.readTree(started.body).path("migration_id").asText();
      if (started.status != 200 || migrationId.isEmpty()) {
        throw new RuntimeException("administrator start returned " + started);
      }
      // Refused interrupts while the migration runs. One that got through while queues were
      // still to start would end the migration interrupted, and the wait for completed below
      // would fail. A leak is missed if the interrupt lands before the record exists (404) or
      // after the last queue has started (completed overwrites it).
      String runningInterruptPath = "/queue-migration/interrupt/" + migrationId;
      expectRefused(MONITORING_USER, "POST", runningInterruptPath, null, NOT_ADMIN);
      expectRefused(MANAGEMENT_USER, "POST", runningInterruptPath, null, NOT_ADMIN);
      expectRefused(NO_TAGS_USER, "POST", runningInterruptPath, null, NOT_MANAGEMENT);
      waitForStatus(config.createMigrationClient(), migrationId, "completed");

      logger.info("=== Phase 4: Who can call each endpoint ===");
      String statusPath = "/queue-migration/status/" + migrationId;
      String checkPath = "/queue-migration/check/" + enc(vhost);
      String emptyStartPath = "/queue-migration/start/" + enc(EMPTY_VHOST);
      // The default vhost's queues are quorum queues after Phase 3, so an administrator's start
      // there is refused by validation rather than starting another migration.
      String defaultStartPath = "/queue-migration/start";
      String interruptPath = "/queue-migration/interrupt/" + migrationId;
      String badStatus = "{\"status\":\"foo_bar\"}";
      // Phase 5 shows an authorized status update reaches the handler.
      String rollbackCompleted = "{\"status\":\"rollback_completed\"}";

      // A monitoring user is refused only on the admin routes, with the admin reason. A
      // management user fails whichever tag check the route needs; a user with no tags is
      // refused before it.
      expectAllowed(MONITORING_USER, "GET", "/queue-migration/status", null, 200);
      expectAllowed(MONITORING_USER, "GET", statusPath, null, 200);
      expectAllowed(MONITORING_USER, "POST", checkPath, "{}", 200);
      expectAllowed(MONITORING_USER, "HEAD", "/queue-migration/status", null, 200);
      expectAllowed(MONITORING_USER, "HEAD", statusPath, null, 200);
      // 404 when no migration is pending rollback, which an earlier scenario may have left.
      int rollbackPendingStatus =
          send(adminUser, adminPassword, "GET", ROLLBACK_PENDING, null).status;
      check(
          rollbackPendingStatus == 200 || rollbackPendingStatus == 404,
          "administrator GET " + ROLLBACK_PENDING + " returned " + rollbackPendingStatus);
      expectAllowed(MONITORING_USER, "GET", ROLLBACK_PENDING, null, rollbackPendingStatus);
      expectRefused(MONITORING_USER, "POST", emptyStartPath, "{}", NOT_ADMIN);
      expectRefused(MONITORING_USER, "POST", defaultStartPath, "{}", NOT_ADMIN);
      expectRefused(MONITORING_USER, "POST", interruptPath, null, NOT_ADMIN);
      expectRefused(MONITORING_USER, "POST", statusPath, rollbackCompleted, NOT_ADMIN);
      for (String user : List.of(MANAGEMENT_USER, NO_TAGS_USER)) {
        boolean management = MANAGEMENT_USER.equals(user);
        String readReason = management ? NOT_MONITOR : NOT_MANAGEMENT;
        String adminReason = management ? NOT_ADMIN : NOT_MANAGEMENT;
        expectRefused(user, "GET", "/queue-migration/status", null, readReason);
        expectRefused(user, "GET", statusPath, null, readReason);
        expectRefused(user, "POST", checkPath, "{}", readReason);
        expectRefused(user, "GET", ROLLBACK_PENDING, null, readReason);
        expectRefused(user, "POST", emptyStartPath, "{}", adminReason);
        expectRefused(user, "POST", defaultStartPath, "{}", adminReason);
        expectRefused(user, "POST", interruptPath, null, adminReason);
        expectRefused(user, "POST", statusPath, rollbackCompleted, adminReason);
      }
      // Reachability as administrator: each admin route answers with something other than 401.
      expectAllowed(adminUser, "GET", "/queue-migration/status", null, 200);
      expectAllowed(adminUser, "POST", checkPath, "{}", 200);
      expectAllowed(adminUser, "POST", emptyStartPath, "{}", 400);
      expectAllowed(adminUser, "POST", defaultStartPath, "{}", 400);
      expectAllowed(adminUser, "POST", "/queue-migration/interrupt/not-a-migration", null, 404);
      // GET on a POST-only route is refused by method, before authorization.
      expectAllowed(MONITORING_USER, "GET", emptyStartPath, null, 405);
      expectAllowed(adminUser, "GET", interruptPath, null, 405);
      expectAllowed(adminUser, "GET", defaultStartPath, null, 405);
      expectAllowed(MONITORING_USER, "HEAD", checkPath, null, 405);

      logger.info(
          "=== Phase 5: Status updates accept only rollback_completed or rollback_skipped ===");
      expectAllowed(adminUser, "POST", statusPath, badStatus, 400);
      expectAllowed(
          adminUser,
          "POST",
          statusPath,
          "{\"status\":\"not_an_existing_atom_"
              + UUID.randomUUID().toString().replace("-", "")
              + "\"}",
          400);
      check("completed".equals(storedStatus(migrationId)), "a refused status value was stored");
      // rollback_completed is accepted, with no migration running, only from rollback_pending,
      // in_progress or interrupted (a repeat is a no-op 200); this one completed.
      expectConflict(statusPath, rollbackCompleted, "completed");
      check(
          "completed".equals(storedStatus(migrationId)),
          "rollback_completed was stored for a completed migration");
      // rollback_skipped is accepted only from rollback_pending, or from in_progress or an
      // unfinished interrupted while its coordinator is known to have stopped; this one
      // completed.
      expectConflict(statusPath, "{\"status\":\"rollback_skipped\"}", "completed");
      check(
          "completed".equals(storedStatus(migrationId)),
          "rollback_skipped was stored for a completed migration");

      logger.info("=== Phase 6: A completed migration cannot be interrupted ===");
      expectConflict(interruptPath, null, "completed");
      check(
          "completed".equals(storedStatus(migrationId)),
          "an interrupt changed a completed migration");

      if (!failures.isEmpty()) {
        throw new RuntimeException(failures.size() + " authorization check(s) failed");
      }
      passed = true;
      logger.info("✅ Authorization test passed!");
    } catch (Exception e) {
      // Report the checks that failed before the exception: they usually explain it.
      failures.forEach(f -> logger.error("❌ {}", f));
      logger.error("❌ Authorization test failed", e);
    } finally {
      if (admin != null) {
        for (String user : List.of(MONITORING_USER, MANAGEMENT_USER, NO_TAGS_USER)) {
          try {
            admin.deleteUser(user);
          } catch (Exception ignored) {
            // Best effort: the user may not have been created.
          }
        }
        try {
          admin.deleteVhost(EMPTY_VHOST);
        } catch (Exception ignored) {
          // Best effort: the vhost may not have been created.
        }
      }
    }
    if (!passed) {
      System.exit(1);
    }
  }

  private static void createUser(Client admin, String vhost, String user, List<String> tags) {
    admin.createUser(user, PASSWORD.toCharArray(), tags);
    admin.updatePermissions(vhost, user, new UserPermissions(".*", ".*", ".*"));
  }

  /** The request must get through authorization and return the expected status. */
  private static void expectAllowed(
      String user, String method, String path, String body, int expectedStatus) throws Exception {
    Response r = sendAs(user, method, path, body);
    check(
        r.status == expectedStatus,
        user + " " + method + " " + path + ": expected " + expectedStatus + ", got " + r);
  }

  /** As administrator, the request must get a 409 naming the migration's current status. */
  private static void expectConflict(String path, String body, String currentStatus)
      throws Exception {
    Response r = send(adminUser, adminPassword, "POST", path, body);
    boolean ok =
        r.status == 409
            && "conflict".equals(mapper.readTree(r.body).path("error").asText())
            && currentStatus.equals(mapper.readTree(r.body).path("status").asText());
    check(ok, "POST " + path + ": expected 409 with status " + currentStatus + ", got " + r);
  }

  /** The request must be refused by authorization: a 401 with the expected reason. */
  private static void expectRefused(
      String user, String method, String path, String body, String reason) throws Exception {
    Response r = sendAs(user, method, path, body);
    boolean ok = r.status == 401 && reason.equals(mapper.readTree(r.body).path("reason").asText());
    check(ok, user + " " + method + " " + path + ": expected 401 " + reason + ", got " + r);
  }

  private static Response sendAs(String user, String method, String path, String body)
      throws Exception {
    String password = adminUser.equals(user) ? adminPassword : PASSWORD;
    return send(user, password, method, path, body);
  }

  private static Response send(
      String user, String password, String method, String path, String body) throws Exception {
    String auth =
        Base64.getEncoder()
            .encodeToString((user + ":" + password).getBytes(StandardCharsets.UTF_8));
    HttpRequest.Builder b =
        HttpRequest.newBuilder()
            .uri(URI.create(apiBase + path))
            .header("Authorization", "Basic " + auth)
            .header("Content-Type", "application/json")
            .timeout(Duration.ofSeconds(60));
    HttpRequest.BodyPublisher publisher =
        body == null
            ? HttpRequest.BodyPublishers.noBody()
            : HttpRequest.BodyPublishers.ofString(body);
    // A new client, and so a new connection, for each request: the broker can send a 401 before
    // it reads the request body, and a kept-alive connection reused after that can get no
    // response at all (#332).
    try (HttpClient http = httpBuilder.build()) {
      HttpResponse<String> resp =
          http.send(b.method(method, publisher).build(), HttpResponse.BodyHandlers.ofString());
      return new Response(resp.statusCode(), resp.body());
    }
  }

  private static int migrationCount() throws Exception {
    Response r = send(adminUser, adminPassword, "GET", "/queue-migration/status", null);
    if (r.status != 200) {
      throw new RuntimeException("GET /queue-migration/status returned " + r);
    }
    return mapper.readTree(r.body).path("migrations").size();
  }

  private static String storedStatus(String migrationId) throws Exception {
    Response r =
        send(adminUser, adminPassword, "GET", "/queue-migration/status/" + migrationId, null);
    JsonNode migration = mapper.readTree(r.body).path("migration");
    return migration.path("status").asText();
  }

  private static void waitForStatus(
      QueueMigrationClient client, String migrationId, String expected) throws Exception {
    String status = client.waitForMigrationComplete(migrationId, Duration.ofMinutes(2)).getStatus();
    if (!expected.equals(status)) {
      throw new RuntimeException("migration " + migrationId + " ended in " + status);
    }
  }

  private static void check(boolean condition, String failure) {
    if (!condition) {
      failures.add(failure);
    }
  }

  private static String enc(String vhost) {
    return URLEncoder.encode(vhost, StandardCharsets.UTF_8).replace("+", "%20");
  }

  private static final class Response {
    final int status;
    final String body;

    Response(int status, String body) {
      this.status = status;
      this.body = body;
    }

    @Override
    public String toString() {
      return status + " " + (body == null ? "" : body.replaceAll("\\s+", " "));
    }
  }
}
