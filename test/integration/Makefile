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
	integration-allow-message-ttl integration-unsafe-mode integration-authorization integration-vhost-with-space

rabbitmq-queue-migration-plugin: $(CURDIR)/docker/rabbitmq_queue_migration.ez

start-cluster: rabbitmq-queue-migration-plugin
	$(MAKE) -C $(CURDIR)/docker start-cluster

stop-cluster:
	$(MAKE) -C $(CURDIR)/docker stop-cluster

integration-test: rabbitmq-queue-migration-plugin start-cluster integration-end-to-end integration-interrupt integration-skip-unsuitable integration-skip-multi-issue integration-unsynchronized-queue integration-migration-scope integration-batch integration-empty-queue integration-already-quorum integration-allow-message-ttl integration-unsafe-mode integration-authorization integration-vhost-with-space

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
# cluster. Setting it, the test and unsetting it run in one shell, so the
# unset is tried on every node whatever happened before, including a set
# that failed partway. The target exits with the test's status, or with 1
# if a node could not be restored.
SCOPE_MAX_QUEUES := 3
SET_SCOPE_MAX_QUEUES := application:set_env(rabbitmq_queue_migration, max_queues_for_migration, $(SCOPE_MAX_QUEUES)).
UNSET_SCOPE_MAX_QUEUES := application:unset_env(rabbitmq_queue_migration, max_queues_for_migration).
SCOPE_NODES := rmq0 rmq1 rmq2
SCOPE_COMPOSE_EXEC := docker compose --file '$(CURDIR)/docker/docker-compose.yml' exec -T

integration-migration-scope: package
	@set -o nounset; \
	test_status=1; \
	set_ok=true; \
	for node in $(SCOPE_NODES); do \
		if ! $(SCOPE_COMPOSE_EXEC) "$$node" rabbitmqctl eval '$(SET_SCOPE_MAX_QUEUES)'; then \
			echo "[ERROR] could not set max_queues_for_migration on $$node" >&2; \
			set_ok=false; \
			break; \
		fi; \
	done; \
	if [ "$$set_ok" = true ]; then \
		java -jar $(JAR) migration-scope-test \
			--max-queues-for-migration=$(SCOPE_MAX_QUEUES) \
			--hostname=localhost \
			--port=15672; \
		test_status=$$?; \
	else \
		echo '[ERROR] not running migration-scope-test: max_queues_for_migration is not set on every node' >&2; \
	fi; \
	restore_ok=true; \
	for node in $(SCOPE_NODES); do \
		if ! $(SCOPE_COMPOSE_EXEC) "$$node" rabbitmqctl eval '$(UNSET_SCOPE_MAX_QUEUES)'; then \
			echo "[ERROR] could not unset max_queues_for_migration on $$node" >&2; \
			restore_ok=false; \
		fi; \
	done; \
	if [ "$$set_ok" = true ] && [ "$$test_status" -eq 0 ]; then \
		echo '[INFO] migration-scope-test passed'; \
	elif [ "$$set_ok" = true ]; then \
		echo "[ERROR] migration-scope-test failed with status $$test_status" >&2; \
	fi; \
	if [ "$$restore_ok" = false ]; then \
		echo '[ERROR] max_queues_for_migration could not be unset on every node' >&2; \
		exit 1; \
	fi; \
	exit "$$test_status"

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

integration-unsafe-mode: package
	java -jar $(JAR) unsafe-mode-test \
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
