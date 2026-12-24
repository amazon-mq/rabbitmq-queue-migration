%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% Migration and queue status records as the HTTP API's JSON.
-module(rqm_mgmt_json).

-include("rqm.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").

-export([
    migration_to_json/1,
    migration_to_json_detail/1,
    queue_status_to_json/1,
    json_text/1
]).

migration_to_json(#queue_migration{
    id = Id,
    vhost = VHost,
    started_at = StartedAt,
    completed_at = CompletedAt,
    total_queues = TotalQueues,
    completed_queues = CompletedQueues,
    skipped_queues = SkippedQueues,
    status = Status,
    skip_unsuitable_queues = SkipUnsuitableQueues,
    tolerance = Tolerance,
    error = Error
}) ->
    #{
        id => rqm_util:format_migration_id(Id),
        display_id => format_display_id(Id, VHost, StartedAt),
        vhost => json_text(VHost),
        started_at => format_timestamp(StartedAt),
        completed_at => format_timestamp(CompletedAt),
        total_queues => TotalQueues,
        completed_queues => CompletedQueues,
        skipped_queues => SkippedQueues,
        progress_percentage => calculate_progress_percentage(CompletedQueues, TotalQueues),
        status => Status,
        skip_unsuitable_queues => SkipUnsuitableQueues,
        tolerance => undefined_to_null(Tolerance),
        error => error_to_json(Error)
    }.

migration_to_json_detail(#queue_migration{
    id = Id,
    vhost = VHost,
    started_at = StartedAt,
    completed_at = CompletedAt,
    total_queues = TotalQueues,
    completed_queues = CompletedQueues,
    skipped_queues = SkippedQueues,
    status = Status,
    snapshots = Snapshots,
    skip_unsuitable_queues = SkipUnsuitableQueues,
    tolerance = Tolerance,
    error = Error
}) ->
    #{
        id => rqm_util:format_migration_id(Id),
        display_id => format_display_id(Id, VHost, StartedAt),
        vhost => json_text(VHost),
        started_at => format_timestamp(StartedAt),
        completed_at => format_timestamp(CompletedAt),
        total_queues => TotalQueues,
        completed_queues => CompletedQueues,
        skipped_queues => SkippedQueues,
        progress_percentage => calculate_progress_percentage(CompletedQueues, TotalQueues),
        status => Status,
        snapshots => format_snapshots(Snapshots),
        skip_unsuitable_queues => SkipUnsuitableQueues,
        tolerance => undefined_to_null(Tolerance),
        error => error_to_json(Error)
    }.

queue_status_to_json(#queue_migration_status{
    queue_resource = Resource,
    started_at = StartedAt,
    completed_at = CompletedAt,
    total_messages = TotalMsgs,
    migrated_messages = MigratedMsgs,
    status = Status,
    error = Error0
}) ->
    {Error, SkipReasons} = skip_reasons_json(Status, Error0),
    maps:merge(
        #{
            resource => format_resource(Resource),
            started_at => format_timestamp(StartedAt),
            completed_at => format_timestamp(CompletedAt),
            total_messages => TotalMsgs,
            migrated_messages => MigratedMsgs,
            progress_percentage => calculate_progress_percentage(MigratedMsgs, TotalMsgs),
            status => Status,
            error => error_to_json(Error)
        },
        SkipReasons
    ).

%% A skipped status holds a list of reasons, or a single reason in records
%% written by earlier versions. `error` keeps one reason for existing clients.
skip_reasons_json(skipped, [First | _] = Reasons) ->
    {First, #{skip_reasons => [error_to_json(R) || R <- Reasons]}};
skip_reasons_json(skipped, Reason) ->
    {Reason, #{skip_reasons => [error_to_json(Reason)]}};
skip_reasons_json(_Status, Error) ->
    {Error, #{}}.

format_display_id(Id, VHost, _StartedAt) ->
    json_text(rqm_util:format_display_id(Id, VHost)).

format_resource(#resource{virtual_host = VHost, name = Name}) ->
    #{
        vhost => json_text(VHost),
        name => json_text(Name)
    }.

format_timestamp(undefined) ->
    null;
format_timestamp(Timestamp) ->
    {{Year, Month, Day}, {Hour, Minute, Second}} = calendar:now_to_datetime(Timestamp),
    list_to_binary(
        io_lib:format(
            "~4..0w-~2..0w-~2..0w ~2..0w:~2..0w:~2..0w",
            [Year, Month, Day, Hour, Minute, Second]
        )
    ).

undefined_to_null(undefined) ->
    null;
undefined_to_null(Error) ->
    Error.

error_to_json(Error) when is_binary(Error) ->
    json_text(Error);
error_to_json(Error) ->
    undefined_to_null(Error).

%% rabbit_json cannot encode a binary that is not valid UTF-8, and one such
%% value fails the whole status response. A migration error stored by 1.x can
%% hold Latin-1 bytes, and a queue name need not be valid UTF-8, so take such
%% a binary as Latin-1. Valid UTF-8 is taken as written, which misreads the
%% rare Latin-1 byte sequence that happens to be valid UTF-8.
json_text(Bin) ->
    case rqm_util:is_valid_utf8(Bin) of
        true -> Bin;
        false -> unicode:characters_to_binary(Bin, latin1)
    end.

calculate_progress_percentage(_, 0) ->
    0;
calculate_progress_percentage(Completed, Total) ->
    trunc((Completed / Total) * 100).

format_snapshots(undefined) ->
    [];
format_snapshots([]) ->
    [];
format_snapshots(Snapshots) ->
    [format_snapshot(Snapshot) || Snapshot <- Snapshots].

%% A snapshot kept after a preparation that never reached queue work (#298).
format_snapshot({Node, SnapshotId, VolumeId, InstanceId, preparation}) ->
    Snapshot = format_snapshot({Node, SnapshotId, VolumeId, InstanceId}),
    Snapshot#{kept_after_preparation => true};
format_snapshot({Node, SnapshotId, VolumeId, InstanceId}) ->
    #{
        node => Node,
        snapshot_id => SnapshotId,
        volume_id => VolumeId,
        instance_id => InstanceId
    };
%% Records written by 1.0.0 and 1.0.1 have no instance ID.
format_snapshot({Node, SnapshotId, VolumeId}) ->
    format_snapshot({Node, SnapshotId, VolumeId, null}).
