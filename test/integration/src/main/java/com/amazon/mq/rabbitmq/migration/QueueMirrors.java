package com.amazon.mq.rabbitmq.migration;

import com.rabbitmq.http.client.Client;
import com.rabbitmq.http.client.domain.QueueInfo;
import java.util.List;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/** Waits for, and checks, a mirrored queue whose mirrors are not all synchronized. */
final class QueueMirrors {

  private static final Logger logger = LoggerFactory.getLogger(QueueMirrors.class);

  private QueueMirrors() {}

  /** Whether the queue has mirrors, and not all of them are synchronized. */
  static boolean isUnsynchronized(QueueInfo queue) {
    List<String> mirrors = queue == null ? null : queue.getMirrorNodes();
    List<String> synchronised = queue == null ? null : queue.getSynchronisedMirrorNodes();
    int synchronisedCount = synchronised == null ? 0 : synchronised.size();
    return mirrors != null && !mirrors.isEmpty() && synchronisedCount < mirrors.size();
  }

  /** A queue with no mirrors yet counts as synchronized, so wait for the policy to add them. */
  static void awaitUnsynchronized(Client httpClient, String vhost, String queueName)
      throws Exception {
    long deadline = System.currentTimeMillis() + 30_000;
    while (System.currentTimeMillis() < deadline) {
      QueueInfo queue = httpClient.getQueue(vhost, queueName);
      if (isUnsynchronized(queue)) {
        logger.info(
            "{} has mirrors {}, synchronised {}",
            queueName,
            queue.getMirrorNodes(),
            queue.getSynchronisedMirrorNodes());
        return;
      }
      Thread.sleep(500);
    }
    throw new RuntimeException("Timeout waiting for unsynchronized mirrors of " + queueName);
  }
}
