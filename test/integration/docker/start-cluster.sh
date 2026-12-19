#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

script_dir="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly script_dir

# Per node, counted from when the previous node is ready: long enough for
# the plugin's whole setup retry budget (10 attempts, 30 seconds apart).
readonly plugin_ready_timeout_seconds=360
readonly plugin_ready_poll_seconds=5

wait_for_message() {
    local -r service="$1"
    local -r message="$2"

    while ! docker compose logs "$service" 2>&1 | grep -q "$message"
    do
        echo "Waiting 5 seconds for $service to start..."
        sleep 5
    done
}

echo '[INFO] starting RabbitMQ cluster...'

docker compose --file "$script_dir/docker-compose.yml" up --detach

wait_for_message rmq0 'completed with'
wait_for_message rmq1 'completed with'
wait_for_message rmq2 'completed with'

# The plugin sets itself up after the broker has booted, and its first
# attempt fails while the nodes are still joining, because it creates its
# marker table only once the whole cluster is up. Until it reports `ready`
# on every node, starting a migration gets a 503, so the tests must not start
# before then.
wait_for_plugin_ready() {
    local -r service="$1"
    local -r deadline=$((SECONDS + plugin_ready_timeout_seconds))
    local status='no answer yet'

    while (( SECONDS < deadline ))
    do
        if status="$(docker compose exec -T "$service" rabbitmqctl eval 'rqm_init_state:status().' 2>&1)"
        then
            status="$(printf '%s\n' "$status" | tr -d '\r' | tail -n 1)"
        else
            status="rabbitmqctl failed: $(printf '%s\n' "$status" | tr -d '\r' | tail -n 1)"
        fi

        case "$status" in
            ready)
                echo "[INFO] queue migration plugin is ready on $service"
                return 0
                ;;
            failed)
                echo "[ERROR] queue migration plugin on $service reports failed: it exhausted its setup attempts; see that node's log" 1>&2
                return 1
                ;;
        esac

        echo "Waiting $plugin_ready_poll_seconds seconds for the queue migration plugin on $service (status: $status)..."
        sleep "$plugin_ready_poll_seconds"
    done

    echo "[ERROR] queue migration plugin on $service did not report ready within $plugin_ready_timeout_seconds seconds; last status: $status" 1>&2
    return 1
}

echo '[INFO] waiting for cluster formation...'
docker compose exec rmq0 rabbitmqctl await_online_nodes 3

echo '[INFO] waiting for the queue migration plugin on every node...'
wait_for_plugin_ready rmq0
wait_for_plugin_ready rmq1
wait_for_plugin_ready rmq2

echo '[INFO] cluster status:'
docker compose exec rmq0 rabbitmqctl cluster_status

echo '[INFO] RabbitMQ cluster started successfully'
