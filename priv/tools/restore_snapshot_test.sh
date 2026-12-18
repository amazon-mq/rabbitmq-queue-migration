#!/usr/bin/env bash

# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
# vim:ft=sh:
# -*- mode: sh; -*-

# restore_snapshot_test.sh
# Restore a RabbitMQ snapshot archive for testing migration recovery

set -o errexit
set -o nounset
set -o pipefail

data_dir=''
snapshot_file=''
declare -i force=0

show_usage() {
    cat << EOF
Usage: $0 --snapshot-file <path> --data-dir <path> [--force]

Restore a RabbitMQ snapshot archive for testing migration recovery.
This script assumes RabbitMQ is already stopped and will not start it.

Options:
  --snapshot-file <path>  Path to the snapshot tar.gz file (required)
  --data-dir <path>       The node's data directory, as rabbit:data_dir() returns
                          it (required)
  --force                 Skip confirmation prompt
  -h, --help             Show this help message

The snapshot archive holds the contents of one node's data directory, so
--data-dir must be that node's data directory, not a directory that holds
several nodes. Its contents are deleted before the archive is extracted.

Example:
  $0 \\
    --snapshot-file /tmp/rabbitmq_migration_snapshots/2025-12-21T17:30:00Z/rabbit@node1.tar.gz \\
    --data-dir /tmp/rabbitmq-test-instances/rabbit@node1/mnesia/rabbit@node1

Testing workflow:
  1. Stop RabbitMQ manually
  2. Run this script to restore snapshot
  3. Start RabbitMQ manually to test restored state
EOF
}

log_info() {
    echo "[$(date '+%H:%M:%S')] $1" >&2
}

log_error() {
    echo "[$(date '+%H:%M:%S')] ERROR: $1" >&2
}

while (( $# > 0 ))
do
    case "$1" in
        --snapshot-file)
            if (( $# < 2 ))
            then
                log_error '--snapshot-file requires a value'
                exit 1
            fi
            snapshot_file="$2"
            shift 2
            ;;
        --data-dir)
            if (( $# < 2 ))
            then
                log_error '--data-dir requires a value'
                exit 1
            fi
            data_dir="$2"
            shift 2
            ;;
        --force)
            force=1
            shift
            ;;
        -h|--help)
            show_usage
            exit 0
            ;;
        *)
            log_error "Unknown option: $1"
            echo 'Use --help for usage information' >&2
            exit 1
            ;;
    esac
done

if [[ -z "$snapshot_file" ]]
then
    log_error '--snapshot-file is required'
    echo 'Use --help for usage information' >&2
    exit 1
fi

if [[ -z "$data_dir" ]]
then
    log_error '--data-dir is required'
    echo 'Use --help for usage information' >&2
    exit 1
fi

if [[ ! -f "$snapshot_file" ]]
then
    log_error "Snapshot file does not exist: $snapshot_file"
    exit 1
fi

if [[ ! -d "$data_dir" ]]
then
    log_error "Data directory does not exist: $data_dir"
    exit 1
fi

# Read the whole archive before anything is deleted, so that a corrupt or
# truncated archive leaves the data directory as it is.
if ! tar -tzf "$snapshot_file" > /dev/null
then
    log_error "Cannot read snapshot archive: $snapshot_file"
    exit 1
fi

log_info 'Snapshot restoration test'
log_info '========================='
log_info "Snapshot file: $snapshot_file"
log_info "Data directory: $data_dir"
echo >&2

if (( force == 0 ))
then
    echo "WARNING: This will completely wipe the data directory: $data_dir" >&2
    echo 'Make sure RabbitMQ is stopped before proceeding.' >&2
    echo >&2
    IFS= read -r -p 'Are you sure you want to continue? (yes/no): ' reply
    if [[ ! "$reply" =~ ^[Yy][Ee][Ss]$ ]]
    then
        echo 'Operation cancelled.' >&2
        exit 0
    fi
fi

log_info 'Wiping data directory...'
rm -rf "${data_dir:?}"/*

mkdir -p "$data_dir"

log_info 'Extracting snapshot archive...'
if tar -xzf "$snapshot_file" -C "$data_dir"
then
    log_info 'Snapshot restoration complete!'
    log_info 'You can now start RabbitMQ to test the restored state.'
else
    log_error 'Failed to extract snapshot archive'
    exit 1
fi
