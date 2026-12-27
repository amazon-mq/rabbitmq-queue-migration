%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% @doc The snapshot a node takes during a migration's preparation, when the
%% migration fails or loses its coordinator before its queue work starts
%% (#298, #335).
%%
%% No queue work of a migration starts before its coordinator records every
%% node's snapshot in the migration record
%% (rqm_coordinator:store_snapshot_information/2). Until then, nothing can be
%% rolled back to the snapshots, so they are deleted. One that cannot be
%% deleted, or that cleanup_snapshots_on_success keeps, is added to the record
%% tagged `preparation', so that the status lists it and an operator can delete
%% it by hand. Such an entry is not one a rollback restores from.
%%
%% A node that restarts loses its listener guard, and with it the snapshot
%% the guard held. So preparation also notes the snapshot in a file in the
%% node's data directory, which the plugin reads when it next starts, before
%% it reports ready (#434).

-module(rqm_prep_snapshots).

-include_lib("kernel/include/logger.hrl").
-include("rqm.hrl").

-export([
    delete/1,
    dispose/4,
    entry/2,
    is_preparation_entry/1,
    has_restorable_snapshots/1,
    queue_work_may_have_started/1,
    pending_state/2,
    record_kept/2,
    clear_pending/0,
    save_pending/2,
    recover_pending/0
]).

-ifdef(TEST).
-export([pending_verdict/2, recover_pending/1, save_pending/4]).
-endif.

-define(PENDING_FILE, "rqm_preparation_snapshot").
-define(PENDING_FORMAT, 2).
-define(COORDINATOR_CHECK_TIMEOUT_MS, 5000).

-ifdef(TEST).
-define(START_CHECK_TIMEOUT_MS, 1000).
-else.
-define(START_CHECK_TIMEOUT_MS, 30000).
-endif.

%% What a node's listener guard does with the snapshot it took for a lost
%% migration: delete it, keep it, or ask the coordinator's node whether queue
%% work may have started.
-type verdict() :: delete | keep | check.
-export_type([verdict/0]).

%% Deletes a snapshot this node took, as its cleanup_snapshots_on_success
%% setting says. Returns kept if the setting keeps it or the delete fails.
-spec delete(binary() | snapshot_state()) -> ok | kept.
delete(SnapshotState) ->
    delete_id(snapshot_id(SnapshotState)).

delete_id(<<"none">>) ->
    ok;
delete_id(Id) ->
    delete_id(rqm_config:cleanup_snapshots_on_success(), Id).

delete_id(false, Id) ->
    ?LOG_WARNING("rqm: cleanup_snapshots_on_success is false, keeping snapshot ~ts", [Id]),
    kept;
delete_id(true, Id) ->
    case rqm_snapshot:cleanup_snapshot(Id) of
        ok ->
            ?LOG_INFO("rqm: deleted the preparation snapshot ~ts", [Id]),
            ok = clear_pending(pending_file(), Id);
        {error, Reason} ->
            ?LOG_WARNING("rqm: failed to clean up snapshot ~ts: ~tp", [Id, Reason]),
            kept
    end.

%% Run by a node's listener guard, in a process of its own, for the snapshot
%% it took for migration {Coordinator, MigrationId}, once that migration is
%% lost or has ended.
-spec dispose(verdict(), {pid(), term()}, binary() | snapshot_state(), term()) -> ok.
dispose(Verdict, {Coordinator, MigrationId} = Owner, SnapshotState, Why) ->
    try
        dispose1(decide(Verdict, Coordinator, MigrationId), Owner, SnapshotState, Why)
    catch
        Class:Reason ->
            ?LOG_WARNING(
                "rqm: could not handle the preparation snapshot ~ts of migration ~ts: ~tp:~tp",
                [
                    snapshot_id(SnapshotState),
                    rqm_util:format_migration_id(MigrationId),
                    Class,
                    Reason
                ]
            )
    end,
    ok.

dispose1(delete, {_Coordinator, MigrationId}, SnapshotState, _Why) ->
    record_if_kept(MigrationId, SnapshotState, delete(SnapshotState));
dispose1(keep, {_Coordinator, MigrationId}, SnapshotState, Why) ->
    ?LOG_WARNING(
        "rqm: keeping the snapshot ~ts taken for migration ~ts: ~ts",
        [snapshot_id(SnapshotState), rqm_util:format_migration_id(MigrationId), Why]
    ).

decide(check, Coordinator, MigrationId) ->
    %% The coordinator's node recorded the snapshots before any queue work,
    %% and its own copy of the record has that write. This node's copy may
    %% not, if this node was cut off when it was written.
    try
        erpc:call(
            node(Coordinator),
            ?MODULE,
            queue_work_may_have_started,
            [MigrationId],
            ?START_CHECK_TIMEOUT_MS
        )
    of
        false -> delete;
        true -> keep
    catch
        _:_ -> keep
    end;
decide(Verdict, _Coordinator, _MigrationId) ->
    Verdict.

%% Whether queue work of migration MigrationId may have started: its record
%% lists the snapshots its coordinator recorded before starting any. Run on
%% the coordinator's node. When unsure, true.
-spec queue_work_may_have_started(term()) -> boolean().
queue_work_may_have_started(MigrationId) ->
    try rqm_db:get_migration(MigrationId) of
        {ok, #queue_migration{snapshots = Snapshots}} when is_list(Snapshots) ->
            has_queue_work_snapshot(Snapshots);
        {ok, #queue_migration{}} ->
            false;
        {error, not_found} ->
            true
    catch
        _:_ -> true
    end.

%% The migration record's entry for a snapshot kept after preparation.
-spec entry(node(), binary() | snapshot_state()) -> tuple().
entry(Node, SnapshotState) when is_binary(SnapshotState) ->
    {Node, SnapshotState, rqm_util:to_unicode(SnapshotState), <<>>, preparation};
entry(Node, {SnapshotId, VolumeId, InstanceId}) ->
    {Node, SnapshotId, VolumeId, InstanceId, preparation}.

%% Whether the snapshots include one the coordinator recorded before queue
%% work, rather than one kept after preparation.
-spec has_queue_work_snapshot([tuple()]) -> boolean().
has_queue_work_snapshot(Snapshots) ->
    lists:any(fun(S) -> not is_preparation_entry(S) end, Snapshots).

-spec is_preparation_entry(tuple()) -> boolean().
is_preparation_entry({_Node, _Id, _Volume, _Instance, preparation}) -> true;
is_preparation_entry(_) -> false.

%% @doc Whether a migration's recorded snapshots can be restored from. In
%% snapshot mode none, each node's entry is a <<"none">> placeholder. A
%% snapshot kept after a preparation that never reached queue work is not
%% one to restore from (#298).
-spec has_restorable_snapshots(undefined | [tuple()]) -> boolean().
has_restorable_snapshots(undefined) ->
    false;
has_restorable_snapshots(Snapshots) ->
    lists:any(
        fun(Snapshot) ->
            element(2, Snapshot) =/= <<"none">> andalso
                not is_preparation_entry(Snapshot)
        end,
        Snapshots
    ).

%% Lists the snapshot in the migration record if the delete kept it.
-spec record_if_kept(term(), binary() | snapshot_state(), ok | kept) -> ok.
record_if_kept(_MigrationId, _SnapshotState, ok) ->
    ok;
record_if_kept(MigrationId, SnapshotState, kept) ->
    record_kept(MigrationId, [entry(node(), SnapshotState)]).

%% Adds the entries to the migration record, so that its status lists them.
-spec record_kept(term(), [tuple()]) -> ok.
record_kept(_MigrationId, []) ->
    ok;
record_kept(undefined, _Entries) ->
    ok;
record_kept(MigrationId, Entries) ->
    try rqm_db:add_kept_snapshots(MigrationId, Entries) of
        {ok, _} ->
            ok;
        {error, Reason} ->
            log_not_recorded(MigrationId, Entries, Reason)
    catch
        Class:Reason ->
            log_not_recorded(MigrationId, Entries, {Class, Reason})
    end.

log_not_recorded(MigrationId, Entries, Reason) ->
    ?LOG_WARNING(
        "rqm: could not list the kept snapshots ~ts in the status of migration ~ts: ~tp",
        [
            lists:join(", ", [Id || {_, Id, _, _, _} <- Entries]),
            rqm_util:format_migration_id(MigrationId),
            Reason
        ]
    ).

snapshot_id(SnapshotState) when is_binary(SnapshotState) ->
    SnapshotState;
snapshot_id({SnapshotId, _VolumeId, _InstanceId}) ->
    SnapshotId.

%%----------------------------------------------------------------------------
%% The snapshot noted for a restart (#434)
%%----------------------------------------------------------------------------

%% Removes the note. Preparation does this before it takes its snapshot, so
%% that no snapshot holds a note, and fails if it cannot: in tar mode two
%% migrations' archives taken in the same second have the same path, so an
%% earlier migration's note could otherwise name this one's archive.
-spec clear_pending() -> ok | {error, term()}.
clear_pending() ->
    remove_note(pending_file()).

remove_note(undefined) ->
    ok;
remove_note(File) ->
    case file:delete(File) of
        ok -> ok;
        {error, enoent} -> ok;
        {error, Reason} -> {error, {preparation_note_not_removed, File, Reason}}
    end.

%% Notes the snapshot this node took for migration Owner during its
%% preparation, and the snapshot mode it was taken in. A failure to write the
%% note is logged, and does not fail the preparation.
-spec save_pending({pid(), term()}, binary() | snapshot_state()) -> ok.
save_pending(Owner, SnapshotState) ->
    save_pending(pending_file(), Owner, rqm_config:snapshot_mode(), SnapshotState).

save_pending(undefined, _Owner, _Mode, _SnapshotState) ->
    ok;
save_pending(_File, _Owner, _Mode, <<"none">>) ->
    ok;
save_pending(File, {Coordinator, _MigrationId} = Owner, Mode, SnapshotState) when
    is_pid(Coordinator)
->
    Tmp = File ++ ".tmp",
    Bin = term_to_binary({?PENDING_FORMAT, Owner, Mode, SnapshotState}),
    case file:write_file(Tmp, Bin) of
        ok -> rename_note(Tmp, File, SnapshotState);
        {error, Reason} -> log_not_saved(File, SnapshotState, Reason)
    end.

rename_note(Tmp, File, SnapshotState) ->
    case file:rename(Tmp, File) of
        ok -> ok;
        {error, Reason} -> log_not_saved(File, SnapshotState, Reason)
    end.

log_not_saved(File, SnapshotState, Reason) ->
    ?LOG_WARNING(
        "rqm: could not note the preparation snapshot ~ts in ~ts: ~tp",
        [snapshot_id(SnapshotState), File, Reason]
    ).

%% Run once when the plugin starts, after its tables are ready and before it
%% reports ready, so that no migration can start meanwhile. Handles the
%% snapshot noted by a preparation this node took part in, if any.
-spec recover_pending() -> ok.
recover_pending() ->
    recover_pending(pending_file()).

recover_pending(undefined) ->
    ok;
recover_pending(File) ->
    try
        case read_pending(File) of
            none -> ok;
            {ok, Owner, Mode, SnapshotState} -> recover_pending(File, Owner, Mode, SnapshotState)
        end
    catch
        Class:Reason ->
            ?LOG_WARNING(
                "rqm: could not handle the preparation snapshot noted in ~ts: ~tp:~tp",
                [File, Class, Reason]
            )
    end.

recover_pending(File, {Coordinator, MigrationId}, Mode, SnapshotState) ->
    Id = snapshot_id(SnapshotState),
    FormattedId = rqm_util:format_migration_id(MigrationId),
    %% Checked before the record is read: a coordinator that has ended can
    %% no longer list snapshots to restore from in it.
    CoordinatorAlive = coordinator_alive(Coordinator),
    State = pending_state(node(Coordinator), MigrationId, Id),
    case pending_verdict(State, CoordinatorAlive) of
        forget ->
            delete_file(File);
        wait ->
            %% Its coordinator deletes it, if it learned of it before this
            %% node restarted. The note stays, for the next start.
            ?LOG_WARNING(
                "rqm: keeping the snapshot ~ts taken for migration ~ts, whose coordinator "
                "still runs; delete it by hand if the migration does not list it",
                [Id, FormattedId]
            );
        {keep, Why} ->
            ?LOG_WARNING(
                "rqm: keeping the snapshot ~ts taken for migration ~ts: ~ts",
                [Id, FormattedId, Why]
            ),
            delete_file(File);
        delete ->
            ?LOG_INFO(
                "rqm: migration ~ts ended before its queue work started, during a restart of this node",
                [FormattedId]
            ),
            ok = record_if_kept(MigrationId, SnapshotState, delete_in_mode(Mode, SnapshotState)),
            delete_file(File)
    end.

%% A snapshot taken in another mode than the one configured now is kept:
%% deleting it in this mode would delete nothing.
delete_in_mode(Mode, SnapshotState) ->
    case rqm_config:snapshot_mode() of
        Mode ->
            delete(SnapshotState);
        Current ->
            ?LOG_WARNING(
                "rqm: keeping the snapshot ~ts: it was taken in snapshot mode ~ts, and the mode "
                "is now ~ts",
                [snapshot_id(SnapshotState), Mode, Current]
            ),
            kept
    end.

%% What a restarted node does with the snapshot it noted: forget the note,
%% when the migration's own record lists the snapshot; keep the snapshot;
%% delete it, when no queue work of the migration started and its coordinator
%% has ended; or wait, while its coordinator runs.
-spec pending_verdict(
    unknown | not_found | started | listed | not_started, boolean() | unknown
) ->
    forget | wait | delete | {keep, string()}.
pending_verdict(started, _CoordinatorAlive) ->
    forget;
pending_verdict(listed, _CoordinatorAlive) ->
    forget;
pending_verdict(unknown, _CoordinatorAlive) ->
    {keep, "its migration record could not be read on its coordinator's node"};
pending_verdict(not_found, _CoordinatorAlive) ->
    {keep, "the migration has no record"};
pending_verdict(not_started, false) ->
    delete;
pending_verdict(not_started, true) ->
    wait;
pending_verdict(not_started, unknown) ->
    {keep, "its coordinator could not be reached"}.

%% Read on the coordinator's node, whose copy of the record has the
%% coordinator's writes; this node's copy may not, if this node was cut off
%% when they were made. If that node cannot be asked, the snapshot is kept.
pending_state(Node, MigrationId, Id) when Node =:= node() ->
    pending_state(MigrationId, Id);
pending_state(Node, MigrationId, Id) ->
    try
        erpc:call(Node, ?MODULE, pending_state, [MigrationId, Id], ?COORDINATOR_CHECK_TIMEOUT_MS)
    catch
        _:_ -> unknown
    end.

-spec pending_state(term(), binary()) -> not_found | started | listed | not_started.
pending_state(MigrationId, Id) ->
    case rqm_db:get_migration(MigrationId) of
        {ok, #queue_migration{snapshots = Snapshots}} when is_list(Snapshots) ->
            snapshots_state(has_queue_work_snapshot(Snapshots), Snapshots, Id);
        {ok, #queue_migration{}} ->
            not_started;
        {error, not_found} ->
            not_found
    end.

snapshots_state(true, _Snapshots, _Id) ->
    started;
snapshots_state(false, Snapshots, Id) ->
    case lists:member(Id, [I || {_, I, _, _, preparation} <- Snapshots]) of
        true -> listed;
        false -> not_started
    end.

coordinator_alive(Coordinator) ->
    Alive = rqm_proc:remote_alive(Coordinator, ?COORDINATOR_CHECK_TIMEOUT_MS),
    known_alive(Alive).

known_alive(unreachable) -> unknown;
known_alive(Alive) when is_boolean(Alive) -> Alive.

read_pending(File) ->
    case file:read_file(File) of
        {ok, Bin} ->
            {?PENDING_FORMAT, Owner, Mode, SnapshotState} = binary_to_term(Bin),
            {ok, Owner, Mode, SnapshotState};
        {error, enoent} ->
            none
    end.

%% Removes the note if it is of snapshot Id. Another migration's preparation
%% may have written a note of its own since.
clear_pending(undefined, _Id) ->
    ok;
clear_pending(File, Id) ->
    try read_pending(File) of
        {ok, _Owner, _Mode, SnapshotState} ->
            clear_if_noted(File, Id, snapshot_id(SnapshotState));
        none ->
            ok
    catch
        _:_ -> ok
    end.

clear_if_noted(File, Id, Id) ->
    delete_file(File);
clear_if_noted(_File, _Id, _NotedId) ->
    ok.

delete_file(undefined) ->
    ok;
delete_file(File) ->
    case file:delete(File) of
        ok ->
            ok;
        {error, enoent} ->
            ok;
        {error, Reason} ->
            ?LOG_WARNING("rqm: could not remove ~ts: ~tp", [File, Reason])
    end.

%% undefined if RabbitMQ has no data directory set, as in some tests.
pending_file() ->
    case application:get_env(rabbit, data_dir) of
        {ok, Dir} -> filename:join(Dir, ?PENDING_FILE);
        undefined -> undefined
    end.
