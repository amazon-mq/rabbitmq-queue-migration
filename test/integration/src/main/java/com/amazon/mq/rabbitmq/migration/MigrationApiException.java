package com.amazon.mq.rabbitmq.migration;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.io.IOException;

/**
 * An error response from the queue migration API (or the management API) that the client did not
 * expect. Carries the HTTP status code and the response body parsed as JSON, so tests can check the
 * response without parsing the exception message.
 */
public class MigrationApiException extends IOException {

  private static final ObjectMapper MAPPER = new ObjectMapper();

  private final int statusCode;
  private final String rawBody;
  private final transient JsonNode body;

  public MigrationApiException(String message, int statusCode, String rawBody) {
    super(message + ". Status: " + statusCode + ", Body: " + rawBody);
    this.statusCode = statusCode;
    this.rawBody = rawBody;
    this.body = parse(rawBody);
  }

  public int getStatusCode() {
    return statusCode;
  }

  /** The response body parsed as JSON, or null if it was empty or not JSON. */
  public JsonNode getBody() {
    return body;
  }

  public String getRawBody() {
    return rawBody;
  }

  private static JsonNode parse(String rawBody) {
    if (rawBody == null || rawBody.isBlank()) {
      return null;
    }
    try {
      return MAPPER.readTree(rawBody);
    } catch (IOException e) {
      return null;
    }
  }
}
