.PHONY: start-cluster stop-cluster mirrored-supervisor-fix

DOCKER_FRESH ?= false

rabbitmq-queue-migration-plugin: $(CURDIR)/rabbitmq_queue_migration.ez
	cp -f rabbitmq_queue_migration.ez rmq0
	cp -f rabbitmq_queue_migration.ez rmq1
	cp -f rabbitmq_queue_migration.ez rmq2

mirrored-supervisor-fix: $(CURDIR)/mirrored_supervisor.erl.src
	cp -f mirrored_supervisor.erl.src rmq0
	cp -f mirrored_supervisor.erl.src rmq1
	cp -f mirrored_supervisor.erl.src rmq2

start-cluster: rabbitmq-queue-migration-plugin mirrored-supervisor-fix
ifeq ($(DOCKER_FRESH),true)
	docker compose build --pull --no-cache
else
	docker compose build
endif
	$(CURDIR)/start-cluster.sh

stop-cluster:
	$(CURDIR)/stop-cluster.sh
