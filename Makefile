PROJECT = rabbitmq_queue_migration
PROJECT_DESCRIPTION = RabbitMQ Queue Migration
PROJECT_MOD = rqm_app
PROJECT_VERSION = 2.1.1

define PROJECT_APP_EXTRA_KEYS
	{broker_version_requirements, []}
endef

DEPS = rabbit_common rabbit rabbitmq_management rabbitmq_aws
TEST_DEPS = rabbitmq_ct_helpers rabbitmq_ct_client_helpers meck
# erlang.mk's package index fetches meck's master branch, which no longer
# exists; pin a release instead.
dep_meck = git https://github.com/eproxus/meck v1.2.1

PLT_APPS += mnesia rabbitmq_shovel

DEP_EARLY_PLUGINS = rabbit_common/mk/rabbitmq-early-plugin.mk
DEP_PLUGINS = rabbit_common/mk/rabbitmq-plugin.mk

include ../../rabbitmq-components.mk
include ../../erlang.mk
