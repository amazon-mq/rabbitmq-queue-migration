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
staging_dir=''
declare -i force=0

# A file rabbit:data_dir() always holds, so its presence tells a node's data
# directory apart from a directory that holds several nodes.
declare -r node_marker='cluster_nodes.config'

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
several nodes: the script refuses a directory, or an archive, without that
node's $node_marker. The archive is first extracted into a temporary
directory inside the data directory, so its volume needs room for both the
current content and the extracted archive. Only when that succeeds is the
data directory's content, hidden files included, replaced with it.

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

remove_staging_dir() {
    if [[ -n "$staging_dir" ]]
    then
        rm -rf -- "$staging_dir"
    fi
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

data_dir="$(cd -- "$data_dir" && pwd -P)"
readonly data_dir

if [[ "$data_dir" == / ]]
then
    log_error 'Refusing to restore into /'
    exit 1
fi

if [[ ! -f "$data_dir/$node_marker" ]]
then
    log_error "Not a node data directory (no $node_marker): $data_dir"
    exit 1
fi

# Read the whole archive before anything is deleted, so that a corrupt or
# truncated archive leaves the data directory as it is.
if ! archive_entries="$(tar -tzf "$snapshot_file")"
then
    log_error "Cannot read snapshot archive: $snapshot_file"
    exit 1
fi

if ! grep -q -x -E "(\./)?$node_marker" <<< "$archive_entries"
then
    log_error "Not a node data directory archive (no top-level $node_marker): $snapshot_file"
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

trap remove_staging_dir EXIT
staging_dir="$(mktemp -d "$data_dir/.restore_snapshot_test.XXXXXX")"

log_info 'Extracting snapshot archive...'
if ! tar -xzf "$snapshot_file" -C "$staging_dir"
then
    log_error 'Failed to extract snapshot archive; the data directory is unchanged'
    exit 1
fi

# From here on, a failure leaves the data directory partly replaced, so keep
# the extracted copy for the user instead of deleting it.
trap - EXIT

log_info 'Wiping data directory...'
if ! find "$data_dir" -mindepth 1 -maxdepth 1 ! -path "$staging_dir" -exec rm -rf -- {} +
then
    log_error "Failed to wipe the data directory; the extracted snapshot is in $staging_dir"
    exit 1
fi

log_info 'Moving the extracted snapshot into place...'
shopt -s dotglob nullglob
if ! mv -- "$staging_dir"/* "$data_dir"/
then
    log_error "Failed to move the extracted snapshot into place; what is left of it is in $staging_dir"
    exit 1
fi
shopt -u dotglob nullglob
rmdir -- "$staging_dir"

log_info 'Snapshot restoration complete!'
log_info 'You can now start RabbitMQ to test the restored state.'
