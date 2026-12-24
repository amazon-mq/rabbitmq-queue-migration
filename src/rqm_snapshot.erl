%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

-module(rqm_snapshot).

-include("rqm.hrl").

-include_lib("kernel/include/logger.hrl").
-include_lib("kernel/include/file.hrl").

-export([
    create_snapshot/1,
    cleanup_snapshot/1,
    check_no_snapshots_in_progress/0,
    check_snapshot_permitted/0
]).

-export_type([data_volume_not_found/0]).

-ifdef(TEST).
-export([snapshot_tags/1, create_snapshot/2]).
-endif.

%% Why a node's data volume was not found, and the device it was looked for at.
-type data_volume_not_found() :: #{reason := term(), ebs_volume_device := string()}.

-define(PURPOSE_TAG_KEY, "rabbitmq-queue-migration:purpose").
-define(PURPOSE_TAG_VALUE, "pre-migration").
%% EC2 rejects a request that would give a resource more than 50 tags.
-define(MAX_SNAPSHOT_TAGS, 50).
%% Inside the 30 seconds rqm_checks:check_snapshot_not_in_progress/0 waits for
%% each node (#326).
-define(SNAPSHOT_CHECK_BUDGET_MS, 25000).

%% @doc Create a snapshot using the configured snapshot mode
-spec create_snapshot(rabbit_types:vhost()) -> {ok, snapshot_state()} | {error, term()}.
create_snapshot(VHost) ->
    SnapshotMode = rqm_config:snapshot_mode(),
    create_snapshot(SnapshotMode, VHost).

%% @doc Create a tar-based fake snapshot
-spec create_snapshot(tar | ebs | none, rabbit_types:vhost()) ->
    {ok, snapshot_state()} | {error, term()}.
create_snapshot(tar, VHost) ->
    ?LOG_DEBUG("rqm: creating fake EBS snapshot (tar archive) for vhost ~ts on node ~tp", [
        VHost, node()
    ]),

    Timestamp = rqm_util:format_iso8601_utc(),
    SnapshotDir = rqm_util:unicode_format("/tmp/rabbitmq_migration_snapshots/~s/", [Timestamp]),
    ok = filelib:ensure_dir(SnapshotDir),

    % Create tar archive filename
    SnapshotFile = rqm_util:unicode_format("~s.tar.gz", [node()]),
    ArchiveFile = filename:join(SnapshotDir, SnapshotFile),

    % Get RabbitMQ data directory
    DataDir = rabbit:data_dir(),
    ?LOG_DEBUG("rqm: RabbitMQ data directory: ~ts", [DataDir]),

    % Create tar command
    TarCommand = io_lib:format("tar -czf ~s -C ~s . && echo -n 'SUCCESS'", [ArchiveFile, DataDir]),
    ?LOG_DEBUG("rqm: creating tar archive with command: ~s", [TarCommand]),
    case os:cmd(TarCommand) of
        "SUCCESS" ->
            % Check if archive was actually created
            case filelib:is_file(ArchiveFile) of
                true ->
                    {ok, FileInfo} = file:read_file_info(ArchiveFile),
                    ArchiveSize = FileInfo#file_info.size,
                    ?LOG_DEBUG("rqm: fake EBS snapshot created: ~ts (~w bytes)", [
                        ArchiveFile, ArchiveSize
                    ]),
                    {ok, {
                        rqm_util:to_unicode(ArchiveFile),
                        SnapshotDir,
                        rqm_util:to_unicode(rabbit_net:hostname())
                    }};
                false ->
                    ?LOG_ERROR("rqm: tar archive was not created: ~s", [ArchiveFile]),
                    {error, archive_not_created}
            end;
        ErrorOutput ->
            ?LOG_ERROR("rqm: tar command failed: ~s", [ErrorOutput]),
            %% Nothing records a failed snapshot, so remove what tar left
            %% behind (#214).
            _ = file:delete(ArchiveFile),
            _ = file:del_dir(SnapshotDir),
            {error, {tar_command_failed, ErrorOutput}}
    end;
%% @doc Create a real EBS snapshot
create_snapshot(ebs, VHost) ->
    ?LOG_DEBUG("rqm: creating real EBS snapshot for vhost ~ts on node ~tp", [VHost, node()]),
    case discover_data_volume() of
        {ok, InstanceId, Volume} ->
            create_ebs_snapshot(
                InstanceId,
                proplists:get_value(volume_id, Volume),
                proplists:get_value(tags, Volume, [])
            );
        {error, _} = Error ->
            ?LOG_ERROR("rqm: failed to find the EBS data volume: ~p", [Error]),
            Error
    end;
%% @doc Skip snapshot creation when mode is none
create_snapshot(none, _VHost) ->
    ?LOG_DEBUG("rqm: snapshot mode is none, skipping snapshot creation"),
    {ok, <<"none">>}.

%% @doc Check that this node's AWS credentials may create its migration snapshot:
%% find its data volume with DescribeVolumes, then send the same CreateSnapshot
%% request, tags included, with DryRun set. Fails when EC2 refuses either
%% request with UnauthorizedOperation, when no AWS credentials can be loaded,
%% and when no attached volume, or more than one, has the configured device
%% (see recurring_discovery_failure/1). Any other outcome, such as throttling
%% or a transport error that outlasts the retries, is logged and passes: it
%% says nothing about permissions, and the real snapshot reports it. An
%% exception is not caught here: the caller,
%% rqm_checks:check_snapshot_permitted_on_all_nodes/0, logs it with the
%% node's name and lets the node pass. Always ok outside ebs mode.
-spec check_snapshot_permitted() ->
    ok
    | {error, {snapshot_not_permitted, string()}}
    | {error, no_aws_credentials}
    | {error, {data_volume_not_found, data_volume_not_found()}}.
check_snapshot_permitted() ->
    check_snapshot_permitted(rqm_config:snapshot_mode()).

check_snapshot_permitted(ebs) ->
    dry_run_result(dry_run_snapshot());
check_snapshot_permitted(tar) ->
    ok;
check_snapshot_permitted(none) ->
    ok.

dry_run_snapshot() ->
    case discover_data_volume(fun rqm_ebs:checked_instance_volumes/0) of
        {ok, _InstanceId, Volume} ->
            VolumeId = proplists:get_value(volume_id, Volume),
            Options = snapshot_options(proplists:get_value(tags, Volume, [])),
            rqm_ebs:create_volume_snapshot(VolumeId, Options#{dry_run => true});
        {error, _} = Error ->
            Error
    end.

%% EC2 answers a DryRun it would have allowed with the DryRunOperation error.
dry_run_result({error, {snapshot_creation_failed, ErrorData}} = Result) ->
    case rqm_ebs:error_code(ErrorData) of
        {ok, "DryRunOperation"} ->
            ok;
        {ok, "UnauthorizedOperation" = Code} ->
            ?LOG_ERROR("rqm: snapshot dry run refused: ~p", [Result]),
            {error, {snapshot_not_permitted, Code}};
        _ ->
            skip_permission_check(Result)
    end;
%% A DescribeVolumes refusal would stop the real snapshot as surely as a
%% CreateSnapshot one (#134).
dry_run_result({error, {volume_discovery_failed, {ec2_error, ErrorData}}} = Result) ->
    case rqm_ebs:error_code(ErrorData) of
        {ok, "UnauthorizedOperation" = Code} ->
            ?LOG_ERROR("rqm: snapshot dry run refused: ~p", [Result]),
            {error, {snapshot_not_permitted, Code}};
        _ ->
            skip_permission_check(Result)
    end;
%% Without credentials the real snapshot cannot be signed either (#134).
%% rqm_ebs:checked_instance_volumes/0 has already tried more than once.
dry_run_result({error, {volume_discovery_failed, credentials}} = Result) ->
    ?LOG_ERROR("rqm: snapshot dry run has no AWS credentials: ~p", [Result]),
    {error, no_aws_credentials};
dry_run_result({error, {volume_discovery_failed, Reason}} = Result) ->
    case recurring_discovery_failure(Reason) of
        true ->
            ?LOG_ERROR("rqm: snapshot dry run cannot find this node's data volume: ~p", [Result]),
            {error,
                {data_volume_not_found, #{
                    reason => Reason, ebs_volume_device => rqm_config:ebs_volume_device()
                }}};
        false ->
            skip_permission_check(Result)
    end;
dry_run_result(Result) ->
    skip_permission_check(Result).

%% Volume discovery failures that the real snapshot would hit again, after
%% migration preparation has closed every client connection: EC2 listed the
%% instance's volumes, and none, or more than one, has the configured device.
%% Other failures may not recur and pass. An instance ID the instance
%% metadata service did not return (undefined) can be a timeout, and no
%% volumes at all can be a DescribeVolumes sent to the wrong region, which
%% rabbitmq_aws_config:region/0 falls back to when the instance metadata
%% service does not answer.
recurring_discovery_failure(no_rabbitmq_volumes_found) -> true;
recurring_discovery_failure({multiple_rabbitmq_volumes_found, _}) -> true;
recurring_discovery_failure(_) -> false.

skip_permission_check(Result) ->
    ?LOG_WARNING("rqm: snapshot permissions not checked, the dry run did not complete: ~p", [
        Result
    ]),
    ok.

%% @doc Check if there are any in-progress EBS snapshots for RabbitMQ volumes
%% Returns ok if no snapshots in progress, {error, {snapshot_in_progress, Details}} otherwise
-spec check_no_snapshots_in_progress() -> ok | {error, {snapshot_in_progress, term()}}.
check_no_snapshots_in_progress() ->
    SnapshotMode = rqm_config:snapshot_mode(),
    check_no_snapshots_in_progress(SnapshotMode).

%% @doc Check if there are any in-progress EBS snapshots for RabbitMQ volumes
%% Returns ok if no snapshots in progress, {error, {snapshot_in_progress, Details}} otherwise
-spec check_no_snapshots_in_progress(atom()) -> ok | {error, {snapshot_in_progress, term()}}.
check_no_snapshots_in_progress(tar) ->
    ?LOG_DEBUG("rqm: skipping snapshot check in tar mode"),
    ok;
check_no_snapshots_in_progress(none) ->
    ok;
check_no_snapshots_in_progress(ebs) ->
    check_ebs_snapshots_in_progress().

%% Finds the volume as the dry run does, so that a refused DescribeVolumes
%% is not retried on every node; the dry run then refuses the start. No retry
%% starts that could not end within SNAPSHOT_CHECK_BUDGET_MS, so that a check
%% the coordinator has stopped waiting for does not go on sending requests
%% ahead of the node's dry run (#326).
check_ebs_snapshots_in_progress() ->
    Deadline = erlang:monotonic_time(millisecond) + ?SNAPSHOT_CHECK_BUDGET_MS,
    case discover_data_volume(fun() -> rqm_ebs:checked_instance_volumes(Deadline) end) of
        {ok, _InstanceId, Volume} ->
            check_volume_snapshots_in_progress(proplists:get_value(volume_id, Volume), Deadline);
        {error, {volume_discovery_failed, _}} = Error ->
            ?LOG_WARNING("rqm: snapshot-in-progress check skipped, data volume not found: ~p", [
                Error
            ]),
            ok
    end.

check_volume_snapshots_in_progress(VolumeId, Deadline) ->
    case describe_snapshots(VolumeId, Deadline) of
        {ok, Snapshots} ->
            InProgress = lists:filter(fun is_snapshot_in_progress/1, Snapshots),
            case InProgress of
                [] ->
                    ok;
                [Snapshot | _] ->
                    SnapshotId = proplists:get_value(snapshot_id, Snapshot, "unknown"),
                    State = proplists:get_value(state, Snapshot, "unknown"),
                    {error,
                        {snapshot_in_progress, #{
                            volume_id => VolumeId,
                            snapshot_id => SnapshotId,
                            state => State
                        }}}
            end;
        {error, Reason} ->
            ?LOG_WARNING("rqm: failed to check snapshots for volume ~s: ~p", [VolumeId, Reason]),
            ok
    end.

%% A refused DescribeSnapshots is not retried, and its error keeps EC2's
%% code (#326).
describe_snapshots(VolumeId, Deadline) ->
    Path =
        "/?Action=DescribeSnapshots"
        "&Filter.1.Name=volume-id&Filter.1.Value.1=" ++ VolumeId ++
            ?EC2_VERSION_PARAM,
    case rqm_ebs:checked_get("DescribeSnapshots", Path, Deadline) of
        {ok, Response} -> parse_snapshots_response(Response);
        {error, Reason} -> {error, Reason}
    end.

parse_snapshots_response([{"DescribeSnapshotsResponse", Data}]) ->
    case proplists:get_value("snapshotSet", Data, []) of
        [] ->
            {ok, []};
        SnapshotSet when is_list(SnapshotSet) ->
            Snapshots = lists:map(fun parse_snapshot/1, SnapshotSet),
            {ok, Snapshots};
        _ ->
            {error, parse_error}
    end;
parse_snapshots_response(_) ->
    {error, parse_error}.

parse_snapshot({"item", Props}) ->
    [
        {snapshot_id, proplists:get_value("snapshotId", Props, "")},
        {volume_id, proplists:get_value("volumeId", Props, "")},
        {state, proplists:get_value("status", Props, "")},
        {progress, proplists:get_value("progress", Props, "")}
    ];
parse_snapshot(_) ->
    [].

is_snapshot_in_progress(Snapshot) ->
    State = proplists:get_value(state, Snapshot, ""),
    State =:= "pending".

%%----------------------------------------------------------------------------
%% Internal functions
%%----------------------------------------------------------------------------

%% @doc Find this node's EBS instance ID and RabbitMQ data volume
-spec discover_data_volume() ->
    {ok, string(), proplists:proplist()} | {error, {volume_discovery_failed, term()}}.
discover_data_volume() ->
    discover_data_volume(fun rqm_ebs:instance_volumes/0).

discover_data_volume(InstanceVolumes) ->
    {ok, Region} = rabbitmq_aws_config:region(),
    ok = rabbitmq_aws:set_region(Region),
    case InstanceVolumes() of
        {ok, {InstanceId, Volumes}} ->
            case find_rabbitmq_volume(Volumes) of
                {ok, Volume} ->
                    {ok, InstanceId, Volume};
                {error, Reason} ->
                    {error, {volume_discovery_failed, Reason}}
            end;
        {error, Reason} ->
            {error, {volume_discovery_failed, Reason}}
    end.

%% @doc Find the RabbitMQ data volume among the attached EBS volumes (expect exactly one)
-spec find_rabbitmq_volume(list()) -> {ok, proplists:proplist()} | {error, term()}.
find_rabbitmq_volume([]) ->
    {error, no_volumes_found};
find_rabbitmq_volume(Volumes) ->
    case [V || V <- Volumes, is_rmq_data_volume(V)] of
        [] ->
            {error, no_rabbitmq_volumes_found};
        [Volume] ->
            {ok, Volume};
        Multiple ->
            MultipleIds = [proplists:get_value(volume_id, V) || V <- Multiple],
            ?LOG_ERROR(
                "rqm: found multiple RabbitMQ volumes: ~p. Expected exactly one volume on device ~s",
                [MultipleIds, rqm_config:ebs_volume_device()]
            ),
            {error, {multiple_rabbitmq_volumes_found, MultipleIds}}
    end.

%% @doc Create EBS snapshot for single volume ID
-spec create_ebs_snapshot(
    InstanceId :: string(), VolumeId :: string(), VolumeTags :: [{string(), string()}]
) ->
    {ok, snapshot_state()} | {error, term()}.
create_ebs_snapshot(InstanceId, VolumeId, VolumeTags) ->
    case rqm_ebs:create_volume_snapshot(VolumeId, snapshot_options(VolumeTags)) of
        {ok, SnapshotId, _Metadata} ->
            {ok, {
                rqm_util:to_unicode(SnapshotId),
                rqm_util:to_unicode(VolumeId),
                rqm_util:to_unicode(InstanceId)
            }};
        {error, Reason} ->
            ?LOG_ERROR("rqm: failed to create snapshot for volume ~s: ~p", [VolumeId, Reason]),
            {error, {snapshot_failed, VolumeId, Reason}}
    end.

%% @doc The CreateSnapshot options, shared by the real request and its dry run
snapshot_options(VolumeTags) ->
    Timestamp = rqm_util:format_iso8601_utc(),
    Description = rqm_util:unicode_format("RabbitMQ migration snapshot ~s on ~s", [
        Timestamp, node()
    ]),
    #{description => Description, tags => snapshot_tags(VolumeTags)}.

%% @doc Build the snapshot tags: the data volume's own tags plus the purpose marker
-spec snapshot_tags([{string(), string()}]) -> [{string(), string()}].
snapshot_tags(VolumeTags) ->
    % Keys starting with "aws:" are reserved for AWS and cannot be set by a request.
    Copied = [
        Tag
     || {Key, _} = Tag <- VolumeTags,
        not lists:prefix("aws:", Key),
        Key =/= ?PURPOSE_TAG_KEY
    ],
    Kept = keep_within_limit(Copied, ?MAX_SNAPSHOT_TAGS - 1),
    case length(Copied) - length(Kept) of
        0 ->
            ok;
        Dropped ->
            ?LOG_WARNING("rqm: not copying ~b volume tag(s) to the snapshot: EC2 allows ~b tags", [
                Dropped, ?MAX_SNAPSHOT_TAGS
            ])
    end,
    Kept ++ [{?PURPOSE_TAG_KEY, ?PURPOSE_TAG_VALUE}].

%% Keep `Name' when tags must be dropped: it is the tag an IAM policy is most
%% likely to scope a cluster's snapshots by.
keep_within_limit(Tags, Limit) when length(Tags) =< Limit ->
    Tags;
keep_within_limit(Tags, Limit) ->
    {Name, Others} = lists:partition(fun({Key, _}) -> Key =:= "Name" end, Tags),
    Name ++ lists:sublist(Others, Limit - length(Name)).

%% @doc Clean up a snapshot based on the configured snapshot mode
-spec cleanup_snapshot(snapshot_id()) -> ok | {error, term()}.
cleanup_snapshot(SnapshotId) ->
    SnapshotMode = rqm_config:snapshot_mode(),
    cleanup_snapshot(SnapshotMode, SnapshotId).

%% @doc Clean up a tar-based snapshot
-spec cleanup_snapshot(tar | ebs | none, snapshot_id()) -> ok | {error, term()}.
cleanup_snapshot(tar, SnapshotId) when is_binary(SnapshotId) ->
    SnapshotPath = binary_to_list(SnapshotId),
    ?LOG_DEBUG("rqm: cleaning up tar snapshot: ~s", [SnapshotPath]),
    case file:delete(SnapshotPath) of
        ok ->
            ?LOG_DEBUG("rqm: successfully deleted tar snapshot: ~s", [SnapshotPath]),
            ok;
        {error, enoent} ->
            ?LOG_WARNING("rqm: tar snapshot file not found (already deleted?): ~s", [SnapshotPath]),
            % Consider this success
            ok;
        {error, Reason} ->
            ?LOG_ERROR("rqm: failed to delete tar snapshot ~s: ~p", [SnapshotPath, Reason]),
            {error, {file_delete_failed, Reason}}
    end;
%% @doc Clean up an EBS snapshot
cleanup_snapshot(ebs, SnapshotId) when is_binary(SnapshotId) ->
    SnapshotIdStr = binary_to_list(SnapshotId),
    ?LOG_DEBUG("rqm: cleaning up EBS snapshot: ~s", [SnapshotIdStr]),
    case rqm_ebs:delete_volume_snapshot(SnapshotIdStr) of
        {ok, _} ->
            ?LOG_DEBUG("rqm: successfully deleted EBS snapshot: ~s", [SnapshotIdStr]),
            ok;
        {error, {not_found, _}} ->
            ?LOG_WARNING("rqm: EBS snapshot not found (already deleted?): ~s", [SnapshotIdStr]),
            % Consider this success
            ok;
        {error, Reason} ->
            ?LOG_ERROR("rqm: failed to delete EBS snapshot ~s: ~p", [SnapshotIdStr, Reason]),
            {error, {ebs_delete_failed, Reason}}
    end;
%% @doc No cleanup needed when mode is none
cleanup_snapshot(none, _SnapshotId) ->
    ok;
%% @doc Fallback for invalid snapshot modes
cleanup_snapshot(InvalidMode, SnapshotId) ->
    ?LOG_WARNING("rqm: invalid snapshot mode ~p for cleanup, skipping snapshot ~p", [
        InvalidMode, SnapshotId
    ]),
    ok.

%% Helper function to check if volume is mounted to /dev/sdh
is_rmq_data_volume(VolumeInfo) ->
    Device = rqm_config:ebs_volume_device(),
    case proplists:get_value(attachment, VolumeInfo) of
        AttachmentInfo when is_list(AttachmentInfo) ->
            proplists:get_value(device, AttachmentInfo) =:= Device;
        _ ->
            false
    end.
