%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% Each node's part of a migration's preparation and restore: suspending its
%% listeners and closing its client connections, quiescing it, taking its
%% snapshot, and afterwards restoring its listeners and cleaning up its
%% snapshot. The coordinator runs these on every node.
-module(rqm_node_prepare).

-include("rqm.hrl").
-include_lib("kernel/include/logger.hrl").

%% How long a preparation waits for Mnesia's transaction log to sync.
-define(LOG_SYNC_TIMEOUT_MS, 30000).

-export([
    start_migration_preparation_on_node/3,
    start_post_migration_restore_on_node/3,
    clean_up_preparation_snapshot/1,
    resume_preparation_listeners/1,
    extract_snapshots_from_preparation_state/1
]).

-ifdef(TEST).
-export([
    prepare_node_connections/2,
    restore_connection_listeners/1,
    node_snapshot/1,
    sync_disk_log/2
]).
-endif.

%% Called on each node that prepared late, by
%% rqm_prepare:resume_late_preparation_listeners/1.
-spec resume_preparation_listeners(map()) -> {ok, map()}.
%% If the listener guard resumes, or has resumed, this suspension, since the
%% failed migration told it so, it is left to the guard: a second resume here
%% would reopen the node a second time (#234). Otherwise, as when the guard
%% does not know the suspension, the listeners are resumed here.
%% A node an operator drained meanwhile is left suspended.
resume_preparation_listeners(PreparationState) ->
    #{connection_preparation_state := ConnectionPreparationState} =
        maps:get(node(), PreparationState),
    Token = maps:get(guard_token, ConnectionPreparationState, undefined),
    case {rqm_listener_guard:owns(Token), rqm_listener_guard:is_being_drained()} of
        {true, _} ->
            {ok, #{resumed_by => rqm_listener_guard}};
        {false, true} ->
            ?LOG_WARNING(
                "rqm: not resuming listeners after a failed preparation: "
                "this node is being drained"
            ),
            {ok, #{resumed => false, reason => draining}};
        {false, false} ->
            restore_connection_listeners(ConnectionPreparationState)
    end.

%% Called on each node that prepared, by
%% rqm_prepare:clean_up_preparation_snapshots/1.
%% Returns kept if the snapshot is kept. The node's listener guard may have
%% handled the snapshot already, as when the failed migration told it so.
-spec clean_up_preparation_snapshot(map()) -> ok | kept.
clean_up_preparation_snapshot(PreparationState) ->
    #{ebs_snapshot_state := SnapshotState} = NodeState = maps:get(node(), PreparationState),
    ConnectionPreparationState = maps:get(connection_preparation_state, NodeState, #{}),
    case rqm_listener_guard:take_snapshot(guard_token(ConnectionPreparationState)) of
        handled -> ok;
        _ -> rqm_prep_snapshots:delete(SnapshotState)
    end.

guard_token(ConnectionPreparationState) ->
    maps:get(guard_token, ConnectionPreparationState, undefined).

start_migration_preparation_on_node(PrepGatherer, VHost, Owner) ->
    %% Migration preparation -
    %% 1 - stop connections
    %% 2 - quiesce node
    %% 3 - EBS snapshot
    ?LOG_DEBUG("rqm: preparation: node ~tp starting for vhost ~tp", [node(), VHost]),
    ok = rqm_gatherer:fork(PrepGatherer),
    PreparationFun = fun() ->
        try
            Result =
                try
                    do_migration_preparation(VHost, Owner)
                catch
                    Class:Reason:Stack ->
                        ?LOG_ERROR("rqm: preparation: exception: ~tp:~tp", [Class, Reason]),
                        ?LOG_ERROR("~tp", [Stack]),
                        {error, {migration_preparation, {Class, Reason}}}
                end,
            ok = rqm_gatherer:in(PrepGatherer, Result)
        after
            ?LOG_DEBUG("rqm: node ~tp finished migration preparation for vhost ~tp", [node(), VHost]),
            ok = rqm_gatherer:finish(PrepGatherer)
        end
    end,
    case rqm_dispatch:submit_migration_work(PreparationFun) of
        ok ->
            ok;
        {error, no_pool} ->
            ?LOG_ERROR("rqm: preparation: the worker pool is not running on node ~tp", [node()]),
            ok = rqm_gatherer:in(
                PrepGatherer, {error, {migration_preparation, {error, worker_pool_not_running}}}
            ),
            ok = rqm_gatherer:finish(PrepGatherer)
    end.

do_migration_preparation(VHost, {_Coordinator, MigrationId} = Owner) ->
    {ok, ConnectionPreparationState} = prepare_node_connections(VHost, Owner),
    try
        {ok, _EbsPreparationState} = quiesce_and_flush_node(VHost),
        %% Noted after the snapshot is taken, so that no snapshot holds a
        %% note: one left by an earlier migration is removed first (#434).
        ok = rqm_prep_snapshots:clear_pending(),
        case rqm_snapshot:create_snapshot(VHost) of
            {ok, EbsSnapshotState} ->
                ok = rqm_prep_snapshots:save_pending(Owner, EbsSnapshotState),
                %% So that this node deletes the snapshot if the migration is
                %% lost before its queue work starts (#298, #335).
                ok = rqm_listener_guard:snapshot_taken(
                    guard_token(ConnectionPreparationState), Owner, EbsSnapshotState
                ),
                MigrationPreparationState = #{
                    vhost => VHost,
                    migration_id => MigrationId,
                    connection_preparation_state => ConnectionPreparationState,
                    ebs_snapshot_state => EbsSnapshotState,
                    preparation_timestamp => erlang:system_time(millisecond)
                },
                {ok, #{node() => MigrationPreparationState}};
            {error, _} = Error ->
                catch restore_connection_listeners(ConnectionPreparationState),
                Error
        end
    catch
        Class:Reason:Stack ->
            ok = restore_connection_listeners_after_failure(ConnectionPreparationState),
            erlang:raise(Class, Reason, Stack)
    end.

%% A preparation that fails resumes the listeners it suspended only while its
%% suspension is still the one the listener guard watches: a newer migration
%% may have suspended them since, or the guard resumes them itself once the
%% node's work ends.
restore_connection_listeners_after_failure(#{vhost := VHost} = ConnectionPreparationState) ->
    Token = maps:get(guard_token, ConnectionPreparationState, undefined),
    case rqm_listener_guard:release_if_current(Token) of
        true ->
            restore_listeners_after_failure(VHost, ConnectionPreparationState);
        false ->
            ?LOG_WARNING(
                "rqm: not resuming listeners for vhost ~ts after a failed preparation: "
                "a newer migration suspended them, or the listener guard resumes them",
                [VHost]
            )
    end.

%% A failed restore is logged as `catch' gives it.
restore_listeners_after_failure(VHost, ConnectionPreparationState) ->
    try restore_connection_listeners(ConnectionPreparationState) of
        {ok, _} ->
            ok
    catch
        throw:Value ->
            log_not_restored(VHost, Value);
        error:Reason:Stack ->
            log_not_restored(VHost, {'EXIT', {Reason, Stack}});
        exit:Reason ->
            log_not_restored(VHost, {'EXIT', Reason})
    end.

log_not_restored(VHost, Error) ->
    ?LOG_ERROR("rqm: normal operations NOT restored for vhost ~ts, ~tp", [
        VHost, Error
    ]).

start_post_migration_restore_on_node(RestoreGatherer, NodePreparationState, VHost) when
    is_map(NodePreparationState)
->
    %% Migration restore -
    %% 1 - restore connection listeners
    %% 2 - cleanup snapshots (if enabled)
    ?LOG_DEBUG("rqm: post-migration restore: node ~tp starting for vhost ~tp", [node(), VHost]),
    %% The coordinator counted this node's restore on the gatherer before it
    %% started this dispatch.
    RestoreFun = fun() ->
        try
            ConnectionPreparationState = maps:get(
                connection_preparation_state, NodePreparationState
            ),
            {ok, ConnectionRestorationState} = restore_connection_listeners(
                ConnectionPreparationState
            ),

            %% The migration handles its snapshot from here, so the listener
            %% guard no longer holds it (#541). Whatever the guard answers,
            %% the snapshot is cleaned up as the settings say, as before the
            %% guard held it.
            _ = rqm_listener_guard:take_snapshot(guard_token(ConnectionPreparationState)),
            ok = cleanup_node_snapshots(NodePreparationState),

            Result = {ok, #{node() => ConnectionRestorationState}},
            ok = rqm_gatherer:in(RestoreGatherer, Result)
        catch
            Class:Reason:Stack ->
                ?LOG_ERROR("rqm: post-migration restore: exception: ~tp:~tp", [Class, Reason]),
                ?LOG_ERROR("~tp", [Stack]),
                ok = rqm_gatherer:in(RestoreGatherer, {error, {Class, Reason}})
        after
            ?LOG_DEBUG("rqm: node ~tp finished post-migration restore for vhost ~tp", [
                node(), VHost
            ]),
            ok = rqm_gatherer:finish(RestoreGatherer)
        end
    end,
    ok = rqm_dispatch:submit_to_worker_pool(RestoreFun).

-spec cleanup_node_snapshots(map()) -> ok.
cleanup_node_snapshots(NodePreparationState) ->
    case rqm_config:cleanup_snapshots_on_success() of
        false ->
            ?LOG_DEBUG("rqm: snapshot cleanup disabled, skipping cleanup"),
            ok;
        true ->
            cleanup_node_snapshot(node_snapshot(NodePreparationState))
    end.

cleanup_node_snapshot(none) ->
    ?LOG_DEBUG("rqm: no snapshots to clean up for node ~tp", [node()]),
    ok;
cleanup_node_snapshot({SnapshotId, _VolumeId, _InstanceId}) ->
    cleanup_single_snapshot(SnapshotId).

%% The snapshot a node's preparation state holds, as rqm_snapshot:create_snapshot/1
%% returned it: an EBS snapshot's id, volume and instance, or a tar archive's
%% path, directory and host; none if the node took none. Snapshot mode none
%% returns the placeholder <<"none">>, which is kept as the entry
%% {<<"none">>, <<"none">>, <<>>}: the migration record lists it like a
%% snapshot, so that the record shows that queue work may have started
%% (rqm_prep_snapshots:queue_work_may_have_started/1), and the readers of
%% the record skip it as a snapshot to restore from.
-spec node_snapshot(map()) -> none | {binary(), binary(), binary()}.
node_snapshot(NodeState) ->
    case maps:get(ebs_snapshot_state, NodeState, undefined) of
        undefined ->
            none;
        <<"none">> ->
            {<<"none">>, <<"none">>, <<>>};
        {SnapshotId, VolumeId, _InstanceId} = Snapshot when
            is_binary(SnapshotId) andalso is_binary(VolumeId)
        ->
            Snapshot;
        Other ->
            ?LOG_WARNING("rqm: unexpected snapshot state format: ~p", [Other]),
            none
    end.

-spec cleanup_single_snapshot(binary()) -> ok.
cleanup_single_snapshot(SnapshotId) ->
    case rqm_snapshot:cleanup_snapshot(SnapshotId) of
        ok ->
            ?LOG_DEBUG("rqm: successfully cleaned up snapshot: ~p", [SnapshotId]);
        {error, Reason} ->
            ?LOG_WARNING("rqm: failed to clean up snapshot ~p: ~p", [SnapshotId, Reason])
    end,
    ok.

%% @doc Prepare the RabbitMQ node connections for migration
%% 1. Suspend non-HTTP listeners (blocks AMQP connections, keeps HTTP API available)
%% 2. Close the client connections of every protocol, and wait for them to go
%% Returns {ok, ConnectionPreparationState} on success for use in restoration
-type connection_preparation_state() :: #{
    node := node(),
    vhost := rabbit_types:vhost(),
    closed_connections := integer(),
    preparation_timestamp := integer(),
    suspended_listeners := list(rabbit_types:listener()),
    guard_token => reference() | undefined,
    migration_id => term()
}.

-spec prepare_node_connections(rabbit_types:vhost(), {pid(), term()}) ->
    {ok, connection_preparation_state()}.

prepare_node_connections(VHost, {_Coordinator, MigrationId} = Owner) ->
    ?LOG_DEBUG("rqm: connection preparation: starting for vhost ~ts", [VHost]),

    % Step 1: Suspend non-HTTP listeners to block new AMQP connections
    % Keep HTTP API available for monitoring and control
    ?LOG_DEBUG("rqm: connection preparation: suspending non-HTTP listeners"),
    %% Resumed by rqm_listener_guard if the coordinator is lost first (#285).
    {SuspendedListeners, GuardToken} =
        case rqm_listener_guard:suspend(Owner) of
            {ok, Listeners, Token} -> {Listeners, Token};
            {error, SuspendError} -> error({listeners_not_suspended, SuspendError})
        end,

    % Step 2: Close existing client connections, of every protocol, and wait
    % for them to close (#300). Then close any connection still on the
    % suspended listeners, such as a client still authenticating, which
    % registers too late for that wait (#331). If either fails, the listeners
    % are resumed at once: the failure does not reach the restore that a
    % later failure gets (#290).
    {NConnections, AllClosed} =
        try
            {Asked, Closed} = rqm_util:close_and_list_client_connections(),
            NKilled = rqm_util:close_listener_connections(SuspendedListeners, Asked),
            _ =
                NKilled > 0 andalso
                    ?LOG_INFO(
                        "rqm: connection preparation: closed ~b connections still on the "
                        "suspended listeners",
                        [NKilled]
                    ),
            {length(Asked), Closed}
        catch
            Class:Reason:Stack ->
                SuspendedState = #{
                    node => node(),
                    vhost => VHost,
                    suspended_listeners => SuspendedListeners,
                    guard_token => GuardToken,
                    migration_id => MigrationId
                },
                ok = restore_connection_listeners_after_failure(SuspendedState),
                erlang:raise(Class, Reason, Stack)
        end,
    case AllClosed of
        true ->
            ?LOG_DEBUG("rqm: connection preparation: verified no local connections");
        _ ->
            ?LOG_ERROR("rqm: connection preparation: local connections still exist!")
    end,

    ConnectionPreparationState = #{
        node => node(),
        vhost => VHost,
        closed_connections => NConnections,
        suspended_listeners => SuspendedListeners,
        guard_token => GuardToken,
        migration_id => MigrationId,
        preparation_timestamp => erlang:system_time(millisecond)
    },

    ?LOG_DEBUG("rqm: connection preparation: completed successfully for vhost ~ts", [VHost]),
    {ok, ConnectionPreparationState}.

%% @doc Restore node connection listeners after successful migration
%% This function reverses the preparation steps:
%% 1. Resume suspended listeners
%% 2. Allow new connections
-type restoration_state() :: #{
    restoration_timestamp := integer(),
    restored_listeners := list(any()),
    vhost := rabbit_types:vhost()
}.

-spec restore_connection_listeners(connection_preparation_state()) ->
    {ok, restoration_state()}.

restore_connection_listeners(
    #{
        node := Node,
        vhost := VHost,
        suspended_listeners := SuspendedListeners
    } = ConnectionPreparationState
) when Node =:= node() ->
    ?LOG_DEBUG("rqm: restoring normal operations for vhost ~ts", [VHost]),

    % Step 1: Resume suspended listeners to allow new AMQP connections. The
    % guard resumes them and stops watching them in one step, so that it does
    % not resume them again if this coordinator exits afterwards (#297).
    ?LOG_DEBUG("rqm: resuming suspended listeners"),
    case
        rqm_listener_guard:resume(
            maps:get(guard_token, ConnectionPreparationState, undefined),
            maps:get(migration_id, ConnectionPreparationState, undefined),
            SuspendedListeners
        )
    of
        {ok, _ResumedByGuard} ->
            ok;
        {error, ResumeError} ->
            %% As before the guard resumed them: the restore fails.
            error({listeners_not_resumed, ResumeError});
        guard_resumes ->
            ?LOG_DEBUG("rqm: the listener guard resumes the listeners for vhost ~ts", [VHost]);
        {superseded, NewerMigrationId} ->
            ?LOG_WARNING(
                "rqm: not resuming listeners for vhost ~ts: migration ~ts has suspended them since",
                [VHost, rqm_util:format_migration_id(NewerMigrationId)]
            );
        not_held ->
            {ok, _ResumedListeners} = rqm_util:resume_non_http_listeners(SuspendedListeners)
    end,

    RestorationState = #{
        vhost => VHost,
        restored_listeners => SuspendedListeners,
        restoration_timestamp => erlang:system_time(millisecond)
    },

    ?LOG_DEBUG("rqm: normal operations restored for vhost ~ts", [VHost]),
    {ok, RestorationState};
restore_connection_listeners(#{
    node := WrongNode,
    vhost := VHost,
    suspended_listeners := SuspendedListeners
}) ->
    ?LOG_ERROR(
        "rqm: unexpected node ~tp when restoring normal operations for vhost ~ts",
        [WrongNode, VHost]
    ),
    RestorationState = #{
        vhost => VHost,
        restored_listeners => SuspendedListeners,
        restoration_timestamp => erlang:system_time(millisecond)
    },
    {ok, RestorationState}.

%% @doc Prepare the RabbitMQ cluster for EBS snapshot creation
%% This function implements the pre-snapshot quiescing workflow:
%% 1. Quiesce cluster state (stub - to be implemented)
%% 2. Flush disk operations (stub - to be implemented)
%% Returns {ok, EbsPreparationState} on success for use in restoration
-type ebs_preparation_state() :: #{
    vhost := rabbit_types:vhost(),
    preparation_timestamp := integer()
}.

-spec quiesce_and_flush_node(rabbit_types:vhost()) ->
    {ok, ebs_preparation_state()}.

quiesce_and_flush_node(VHost) ->
    ?LOG_DEBUG("rqm: quiescing and flushing node ~tp for vhost ~ts", [node(), VHost]),

    ok = sync_transaction_log(),

    % Sync filesystem to ensure all data is written to disk
    % This is the most critical step for EBS snapshot consistency
    ?LOG_DEBUG("rqm: syncing filesystem"),
    case os:type() of
        {unix, _} ->
            _ = os:cmd("sync"),
            ok;
        _ ->
            % On non-Unix systems, we can't easily force a sync
            ?LOG_DEBUG("rqm: filesystem sync not available on this platform"),
            ok
    end,

    EbsPreparationState = #{
        vhost => VHost,
        preparation_timestamp => erlang:system_time(millisecond)
    },

    ?LOG_DEBUG("rqm: node ~tp successfully quiesced and flushed for vhost ~ts", [node(), VHost]),
    {ok, EbsPreparationState}.

%% Mnesia logs each commit to its transaction log asynchronously, and the log
%% holds writes in memory for up to 2 seconds before writing them to its file.
%% Write and sync them now, or a snapshot taken right after the migration record
%% was created can miss it, and a cluster restored from the snapshot comes back
%% without it (#539). A RAM node keeps no transaction log. The sync asks the log
%% directly, in a process of its own with a time limit, as OTP's disk_log does
%% not answer a sync that follows a failed write of its cache, and a sync
%% through mnesia_monitor would leave that process waiting on it too.
-spec sync_transaction_log() -> ok.

sync_transaction_log() ->
    case mnesia:system_info(use_dir) of
        true -> sync_disk_log(latest_log, ?LOG_SYNC_TIMEOUT_MS);
        false -> ok
    end.

-spec sync_disk_log(disk_log:log(), timeout()) -> ok.

sync_disk_log(Log, Timeout) ->
    case rqm_proc:run(fun() -> disk_log:sync(Log) end, Timeout) of
        {ok, ok} -> ok;
        {ok, {error, Reason}} -> error({transaction_log_sync_failed, Reason});
        {'EXIT', Reason} -> error({transaction_log_sync_failed, Reason});
        timeout -> error({transaction_log_sync_failed, timeout})
    end.

%% @doc Extract snapshot information from preparation state
-spec extract_snapshots_from_preparation_state(map()) -> [{atom(), binary(), binary(), binary()}].
extract_snapshots_from_preparation_state(PreparationState) ->
    maps:fold(fun extract_node_snapshots/3, [], PreparationState).

%% @doc Extract snapshots from a single node's preparation state
extract_node_snapshots(Node, NodeState, Acc) ->
    case node_snapshot(NodeState) of
        none ->
            Acc;
        {SnapshotId, VolumeId, InstanceId} ->
            [{Node, SnapshotId, VolumeId, InstanceId} | Acc]
    end.
