%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% Migration errors: the text stored in a failed migration's record, and the
%% migration id as the engine's log lines show it.
-module(rqm_migration_error).

-include("rqm.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").

-export([
    format_migration_id/1,
    format_migration_error/2,
    count_errors_and_aborted/1
]).

%% Helper function to format migration ID for logging
%% Extracts timestamp from {Timestamp, Node} tuple and formats as string
format_migration_id({Timestamp, _Node}) ->
    integer_to_list(Timestamp).

%% Format error for storage in migration record
format_migration_error(_Class, {migration_failed_rollback_pending, {errors, Errors}}) ->
    {ErrorCount, AbortedCount} = count_errors_and_aborted(Errors),
    FirstError = format_first_error(Errors),
    rqm_util:unicode_format("Migration failed: ~p error(s), ~p aborted. Rollback pending.~ts", [
        ErrorCount, AbortedCount, FirstError
    ]);
format_migration_error(_Class, {migration_failed_no_rollback, {errors, Errors}}) ->
    {ErrorCount, AbortedCount} = count_errors_and_aborted(Errors),
    FirstError = format_first_error(Errors),
    rqm_util:unicode_format("Migration failed: ~p error(s), ~p aborted. No rollback needed.~ts", [
        ErrorCount, AbortedCount, FirstError
    ]);
format_migration_error(_Class, {queues_over_quorum_length_limit, Over, Unknown}) ->
    rqm_checks_format:format_over_quorum_length_limit_error(Over, Unknown);
format_migration_error(_Class, {preparation_failed, Reason}) when is_binary(Reason) ->
    <<"Preparation failed: ", Reason/binary>>;
format_migration_error(_Class, {preparation_failed, Reason}) ->
    rqm_util:unicode_format("Preparation failed: ~tp", [Reason]);
format_migration_error(
    _Class,
    {error,
        {migration_preparation, {snapshot_failed, _Volume, {snapshot_creation_failed, Details}}}}
) ->
    %% The AWS message is logged when the snapshot fails but not stored here:
    %% for UnauthorizedOperation it can name the instance role, and this text
    %% is shown to every management user who can see migration status.
    case rqm_ebs:error_code(Details) of
        {ok, Code} ->
            rqm_util:unicode_format("Snapshot creation failed: ~ts~ts", [
                Code, snapshot_error_hint(Code)
            ]);
        error ->
            <<"Snapshot creation failed">>
    end;
format_migration_error(_Class, {node_lost, Node, {dispatch_failed, _, {Class, Reason}}}) ->
    %% The node is still running: the dispatch of its queues failed.
    rqm_util:unicode_format(
        "The migration's dispatch on node ~ts failed (~ts:~tp). Queues already migrating "
        "on other nodes may still finish: check every queue before starting again",
        [Node, Class, Reason]
    );
format_migration_error(_Class, {node_lost, Node, _Reason}) ->
    rqm_util:unicode_format(
        "Node ~ts was lost during the migration. Queues already migrating on other "
        "nodes may still finish: check every queue before starting again",
        [Node]
    );
format_migration_error(Class, Ex) ->
    rqm_util:unicode_format("~tp: ~tp", [Class, Ex]).

%% EC2 returns UnauthorizedOperation for any refused permission, including the
%% CreateTags check on a tagged CreateSnapshot, which 1.x roles do not allow.
snapshot_error_hint("UnauthorizedOperation") ->
    " (the plugin's AWS credentials, normally the EC2 instance role, lack a required "
    "permission; "
    ?MISSING_CREATE_TAGS_HINT
    ")";
snapshot_error_hint(_) ->
    "".

%% Helper function to count errors and aborted results
count_errors_and_aborted(Errors) ->
    ErrorCount = length([E || E <- Errors, element(1, E) =:= error]),
    AbortedCount = length([A || A <- Errors, element(1, A) =:= aborted]),
    {ErrorCount, AbortedCount}.

%% Helper function to format the first error for display
format_first_error(Errors) ->
    case [E || E <- Errors, element(1, E) =:= error] of
        [] ->
            "";
        [{error, Resource, {_Class, Reason, _Stack}} | _] ->
            QueueName =
                case Resource of
                    #resource{name = Name} -> Name;
                    _ -> <<"unknown">>
                end,
            ReasonStr = format_error_reason(Reason),
            io_lib:format(" First error: ~ts - ~ts", [QueueName, ReasonStr]);
        [{error, Resource, Reason} | _] ->
            QueueName =
                case Resource of
                    #resource{name = Name} -> Name;
                    _ -> <<"unknown">>
                end,
            ReasonStr = format_error_reason(Reason),
            io_lib:format(" First error: ~ts - ~ts", [QueueName, ReasonStr])
    end.

format_error_reason({message_count_mismatch, Expected, Actual, Diff}) ->
    io_lib:format("message count mismatch (expected: ~p, actual: ~p, diff: ~p)", [
        Expected, Actual, Diff
    ]);
%% A reason already recorded as text, as a timed-out queue's is (#260).
format_error_reason(Reason) when is_binary(Reason) ->
    Reason;
format_error_reason(Reason) ->
    io_lib:format("~tp", [Reason]).
