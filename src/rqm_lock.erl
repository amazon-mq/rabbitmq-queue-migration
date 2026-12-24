%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% The global migration lock: whether a migration is running, and taking the
%% lock for a start.
-module(rqm_lock).

-include("rqm.hrl").

-export([
    status/0,
    migration_running/0,
    get_queue_migrate_lock/1
]).

%% The migration lock's requester id for status reads.
-define(STATUS_LOCK_ID, {?RQM_LOCK_RESOURCE, status}).

%% Answers from migration_running/0, so that every caller that asks whether
%% a migration is running gets the same answer (#366).
status() ->
    case migration_running() of
        false ->
            {ok, not_running};
        true ->
            {ok, in_progress}
    end.

%% Whether a migration is running, or a start is being checked, as a start
%% would find it: the lock is tried with the start's retries, so that a
%% moment's hold by rqm:start/1 does not count. Every probe uses the same
%% requester id, so probes that overlap share the lock rather than seeing
%% each other as a migration. A start's or a migration's hold still makes
%% them fail.
-spec migration_running() -> boolean().
migration_running() ->
    Id = ?STATUS_LOCK_ID,
    try
        not global:set_lock(Id, [node() | nodes()], ?START_LOCK_RETRIES)
    after
        global:del_lock(Id)
    end.

-spec get_queue_migrate_lock(list(node())) ->
    {true, {?RQM_LOCK_RESOURCE, reference()}} | false.
get_queue_migrate_lock(Nodes) when is_list(Nodes) ->
    %% A fresh id for each start, not this process: a failed preparation's
    %% cleanup can still hold the last start's lock under its id, and global
    %% would let a retry from the same process join it (#258).
    Id = {?RQM_LOCK_RESOURCE, make_ref()},
    %% Retried, as a validated start is, so that a status read or a check
    %% does not refuse it (#213).
    case global:set_lock(Id, Nodes, ?START_LOCK_RETRIES) of
        true ->
            {true, Id};
        false ->
            false
    end.
