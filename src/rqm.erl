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
    validate_and_start/1,
    get_rollback_pending_migration_json/0,
    mark_rollback_completed/1
]).

%% Exported for testing
-ifdef(TEST).
-export([
    start_with_lock/3,
    run_validated_migration/4
]).
-endif.

%% Public API

%% @doc Validate, then run the migration in the calling process. Like
%% validate_and_start/1, it takes the migration lock before its checks and
%% holds it until the migration ends, so that no other migration can run in
%% between and make the checks stale (#245).
start(OptsMap) when is_map(OptsMap) ->
    case rqm_lock:get_queue_migrate_lock([node() | nodes()]) of
        false ->
            ?LOG_WARNING("rqm: already in progress."),
            {error, in_progress};
        {true, LockId} ->
            try
                validate_and_run(LockId, OptsMap)
            after
                global:del_lock(LockId)
            end
    end.

%% The migration takes the lock again under the same requester id, which
%% start/1 already holds.
validate_and_run(LockId, OptsMap) ->
    try
        %% start/1 holds the lock through the checks, as a validated start
        %% does, so a record left in_progress is not a running migration.
        Opts0 = rqm_validation:build_migration_opts(migration, OptsMap),
        Opts1 = Opts0#migration_opts{lock_held = true},
        case rqm_validation:pre_migration_validation(shovel_plugin, Opts1) of
            {ok, Nodes, ValidatedOpts} -> run_migration(LockId, Nodes, ValidatedOpts);
            {error, _} = Error -> Error
        end
    catch
        Class:Reason:Stack ->
            log_start_exception(Class, Reason, Stack),
            {error, {exception, Class, Reason}}
    end.

%% @doc Validate migration prerequisites without starting the migration
%% This function runs all validation checks synchronously and returns
%% ok if validation passes, or {error, Reason} if validation fails.
validate_migration(OptsMap) when is_map(OptsMap) ->
    Opts = rqm_validation:build_migration_opts(validation_only, OptsMap),
    case rqm_validation:pre_migration_validation(shovel_plugin, Opts) of
        {ok, _Nodes, _Opts} -> ok;
        {error, _} = Error -> Error
    end.

%% @doc Refuse a start while a migration is running, otherwise validate once
%% and start the migration in the background with the validated options. The
%% start holds the migration lock from before its checks until the migration
%% holds it, so no other migration can run in between and make the checks
%% stale. The returned id is the migration's, and its record exists by the
%% time it is returned: if the migration cannot take the lock after all, a
%% failed migration is recorded under it, so its status can be read.
-spec validate_and_start(map()) -> {ok, term()} | {error, term()}.
validate_and_start(OptsMap) when is_map(OptsMap) ->
    LockId = {?RQM_LOCK_RESOURCE, make_ref()},
    case global:set_lock(LockId, [node() | nodes()], ?START_LOCK_RETRIES) of
        false ->
            ?LOG_WARNING("rqm: already in progress."),
            {error, in_progress};
        true ->
            try
                validate_and_hand_off(LockId, OptsMap)
            after
                global:del_lock(LockId)
            end
    end.

validate_and_hand_off(LockId, OptsMap) ->
    Opts0 = rqm_validation:build_migration_opts(migration, OptsMap),
    Opts1 = Opts0#migration_opts{lock_held = true},
    case rqm_validation:pre_migration_validation(shovel_plugin, Opts1) of
        {ok, Nodes, ValidatedOpts} ->
            MigrationId = rqm_util:generate_migration_id(),
            StartOpts = ValidatedOpts#migration_opts{migration_id = MigrationId},
            Self = self(),
            Ref = make_ref(),
            {Pid, MRef} = spawn_monitor(fun() ->
                run_validated_migration(LockId, Nodes, StartOpts, fun(Started) ->
                    Self ! {Ref, Started},
                    ok
                end)
            end),
            %% Keep this start's hold on the lock until the migration has its
            %% own, so that the lock is never free in between. A migration
            %% that ends without letting the start go failed before it had a
            %% record, so its id would never have a status (#242).
            Result =
                receive
                    {Ref, ok} ->
                        {ok, MigrationId};
                    {Ref, {error, _} = Error} ->
                        Error;
                    {'DOWN', MRef, process, Pid, _} ->
                        ?LOG_ERROR("rqm: migration ~s did not start", [
                            rqm_migration_error:format_migration_id(MigrationId)
                        ]),
                        {error, {not_started, MigrationId}}
                end,
            erlang:demonitor(MRef, [flush]),
            Result;
        {error, _} = Error ->
            Error
    end.

run_migration(LockId, Nodes, #migration_opts{vhost = VHost} = Opts) ->
    handle_migration_result(start_migration(LockId, Nodes, Opts), VHost).

%% The migration takes the lock under the same requester id as the start
%% that validated it, which still holds it, then tells the start it may let
%% go. It retries like the start, which matters only on a node that joined
%% after the start took the lock: the start's own hold never blocks it. If it
%% still cannot take the lock, it records a failed migration before letting
%% the start go, so that the id the start endpoint returns has a status.
%% If that id already has a record, the start is refused instead: its id
%% would name another migration (#314).
run_validated_migration(LockId, Nodes, #migration_opts{vhost = VHost} = Opts, LetStartGo) ->
    try
        case global:set_lock(LockId, Nodes, ?START_LOCK_RETRIES) of
            true ->
                %% Create the migration's record before letting the start
                %% go, so that a start is never answered with an id whose
                %% record belongs to another migration (#212).
                case create_migration_record(LockId, Opts) of
                    ok ->
                        LetStartGo(ok),
                        handle_migration_result(
                            rqm_coordinator:run_created_migration(LockId, Nodes, Opts), VHost
                        );
                    {error, _} = Error ->
                        LetStartGo(Error),
                        handle_migration_result(Error, VHost)
                end;
            false ->
                not_started(record_not_started(Opts), LetStartGo)
        end
    catch
        Class:Reason:Stack ->
            log_start_exception(Class, Reason, Stack),
            {error, {exception, Class, Reason}}
    end.

record_not_started(
    #migration_opts{
        vhost = VHost,
        migration_id = MigrationId,
        skip_unsuitable_queues = SkipUnsuitableQueues,
        tolerance = Tolerance
    }
) ->
    ?LOG_ERROR("rqm: migration ~s not started: another migration is in progress", [
        rqm_migration_error:format_migration_id(MigrationId)
    ]),
    case
        rqm_db:create_not_started_migration(
            MigrationId,
            VHost,
            SkipUnsuitableQueues,
            Tolerance,
            <<"Not started: another migration is in progress">>
        )
    of
        ok ->
            {error, in_progress};
        {error, exists} ->
            ?LOG_WARNING(
                "rqm: migration ~s already has a record; leaving it as it is",
                [rqm_migration_error:format_migration_id(MigrationId)]
            ),
            {error, {migration_exists, MigrationId}}
    end.

not_started({error, in_progress} = Result, LetStartGo) ->
    LetStartGo(ok),
    Result;
not_started({error, {migration_exists, _}} = Result, LetStartGo) ->
    LetStartGo(Result),
    Result.

log_start_exception(Class, Reason, Stack) ->
    ?LOG_ERROR("rqm: exception in ~tp", [?MODULE]),
    ?LOG_ERROR(" - class ~tp", [Class]),
    ?LOG_ERROR(" - rsn ~tp", [Reason]),
    ?LOG_ERROR("~tp", [Stack]).

handle_migration_result(ok, VHost) ->
    ?LOG_INFO("rqm: completed successfully for vhost ~ts", [VHost]);
handle_migration_result({error, {migration_exists, _}} = Error, _VHost) ->
    %% Nothing ran, so there is nothing to roll back.
    Error;
handle_migration_result({error, MigrationError}, _VHost) ->
    ?LOG_ERROR("rqm: migration failed: ~p", [MigrationError]),
    % Do not attempt to restore normal operations as cluster state may be inconsistent
    {error, {migration_failed, MigrationError}}.

start_migration(LockId, Nodes, #migration_opts{migration_id = undefined} = Opts0) ->
    MigrationId = rqm_util:generate_migration_id(),
    Opts1 = Opts0#migration_opts{migration_id = MigrationId},
    start_migration(LockId, Nodes, Opts1);
start_migration(LockId, Nodes, Opts) ->
    %% Under start/1's requester id, which it already holds, so the lock is
    %% never free between the checks and the migration.
    maybe_start_with_lock(
        global:set_lock(LockId, Nodes, ?START_LOCK_RETRIES), LockId, Nodes, Opts
    ).

maybe_start_with_lock(true, GlobalLockId, Nodes, Opts) ->
    start_with_lock(GlobalLockId, Nodes, Opts);
maybe_start_with_lock(false, _GlobalLockId, _Nodes, _Opts) ->
    ?LOG_WARNING("rqm: already in progress."),
    {error, in_progress}.

start_with_lock(GlobalLockId, Nodes, Opts) ->
    case create_migration_record(GlobalLockId, Opts) of
        ok -> rqm_coordinator:run_created_migration(GlobalLockId, Nodes, Opts);
        {error, _} = Error -> Error
    end.

%% Create the migration's record FIRST, so that failures are always tracked.
%% If it cannot be created, the migration does not run, so release its lock.
create_migration_record(
    GlobalLockId,
    #migration_opts{
        vhost = VHost,
        skip_unsuitable_queues = SkipUnsuitableQueues,
        unsuitable_queues = UnsuitableQueues,
        migration_id = MigrationId,
        tolerance = Tolerance
    }
) ->
    SkippedCount = rqm_checks_format:unsuitable_queue_count(UnsuitableQueues),
    try
        rqm_db:create_migration(
            MigrationId,
            VHost,
            os:timestamp(),
            SkipUnsuitableQueues,
            SkippedCount,
            Tolerance
        )
    of
        {ok, _} ->
            ok;
        {error, exists} ->
            %% Another migration has this id's record; leave it alone.
            global:del_lock(GlobalLockId),
            ?LOG_ERROR(
                "rqm: migration ~s not started: a migration with this id already exists",
                [rqm_migration_error:format_migration_id(MigrationId)]
            ),
            {error, {migration_exists, MigrationId}}
    catch
        Class:Reason:Stack ->
            global:del_lock(GlobalLockId),
            erlang:raise(Class, Reason, Stack)
    end.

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
