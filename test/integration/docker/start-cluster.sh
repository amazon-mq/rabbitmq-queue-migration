#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

script_dir="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly script_dir

# How long to wait for each node to boot: 60 checks, 5 seconds apart.
declare -ri max_attempts=60
declare -ri attempt_interval=5

compose() {
    docker compose --file "$script_dir/docker-compose.yml" "$@"
}

# Wait until the service's log contains the message. Fail if the service
# stops running first, or the message has not appeared after max_attempts
# checks.
wait_for_message() {
    local -r service="$1"
    local -r message="$2"
    local -i attempt=1
    local logs
    local running

    while true
    do
        if ! logs="$(compose logs "$service" 2>&1)"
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

echo '[INFO] waiting for cluster formation...'
compose exec rmq0 rabbitmqctl await_online_nodes 3

echo '[INFO] cluster status:'
compose exec rmq0 rabbitmqctl cluster_status

echo '[INFO] RabbitMQ cluster started successfully'
