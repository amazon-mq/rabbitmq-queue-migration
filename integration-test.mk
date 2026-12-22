.PHONY: rabbitmq-queue-migration-plugin integration-test

DOCKER_EZ := $(CURDIR)/test/integration/docker/rabbitmq_queue_migration.ez

# Copy the most recently built plugin archive into the Docker build directory
# on every run, so a rebuilt plugin is never left out. With no archive in
# plugins/ (as in CI, which downloads the archive straight into the Docker
# build directory), keep the one already there.
#
# If plugins/rabbitmq_queue_migration-*.ez does not yet exist, run:
#
# make DIST_AS_EZS=true dist
#
rabbitmq-queue-migration-plugin:
	@set -o errexit -o nounset; \
	newest_ez="$$(ls -t $(CURDIR)/plugins/rabbitmq_queue_migration-*.ez 2> /dev/null | head -n 1)"; \
	if [ -n "$$newest_ez" ]; \
	then \
		echo "Using $$newest_ez"; \
		cp -f "$$newest_ez" '$(DOCKER_EZ)'; \
	elif [ ! -f '$(DOCKER_EZ)' ]; \
	then \
		echo 'No plugin archive in $(CURDIR)/plugins; run: make DIST_AS_EZS=true dist' >&2; \
		exit 1; \
	fi

.PHONY: integration-test stop-cluster
integration-test: rabbitmq-queue-migration-plugin
	$(MAKE) -C $(CURDIR)/test/integration integration-test
