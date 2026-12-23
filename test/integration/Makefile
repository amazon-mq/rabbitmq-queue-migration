.DEFAULT_GOAL := package
.PHONY: clean compile debug run run-example

SRC_DIRS := $(CURDIR)/src/main/java/com/amazon/mq/rabbitmq
SRCS := $(shell find $(SRC_DIRS) -name '*.java')
JAR := $(CURDIR)/target/migration-test-setup-1.0.0.jar

clean:
	$(CURDIR)/mvnw clean

compile:
	$(CURDIR)/mvnw compile

debug:
	@echo $(SRCS)

$(JAR): $(SRCS)
	$(CURDIR)/mvnw package -B -q -DskipTests=true

package: $(JAR)

run: package
	java -jar $(JAR) $(ARGS)

run-example: compile
	$(CURDIR)/mvnw exec:java -Dexec.mainClass="com.amazon.mq.rabbitmq.publishing.PublishingExample"

# integration-test

.PHONY: integration-test start-cluster stop-cluster \
	integration-end-to-end integration-interrupt integration-skip-unsuitable \
	integration-skip-multi-issue integration-unsynchronized-queue integration-migration-scope \
	integration-batch integration-empty-queue integration-already-quorum \
	integration-allow-message-ttl integration-authorization integration-vhost-with-space

rabbitmq-queue-migration-plugin: $(CURDIR)/docker/rabbitmq_queue_migration.ez

start-cluster: rabbitmq-queue-migration-plugin
	$(MAKE) -C $(CURDIR)/docker start-cluster

stop-cluster:
	$(MAKE) -C $(CURDIR)/docker stop-cluster

integration-test: rabbitmq-queue-migration-plugin start-cluster integration-end-to-end integration-interrupt integration-skip-unsuitable integration-skip-multi-issue integration-unsynchronized-queue integration-migration-scope integration-batch integration-empty-queue integration-already-quorum integration-allow-message-ttl integration-authorization integration-vhost-with-space

integration-end-to-end: package
	java -jar $(JAR) end-to-end \
		--queue-count=10 \
		--total-messages=1000 \
		--migration-timeout=300 \
		--set-default-queue-type=quorum \
		--hostname=localhost \
		--port=15672

integration-interrupt: package
	java -jar $(JAR) interrupt-test \
		--hostname=localhost \
		--port=15672

integration-skip-unsuitable: package
	java -jar $(JAR) skip-unsuitable-test \
		--hostname=localhost \
		--port=15672

integration-skip-multi-issue: package
	java -jar $(JAR) skip-multi-issue-test \
		--hostname=localhost \
		--port=15672

integration-unsynchronized-queue: package
	java -jar $(JAR) unsynchronized-queue-test \
		--hostname=localhost \
		--port=15672

# The test's too_many_queues phase needs max_queues_for_migration set on the
# cluster. It is set on every node first, and unset afterwards whether or not
# the test passes.
SCOPE_MAX_QUEUES := 3
SET_SCOPE_MAX_QUEUES := application:set_env(rabbitmq_queue_migration, max_queues_for_migration, $(SCOPE_MAX_QUEUES)).
UNSET_SCOPE_MAX_QUEUES := application:unset_env(rabbitmq_queue_migration, max_queues_for_migration).

# Evaluates the Erlang expression on every node of the Docker cluster.
define eval-on-every-node
for node in rmq0 rmq1 rmq2; do \
	docker compose --file '$(CURDIR)/docker/docker-compose.yml' exec -T "$$node" \
		rabbitmqctl eval '$(1)' || exit 1; \
done
endef

integration-migration-scope: package
	$(call eval-on-every-node,$(SET_SCOPE_MAX_QUEUES))
	java -jar $(JAR) migration-scope-test \
		--max-queues-for-migration=$(SCOPE_MAX_QUEUES) \
		--hostname=localhost \
		--port=15672; \
	status=$$?; \
	$(call eval-on-every-node,$(UNSET_SCOPE_MAX_QUEUES)); \
	exit $$status

integration-batch: package
	java -jar $(JAR) batch-test \
		--hostname=localhost \
		--port=15672

integration-empty-queue: package
	java -jar $(JAR) empty-queue-test \
		--hostname=localhost \
		--port=15672

integration-already-quorum: package
	java -jar $(JAR) already-quorum-test \
		--hostname=localhost \
		--port=15672

integration-allow-message-ttl: package
	java -jar $(JAR) allow-message-ttl-test \
		--hostname=localhost \
		--port=15672

integration-authorization: package
	java -jar $(JAR) authorization-test \
		--hostname=localhost \
		--port=15672

# A vhost whose name has a space must be encoded as %20 in API paths and
# shovel URIs.
integration-vhost-with-space: package
	java -jar $(JAR) end-to-end \
		--vhost='rqm vhost with space' \
		--queue-count=10 \
		--total-messages=400 \
		--migration-timeout=300 \
		--hostname=localhost \
		--port=15672

# formatting

# Pinned, so that the result does not depend on when the jar was downloaded
# (#416). Changing the version means reformatting every file once with it.
GJF_VERSION := 2.0.0
GJF_JAR := $(CURDIR)/target/google-java-format-$(GJF_VERSION).jar

$(GJF_JAR):
	@mkdir -p $(CURDIR)/target
	gh release download v$(GJF_VERSION) --repo google/google-java-format \
		--pattern 'google-java-format-$(GJF_VERSION)-all-deps.jar' \
		--output $(GJF_JAR)

.PHONY: format format-check

format: $(GJF_JAR)
	java -jar $(GJF_JAR) --replace $(SRCS)

format-check: $(GJF_JAR)
	java -jar $(GJF_JAR) --dry-run --set-exit-if-changed $(SRCS)
