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

# How long to wait for each node to boot: 60 checks, 5 seconds apart.
declare -ri max_attempts=60
declare -ri attempt_interval=5

compose() {
    docker compose --file "$script_dir/docker-compose.yml" "$@"
}

# Wait until the service's log, since its container last started, contains
# the message. Fail if the service stops running first, or the message has
# not appeared after max_attempts checks.
#
# `up` restarts containers that were stopped but not removed, and their logs
# still hold the earlier boot's lines, so only lines from the current boot
# count. The start time comes from the Docker daemon, whose clock also
# timestamps the log lines.
wait_for_message() {
    local -r service="$1"
    local -r message="$2"
    local -i attempt=1
    local container
    local started_at
    local logs
    local running

    if ! container="$(compose ps --quiet "$service" 2>&1)" || [[ -z "$container" ]]
    then
        echo "[ERROR] could not find the container of $service: $container" >&2
        exit 1
    fi

    if ! started_at="$(docker inspect --format '{{.State.StartedAt}}' "$container" 2>&1)"
    then
        echo "[ERROR] could not read the start time of $service: $started_at" >&2
        exit 1
    fi

    while true
    do
        if ! logs="$(compose logs --since "$started_at" "$service" 2>&1)"
        then
            echo "[ERROR] could not read the logs of $service:" >&2
            echo "$logs" >&2
            exit 1
        fi

        if [[ "$logs" == *"$message"* ]]
        then
            return 0
        fi

        if ! running="$(compose ps --status running --services 2>&1)"
        then
            echo '[ERROR] could not list the running services:' >&2
            echo "$running" >&2
            exit 1
        fi

        if [[ $'\n'"$running"$'\n' != *$'\n'"$service"$'\n'* ]]
        then
            echo "[ERROR] $service is not running; last 50 log lines:" >&2
            compose logs --tail 50 "$service" >&2
            exit 1
        fi

        if (( attempt >= max_attempts ))
        then
            echo "[ERROR] $service did not log '$message' in $max_attempts checks, $attempt_interval seconds apart; last 50 log lines:" >&2
            compose logs --tail 50 "$service" >&2
            exit 1
        fi

        echo "Waiting $attempt_interval seconds for $service to start..."
        sleep "$attempt_interval"
        attempt=$(( attempt + 1 ))
    done
}

echo '[INFO] starting RabbitMQ cluster...'

compose up --detach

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
        if status="$(compose exec -T "$service" rabbitmqctl eval 'rqm_init_state:status().' 2>&1)"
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
compose exec rmq0 rabbitmqctl await_online_nodes 3

echo '[INFO] waiting for the queue migration plugin on every node...'
wait_for_plugin_ready rmq0
wait_for_plugin_ready rmq1
wait_for_plugin_ready rmq2

echo '[INFO] cluster status:'
compose exec rmq0 rabbitmqctl cluster_status

echo '[INFO] RabbitMQ cluster started successfully'
