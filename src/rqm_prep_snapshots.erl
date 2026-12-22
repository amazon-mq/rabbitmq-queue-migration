%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% @doc The snapshot a node takes during a migration's preparation, when the
%% migration fails or loses its coordinator before its queue work starts
%% (#298, #335).
%%
%% No queue work of a migration starts before its coordinator records every
%% node's snapshot in the migration record (rqm:store_snapshot_information/2).
%% Until then, nothing can be rolled back to the snapshots, so they are
%% deleted. One that cannot be deleted, or that cleanup_snapshots_on_success
%% keeps, is added to the record tagged `preparation', so that the status
%% lists it and an operator can delete it by hand. Such an entry is not one a
%% rollback restores from.

-module(rqm_prep_snapshots).

-include_lib("kernel/include/logger.hrl").
-include("rqm.hrl").

-export([
    delete/1,
    dispose/4,
    entry/2,
    is_preparation_entry/1,
    queue_work_may_have_started/1,
    record_kept/2
]).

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
    case snapshot_id(SnapshotState) of
        <<"none">> ->
            ok;
        Id ->
            case rqm_config:cleanup_snapshots_on_success() of
                false ->
                    ?LOG_WARNING(
                        "rqm: cleanup_snapshots_on_success is false, keeping snapshot ~ts", [Id]
                    ),
                    kept;
                true ->
                    case rqm_snapshot:cleanup_snapshot(Id) of
                        ok ->
                            ?LOG_INFO("rqm: deleted the preparation snapshot ~ts", [Id]),
                            ok;
                        {error, Reason} ->
                            ?LOG_WARNING("rqm: failed to clean up snapshot ~ts: ~tp", [Id, Reason]),
                            kept
                    end
            end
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
    case delete(SnapshotState) of
        ok -> ok;
        kept -> record_kept(MigrationId, [entry(node(), SnapshotState)])
    end;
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
        _ -> keep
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
            lists:any(fun(S) -> not is_preparation_entry(S) end, Snapshots);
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

-spec is_preparation_entry(tuple()) -> boolean().
is_preparation_entry({_Node, _Id, _Volume, _Instance, preparation}) -> true;
is_preparation_entry(_) -> false.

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
