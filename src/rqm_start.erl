%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% Starting a migration: taking the migration lock, validating, creating the
%% migration record and running it, in the calling process for rqm:start/1
%% or in the background for POST /start, which hands the lock to the
%% migration.
-module(rqm_start).

-include("rqm.hrl").
-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").

-export([
    validate_and_run/2,
    validate_and_start/1
]).

-ifdef(TEST).
-export([
    start_with_lock/3,
    run_validated_migration/4
]).
-endif.

%% The migration takes the lock again under the same requester id, which
%% rqm:start/1 already holds.
validate_and_run(LockId, OptsMap) ->
    try
        %% rqm:start/1 holds the lock through the checks, as a validated
        %% start does, so a record left in_progress is not a running
        %% migration.
        case rqm_validation:validated_migration_opts(migration, OptsMap) of
            {ok, Opts} -> validate_and_run_opts(LockId, Opts);
            {error, _} = Error -> Error
        end
    catch
        Class:Reason:Stack ->
            log_start_exception(Class, Reason, Stack),
            {error, {exception, Class, Reason}}
    end.

validate_and_run_opts(LockId, Opts0) ->
    Opts1 = Opts0#migration_opts{lock_held = true},
    case rqm_validation:pre_migration_validation(shovel_plugin, Opts1) of
        {ok, Nodes, ValidatedOpts} -> run_migration(LockId, Nodes, ValidatedOpts);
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
    case rqm_validation:validated_migration_opts(migration, OptsMap) of
        {ok, Opts} -> validate_and_hand_off_opts(LockId, Opts);
        {error, _} = Error -> Error
    end.

validate_and_hand_off_opts(LockId, Opts0) ->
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
                            rqm_util:format_migration_id(MigrationId)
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
run_validated_migration(LockId, Nodes, #migration_opts{} = Opts, LetStartGo) ->
    try
        case global:set_lock(LockId, Nodes, ?START_LOCK_RETRIES) of
            true ->
                %% Create the migration's record before letting the start
                %% go, so that a start is never answered with an id whose
                %% record belongs to another migration (#212).
                Created = create_migration_record(LockId, Opts),
                run_created(Created, LockId, Nodes, Opts, LetStartGo);
            false ->
                not_started(record_not_started(Opts), LetStartGo)
        end
    catch
        Class:Reason:Stack ->
            log_start_exception(Class, Reason, Stack),
            {error, {exception, Class, Reason}}
    end.

%% In run_validated_migration/4's try, so that a raise is handled there.
run_created(ok, LockId, Nodes, #migration_opts{vhost = VHost} = Opts, LetStartGo) ->
    LetStartGo(ok),
    handle_migration_result(
        rqm_coordinator:run_created_migration(LockId, Nodes, Opts), VHost
    );
run_created({error, _} = Error, _LockId, _Nodes, #migration_opts{vhost = VHost}, LetStartGo) ->
    LetStartGo(Error),
    handle_migration_result(Error, VHost).

record_not_started(
    #migration_opts{
        vhost = VHost,
        migration_id = MigrationId,
        skip_unsuitable_queues = SkipUnsuitableQueues,
        tolerance = Tolerance,
        migration_mode = Mode
    }
) ->
    ?LOG_ERROR("rqm: migration ~s not started: another migration is in progress", [
        rqm_util:format_migration_id(MigrationId)
    ]),
    case
        rqm_db:create_not_started_migration(
            MigrationId,
            VHost,
            SkipUnsuitableQueues,
            Tolerance,
            <<"Not started: another migration is in progress">>,
            Mode
        )
    of
        ok ->
            {error, in_progress};
        {error, exists} ->
            ?LOG_WARNING(
                "rqm: migration ~s already has a record; leaving it as it is",
                [rqm_util:format_migration_id(MigrationId)]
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
    ?LOG_ERROR("rqm: exception in ~tp", [rqm]),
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
    %% Under rqm:start/1's requester id, which it already holds, so the lock
    %% is never free between the checks and the migration.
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
        tolerance = Tolerance,
        migration_mode = Mode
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
            Tolerance,
            Mode
        )
    of
        {ok, _} ->
            ok;
        {error, exists} ->
            %% Another migration has this id's record; leave it alone.
            global:del_lock(GlobalLockId),
            ?LOG_ERROR(
                "rqm: migration ~s not started: a migration with this id already exists",
                [rqm_util:format_migration_id(MigrationId)]
            ),
            {error, {migration_exists, MigrationId}}
    catch
        Class:Reason:Stack ->
            global:del_lock(GlobalLockId),
            erlang:raise(Class, Reason, Stack)
    end.
