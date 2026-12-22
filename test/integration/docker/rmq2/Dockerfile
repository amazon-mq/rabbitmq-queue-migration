FROM rabbitmq:3.13.7-management

COPY --chown=rabbitmq:rabbitmq --chmod=0400 erlang.cookie /var/lib/rabbitmq/.erlang.cookie
COPY --chown=rabbitmq:rabbitmq enabled_plugins /etc/rabbitmq/enabled_plugins
COPY --chown=rabbitmq:rabbitmq rabbitmq.conf /etc/rabbitmq/rabbitmq.conf

COPY rabbitmq_queue_migration.ez /opt/rabbitmq/plugins/

RUN set -eux; \
    export DEBIAN_FRONTEND=noninteractive; \
    apt-get update; \
    apt-get install --yes --no-install-recommends unzip; \
    unzip -d /opt/rabbitmq/plugins /opt/rabbitmq/plugins/rabbitmq_queue_migration.ez

# RabbitMQ 3.13.7 lacks rabbitmq/rabbitmq-server#15229: concurrent deletes of a
# shovel's mirrored_supervisor child can crash the node's dynamic shovel
# supervisor for good. No 3.13 release will carry the fix, so the tests run on
# 3.13.7 with it applied. mirrored_supervisor.erl.src is the v3.13.7 file with
# #15229's change, named .src so that the plugin's test build does not compile it.
# The build fails if that change is missing or the module is unchanged.
COPY mirrored_supervisor.erl.src /tmp/mirrored_supervisor.erl

RUN set -eux; \
    ebin=/opt/rabbitmq/plugins/rabbit-3.13.7/ebin; \
    grep -q -F '[] -> undefined' /tmp/mirrored_supervisor.erl; \
    stock_md5="$(erl -noshell -pa "$ebin" -eval 'io:format("~w", [mirrored_supervisor:module_info(md5)]), halt().')"; \
    erlc -pa /opt/rabbitmq/plugins/rabbit_common-3.13.7/ebin -o "$ebin" /tmp/mirrored_supervisor.erl; \
    rm /tmp/mirrored_supervisor.erl; \
    chown rabbitmq:rabbitmq "$ebin/mirrored_supervisor.beam"; \
    patched_md5="$(erl -noshell -pa "$ebin" -eval 'io:format("~w", [mirrored_supervisor:module_info(md5)]), halt().')"; \
    test "$patched_md5" != "$stock_md5"

EXPOSE 4369 5674 15674 15692 25672 35672-35682
