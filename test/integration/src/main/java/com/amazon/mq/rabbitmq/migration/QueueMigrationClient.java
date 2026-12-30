package com.amazon.mq.rabbitmq.migration;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.io.EOFException;
import java.io.IOException;
import java.net.URI;
import java.net.URLEncoder;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.Base64;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import javax.net.ssl.SSLContext;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Client for RabbitMQ Queue Migration API endpoints. Handles /api/queue-migration REST calls using
 * plain Java HTTP client.
 */
public class QueueMigrationClient {

  private static final Logger logger = LoggerFactory.getLogger(QueueMigrationClient.class);

  /** Statuses after which the server does no more work on a migration (see rqm.hrl). */
  private static final Set<String> TERMINAL_STATUSES =
      Set.of(
          "completed",
          "failed",
          "interrupted",
          "rollback_pending",
          "rollback_completed",
          "rollback_skipped");

  /** Statuses the tests treat as a failed migration. */
  private static final Set<String> FAILED_STATUSES = Set.of("failed", "rollback_pending");

  private final String baseUrl;
  private final String authHeader;
  private final String vhost;
  private final HttpClient httpClient;
  private final ObjectMapper objectMapper;

  // Optional vhost default queue type ("quorum" or "classic") to request on every
  // migration this client starts; null means do not send the option. This is a
  // global option applied to whatever migration a test triggers, not a per-call argument.
  private String setDefaultQueueType = null;

  public QueueMigrationClient(String host, int port, String username, String password) {
    this(host, port, username, password, TestConfiguration.getDefaultVirtualHost(), null);
  }

  public QueueMigrationClient(
      String host, int port, String username, String password, String vhost) {
    this(host, port, username, password, vhost, null);
  }

  public QueueMigrationClient(
      String host,
      int port,
      String username,
      String password,
      String vhost,
      SSLContext sslContext) {
    String scheme = sslContext != null ? "https" : "http";
    this.baseUrl = String.format("%s://%s:%d/api", scheme, host, port);
    this.authHeader =
        "Basic " + Base64.getEncoder().encodeToString((username + ":" + password).getBytes());
    this.vhost = vhost;

    HttpClient.Builder builder =
        HttpClient.newBuilder()
            .version(HttpClient.Version.HTTP_1_1)
            .connectTimeout(Duration.ofSeconds(10));
    if (sslContext != null) {
      builder.sslContext(sslContext);
    }
    this.httpClient = builder.build();
    this.objectMapper = new ObjectMapper();

    logger.info("Queue Migration Client initialized for {}:{}", host, port);
  }

  /**
   * Set the vhost default queue type ("quorum" or "classic") to request on every migration this
   * client starts. Null leaves the option unset. Applied globally so it rides along with whatever
   * migration a test triggers, without changing the startMigration call signatures.
   */
  public void setDefaultQueueType(String setDefaultQueueType) {
    this.setDefaultQueueType = setDefaultQueueType;
  }

  /** Start queue migration for the default virtual host */
  public MigrationResponse startMigration() throws IOException, InterruptedException {
    return startMigration(false, null, null);
  }

  /** Start queue migration with skip unsuitable queues option */
  public MigrationResponse startMigration(boolean skipUnsuitableQueues)
      throws IOException, InterruptedException {
    return startMigration(skipUnsuitableQueues, null, null);
  }

  /** Start queue migration with batch options */
  public MigrationResponse startMigration(Integer batchSize, String batchOrder)
      throws IOException, InterruptedException {
    return startMigration(false, batchSize, batchOrder);
  }

  /** Start queue migration with skip/batch options */
  public MigrationResponse startMigration(
      boolean skipUnsuitableQueues, Integer batchSize, String batchOrder)
      throws IOException, InterruptedException {
    return startMigration(skipUnsuitableQueues, batchSize, batchOrder, false);
  }

  /** Start queue migration with skip/batch/TTL options */
  public MigrationResponse startMigration(
      boolean skipUnsuitableQueues, Integer batchSize, String batchOrder, boolean allowMessageTtl)
      throws IOException, InterruptedException {
    return startMigration(skipUnsuitableQueues, batchSize, batchOrder, allowMessageTtl, null);
  }

  /** Start queue migration with all options; null queueNames migrates every eligible queue */
  public MigrationResponse startMigration(
      boolean skipUnsuitableQueues,
      Integer batchSize,
      String batchOrder,
      boolean allowMessageTtl,
      List<String> queueNames)
      throws IOException, InterruptedException {
    Map<String, Object> options = new HashMap<>();

    if (skipUnsuitableQueues) {
      options.put("skip_unsuitable_queues", true);
    }

    if (batchSize != null) {
      options.put("batch_size", batchSize);
    }

    if (batchOrder != null) {
      options.put("batch_order", batchOrder);
    }

    if (allowMessageTtl) {
      options.put("allow_message_ttl", true);
    }

    if (queueNames != null) {
      options.put("queue_names", queueNames);
    }

    if (setDefaultQueueType != null) {
      options.put("set_default_queue_type", setDefaultQueueType);
    }

    String requestBody = objectMapper.writeValueAsString(options);

    logger.info("Starting queue migration for vhost '{}' with options: {}", vhost, requestBody);

    String encodedVhost = encodePathSegment(vhost);
    String endpoint = baseUrl + "/queue-migration/start/" + encodedVhost;

    logger.info("Building HTTP request to: {}", endpoint);
    HttpRequest request =
        HttpRequest.newBuilder()
            .uri(URI.create(endpoint))
            .header("Authorization", authHeader)
            .header("Content-Type", "application/json")
            .POST(HttpRequest.BodyPublishers.ofString(requestBody))
            .timeout(Duration.ofSeconds(30))
            .build();

    logger.info("Sending HTTP POST request...");
    HttpResponse<String> response;
    try {
      response = httpClient.send(request, HttpResponse.BodyHandlers.ofString());
      logger.info("Received HTTP response: status={}", response.statusCode());
    } catch (IOException e) {
      logger.error("IOException during HTTP request: {}", e.getMessage());
      // Java HTTP client sometimes throws EOF on error responses: an
      // EOFException somewhere in the cause chain. Treat as a failed request.
      if (causedByEof(e)) {
        throw new IOException(
            "Migration start failed (likely unsuitable queues or validation error)", e);
      }
      throw new IOException("Failed to send migration start request: " + e.getMessage(), e);
    }

    int statusCode = response.statusCode();
    String responseBody = response.body();

    logger.info("Response body: {}", responseBody);

    if (statusCode != 200 && statusCode != 202 && statusCode != 204) {
      throw new MigrationApiException("Failed to start migration", statusCode, responseBody);
    }

    return parseResponse(responseBody);
  }

  /**
   * Runs the compatibility check with the same options a start would get, and returns the response
   * body. The check answers 200 whether or not the vhost is ready.
   */
  public JsonNode checkMigration(boolean skipUnsuitableQueues, List<String> queueNames)
      throws IOException, InterruptedException {
    return checkMigration(skipUnsuitableQueues, null, queueNames);
  }

  /** As {@link #checkMigration(boolean, List)}, with a batch_size unless it is null. */
  public JsonNode checkMigration(
      boolean skipUnsuitableQueues, Integer batchSize, List<String> queueNames)
      throws IOException, InterruptedException {
    Map<String, Object> options = new HashMap<>();
    if (skipUnsuitableQueues) {
      options.put("skip_unsuitable_queues", true);
    }
    if (batchSize != null) {
      options.put("batch_size", batchSize);
    }
    if (queueNames != null) {
      options.put("queue_names", queueNames);
    }
    String encodedVhost = encodePathSegment(vhost);
    HttpRequest request =
        HttpRequest.newBuilder()
            .uri(URI.create(baseUrl + "/queue-migration/check/" + encodedVhost))
            .header("Authorization", authHeader)
            .header("Content-Type", "application/json")
            .POST(HttpRequest.BodyPublishers.ofString(objectMapper.writeValueAsString(options)))
            .timeout(Duration.ofSeconds(60))
            .build();
    HttpResponse<String> response = httpClient.send(request, HttpResponse.BodyHandlers.ofString());
    if (response.statusCode() != 200) {
      throw new MigrationApiException("Check failed", response.statusCode(), response.body());
    }
    return objectMapper.readTree(response.body());
  }

  /**
   * Posts a raw body to the start or check endpoint ("start" or "check") for this client's vhost,
   * and returns the response whatever its status.
   */
  public HttpResponse<String> postRawBody(String endpoint, String body)
      throws IOException, InterruptedException {
    String encodedVhost = encodePathSegment(vhost);
    HttpRequest request =
        HttpRequest.newBuilder()
            .uri(URI.create(baseUrl + "/queue-migration/" + endpoint + "/" + encodedVhost))
            .header("Authorization", authHeader)
            .header("Content-Type", "application/json")
            .POST(HttpRequest.BodyPublishers.ofString(body))
            .timeout(Duration.ofSeconds(60))
            .build();
    return httpClient.send(request, HttpResponse.BodyHandlers.ofString());
  }

  /**
   * Posts to a migration's endpoint ("interrupt" or "status") and returns the response whatever its
   * status. The body may be null.
   */
  public HttpResponse<String> postMigrationRaw(String endpoint, String migrationId, String body)
      throws IOException, InterruptedException {
    HttpRequest request =
        HttpRequest.newBuilder()
            .uri(URI.create(baseUrl + "/queue-migration/" + endpoint + "/" + migrationId))
            .header("Authorization", authHeader)
            .header("Content-Type", "application/json")
            .POST(
                body == null
                    ? HttpRequest.BodyPublishers.noBody()
                    : HttpRequest.BodyPublishers.ofString(body))
            .timeout(Duration.ofSeconds(30))
            .build();
    return httpClient.send(request, HttpResponse.BodyHandlers.ofString());
  }

  /** The id of the most recent rollback_pending migration, or null if there is none. */
  public String getRollbackPendingMigrationId() throws IOException, InterruptedException {
    HttpRequest request =
        HttpRequest.newBuilder()
            .uri(URI.create(baseUrl + "/queue-migration/rollback-pending"))
            .header("Authorization", authHeader)
            .GET()
            .timeout(Duration.ofSeconds(10))
            .build();
    HttpResponse<String> response = httpClient.send(request, HttpResponse.BodyHandlers.ofString());
    if (response.statusCode() == 404) {
      return null;
    }
    if (response.statusCode() != 200) {
      throw new MigrationApiException(
          "Failed to get rollback pending migration", response.statusCode(), response.body());
    }
    return objectMapper.readTree(response.body()).path("id").asText();
  }

  /** Interrupt an in-progress migration */
  public void interruptMigration(String migrationId) throws IOException, InterruptedException {
    logger.info("Interrupting migration: {}", migrationId);

    HttpRequest request =
        HttpRequest.newBuilder()
            .uri(URI.create(baseUrl + "/queue-migration/interrupt/" + migrationId))
            .header("Authorization", authHeader)
            .header("Content-Type", "application/json")
            .POST(HttpRequest.BodyPublishers.noBody())
            .timeout(Duration.ofSeconds(30))
            .build();

    HttpResponse<String> response = httpClient.send(request, HttpResponse.BodyHandlers.ofString());

    if (response.statusCode() != 200
        && response.statusCode() != 202
        && response.statusCode() != 204) {
      throw new MigrationApiException(
          "Failed to interrupt migration", response.statusCode(), response.body());
    }

    logger.info("Migration interrupt request completed with status: {}", response.statusCode());
  }

  /** Get detailed migration status including per-queue information */
  public MigrationDetailResponse getMigrationDetails(String migrationId)
      throws IOException, InterruptedException {
    HttpRequest request =
        HttpRequest.newBuilder()
            .uri(URI.create(baseUrl + "/queue-migration/status/" + migrationId))
            .header("Authorization", authHeader)
            .GET()
            .timeout(Duration.ofSeconds(10))
            .build();

    HttpResponse<String> response = httpClient.send(request, HttpResponse.BodyHandlers.ofString());

    if (response.statusCode() == 404) {
      return null;
    }

    if (response.statusCode() != 200) {
      throw new MigrationApiException(
          "Failed to get migration details", response.statusCode(), response.body());
    }

    return parseMigrationDetails(response.body());
  }

  /** The migration's detailed status as the API returns it, whatever its HTTP status. */
  public HttpResponse<String> getMigrationDetailsRaw(String migrationId)
      throws IOException, InterruptedException {
    HttpRequest request =
        HttpRequest.newBuilder()
            .uri(URI.create(baseUrl + "/queue-migration/status/" + migrationId))
            .header("Authorization", authHeader)
            .GET()
            .timeout(Duration.ofSeconds(10))
            .build();
    return httpClient.send(request, HttpResponse.BodyHandlers.ofString());
  }

  /**
   * Poll the migration's details every two seconds until its status is terminal, and return the
   * final details. A 404 (the record is created asynchronously) counts as not finished yet.
   *
   * @throws RuntimeException if the migration is not terminal within the timeout
   */
  public MigrationDetailResponse waitForMigrationComplete(String migrationId, Duration timeout)
      throws IOException, InterruptedException {
    logger.info("Waiting for migration {} to complete...", migrationId);
    long deadline = System.nanoTime() + timeout.toNanos();
    String lastStatus = null;
    while (System.nanoTime() < deadline) {
      MigrationDetailResponse details = getMigrationDetails(migrationId);
      if (details != null) {
        lastStatus = details.getStatus();
        logger.info(
            "Migration status: {}, completed: {}/{} queues",
            details.getStatus(),
            details.getCompletedQueues(),
            details.getTotalQueues());
        if (details.isTerminal()) {
          // The migration holds the migration lock after its final status,
          // for a moment or, after an interrupt or a failure, until its
          // other queues finish, and /check and a start see it as in
          // progress until it lets go.
          waitForNotRunning(migrationId, details.getStatus(), deadline);
          // Queues still running after an interrupt or a failure can finish
          // while the lock is held, so report the details as they end.
          MigrationDetailResponse finalDetails = getMigrationDetails(migrationId);
          return finalDetails != null ? finalDetails : details;
        }
      }
      Thread.sleep(2000);
    }
    throw new RuntimeException(
        "Timeout waiting for migration "
            + migrationId
            + " to complete (last status: "
            + lastStatus
            + ")");
  }

  private void waitForNotRunning(String migrationId, String status, long deadline)
      throws IOException, InterruptedException {
    while (!"not_running".equals(getMigrationStatus().getOverallStatus())) {
      if (System.nanoTime() >= deadline) {
        throw new RuntimeException(
            "Timeout waiting for the migration status to be not_running after migration "
                + migrationId
                + " ended "
                + status);
      }
      Thread.sleep(500);
    }
  }

  /** True unless the migration is still pending or in progress. */
  static boolean isTerminalStatus(String status) {
    return TERMINAL_STATUSES.contains(status);
  }

  /** True if the migration failed, including a failure awaiting rollback. */
  static boolean isFailedStatus(String status) {
    return FAILED_STATUSES.contains(status);
  }

  /**
   * Percent-encodes a vhost name for a URL path. URLEncoder writes a space as "+", which the
   * management API keeps as a literal "+" in a path, so a space becomes "%20" instead.
   */
  private static String encodePathSegment(String segment) {
    return URLEncoder.encode(segment, StandardCharsets.UTF_8).replace("+", "%20");
  }

  /**
   * Return the `default_queue_type` of a virtual host as reported by the management API. The broker
   * reports the string "undefined" when no default queue type is set.
   */
  public String getVhostDefaultQueueType(String vhostName)
      throws IOException, InterruptedException {
    String encodedVhost = encodePathSegment(vhostName);
    HttpRequest request =
        HttpRequest.newBuilder()
            .uri(URI.create(baseUrl + "/vhosts/" + encodedVhost))
            .header("Authorization", authHeader)
            .GET()
            .timeout(Duration.ofSeconds(10))
            .build();

    HttpResponse<String> response = httpClient.send(request, HttpResponse.BodyHandlers.ofString());

    if (response.statusCode() != 200) {
      throw new MigrationApiException(
          "Failed to get vhost " + vhostName, response.statusCode(), response.body());
    }

    JsonNode root = objectMapper.readTree(response.body());
    JsonNode dqt = root.get("default_queue_type");
    return (dqt == null || dqt.isNull()) ? null : dqt.asText();
  }

  private MigrationDetailResponse parseMigrationDetails(String responseBody) throws IOException {
    JsonNode root = objectMapper.readTree(responseBody);
    JsonNode migration = root.get("migration");

    String status = migration.get("status").asText();
    String displayId = migration.get("display_id").asText();
    int completedQueues = migration.get("completed_queues").asInt();
    int totalQueues = migration.get("total_queues").asInt();
    int skippedQueues = migration.path("skipped_queues").asInt();

    java.util.List<QueueMigrationStatus> queueStatuses = new java.util.ArrayList<>();
    JsonNode queues = root.get("queues");
    if (queues != null && queues.isArray()) {
      for (JsonNode queueNode : queues) {
        String queueName = queueNode.get("resource").get("name").asText();
        String queueStatus = queueNode.get("status").asText();
        String error = null;
        JsonNode errorNode = queueNode.get("error");
        if (errorNode != null && !errorNode.isNull()) {
          error = errorNode.asText();
        }
        java.util.List<String> skipReasons = new java.util.ArrayList<>();
        JsonNode skipReasonsNode = queueNode.get("skip_reasons");
        if (skipReasonsNode != null && skipReasonsNode.isArray()) {
          skipReasonsNode.forEach(r -> skipReasons.add(r.asText()));
        }
        queueStatuses.add(
            new QueueMigrationStatus(
                queueName,
                queueStatus,
                error,
                skipReasons,
                queueNode.path("total_messages").asLong(-1),
                queueNode.path("migrated_messages").asLong(-1)));
      }
    }

    return new MigrationDetailResponse(
        displayId, status, completedQueues, totalQueues, skippedQueues, queueStatuses);
  }

  /** Get current migration status */
  public MigrationStatusResponse getMigrationStatus() throws IOException, InterruptedException {
    HttpRequest request =
        HttpRequest.newBuilder()
            .uri(URI.create(baseUrl + "/queue-migration/status"))
            .header("Authorization", authHeader)
            .GET()
            .timeout(Duration.ofSeconds(10))
            .build();

    HttpResponse<String> response = httpClient.send(request, HttpResponse.BodyHandlers.ofString());

    if (response.statusCode() != 200) {
      throw new MigrationApiException(
          "Failed to get migration status", response.statusCode(), response.body());
    }

    return parseMigrationStatus(response.body());
  }

  private MigrationResponse parseResponse(String responseBody) throws IOException {
    if (responseBody == null || responseBody.trim().isEmpty()) {
      return new MigrationResponse("started", null);
    }

    try {
      JsonNode node = objectMapper.readTree(responseBody);
      String status = node.has("status") ? node.get("status").asText() : "started";
      String migrationId = node.has("migration_id") ? node.get("migration_id").asText() : null;
      return new MigrationResponse(status, migrationId);
    } catch (Exception e) {
      logger.warn("Failed to parse migration response, using defaults: {}", e.getMessage());
      return new MigrationResponse("started", null);
    }
  }

  private MigrationStatusResponse parseMigrationStatus(String responseBody) throws IOException {
    JsonNode rootNode = objectMapper.readTree(responseBody);

    String overallStatus = rootNode.has("status") ? rootNode.get("status").asText() : "unknown";

    if (!rootNode.has("migrations") || !rootNode.get("migrations").isArray()) {
      return new MigrationStatusResponse(overallStatus, null);
    }

    JsonNode migrationsArray = rootNode.get("migrations");
    if (migrationsArray.size() == 0) {
      return new MigrationStatusResponse(overallStatus, null);
    }

    // Find the most recent migration (last in array, or by started_at timestamp)
    JsonNode latestMigration = null;
    String latestStartTime = "";

    for (JsonNode migration : migrationsArray) {
      String startedAt = migration.has("started_at") ? migration.get("started_at").asText() : "";
      if (latestMigration == null || startedAt.compareTo(latestStartTime) > 0) {
        latestMigration = migration;
        latestStartTime = startedAt;
      }
    }

    if (latestMigration == null) {
      return new MigrationStatusResponse(overallStatus, null);
    }

    MigrationInfo migrationInfo =
        new MigrationInfo(
            latestMigration.has("id") ? latestMigration.get("id").asText() : null,
            latestMigration.has("display_id")
                ? latestMigration.get("display_id").asText()
                : "unknown",
            latestMigration.has("status") ? latestMigration.get("status").asText() : "unknown",
            latestMigration.has("error") && !latestMigration.get("error").isNull()
                ? latestMigration.get("error").asText()
                : null,
            latestMigration.has("progress_percentage")
                ? latestMigration.get("progress_percentage").asInt()
                : 0,
            latestMigration.has("completed_queues")
                ? latestMigration.get("completed_queues").asInt()
                : 0,
            latestMigration.has("total_queues") ? latestMigration.get("total_queues").asInt() : 0,
            latestMigration.has("started_at")
                ? latestMigration.get("started_at").asText()
                : "unknown",
            latestMigration.has("completed_at")
                ? latestMigration.get("completed_at").asText()
                : null);

    return new MigrationStatusResponse(overallStatus, migrationInfo);
  }

  /** Response from migration start request */
  public static class MigrationResponse {
    private final String status;
    private final String migrationId;

    public MigrationResponse(String status, String migrationId) {
      this.status = status;
      this.migrationId = migrationId;
    }

    public String getStatus() {
      return status;
    }

    public String getMigrationId() {
      return migrationId;
    }

    @Override
    public String toString() {
      return String.format("MigrationResponse{status='%s', migrationId='%s'}", status, migrationId);
    }
  }

  /** Response from migration status request */
  public static class MigrationStatusResponse {
    private final String overallStatus;
    private final MigrationInfo migrationInfo;

    public MigrationStatusResponse(String overallStatus, MigrationInfo migrationInfo) {
      this.overallStatus = overallStatus;
      this.migrationInfo = migrationInfo;
    }

    public String getOverallStatus() {
      return overallStatus;
    }

    public MigrationInfo getMigrationInfo() {
      return migrationInfo;
    }

    public boolean hasMigration() {
      return migrationInfo != null;
    }

    @Override
    public String toString() {
      return String.format(
          "MigrationStatusResponse{overallStatus='%s', migrationInfo=%s}",
          overallStatus, migrationInfo);
    }
  }

  /** Information about a specific migration */
  public static class MigrationInfo {
    private final String id;
    private final String displayId;
    private final String status;
    private final String error;
    private final int progressPercentage;
    private final int completedQueues;
    private final int totalQueues;
    private final String startedAt;
    private final String completedAt;

    public MigrationInfo(
        String id,
        String displayId,
        String status,
        String error,
        int progressPercentage,
        int completedQueues,
        int totalQueues,
        String startedAt,
        String completedAt) {
      this.id = id;
      this.displayId = displayId;
      this.status = status;
      this.error = error;
      this.progressPercentage = progressPercentage;
      this.completedQueues = completedQueues;
      this.totalQueues = totalQueues;
      this.startedAt = startedAt;
      this.completedAt = completedAt;
    }

    public String getId() {
      return id;
    }

    public String getDisplayId() {
      return displayId;
    }

    public String getStatus() {
      return status;
    }

    public String getError() {
      return error;
    }

    public int getProgressPercentage() {
      return progressPercentage;
    }

    public int getCompletedQueues() {
      return completedQueues;
    }

    public int getTotalQueues() {
      return totalQueues;
    }

    public String getStartedAt() {
      return startedAt;
    }

    public String getCompletedAt() {
      return completedAt;
    }

    public boolean isCompleted() {
      return "completed".equals(status);
    }

    public boolean isFailed() {
      return isFailedStatus(status);
    }

    public boolean isTerminal() {
      return isTerminalStatus(status);
    }

    public boolean isInProgress() {
      return "in_progress".equals(status);
    }

    public boolean isInterrupted() {
      return "interrupted".equals(status);
    }

    @Override
    public String toString() {
      return String.format(
          "MigrationInfo{id='%s', status='%s', progress=%d%%, queues=%d/%d, started='%s'}",
          displayId, status, progressPercentage, completedQueues, totalQueues, startedAt);
    }
  }

  /** Detailed migration response with per-queue status */
  public static class MigrationDetailResponse {
    private final String displayId;
    private final String status;
    private final int completedQueues;
    private final int totalQueues;
    private final int skippedQueues;
    private final java.util.List<QueueMigrationStatus> queueStatuses;

    public MigrationDetailResponse(
        String displayId,
        String status,
        int completedQueues,
        int totalQueues,
        int skippedQueues,
        java.util.List<QueueMigrationStatus> queueStatuses) {
      this.displayId = displayId;
      this.status = status;
      this.completedQueues = completedQueues;
      this.totalQueues = totalQueues;
      this.skippedQueues = skippedQueues;
      this.queueStatuses = queueStatuses;
    }

    public String getDisplayId() {
      return displayId;
    }

    public String getStatus() {
      return status;
    }

    public int getCompletedQueues() {
      return completedQueues;
    }

    public int getTotalQueues() {
      return totalQueues;
    }

    public int getSkippedQueues() {
      return skippedQueues;
    }

    public java.util.List<QueueMigrationStatus> getQueueStatuses() {
      return queueStatuses;
    }

    public boolean isInterrupted() {
      return "interrupted".equals(status);
    }

    public boolean isCompleted() {
      return "completed".equals(status);
    }

    public boolean isInProgress() {
      return "in_progress".equals(status);
    }

    public boolean isFailed() {
      return isFailedStatus(status);
    }

    public boolean isTerminal() {
      return isTerminalStatus(status);
    }
  }

  /** Status of a single queue in a migration */
  public static class QueueMigrationStatus {
    private final String queueName;
    private final String status;
    private final String reason;
    private final java.util.List<String> skipReasons;
    private final long totalMessages;
    private final long migratedMessages;

    public QueueMigrationStatus(String queueName, String status, String reason) {
      this(queueName, status, reason, java.util.List.of());
    }

    public QueueMigrationStatus(
        String queueName, String status, String reason, java.util.List<String> skipReasons) {
      this(queueName, status, reason, skipReasons, -1, -1);
    }

    /** A message count missing from the status is -1. */
    public QueueMigrationStatus(
        String queueName,
        String status,
        String reason,
        java.util.List<String> skipReasons,
        long totalMessages,
        long migratedMessages) {
      this.queueName = queueName;
      this.status = status;
      this.reason = reason;
      this.skipReasons = skipReasons;
      this.totalMessages = totalMessages;
      this.migratedMessages = migratedMessages;
    }

    public String getQueueName() {
      return queueName;
    }

    public String getStatus() {
      return status;
    }

    public String getReason() {
      return reason;
    }

    public java.util.List<String> getSkipReasons() {
      return skipReasons;
    }

    /** The queue's message count when its migration started. */
    public long getTotalMessages() {
      return totalMessages;
    }

    /** For a completed queue, the message count verification counted in the quorum queue. */
    public long getMigratedMessages() {
      return migratedMessages;
    }

    public boolean isCompleted() {
      return "completed".equals(status);
    }

    public boolean isSkipped() {
      return "skipped".equals(status);
    }
  }

  private static boolean causedByEof(Throwable e) {
    for (Throwable t = e; t != null; t = t.getCause()) {
      if (t instanceof EOFException) {
        return true;
      }
    }
    return false;
  }
}
