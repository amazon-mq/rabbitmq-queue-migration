%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

-module(rqm_mgmt).

-behaviour(rabbit_mgmt_extension).

-export([dispatcher/0, web_ui/0, to_json/2, migration_to_json_detail/1]).
-export([
    init/2,
    service_available/2,
    content_types_accepted/2,
    content_types_provided/2,
    allowed_methods/2,
    resource_exists/2,
    is_authorized/2,
    accept_content/2
]).

%% Exported for testing
-ifdef(TEST).
-export([
    parse_all_options/2,
    decode_body/1,
    maybe_parse_json_body/2,
    migration_to_json/1,
    queue_status_to_json/1,
    format_queue_checks/1,
    format_readiness/1,
    start_validated_migration/3,
    compatibility_check_scope/1,
    requires_admin/2,
    accept_status_update/3
]).
-endif.

-import(rabbit_misc, [pget/2]).

-include("rqm.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").
-include_lib("rabbitmq_management_agent/include/rabbit_mgmt_records.hrl").
-include_lib("kernel/include/logger.hrl").

dispatcher() ->
    [
        {"/queue-migration/check/:vhost", ?MODULE, [check]},
        {"/queue-migration/check-all-vhosts", ?MODULE, [check_all_vhosts]},
        {"/queue-migration/start", ?MODULE, [start]},
        {"/queue-migration/start/:vhost", ?MODULE, [start_vhost]},
        {"/queue-migration/status", ?MODULE, [status_list]},
        {"/queue-migration/status/:migration_id", ?MODULE, [status_detail]},
        {"/queue-migration/interrupt/:migration_id", ?MODULE, [interrupt]},
        {"/queue-migration/rollback-pending", ?MODULE, [rollback_pending]}
    ].

web_ui() -> [{javascript, <<"queue-migration.js">>}].

%%--------------------------------------------------------------------

init(Req, [EndpointType]) ->
    {cowboy_rest, rabbit_mgmt_headers:set_common_permission_headers(Req, ?MODULE),
        {EndpointType, #context{}}}.

%% @doc Gate every HTTP route on the plugin's init state. While the
%% plugin is `ready` (`rqm_init_state:status_detail/0` returns
%% `{ok, ready}`), callers see normal 2xx responses. Otherwise the
%% plugin returns 503 Service Unavailable with a JSON body identifying
%% the init state. This single callback covers all routes that
%% `dispatcher/0` registers.
service_available(ReqData, {EndpointType, Context}) ->
    case init_status_detail() of
        {ok, ready} ->
            {true, ReqData, {EndpointType, Context}};
        {ok, {not_ready, Detail}} when is_map(Detail) ->
            ReqData1 = cowboy_req:set_resp_header(
                <<"content-type">>, <<"application/json">>, ReqData
            ),
            ReqData2 = cowboy_req:set_resp_body(
                rabbit_json:encode(Detail), ReqData1
            ),
            {false, ReqData2, {EndpointType, Context}}
    end.

%% The init-state server answers from its state, but not while it is running
%% a schema setup attempt, which can outlast the call's timeout, nor while it
%% is not running, before the plugin has started it or after it stops. Report
%% that as unavailable rather than failing the request, or as failed when the
%% plugin failed to start at broker boot (#341).
init_status_detail() ->
    try
        rqm_init_state:status_detail()
    catch
        exit:{Reason, _} when
            Reason =:= timeout; Reason =:= noproc; Reason =:= shutdown; Reason =:= normal
        ->
            ?LOG_DEBUG("rqm: init state server did not answer (~tp); replying 503", [Reason]),
            case rqm_init_state:start_failure_detail() of
                undefined ->
                    {ok,
                        {not_ready, #{
                            status => <<"unavailable">>,
                            version => rqm_util:plugin_version(),
                            reason =>
                                <<"The plugin did not report its initialization state in time">>
                        }}};
                Detail ->
                    {ok, {not_ready, Detail}}
            end
    end.

content_types_accepted(ReqData, {EndpointType, Context}) ->
    {[{'*', accept_content}], ReqData, {EndpointType, Context}}.

content_types_provided(ReqData, {EndpointType, Context}) ->
    {[{<<"application/json">>, to_json}], ReqData, {EndpointType, Context}}.

%% With CORS enabled, the management plugin answers a preflight OPTIONS from
%% init/2, before cowboy_rest runs, by calling allowed_methods(undefined,
%% undefined) for the Access-Control-Allow-Methods header (#256). Answer with
%% every method any of the plugin's routes allows.
allowed_methods(undefined, undefined) ->
    Methods = lists:usort(
        lists:append([
            element(1, allowed_methods(undefined, {EndpointType, #context{}}))
         || {_Path, ?MODULE, [EndpointType]} <- dispatcher()
        ])
    ),
    {Methods, undefined, undefined};
allowed_methods(ReqData, {EndpointType, Context}) when
    EndpointType =:= check;
    EndpointType =:= check_all_vhosts
->
    {[<<"POST">>, <<"OPTIONS">>], ReqData, {EndpointType, Context}};
allowed_methods(ReqData, {EndpointType, Context}) when
    EndpointType =:= status_list;
    EndpointType =:= rollback_pending
->
    {[<<"GET">>, <<"HEAD">>, <<"OPTIONS">>], ReqData, {EndpointType, Context}};
allowed_methods(ReqData, {EndpointType, Context}) when
    EndpointType =:= start;
    EndpointType =:= start_vhost;
    EndpointType =:= interrupt
->
    {[<<"POST">>, <<"OPTIONS">>], ReqData, {EndpointType, Context}};
allowed_methods(ReqData, {status_detail, Context}) ->
    {[<<"GET">>, <<"HEAD">>, <<"POST">>, <<"OPTIONS">>], ReqData, {status_detail, Context}}.

resource_exists(ReqData, {status_detail, Context}) ->
    MigrationIdUrlEncoded = cowboy_req:binding(migration_id, ReqData),
    case rqm_util:parse_migration_id(MigrationIdUrlEncoded) of
        {ok, MigrationId} ->
            case rqm_db:queue_migration_exists(MigrationId) of
                true ->
                    State = {migration_id, MigrationId},
                    {true, ReqData, {status_detail, Context#context{impl = State}}};
                _ ->
                    {false, ReqData, {status_detail, Context}}
            end;
        error ->
            {false, ReqData, {status_detail, Context}}
    end;
resource_exists(ReqData, {EndpointType, Context}) ->
    {true, ReqData, {EndpointType, Context}}.

to_json(ReqData, {rollback_pending, Context}) ->
    case rqm_db:get_rollback_pending_migrations() of
        [Migration | _] = Pending ->
            %% The most recent one, and how many there are: every one of them
            %% blocks new migrations until it is marked.
            Json = rabbit_json:encode(
                (migration_to_json_detail(Migration))#{rollback_pending_count => length(Pending)}
            ),
            {Json, ReqData, {rollback_pending, Context}};
        [] ->
            ReqData2 = cowboy_req:reply(
                404,
                #{<<"content-type">> => <<"application/json">>},
                rabbit_json:encode(#{error => <<"No rollback pending migration found">>}),
                ReqData
            ),
            {stop, ReqData2, {rollback_pending, Context}}
    end;
to_json(ReqData, {status_list, Context}) ->
    {ok, Status} = rqm:status(),
    Migrations = rqm_db:get_all_migrations(),
    Detectable = orphans_detectable(Status, lists:any(fun rqm_db:is_unfinished/1, Migrations)),
    MigrationData = [
        begin
            MigrationJson = migration_to_json(M),
            MigrationJson#{orphaned => orphaned(M, Detectable)}
        end
     || M <- Migrations
    ],
    Json = rabbit_json:encode(#{
        status => Status,
        version => rqm_util:plugin_version(),
        migrations => MigrationData
    }),
    {Json, ReqData, {status_list, Context}};
to_json(ReqData, {status_detail, #context{impl = {migration_id, MigrationId}}} = Context) ->
    %% The status is read before the record, so that a migration ending in
    %% between is not shown orphaned (#294).
    {ok, Status} = rqm:status(),
    {ok, {Migration, QueueStatuses}} = rqm_db:get_queue_migration_status(MigrationId),
    Detectable = orphans_detectable(Status, rqm_db:is_unfinished(Migration)),
    Json = rabbit_json:encode(#{
        migration => begin
            Detail = migration_to_json_detail(Migration),
            Detail#{
                orphaned => orphaned(Migration, Detectable),
                failed_by_earlier_version_fix => failed_by_earlier_version_fix(Migration)
            }
        end,
        queues => [queue_status_to_json(Q) || Q <- QueueStatuses]
    }),
    {Json, ReqData, {status_detail, Context}}.

is_authorized(ReqData, {EndpointType, Context}) ->
    {Res, RD, C} =
        case requires_admin(EndpointType, cowboy_req:method(ReqData)) of
            true -> rabbit_mgmt_util:is_authorized_admin(ReqData, Context);
            false -> rabbit_mgmt_util:is_authorized_monitor(ReqData, Context)
        end,
    {Res, RD, {EndpointType, C}}.

%% Reading status and running the compatibility check, which changes nothing,
%% need the monitoring tag. Everything else, including any route or method
%% added later and not listed here, needs administrator.
%% The management plugin lets OPTIONS through without checking credentials;
%% this clause only keeps the policy complete.
requires_admin(_EndpointType, <<"OPTIONS">>) ->
    false;
requires_admin(EndpointType, <<"POST">>) when
    EndpointType =:= check; EndpointType =:= check_all_vhosts
->
    false;
requires_admin(EndpointType, Method) when
    (EndpointType =:= status_list orelse EndpointType =:= status_detail orelse
        EndpointType =:= rollback_pending) andalso
        (Method =:= <<"GET">> orelse Method =:= <<"HEAD">>)
->
    false;
requires_admin(_EndpointType, _Method) ->
    true.

bad_request(ErrorJson, ReqData, {EndpointType, Context}) ->
    ReqData2 = cowboy_req:set_resp_body(ErrorJson, ReqData),
    ReqData3 = cowboy_req:reply(400, #{<<"content-type">> => <<"application/json">>}, ReqData2),
    {stop, ReqData3, {EndpointType, Context}}.

accept_content(ReqData, Context) ->
    accept_content(get_and_validate_vhost(ReqData), ReqData, Context).

accept_content({false, _VHost}, ReqData, ContextArg) ->
    ErrorJson = rabbit_json:encode(#{
        error => bad_request,
        reason => <<"invalid virtual host argument">>
    }),
    bad_request(ErrorJson, ReqData, ContextArg);
accept_content({true, VHost}, ReqData, ContextArg) ->
    do_accept_content(VHost, ReqData, ContextArg).

do_accept_content(VHost, ReqData, {check, Context}) ->
    accept_compatibility_check(VHost, ReqData, {check, Context});
do_accept_content(_VHost, ReqData, {check_all_vhosts, Context}) ->
    do_accept_compatibility_check(all_vhosts, ReqData, {check_all_vhosts, Context});
do_accept_content(VHost, ReqData, {start, Context}) ->
    accept_migration_start(VHost, ReqData, {start, Context});
do_accept_content(VHost, ReqData, {start_vhost, Context}) ->
    accept_migration_start(VHost, ReqData, {start_vhost, Context});
do_accept_content(_VHost, ReqData, {status_detail, Context}) ->
    MigrationIdUrlEncoded = cowboy_req:binding(migration_id, ReqData),
    accept_status_update(MigrationIdUrlEncoded, ReqData, {status_detail, Context});
do_accept_content(_VHost, ReqData, {interrupt, Context}) ->
    MigrationIdUrlEncoded = cowboy_req:binding(migration_id, ReqData),
    accept_interrupt(MigrationIdUrlEncoded, ReqData, {interrupt, Context}).

accept_migration_start(VHost, ReqData, {EndpointType, Context} = ContextArg) ->
    % Parse request body for options
    case parse_migration_options(VHost, ReqData) of
        {ok, Opts0} ->
            start_validated_migration(Opts0, ReqData, {EndpointType, Context});
        {error, Reason} ->
            ErrorJson = rabbit_json:encode(#{error => bad_request, reason => Reason}),
            bad_request(ErrorJson, ReqData, ContextArg)
    end.

start_validated_migration(Opts0, ReqData, {EndpointType, Context}) ->
    % Validation runs once, before the reply; the migration then starts in the
    % background with the validated options (#123).
    case rqm:validate_and_start(Opts0) of
        {ok, MigrationId} ->
            Json = rabbit_json:encode(#{
                migration_id => rqm_util:format_migration_id(MigrationId),
                status => <<"started">>
            }),
            ReqData2 = cowboy_req:set_resp_body(Json, ReqData),
            {true, ReqData2, {EndpointType, Context}};
        {error, {unsuitable_queues, Details}} = Error ->
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => rqm_checks:format_validation_error(Error),
                problematic_queue_count => rqm_checks:unsuitable_queue_count(
                    maps:get(problematic_queues, Details, [])
                )
            }),
            bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, queue_leaders_imbalanced} ->
            Message =
                <<"Queue leaders are imbalanced. Re-balance queue leaders before migration.">>,
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => Message
            }),
            bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, {insufficient_disk_space, #{reason := Reason}}} = Error when
            Reason =:= disk_space_unknown; Reason =:= queue_size_unknown
        ->
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => rqm_checks:format_validation_error(Error)
            }),
            bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, {insufficient_disk_space, Details}} ->
            RequiredMB = maps:get(required_free_mb, Details, 0),
            AvailableMB = maps:get(available_for_migration_mb, Details, 0),
            Message = rqm_util:unicode_format(
                "Insufficient disk space for migration. Required: ~pMB, Available: ~pMB", [
                    RequiredMB, AvailableMB
                ]
            ),
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => Message,
                required_free_mb => RequiredMB,
                available_for_migration_mb => AvailableMB
            }),
            bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, {no_eligible_queues, Details}} = Error ->
            TotalQueues = maps:get(total, Details, 0),
            UnsuitableQueues = maps:get(unsuitable, Details, 0),
            Message = rqm_checks:format_validation_error(Error),
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => Message,
                total_queues => TotalQueues,
                unsuitable_queues => UnsuitableQueues
            }),
            bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, {no_matching_queues, #{specified := Specified}}} = Error ->
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => rqm_checks:format_validation_error(Error),
                queue_names => Specified
            }),
            bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error,
            {unsuitable_named_queues, #{
                specified := Specified, unsuitable := Count, not_found := NotFound
            }}} = Error ->
            Reason = rqm_checks:format_validation_error(Error),
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => Reason,
                queue_names => Specified,
                unsuitable_queues => Count,
                not_found => NotFound
            }),
            bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, {unsynchronized_queues, QueueNames}} ->
            Message = rqm_util:unicode_format(
                "~p queue(s) have mirrors that are not synchronized. Wait for them to "
                "synchronize, synchronize them with 'rabbitmqctl sync_queue', "
                "or start with skip_unsuitable_queues to skip them.",
                [length(QueueNames)]
            ),
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => Message,
                unsynchronized_queues => [json_text(Name) || Name <- QueueNames]
            }),
            bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, {rollback_pending, Pending}} = Error ->
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => rqm_checks:format_validation_error(Error),
                rollback_pending_migration_ids => [
                    rqm_util:format_migration_id(Id)
                 || {Id, _VHost, _HasSnapshots} <- Pending
                ]
            }),
            bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, {orphaned_in_progress, Orphaned}} = Error ->
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => rqm_checks:format_validation_error(Error),
                orphaned_migration_ids => [
                    rqm_util:format_migration_id(Id)
                 || {Id, _VHost, _HasSnapshots} <- Orphaned
                ]
            }),
            bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, {earlier_migration_work, #{nodes := Nodes, shovels := Shovels}}} = Error ->
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => rqm_checks:format_validation_error(Error),
                nodes_with_migration_work => Nodes,
                migration_shovels => [#{vhost => VHost, name => Name} || {VHost, Name} <- Shovels]
            }),
            bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, {too_many_queues, #{queue_count := QueueCount, max_queues := MaxQueues}}} = Error ->
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => rqm_checks:format_validation_error(Error),
                queue_count => QueueCount,
                max_queues => MaxQueues
            }),
            bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, _} = Error ->
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => rqm_checks:format_validation_error(Error)
            }),
            bad_request(ErrorJson, ReqData, {EndpointType, Context})
    end.

accept_status_update(MigrationIdUrlEncoded, ReqData, {EndpointType, Context}) ->
    case rqm_util:parse_migration_id(MigrationIdUrlEncoded) of
        {ok, MigrationId} ->
            {ok, Body, ReqData2} = cowboy_req:read_body(ReqData),
            case rabbit_json:try_decode(Body) of
                {ok, #{<<"status">> := StatusBin}} when
                    StatusBin =:= <<"rollback_completed">>; StatusBin =:= <<"rollback_skipped">>
                ->
                    To = binary_to_existing_atom(StatusBin),
                    case rqm:end_rollback(MigrationId, To) of
                        {ok, Change, Migration} ->
                            log_rollback_skipped(To, Change, Migration, Context),
                            Json = rabbit_json:encode(#{
                                updated => Change =:= changed,
                                migration_id => MigrationIdUrlEncoded,
                                status => StatusBin
                            }),
                            ReqData3 = cowboy_req:set_resp_body(Json, ReqData2),
                            {true, ReqData3, {EndpointType, Context}};
                        {error, not_found} ->
                            not_found_reply(ReqData2, {EndpointType, Context});
                        {error, {conflict, Status, Why}} ->
                            Reason = rollback_end_conflict_reason(To, Why, Status),
                            conflict_reply(
                                Reason,
                                MigrationIdUrlEncoded,
                                Status,
                                ReqData2,
                                {EndpointType, Context}
                            )
                    end;
                {error, _} ->
                    ErrorJson = rabbit_json:encode(#{error => <<"Invalid JSON">>}),
                    bad_request(ErrorJson, ReqData2, {EndpointType, Context});
                {ok, #{<<"status">> := _}} ->
                    ErrorJson = rabbit_json:encode(#{
                        error =>
                            <<"The only statuses that can be set are 'rollback_completed' and 'rollback_skipped'">>
                    }),
                    bad_request(ErrorJson, ReqData2, {EndpointType, Context});
                {ok, _} ->
                    ErrorJson = rabbit_json:encode(#{error => <<"Missing 'status' field">>}),
                    bad_request(ErrorJson, ReqData2, {EndpointType, Context})
            end;
        error ->
            not_found_reply(ReqData, {EndpointType, Context})
    end.

accept_interrupt(MigrationIdUrlEncoded, ReqData, {EndpointType, Context}) ->
    case rqm_util:parse_migration_id(MigrationIdUrlEncoded) of
        {ok, MigrationId} ->
            case rqm_db:transition_migration_status(MigrationId, [in_progress], interrupted) of
                {ok, _Change, _Migration} ->
                    Json = rabbit_json:encode(#{
                        interrupted => true,
                        migration_id => MigrationIdUrlEncoded
                    }),
                    ReqData2 = cowboy_req:set_resp_body(Json, ReqData),
                    {true, ReqData2, {EndpointType, Context}};
                {error, not_found} ->
                    not_found_reply(ReqData, {EndpointType, Context});
                {error, {conflict, Status}} ->
                    Reason = conflict_reason(Status, in_progress, "interrupted"),
                    conflict_reply(
                        Reason, MigrationIdUrlEncoded, Status, ReqData, {EndpointType, Context}
                    )
            end;
        error ->
            not_found_reply(ReqData, {EndpointType, Context})
    end.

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
    (format_snapshot({Node, SnapshotId, VolumeId, InstanceId}))#{kept_after_preparation => true};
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

parse_migration_options(VHost, ReqData) ->
    maybe_parse_json_body(#{vhost => VHost}, read_body(ReqData)).

%% Parse only the body options (no vhost), for the compatibility check endpoint
%% which receives the vhost separately. Uses the same parser as the start
%% endpoints so the two cannot diverge.
parse_options_from_body(ReqData) ->
    maybe_parse_json_body(#{}, read_body(ReqData)).

read_body(ReqData) ->
    HasBody = cowboy_req:has_body(ReqData),
    read_body(HasBody, ReqData).

read_body(false, _ReqData) ->
    empty;
read_body(true, ReqData) ->
    {ok, Body, _} = cowboy_req:read_body(ReqData),
    decode_body(Body).

%% An empty body means the defaults. Any other body must be a JSON object,
%% so a malformed request can't fall back to migrating the whole vhost.
decode_body(Body) ->
    case is_blank(Body) of
        true -> empty;
        false -> try_decode_json(rabbit_json:try_decode(Body))
    end.

%% Bytewise, so a body that isn't valid UTF-8 can't crash the handler.
is_blank(Body) ->
    <<<<C>> || <<C>> <= Body, not lists:member(C, " \t\r\n")>> =:= <<>>.

try_decode_json({ok, Json}) when is_map(Json) ->
    {ok, Json};
try_decode_json({ok, _}) ->
    {error, <<"Request body must be a JSON object">>};
try_decode_json({error, _}) ->
    {error, <<"Request body is not valid JSON">>}.

maybe_parse_json_body(Opts, {ok, Json}) ->
    parse_all_options(Opts, Json);
maybe_parse_json_body(Opts, empty) ->
    {ok, Opts};
maybe_parse_json_body(_Opts, {error, _} = Error) ->
    Error.

%% Validate and apply every option in turn, stopping at the first invalid
%% value. An absent option keeps its default; a present-but-invalid value is
%% rejected so misuse fails loudly rather than being silently ignored.
parse_all_options(Opts0, Json) ->
    case unknown_options(Json) of
        [] -> parse_known_options(Opts0, Json);
        Unknown -> {error, unknown_options_reason(Unknown)}
    end.

%% The options a request body may contain. "vhost" is accepted and ignored:
%% the vhost always comes from the URL path.
option_keys() ->
    [
        <<"skip_unsuitable_queues">>,
        <<"batch_size">>,
        <<"batch_order">>,
        <<"queue_names">>,
        <<"tolerance">>,
        <<"allow_message_ttl">>,
        <<"set_default_queue_type">>
    ].

unknown_options(Json) ->
    lists:sort(maps:keys(Json) -- [<<"vhost">> | option_keys()]).

unknown_options_reason(Unknown) ->
    iolist_to_binary([
        <<"Unknown option(s): ">>,
        lists:join(<<", ">>, Unknown),
        <<". Valid options: ">>,
        lists:join(<<", ">>, option_keys())
    ]).

parse_known_options(Opts0, Json) ->
    Parsers = [
        fun parse_skip_unsuitable_queues/2,
        fun parse_batch_size/2,
        fun parse_batch_order/2,
        fun parse_queue_names/2,
        fun parse_tolerance/2,
        fun parse_allow_message_ttl/2,
        fun parse_set_default_queue_type/2
    ],
    lists:foldl(
        fun
            (Parser, {ok, Opts}) -> Parser(Json, Opts);
            (_Parser, {error, _} = Error) -> Error
        end,
        {ok, Opts0},
        Parsers
    ).

parse_skip_unsuitable_queues(Json, Opts) ->
    case maps:get(<<"skip_unsuitable_queues">>, Json, false) of
        V when is_boolean(V) -> {ok, Opts#{skip_unsuitable_queues => V}};
        _ -> invalid_option(<<"skip_unsuitable_queues">>, <<"must be a boolean">>)
    end.

parse_batch_size(Json, Opts) ->
    case maps:get(<<"batch_size">>, Json, undefined) of
        undefined -> {ok, Opts};
        <<"all">> -> {ok, Opts#{batch_size => all}};
        0 -> {ok, Opts#{batch_size => all}};
        N when is_integer(N), N > 0 -> {ok, Opts#{batch_size => N}};
        _ -> invalid_option(<<"batch_size">>, <<"must be \"all\" or a non-negative integer">>)
    end.

parse_batch_order(Json, Opts) ->
    case maps:get(<<"batch_order">>, Json, undefined) of
        undefined ->
            {ok, Opts};
        <<"smallest_first">> ->
            {ok, Opts#{batch_order => smallest_first}};
        <<"largest_first">> ->
            {ok, Opts#{batch_order => largest_first}};
        _ ->
            invalid_option(<<"batch_order">>, <<"must be \"smallest_first\" or \"largest_first\"">>)
    end.

parse_queue_names(Json, Opts) ->
    case maps:get(<<"queue_names">>, Json, undefined) of
        undefined ->
            {ok, Opts};
        Names when is_list(Names) ->
            case lists:all(fun is_binary/1, Names) of
                true ->
                    QueueNames = [rqm_util:to_unicode(N) || N <- Names],
                    {ok, Opts#{queue_names => QueueNames}};
                false ->
                    invalid_option(<<"queue_names">>, <<"must be a list of strings">>)
            end;
        _ ->
            invalid_option(<<"queue_names">>, <<"must be a list of queue names">>)
    end.

parse_tolerance(Json, Opts) ->
    case maps:get(<<"tolerance">>, Json, undefined) of
        undefined -> {ok, Opts};
        V when is_number(V), V >= 0.0, V =< 100.0 -> {ok, Opts#{tolerance => float(V)}};
        _ -> invalid_option(<<"tolerance">>, <<"must be a number between 0.0 and 100.0">>)
    end.

parse_allow_message_ttl(Json, Opts) ->
    case maps:get(<<"allow_message_ttl">>, Json, false) of
        V when is_boolean(V) -> {ok, Opts#{allow_message_ttl => V}};
        _ -> invalid_option(<<"allow_message_ttl">>, <<"must be a boolean">>)
    end.

parse_set_default_queue_type(Json, Opts) ->
    case maps:get(<<"set_default_queue_type">>, Json, undefined) of
        undefined -> {ok, Opts};
        <<"quorum">> -> {ok, Opts#{set_default_queue_type => <<"quorum">>}};
        <<"classic">> -> {ok, Opts#{set_default_queue_type => <<"classic">>}};
        _ -> invalid_option(<<"set_default_queue_type">>, <<"must be \"quorum\" or \"classic\"">>)
    end.

invalid_option(Option, Detail) ->
    {error, <<"Invalid value for option '", Option/binary, "': ", Detail/binary>>}.

rollback_end_conflict_reason(To, running, _Status) ->
    rqm_util:unicode_format(
        "A migration is running. A migration can be marked ~ts only when no migration is running.",
        [To]
    );
rollback_end_conflict_reason(rollback_skipped, interrupt_finished, _Status) ->
    <<
        "The migration is interrupted, and its coordinator finished the interrupt, so it "
        "keeps that outcome. Only an interrupted migration left unfinished because its "
        "coordinator stopped can be marked rollback_skipped."
    >>;
rollback_end_conflict_reason(rollback_skipped, cluster_not_whole, Status) ->
    rqm_util:unicode_format(
        "The migration is ~ts, but not every cluster node is running and connected, so its "
        "coordinator may still be running. Wait until every node is up, then repeat the request.",
        [Status]
    );
rollback_end_conflict_reason(rollback_skipped, not_allowed, Status) ->
    rabbit_data_coercion:to_binary(
        io_lib:format(
            "The migration is ~ts. Only a migration that is rollback_pending, in_progress "
            "or interrupted, or one an earlier plugin version left unfinished and this "
            "version marked failed, can be marked rollback_skipped.",
            [Status]
        )
    );
rollback_end_conflict_reason(rollback_completed, _Why, Status) ->
    rabbit_data_coercion:to_binary(
        io_lib:format(
            "The migration is ~ts. Only a migration that is rollback_pending, or one "
            "left in_progress or interrupted by a snapshot restore, or one an earlier "
            "plugin version left unfinished and this version marked failed, can be "
            "marked rollback_completed.",
            [Status]
        )
    ).

%% Skipping a rollback cannot be undone safely once another migration has
%% run, so record who did it.
log_rollback_skipped(
    rollback_skipped, changed, #queue_migration{id = Id, snapshots = Snapshots}, Context
) ->
    ?LOG_INFO(
        "rqm: migration ~ts marked rollback_skipped by user '~ts'~ts",
        [
            rqm_util:format_migration_id(Id),
            acting_user(Context),
            skipped_snapshots_warning(rqm_util:has_restorable_snapshots(Snapshots))
        ]
    );
log_rollback_skipped(_To, _Change, _Migration, _Context) ->
    ok.

skipped_snapshots_warning(true) ->
    "; restoring from its snapshots would now undo any later migration";
skipped_snapshots_warning(false) ->
    "".

acting_user(#context{user = #user{username = Username}}) ->
    Username;
acting_user(_Context) ->
    <<"unknown">>.

%% A migration left unfinished while no migration runs, and every node is up,
%% lost its coordinator (#246).
%% Whether a migration left unfinished can be known to be orphaned, given the
%% system status already read. The cluster check, which can take seconds, is
%% made only when some migration is unfinished.
orphans_detectable(not_running, true) ->
    %% As orphans_detectable/1 with the lock held: the status says no
    %% migration runs.
    rqm_checks:orphans_detectable(true);
orphans_detectable(_Status, _AnyUnfinished) ->
    false.

orphaned(#queue_migration{} = Migration, Detectable) ->
    Detectable andalso rqm_db:is_unfinished(Migration).

%% A migration the one-time fix of records left by an earlier plugin version
%% marked failed (#365).
failed_by_earlier_version_fix(#queue_migration{id = Id, status = failed}) ->
    rqm_db:failed_by_earlier_version_fix(Id);
failed_by_earlier_version_fix(#queue_migration{}) ->
    false.

conflict_reason(Status, Required, Action) ->
    rabbit_data_coercion:to_binary(
        io_lib:format(
            "The migration is ~ts. Only a migration that is ~ts can be ~ts.",
            [Status, Required, Action]
        )
    ).

conflict_reply(Reason, MigrationIdUrlEncoded, Status, ReqData, State) ->
    ErrorJson = rabbit_json:encode(#{
        error => conflict,
        reason => Reason,
        migration_id => MigrationIdUrlEncoded,
        status => Status
    }),
    ReqData2 = cowboy_req:set_resp_body(ErrorJson, ReqData),
    ReqData3 = cowboy_req:reply(409, #{<<"content-type">> => <<"application/json">>}, ReqData2),
    {stop, ReqData3, State}.

not_found_reply(ReqData, State) ->
    ErrorJson = rabbit_json:encode(#{error => <<"Migration not found">>}),
    ReqData2 = cowboy_req:set_resp_body(ErrorJson, ReqData),
    ReqData3 = cowboy_req:reply(404, #{<<"content-type">> => <<"application/json">>}, ReqData2),
    {stop, ReqData3, State}.

%%--------------------------------------------------------------------
%% Compatibility check handlers
%%--------------------------------------------------------------------

%% /check/all checks every vhost, unless a vhost is named all: then it checks
%% that vhost, as /check/:vhost does for any other name. /check-all-vhosts
%% always checks every vhost.
accept_compatibility_check(VHost, ReqData, ContextArg) when is_binary(VHost) ->
    do_accept_compatibility_check(compatibility_check_scope(VHost), ReqData, ContextArg).

compatibility_check_scope(<<"all">> = VHost) ->
    case rabbit_vhost:exists(VHost) of
        true -> VHost;
        false -> all_vhosts
    end;
compatibility_check_scope(VHost) ->
    VHost.

do_accept_compatibility_check(VHost, ReqData, {EndpointType, Context} = ContextArg) ->
    % Parse the same options as the start endpoints so the compatibility check
    % passes or fails exactly as the actual migration would (for example,
    % allow_message_ttl must be honored identically).
    case parse_options_from_body(ReqData) of
        {ok, OptsMap} ->
            run_compatibility_check(VHost, OptsMap, ReqData, {EndpointType, Context});
        {error, Reason} ->
            ErrorJson = rabbit_json:encode(#{error => bad_request, reason => Reason}),
            bad_request(ErrorJson, ReqData, ContextArg)
    end.

run_compatibility_check(all_vhosts, OptsMap, ReqData, {EndpointType, Context}) ->
    AllVhosts = rabbit_vhost:list(),
    ClusterResults = rqm_checks:cluster_check_results(),
    Results = [
        format_readiness(rqm_compat_checker:check_migration_readiness(VH, OptsMap, ClusterResults))
     || VH <- AllVhosts
    ],
    Json = rabbit_json:encode(#{vhost => <<"all">>, vhost_results => Results}),
    {true, cowboy_req:set_resp_body(Json, ReqData), {EndpointType, Context}};
run_compatibility_check(VHost, OptsMap, ReqData, {EndpointType, Context}) ->
    Result = rqm_compat_checker:check_migration_readiness(VHost, OptsMap),
    Json = rabbit_json:encode(format_readiness(Result)),
    {true, cowboy_req:set_resp_body(Json, ReqData), {EndpointType, Context}}.

format_readiness(#{
    vhost := VHost,
    overall_ready := Ready,
    skip_unsuitable_queues := Skip,
    system_checks := SysChecks,
    queue_checks := QueueChecks
}) ->
    #{
        vhost => json_text(VHost),
        overall_ready => Ready,
        skip_unsuitable_queues => Skip,
        system_checks => format_system_checks(SysChecks),
        queue_checks => format_queue_checks(QueueChecks)
    }.

format_system_checks(#{all_passed := AllPassed, checks := Checks}) ->
    #{all_passed => AllPassed, checks => Checks}.

format_queue_checks(#{summary := Summary, results := []}) ->
    #{summary => Summary, results => []};
format_queue_checks(#{summary := Summary, results := Results}) ->
    Sorted = lists:sort(fun({A, _}, {B, _}) -> queue_sort_key(A) =< queue_sort_key(B) end, Results),
    #{summary => Summary, results => [format_queue_result(R) || R <- Sorted]}.

queue_sort_key(#resource{virtual_host = VHost, name = Name}) -> {VHost, Name}.

format_queue_result({#resource{name = Name, virtual_host = VHost}, {compatible, _}}) ->
    #{name => json_text(Name), vhost => json_text(VHost), compatible => true, issues => []};
format_queue_result({#resource{name = Name, virtual_host = VHost}, {unsuitable, Issues}}) ->
    #{
        name => json_text(Name),
        vhost => json_text(VHost),
        compatible => false,
        issues => [format_issue(I) || I <- Issues]
    }.

format_issue({exclusive, Reason}) ->
    #{type => <<"exclusive">>, reason => list_to_binary(Reason)};
format_issue({Type, Reason}) when is_atom(Type), is_list(Reason) ->
    #{type => atom_to_binary(Type, utf8), reason => list_to_binary(Reason)};
format_issue({unsupported_argument, ArgName, Reason}) ->
    #{type => <<"unsupported_argument">>, argument => ArgName, reason => list_to_binary(Reason)}.

get_and_validate_vhost(ReqData) ->
    VHost1 =
        case cowboy_req:binding(vhost, ReqData) of
            undefined ->
                <<"/">>;
            VHost0 when is_binary(VHost0) ->
                VHost0
        end,
    {rqm_util:is_valid_utf8(VHost1), VHost1}.
