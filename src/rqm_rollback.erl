%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% The rule for ending a migration's pending rollback, shared by the HTTP
%% status endpoint and rqm:mark_rollback_completed/1: from which statuses a
%% migration can be marked rollback_completed or rollback_skipped, and why
%% it cannot be otherwise.
-module(rqm_rollback).

-include("rqm.hrl").

-export([
    end_rollback/2
]).

%% @doc End a migration's pending rollback by marking it To. MigrationId is
%% the parsed id, from rqm_util:parse_migration_id/1, not the URL-safe one
%% that mark_rollback_completed/1 and the HTTP API take. The HTTP status
%% endpoint and mark_rollback_completed/1 both call this, so they apply one
%% rule. A conflict also says why, so a caller can explain it without
%% working the rule out again: a migration is running; the cluster is not
%% whole, so an unfinished migration's coordinator may still run; its
%% coordinator finished its interrupt (#294); it is unsafe, took no snapshots
%% and so cannot have been rolled back (#561); or its status does not allow
%% it.
-type rollback_end_conflict() ::
    running | cluster_not_whole | interrupt_finished | unsafe | not_allowed.
-spec end_rollback(term(), rollback_completed | rollback_skipped) ->
    {ok, changed | unchanged, #queue_migration{}}
    | {error, not_found}
    | {error, {conflict, migration_status(), rollback_end_conflict()}}.
end_rollback(MigrationId, To) ->
    Running = rqm_lock:migration_running(),
    Mode = rqm_db:migration_mode(MigrationId),
    From =
        rollback_end_from(To, Running, Mode, MigrationId) ++
            failed_from(To, Mode, MigrationId, Running),
    Result0 = rqm_db:transition_migration_status(MigrationId, From, To),
    case retry_if_fixed_meanwhile(Result0, MigrationId, From, {To, Mode}, Running) of
        {error, {conflict, Status}} ->
            {error,
                {conflict, Status, rollback_end_conflict(MigrationId, {To, Mode}, Status, Running)}};
        Result ->
            Result
    end.

rollback_end_conflict(_MigrationId, _To, _Status, true) ->
    running;
rollback_end_conflict(_MigrationId, {rollback_completed, unsafe}, _Status, false) ->
    unsafe;
rollback_end_conflict(MigrationId, {rollback_skipped, _Mode}, interrupted, false) ->
    case unfinished_interrupt_from(MigrationId) of
        [] -> interrupt_finished;
        [interrupted] -> cluster_not_whole
    end;
rollback_end_conflict(_MigrationId, {rollback_skipped, _Mode}, in_progress, false) ->
    cluster_not_whole;
rollback_end_conflict(_MigrationId, _To, _Status, false) ->
    not_allowed.

%% A migration's rollback is marked completed or skipped only while no
%% migration is running. While one runs, a rollback_pending migration's
%% coordinator is still finishing and would overwrite the mark. With none
%% running, a rollback_pending migration can be marked either way. One left
%% in_progress or interrupted can also be marked rollback_completed: a cluster
%% restored from a migration's snapshots has that migration's record as it was
%% when the snapshot was taken. One left in_progress whose coordinator is
%% gone, or interrupted before its coordinator finished it, can also be
%% marked rollback_skipped, to keep the cluster as it is (#246). One whose
%% coordinator finished its interrupt has its outcome, which skipping would
%% overwrite (#294).
%%
%% An unsafe migration took no snapshots, so it is never marked
%% rollback_completed (#561).
rollback_end_from(_To, true, _Mode, _MigrationId) ->
    [];
rollback_end_from(rollback_completed, false, unsafe, _MigrationId) ->
    [];
rollback_end_from(rollback_completed, false, safe, _MigrationId) ->
    [rollback_pending, in_progress, interrupted];
rollback_end_from(rollback_skipped, false, _Mode, MigrationId) ->
    %% One left in_progress or interrupted is only known to be orphaned when
    %% every node is up and connected: across a partition its coordinator may
    %% still be running on the far side.
    case rqm_checks_unresolved:orphans_detectable(true) of
        true -> [rollback_pending, in_progress] ++ unfinished_interrupt_from(MigrationId);
        false -> [rollback_pending]
    end.

%% No migration is running, so an unfinished interrupt stays unfinished
%% until it is marked.
unfinished_interrupt_from(MigrationId) ->
    case rqm_db:get_migration(MigrationId) of
        {ok, #queue_migration{status = interrupted} = Migration} ->
            unfinished_interrupt(rqm_db:is_unfinished(Migration));
        _ ->
            []
    end.

unfinished_interrupt(true) ->
    [interrupted];
unfinished_interrupt(false) ->
    [].

%% A migration the one-time fix of records left by an earlier plugin version
%% marked failed can also be marked either way, since the fix cannot tell
%% whether it was rolled back (#365). A failed unsafe migration can be marked
%% rollback_skipped, once its failed queues are looked at (#561). Every other
%% failed migration is finished.
failed_from(_To, _Mode, _MigrationId, true) ->
    [];
failed_from(rollback_skipped, unsafe, _MigrationId, false) ->
    [failed];
failed_from(_To, _Mode, MigrationId, false) ->
    case rqm_db:failed_by_earlier_version_fix(MigrationId) of
        true -> [failed];
        false -> []
    end.

%% The one-time fix may have marked the migration failed after From was
%% built, for example on a cluster just restored from snapshots taken before
%% the upgrade. It writes the marker in the same transaction, and the marker
%% does not change afterwards, so read it again and repeat the transition
%% once.
retry_if_fixed_meanwhile(
    {error, {conflict, failed}} = Conflict, MigrationId, From, {To, Mode}, Running
) ->
    case
        not lists:member(failed, From) andalso
            failed_from(To, Mode, MigrationId, Running) =:= [failed]
    of
        true -> rqm_db:transition_migration_status(MigrationId, From ++ [failed], To);
        false -> Conflict
    end;
retry_if_fixed_meanwhile(Result, _MigrationId, _From, _To, _Running) ->
    Result.
