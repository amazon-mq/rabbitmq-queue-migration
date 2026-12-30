%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

-module(rqm).

-include("rqm.hrl").

-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit/include/amqqueue.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").

-export([
    start/1,
    validate_migration/1,
    get_rollback_pending_migration_json/0,
    mark_rollback_completed/1
]).

%% Public API

%% @doc Validate, then run the migration in the calling process. Like
%% rqm_start:validate_and_start/1, it takes the migration lock before its checks and
%% holds it until the migration ends, so that no other migration can run in
%% between and make the checks stale (#245).
start(OptsMap) when is_map(OptsMap) ->
    case rqm_lock:get_queue_migrate_lock([node() | nodes()]) of
        false ->
            ?LOG_WARNING("rqm: already in progress."),
            {error, in_progress};
        {true, LockId} ->
            try
                rqm_start:validate_and_run(LockId, OptsMap)
            after
                global:del_lock(LockId)
            end
    end.

%% @doc Validate migration prerequisites without starting the migration
%% This function runs all validation checks synchronously and returns
%% ok if validation passes, or {error, Reason} if validation fails.
validate_migration(OptsMap) when is_map(OptsMap) ->
    case rqm_validation:validated_migration_opts(validation_only, OptsMap) of
        {ok, Opts} -> validated(rqm_validation:pre_migration_validation(shovel_plugin, Opts));
        {error, _} = Error -> Error
    end.

validated({ok, _Nodes, _Opts}) -> ok;
validated({error, _} = Error) -> Error.

%% @doc Get rollback pending migration as JSON string for HOTW workflow
%% Returns the most recent rollback_pending migration, which may still be
%% running, as the JSON binary itself, not wrapped in {ok, _}, and
%% {error, not_found} if there is none. External callers depend on the bare
%% binary (#251).
-spec get_rollback_pending_migration_json() -> binary() | {error, not_found}.
get_rollback_pending_migration_json() ->
    case rqm_db:get_rollback_pending_migration() of
        {ok, Migration} ->
            rabbit_json:encode(rqm_mgmt_json:migration_to_json_detail(Migration));
        {error, not_found} ->
            {error, not_found}
    end.

%% @doc Mark a migration rollback_completed, after the cluster has been
%% restored from its snapshots. MigrationId is the id as
%% get_rollback_pending_migration_json/0 and the HTTP API return it. Applies
%% the same rule as the HTTP status endpoint (rqm_rollback:end_rollback/2), so a repeat
%% returns {ok, unchanged}. Like the HTTP API, which answers 503 then, it
%% changes nothing while the plugin on this node is not ready, whose tables
%% may not be loaded (#400): wait until rqm_init_state:status() returns
%% ready. Keep the id from before the restore, since the restored record is
%% no longer rollback_pending. rabbitmqctl eval exits 0 whatever this
%% returns, so a caller checks the printed result (#347).
-spec mark_rollback_completed(binary()) ->
    {ok, changed | unchanged}
    | {error,
        not_found
        | invalid_migration_id
        | {conflict, migration_status()}
        | {plugin_not_ready, initializing | failed | unavailable}}.
mark_rollback_completed(MigrationIdUrlEncoded) ->
    case rqm_util:parse_migration_id(MigrationIdUrlEncoded) of
        {ok, MigrationId} ->
            mark_rollback_completed_when_ready(
                MigrationId, rqm_checks_plugin:local_plugin_status()
            );
        error ->
            {error, invalid_migration_id}
    end.

mark_rollback_completed_when_ready(MigrationId, ready) ->
    case rqm_rollback:end_rollback(MigrationId, rollback_completed) of
        {ok, Change, _Migration} ->
            {ok, Change};
        {error, not_found} ->
            {error, not_found};
        {error, {conflict, Status, _Running}} ->
            {error, {conflict, Status}}
    end;
mark_rollback_completed_when_ready(_MigrationId, Status) ->
    {error, {plugin_not_ready, Status}}.
