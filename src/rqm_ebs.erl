%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% @doc AWS EBS module
%% This module provides higher-level AWS operations like EBS snapshots.
%% @end

-module(rqm_ebs).

-include("rqm.hrl").

-include_lib("kernel/include/logger.hrl").

-export([
    instance_volumes/0,
    checked_instance_volumes/0,
    checked_instance_volumes/1,
    checked_get/3,
    create_volume_snapshot/1,
    create_volume_snapshot/2,
    delete_volume_snapshot/1,
    delete_volume_snapshot/2,
    error_code/1
]).

-ifdef(TEST).
-export([
    build_snapshot_body/4,
    parse_volume/1
]).
-endif.

%% As rabbitmq_aws:api_get_request/2 makes them.
-define(DELETE_ATTEMPTS, 5).
-define(DELETE_RETRY_WAIT_MS, 500).
-define(DESCRIBE_ATTEMPTS, 5).
-define(DESCRIBE_RETRY_WAIT_MS, 500).
%% Each attempt can wait on several instance metadata requests; three keep
%% the lookup inside the dry run's 30-second erpc timeout.
-define(CREDENTIALS_ATTEMPTS, 3).
%% rabbitmq_aws's HTTP timeout, DEFAULT_HTTP_TIMEOUT, with a margin.
-define(EC2_REQUEST_MS, 3000).
%% rabbitmq_aws:api_get_request/2 at its slowest: loading credentials (three
%% instance metadata requests), then MAX_RETRIES requests with
%% LINEAR_BACK_OFF_MILLIS between them, each up to DEFAULT_HTTP_TIMEOUT.
-define(API_GET_REQUEST_MS, 21000).

-type attachment_info() :: [{device, string()} | {state, string()}].
-type volume_info() :: [
    {volume_id, string()}
    | {size, string()}
    | {volume_type, string()}
    | {state, string()}
    | {attachment, attachment_info()}
    | {tags, [{string(), string()}]}
].
-type volumes_list() :: [volume_info()].

-type snapshot_options() :: #{
    description => string() | binary(),
    tags => [{string(), string()}],
    dry_run => boolean()
}.

-type delete_options() :: #{
    dry_run => boolean()
}.

-type snapshot_metadata() :: #{
    snapshot_id => string(),
    volume_id => string(),
    state => string(),
    start_time => string(),
    progress => string(),
    description => string()
}.

-spec instance_volumes() ->
    {'ok', {string(), volumes_list()}} | {'error', term()}.
%% @doc Return the EBS volumes attached to the current instance from the EC2 API.
%% @end
instance_volumes() ->
    instance_volumes(fun(Path) -> rabbitmq_aws:api_get_request("ec2", Path) end).

-spec checked_instance_volumes() ->
    {'ok', {string(), volumes_list()}} | {'error', term()}.
%% @doc Like instance_volumes/0, but returning EC2's error as
%% `{ec2_error, ErrorData}', and an UnauthorizedOperation without retrying it.
%% rabbitmq_aws:api_get_request/2 retries an EC2 error response and then
%% returns only "AWS service is unavailable", so a refusal could not be told
%% from an outage. Returns `{error, credentials}' when no AWS credentials can
%% be loaded.
%% @end
checked_instance_volumes() ->
    checked_instance_volumes(infinity).

-spec checked_instance_volumes(integer() | infinity) ->
    {'ok', {string(), volumes_list()}} | {'error', term()}.
%% @doc As checked_instance_volumes/0, but with no retry started that could
%% not end before Deadline, in erlang:monotonic_time(millisecond).
%% @end
checked_instance_volumes(Deadline) ->
    instance_volumes(fun(Path) -> checked_get("DescribeVolumes", Path, Deadline) end).

-spec checked_get(string(), string(), integer() | infinity) -> {ok, term()} | {error, term()}.
%% @doc An EC2 GET of Path, for Action, retried as
%% rabbitmq_aws:api_get_request/2 retries it, but returning EC2's error as
%% `{ec2_error, ErrorData}': an UnauthorizedOperation at once, and any other
%% failure once the attempts run out, or once a retry could not end before
%% Deadline (#326).
%% @end
checked_get(Action, Path, Deadline) ->
    checked_get(Action, Path, ?DESCRIBE_ATTEMPTS, Deadline).

instance_volumes(Get) ->
    case rabbitmq_aws_config:instance_id() of
        {ok, InstanceId} -> instance_volumes(Get, InstanceId);
        {error, _} = Error -> Error
    end.

instance_volumes(Get, InstanceId) ->
    Path =
        "/?Action=DescribeVolumes&Filter.1.Name=attachment.instance-id&Filter.1.Value.1=" ++
            InstanceId ++ ?EC2_VERSION_PARAM,
    case Get(Path) of
        {ok, Response} -> instance_volumes_result(InstanceId, parse_volumes_response(Response));
        {error, _} = Error -> Error
    end.

instance_volumes_result(InstanceId, {ok, Volumes}) ->
    {ok, {InstanceId, Volumes}};
instance_volumes_result(_InstanceId, {error, _} = Error) ->
    Error.

-spec create_volume_snapshot(string()) -> {ok, string(), snapshot_metadata()} | {error, term()}.
%% @doc Create a snapshot of the specified EBS volume with default options.
%% @end
create_volume_snapshot(VolumeId) ->
    create_volume_snapshot(VolumeId, #{}).

-spec create_volume_snapshot(string(), snapshot_options()) ->
    {ok, string(), snapshot_metadata()} | {error, term()}.
%% @doc Create a snapshot of the specified EBS volume with custom options.
%% @end
create_volume_snapshot(VolumeId, Options) ->
    Description = maps:get(description, Options, "RabbitMQ automated snapshot"),
    Tags = maps:get(tags, Options, []),
    DryRun = maps:get(dry_run, Options, false),

    Body = build_snapshot_body(VolumeId, Description, Tags, DryRun),
    Headers = [{"content-type", "application/x-www-form-urlencoded"}],
    case rabbitmq_aws:post("ec2", "/", Body, Headers) of
        {ok, {_Headers, Response}} ->
            parse_snapshot_response(Response);
        {error, Message, {_Headers, Response}} ->
            parse_snapshot_error(Message, Response);
        %% httpc failed before any response: a timeout, a refused connection, DNS.
        {error, Reason, undefined} ->
            {error, {request_failed, Reason}};
        {error, _} = Error ->
            Error
    end.

-spec delete_volume_snapshot(string()) -> {ok, string()} | {error, term()}.
%% @doc Delete the specified EBS snapshot with default options.
%% @end
delete_volume_snapshot(SnapshotId) ->
    delete_volume_snapshot(SnapshotId, #{}).

-spec delete_volume_snapshot(string(), delete_options()) -> {ok, string()} | {error, term()}.
%% @doc Delete the specified EBS snapshot with custom options.
%% @end
delete_volume_snapshot(SnapshotId, Options) ->
    DryRun = maps:get(dry_run, Options, false),

    Path = build_delete_path(SnapshotId, DryRun),
    delete_snapshot_request(SnapshotId, Path, ?DELETE_ATTEMPTS).

-spec error_code(term()) -> {ok, string()} | error.
%% @doc Extract the first error's code from a parsed EC2 error `Response'.
%% @end
error_code(ErrorData) when is_list(ErrorData) ->
    case proplists:get_value("Errors", ErrorData) of
        [{"Error", ErrorProps} | _] when is_list(ErrorProps) ->
            {ok, proplists:get_value("Code", ErrorProps, "")};
        _ ->
            error
    end;
error_code(_) ->
    error.

%%----------------------------------------------------------------------------------------------------
%% private functions
%%----------------------------------------------------------------------------------------------------

-spec parse_volumes_response(term()) -> {'ok', volumes_list()} | {'error', 'parse_error'}.
%% @doc Parse the DescribeVolumes XML response into a list of volume information.
%% @end
parse_volumes_response([{"DescribeVolumesResponse", VolumeData}]) ->
    parse_volume_set(proplists:get_value("volumeSet", VolumeData, []));
parse_volumes_response(_) ->
    {error, parse_error}.

-spec parse_volume_set(term()) -> {'ok', volumes_list()} | {'error', 'parse_error'}.
parse_volume_set(VolumeSet) when is_list(VolumeSet) ->
    {ok, lists:map(fun parse_volume/1, VolumeSet)};
parse_volume_set(_) ->
    {error, parse_error}.

-spec parse_volume(term()) -> volume_info().
%% @doc Parse individual volume data from XML response.
%% @end
parse_volume({"item", VolumeProps}) ->
    VolumeId = proplists:get_value("volumeId", VolumeProps, ""),
    Size = proplists:get_value("size", VolumeProps, ""),
    VolumeType = proplists:get_value("volumeType", VolumeProps, ""),
    State = proplists:get_value("status", VolumeProps, ""),

    [
        {volume_id, VolumeId},
        {size, Size},
        {volume_type, VolumeType},
        {state, State},
        {attachment, parse_attachment_set(proplists:get_value("attachmentSet", VolumeProps, []))},
        {tags, parse_tag_set(proplists:get_value("tagSet", VolumeProps, []))}
    ];
parse_volume(_) ->
    [].

-spec parse_attachment_set(term()) -> attachment_info().
parse_attachment_set([{"item", AttachProps}]) ->
    [
        {device, proplists:get_value("device", AttachProps, "")},
        {state, proplists:get_value("status", AttachProps, "")}
    ];
parse_attachment_set(_) ->
    [].

-spec parse_tag_set(term()) -> [{string(), string()}].
parse_tag_set(TagSet) when is_list(TagSet) ->
    [
        {proplists:get_value("key", TagProps, ""), proplists:get_value("value", TagProps, "")}
     || {"item", TagProps} <- TagSet
    ];
parse_tag_set(_) ->
    [].

-spec build_snapshot_body(string(), string() | binary(), [{string(), string()}], boolean()) ->
    string().
build_snapshot_body(VolumeId, Description, Tags, DryRun) ->
    DescStr = unicode:characters_to_list(Description),
    BaseBody =
        "Action=CreateSnapshot&VolumeId=" ++ VolumeId ++
            "&Description=" ++ uri_string:quote(DescStr) ++
            build_tag_specification(Tags) ++
            ?EC2_VERSION_PARAM,
    case DryRun of
        true -> BaseBody ++ "&DryRun=true";
        false -> BaseBody
    end.

-spec build_tag_specification([{string(), string()}]) -> string().
build_tag_specification([]) ->
    "";
build_tag_specification(Tags) ->
    "&TagSpecification.1.ResourceType=snapshot" ++
        lists:append([build_tag_param(N, Key, Value) || {N, {Key, Value}} <- lists:enumerate(Tags)]).

-spec build_tag_param(pos_integer(), string(), string()) -> string().
build_tag_param(N, Key, Value) ->
    Prefix = "&TagSpecification.1.Tag." ++ integer_to_list(N),
    Prefix ++ ".Key=" ++ uri_string:quote(unicode:characters_to_list(Key)) ++
        Prefix ++ ".Value=" ++ uri_string:quote(unicode:characters_to_list(Value)).

-spec build_delete_path(string(), boolean()) -> string().
build_delete_path(SnapshotId, DryRun) ->
    BasePath =
        "/?Action=DeleteSnapshot&SnapshotId=" ++ SnapshotId ++
            ?EC2_VERSION_PARAM,
    case DryRun of
        true -> BasePath ++ "&DryRun=true";
        false -> BasePath
    end.

-spec parse_snapshot_response(term()) -> {ok, string(), snapshot_metadata()} | {error, term()}.
parse_snapshot_response([{"CreateSnapshotResponse", SnapshotData}]) ->
    SnapshotId = proplists:get_value("snapshotId", SnapshotData, ""),
    Metadata = #{
        snapshot_id => SnapshotId,
        volume_id => proplists:get_value("volumeId", SnapshotData, ""),
        state => proplists:get_value("status", SnapshotData, ""),
        start_time => proplists:get_value("startTime", SnapshotData, ""),
        progress => proplists:get_value("progress", SnapshotData, ""),
        description => proplists:get_value("description", SnapshotData, "")
    },
    {ok, SnapshotId, Metadata};
parse_snapshot_response(_Response) ->
    {error, {unexpected_response, "CreateSnapshot response not recognized"}}.

%% `Response' is the decoded EC2 error, or the raw body when it could not be
%% decoded, as for a 200 whose body is not XML.
-spec parse_snapshot_error(term(), term()) -> {error, term()}.
parse_snapshot_error(_Message, [{"Response", ErrorData}]) ->
    {error, {snapshot_creation_failed, ErrorData}};
parse_snapshot_error(Message, _Response) ->
    {error, {unexpected_response, Message}}.

-spec parse_delete_response(term(), string()) -> {ok, string()} | {error, term()}.
parse_delete_response([{"DeleteSnapshotResponse", _ResponseData}], SnapshotId) ->
    {ok, SnapshotId};
parse_delete_response(Response, SnapshotId) ->
    ?LOG_WARNING("rqm: DeleteSnapshot for ~ts returned an unexpected response: ~tp", [
        SnapshotId, Response
    ]),
    {error, {unexpected_response, "DeleteSnapshot response not recognized"}}.

%% rabbitmq_aws:api_get_request/2 retries an EC2 error response and then
%% returns only "AWS service is unavailable", so the error code is lost. This
%% retries the same way, but keeps the code: InvalidSnapshot.InUse returns at
%% once, and InvalidSnapshot.NotFound is returned if it is still the answer
%% when the attempts run out, since EC2 can report a new snapshot as missing
%% for a short time.
-spec delete_snapshot_request(string(), string(), pos_integer()) ->
    {ok, string()} | {error, term()}.
delete_snapshot_request(SnapshotId, Path, Attempts) ->
    case ec2_get(SnapshotId, Path) of
        {ok, {_Headers, Response}} ->
            parse_delete_response(Response, SnapshotId);
        {error, {credentials, _}} ->
            {error, credentials};
        {error, Message, Response} ->
            Failure = {SnapshotId, Path, Message, Response},
            delete_failed(categorize_delete_error(SnapshotId, Response), Attempts, Failure)
    end.

%% A failed DeleteSnapshot, by its category from categorize_delete_error/2.
-spec delete_failed({error, term()} | retry, pos_integer(), {string(), string(), term(), term()}) ->
    {ok, string()} | {error, term()}.
delete_failed({error, {in_use, _}} = Error, _Attempts, _Failure) ->
    Error;
delete_failed({error, {not_found, _}} = Error, 1, _Failure) ->
    Error;
delete_failed(retry, 1, {SnapshotId, _Path, Message, Response}) ->
    ?LOG_ERROR("rqm: DeleteSnapshot for ~ts failed after ~b attempts: ~tp ~tp", [
        SnapshotId, ?DELETE_ATTEMPTS, Message, Response
    ]),
    {error, "AWS service is unavailable"};
delete_failed({error, {not_found, _}}, Attempts, Failure) ->
    retry_delete(Attempts, Failure);
delete_failed(retry, Attempts, Failure) ->
    retry_delete(Attempts, Failure).

retry_delete(Attempts, {SnapshotId, Path, Message, Response}) ->
    ?LOG_WARNING(
        "rqm: DeleteSnapshot for ~ts failed, ~b attempt(s) left: ~tp ~tp", [
            SnapshotId, Attempts - 1, Message, Response
        ]
    ),
    timer:sleep(?DELETE_RETRY_WAIT_MS),
    delete_snapshot_request(SnapshotId, Path, Attempts - 1).

%% rabbitmq_aws:get/2 does not refresh missing or expired credentials. Only
%% rabbitmq_aws:api_get_request/2 does, in the calling process;
%% rabbitmq_aws:refresh_credentials/0 would load them inside the rabbitmq_aws
%% server, which cannot then reach IMDS. So refresh them with a read-only
%% request that succeeds whether or not the snapshot exists, then try again.
-spec ec2_get(string(), string()) -> term().
ec2_get(SnapshotId, Path) ->
    case rabbitmq_aws:get("ec2", Path) of
        {error, {credentials, _}} -> refresh_and_get(SnapshotId, Path);
        Result -> Result
    end.

refresh_and_get(SnapshotId, Path) ->
    RefreshPath =
        "/?Action=DescribeSnapshots&Filter.1.Name=snapshot-id&Filter.1.Value.1=" ++
            SnapshotId ++ ?EC2_VERSION_PARAM,
    case rabbitmq_aws:api_get_request("ec2", RefreshPath) of
        {error, credentials} -> {error, {credentials, refresh_failed}};
        {ok, _} -> rabbitmq_aws:get("ec2", Path);
        {error, _} -> rabbitmq_aws:get("ec2", Path)
    end.

-spec checked_get(string(), string(), pos_integer(), integer() | infinity) ->
    {ok, term()} | {error, term()}.
checked_get(Action, Path, Attempts, Deadline) ->
    case ends_in_time(Deadline, ?EC2_REQUEST_MS) of
        true -> checked_get_in_time(Action, Path, Attempts, Deadline);
        false -> {error, {deadline_reached, Action}}
    end.

checked_get_in_time(Action, Path, Attempts, Deadline) ->
    case rabbitmq_aws:get("ec2", Path) of
        {error, {credentials, _}} ->
            checked_get_loading_credentials(Action, Path, ?CREDENTIALS_ATTEMPTS, Deadline);
        Result ->
            checked_get_answer(checked_get_result(Result), Action, Path, Attempts, Deadline)
    end.

%% EC2 refuses an UnauthorizedOperation for good, so it is not retried.
checked_get_answer({ok, _} = Ok, _Action, _Path, _Attempts, _Deadline) ->
    Ok;
checked_get_answer({error, {ec2_error, ErrorData}} = Error, Action, Path, Attempts, Deadline) ->
    case error_code(ErrorData) of
        {ok, "UnauthorizedOperation"} -> Error;
        _ -> retry_checked_get(Error, Action, Path, Attempts, Deadline)
    end;
checked_get_answer({error, _} = Error, Action, Path, Attempts, Deadline) ->
    retry_checked_get(Error, Action, Path, Attempts, Deadline).

retry_checked_get(Error, _Action, _Path, 1, _Deadline) ->
    Error;
retry_checked_get(Error, Action, Path, Attempts, Deadline) ->
    case retry_ends_in_time(Deadline) of
        true ->
            ?LOG_WARNING("rqm: ~s failed, ~b attempt(s) left: ~tp", [Action, Attempts - 1, Error]),
            timer:sleep(?DESCRIBE_RETRY_WAIT_MS),
            checked_get(Action, Path, Attempts - 1, Deadline);
        false ->
            Error
    end.

%% A retry waits, then sends a request that can take up to rabbitmq_aws's own
%% HTTP timeout.
retry_ends_in_time(Deadline) ->
    ends_in_time(Deadline, ?DESCRIBE_RETRY_WAIT_MS + ?EC2_REQUEST_MS).

%% Whether something that takes up to Ms, started now, ends before Deadline.
ends_in_time(infinity, _Ms) ->
    true;
ends_in_time(Deadline, Ms) ->
    erlang:monotonic_time(millisecond) + Ms < Deadline.

%% get/2 cannot sign a request on a node where nothing has loaded credentials
%% yet, or once they have expired. api_get_request/2 loads them in this
%% process (rabbitmq_aws:refresh_credentials/0 would load them inside the
%% rabbitmq_aws server, which cannot then reach IMDS) and sends the request
%% with its own retries, so its answer is used as it is, except that it ends
%% an EC2 error as "AWS service is unavailable": then ask once more, with the
%% credentials now loaded, for EC2's error. When no credentials can be
%% loaded, try again, as the instance metadata service may not have answered.
%% Neither api_get_request/2 nor the request after it starts unless it can
%% end before Deadline.
checked_get_loading_credentials(Action, Path, Attempts, Deadline) ->
    case ends_in_time(Deadline, ?API_GET_REQUEST_MS) of
        true -> checked_get_loading_credentials_in_time(Action, Path, Attempts, Deadline);
        false -> {error, {deadline_reached, Action}}
    end.

checked_get_loading_credentials_in_time(Action, Path, Attempts, Deadline) ->
    case rabbitmq_aws:api_get_request("ec2", Path) of
        {ok, Response} ->
            {ok, Response};
        {error, credentials} = Error when Attempts > 1 ->
            retry_loading_credentials(Error, Action, Path, Attempts, Deadline);
        {error, credentials} = Error ->
            Error;
        {error, _} ->
            checked_get_with_credentials(Action, Path, Deadline)
    end.

retry_loading_credentials(Error, Action, Path, Attempts, Deadline) ->
    case ends_in_time(Deadline, ?DESCRIBE_RETRY_WAIT_MS + ?API_GET_REQUEST_MS) of
        true ->
            ?LOG_WARNING("rqm: no AWS credentials for ~s, ~b attempt(s) left", [
                Action, Attempts - 1
            ]),
            timer:sleep(?DESCRIBE_RETRY_WAIT_MS),
            checked_get_loading_credentials(Action, Path, Attempts - 1, Deadline);
        false ->
            Error
    end.

%% Ask once more, with the credentials api_get_request/2 loaded, for EC2's
%% error.
checked_get_with_credentials(Action, Path, Deadline) ->
    case ends_in_time(Deadline, ?EC2_REQUEST_MS) of
        true -> checked_get_result(rabbitmq_aws:get("ec2", Path));
        false -> {error, {deadline_reached, Action}}
    end.

checked_get_result({ok, {_Headers, Response}}) ->
    {ok, Response};
checked_get_result({error, {credentials, _}}) ->
    {error, credentials};
checked_get_result({error, _Message, {_Headers, [{"Response", ErrorData}]}}) ->
    {error, {ec2_error, ErrorData}};
checked_get_result({error, Message, {_Headers, _Response}}) ->
    {error, {unexpected_response, Message}};
checked_get_result({error, Reason, undefined}) ->
    {error, {request_failed, Reason}}.

-spec categorize_delete_error(string(), term()) -> {error, term()} | retry.
categorize_delete_error(SnapshotId, {_Headers, [{"Response", ErrorData}]}) ->
    case error_code(ErrorData) of
        {ok, "InvalidSnapshot.NotFound"} ->
            Msg = io_lib:format("Snapshot '~tp' not found", [SnapshotId]),
            {error, {not_found, Msg}};
        {ok, "InvalidSnapshot.InUse"} ->
            Msg = io_lib:format("Snapshot '~tp' is currently in use", [SnapshotId]),
            {error, {in_use, Msg}};
        _ ->
            retry
    end;
categorize_delete_error(_SnapshotId, _Response) ->
    retry.
