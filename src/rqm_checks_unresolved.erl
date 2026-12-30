%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% Whether an earlier migration is unresolved: rollback_pending, left
%% in_progress by a lost coordinator, or with migration work still going on.
-module(rqm_checks_unresolved).

-export([
    check_no_rollback_pending/0,
    check_no_rollback_pending/1,
    orphans_detectable/1
]).

-include("rqm.hrl").
-include("rqm_checks.hrl").

-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").
-include_lib("rabbit/include/amqqueue.hrl").

%% @doc Refuse a migration while an earlier one is rollback_pending. Restoring
%% the cluster from that migration's snapshots would undo anything a later
%% migration did, in every vhost, so each such migration must first be marked
%% rollback_completed (restored) or rollback_skipped (kept as it is). The error
%% lists every one, most recent first, as {Id, VHost, HasSnapshots}, where
%% HasSnapshots says whether the migration recorded snapshots to restore from.
%%
%% A migration left in_progress while no migration runs lost its coordinator,
%% for example to a node crash, and is refused the same way: its snapshots can
%% still be restored (#246). The caller passes whether it holds the migration
%% lock. If it does, no migration can be running, so every in_progress record
%% is left over; if not, in_progress records are left over only while no
%% migration holds the lock. These are reported, as
%% {orphaned_in_progress, Migrations}, only when no migration is
%% rollback_pending.
%%
%% Once those are marked, a lost coordinator's work can still be going on:
%% tasks on the other nodes, and its node's migration shovels, restarted on
%% another node. A later migration could reuse their names and queues (#293),
%% so while an orphan is detectable a start is also refused while any node
%% has migration work queued or running, or a migration shovel parameter is
%% left in any vhost, as {earlier_migration_work, #{nodes, shovels}}.
%%
%% It reads the plugin's tables, which may not exist or be loaded while the
%% plugin on this node is not ready, so it reports that first, as
%% rqm_checks_plugin:check_plugin_ready_on_all_nodes/0 does, rather than
%% raising (#387).
-type unresolved_migration() :: {term(), rabbit_types:vhost(), boolean()}.
-type earlier_migration_work() :: #{
    nodes := [node()], shovels := [{rabbit_types:vhost(), binary()}]
}.
-spec check_no_rollback_pending(boolean()) ->
    ok
    | {error, {rollback_pending | unsafe_failed | orphaned_in_progress, [unresolved_migration()]}}
    | {error, {earlier_migration_work, earlier_migration_work()}}
    | {error, {plugin_not_ready_on_nodes, [{node(), atom()}]}}.
check_no_rollback_pending(LockHeld) ->
    case rqm_checks_plugin:local_plugin_status() of
        ready ->
            check_no_unresolved_migration(LockHeld);
        Status ->
            {error, {plugin_not_ready_on_nodes, [{node(), Status}]}}
    end.

check_no_unresolved_migration(LockHeld) ->
    case rqm_db:get_rollback_pending_migrations() of
        [] ->
            check_no_unsafe_failed(LockHeld);
        Migrations ->
            {error, {rollback_pending, unresolved_migrations(Migrations)}}
    end.

%% A failed unsafe migration has no snapshots to restore, but may have left a
%% queue's messages split between its source and its temporary queue, so it
%% is refused the same way until it is marked rollback_skipped (#561).
check_no_unsafe_failed(LockHeld) ->
    case rqm_db:get_unresolved_unsafe_migrations() of
        [] ->
            check_no_orphaned_in_progress(LockHeld);
        Migrations ->
            {error, {unsafe_failed, unresolved_migrations(Migrations)}}
    end.

%% For callers that do not hold the migration lock, such as /check.
-spec check_no_rollback_pending() ->
    ok
    | {error, {rollback_pending | unsafe_failed | orphaned_in_progress, [unresolved_migration()]}}
    | {error, {earlier_migration_work, earlier_migration_work()}}
    | {error, {plugin_not_ready_on_nodes, [{node(), atom()}]}}.
check_no_rollback_pending() ->
    check_no_rollback_pending(false).

check_no_orphaned_in_progress(LockHeld) ->
    case rqm_db:get_in_progress_migrations() of
        [] ->
            check_no_earlier_migration_work(LockHeld);
        Migrations ->
            orphaned_in_progress(orphans_detectable(LockHeld), Migrations)
    end.

orphaned_in_progress(true, Migrations) ->
    {error, {orphaned_in_progress, unresolved_migrations(Migrations)}};
orphaned_in_progress(false, _Migrations) ->
    ok.

check_no_earlier_migration_work(LockHeld) ->
    case {nodes_with_migration_work(), migration_shovels()} of
        {[], []} ->
            ok;
        {Nodes, Shovels} ->
            earlier_migration_work(orphans_detectable(LockHeld), Nodes, Shovels)
    end.

earlier_migration_work(true, Nodes, Shovels) ->
    {error, {earlier_migration_work, #{nodes => Nodes, shovels => Shovels}}};
earlier_migration_work(false, _Nodes, _Shovels) ->
    ok.

%% A node that does not answer may have work, so it is listed too.
nodes_with_migration_work() ->
    Nodes = rabbit_nodes:list_running(),
    Results = erpc:multicall(Nodes, rqm_listener_guard, has_work, [], ?CHECK_CALL_TIMEOUT_MS),
    [Node || {Node, Result} <- lists:zip(Nodes, Results), Result =/= {ok, false}].

%% Shovel parameters with a migration shovel's name and definition, and
%% dynamic shovels with a migration shovel's name still running after their
%% parameter was deleted (#214). A shovel of the user's own named like one
%% does not count, as it moves no messages through a temporary queue.
migration_shovels() ->
    Stored = [
        {{VHost, Name}, Value}
     || Param <- rabbit_runtime_parameters:list_component(<<"shovel">>),
        {vhost, VHost} <- [lists:keyfind(vhost, 1, Param)],
        {name, Name} <- [lists:keyfind(name, 1, Param)],
        {value, Value} <- [lists:keyfind(value, 1, Param)]
    ],
    FromParameters = [Key || {{_, Name} = Key, Value} <- Stored, is_migration_shovel(Name, Value)],
    Running =
        case rqm_shovel:running_dynamic_shovels() of
            {ok, Shovels} -> Shovels;
            %% check_shovel_plugin/0 refuses the start.
            unknown -> []
        end,
    WithoutParameter = [
        Key
     || {_, Name} = Key <- Running,
        not lists:keymember(Key, 1, Stored),
        migration_shovel_queue(Name) =/= error
    ],
    lists:usort(FromParameters ++ WithoutParameter).

%% As rqm_phases:create_migration_shovel_name/2 names it, and moving from the queue
%% to its temporary queue (phase one) or back (phase two), as
%% rqm_shovel:build_definition/4 defines it.
is_migration_shovel(Name, Value) ->
    case migration_shovel_queue(Name) of
        {ok, Queue, phase_one} ->
            definition(<<"src-queue">>, Value) =:= Queue andalso
                is_temp_name(definition(<<"dest-queue">>, Value), Queue);
        {ok, Queue, phase_two} ->
            is_temp_name(definition(<<"src-queue">>, Value), Queue) andalso
                definition(<<"dest-queue">>, Value) =:= Queue;
        error ->
            false
    end.

migration_shovel_queue(<<"migration_", Rest/binary>>) when byte_size(Rest) > 3 ->
    Size = byte_size(Rest) - 3,
    case Rest of
        <<Queue:Size/binary, "_p1">> -> {ok, Queue, phase_one};
        <<Queue:Size/binary, "_p2">> -> {ok, Queue, phase_two};
        _ -> error
    end;
migration_shovel_queue(_) ->
    error.

definition(Key, Value) when is_map(Value) ->
    maps:get(Key, Value, undefined);
definition(Key, Value) when is_list(Value) ->
    proplists:get_value(Key, Value);
definition(_Key, _Value) ->
    undefined.

%% As rqm_queue_naming:add_temp_prefix/2 names it: tmp_<timestamp>_<queue>.
is_temp_name(<<"tmp_", Rest/binary>>, Queue) ->
    case binary:split(Rest, <<"_">>) of
        [Timestamp, Queue] when Timestamp =/= <<>> ->
            lists:all(fun(C) -> C >= $0 andalso C =< $9 end, binary_to_list(Timestamp));
        _ ->
            false
    end;
is_temp_name(_, _Queue) ->
    false.

%% A migration is only known to have lost its coordinator when nothing runs
%% and every cluster node is up and connected: across a partition, or while a
%% node is down, the coordinator may be alive on the far side, holding a lock
%% this side cannot see. A start is refused then anyway, by
%% rqm_checks_cluster:check_cluster_partitions/0.
-spec orphans_detectable(boolean()) -> boolean().
orphans_detectable(LockHeld) ->
    (LockHeld orelse rqm_lock:status() =:= {ok, not_running}) andalso
        element(1, rqm_checks_cluster:check_cluster_partitions()) =:= ok.

unresolved_migrations(Migrations) ->
    [
        {Id, VHost, rqm_prep_snapshots:has_restorable_snapshots(Snapshots)}
     || #queue_migration{id = Id, vhost = VHost, snapshots = Snapshots} <- Migrations
    ].
