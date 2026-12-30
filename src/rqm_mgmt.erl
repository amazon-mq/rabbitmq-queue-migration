%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

-module(rqm_mgmt).

-behaviour(rabbit_mgmt_extension).

-export([dispatcher/0, web_ui/0, to_json/2]).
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
    start_validated_migration/3,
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
            migration_exists(
                rqm_db:queue_migration_exists(MigrationId), MigrationId, ReqData, Context
            );
        error ->
            {false, ReqData, {status_detail, Context}}
    end;
resource_exists(ReqData, {EndpointType, Context}) ->
    {true, ReqData, {EndpointType, Context}}.

migration_exists(true, MigrationId, ReqData, Context) ->
    State = {migration_id, MigrationId},
    {true, ReqData, {status_detail, Context#context{impl = State}}};
migration_exists(false, _MigrationId, ReqData, Context) ->
    {false, ReqData, {status_detail, Context}}.

to_json(ReqData, {rollback_pending, Context}) ->
    case rqm_db:get_rollback_pending_migrations() of
        [Migration | _] = Pending ->
            %% The most recent one, and how many there are: every one of them
            %% blocks new migrations until it is marked.
            Detail0 = rqm_mgmt_json:migration_to_json_detail(Migration),
            Detail1 = Detail0#{rollback_pending_count => length(Pending)},
            Json = rabbit_json:encode(Detail1),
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
    {ok, Status} = rqm_lock:status(),
    Migrations = rqm_db:get_all_migrations(),
    Detectable = orphans_detectable(Status, lists:any(fun rqm_db:is_unfinished/1, Migrations)),
    MigrationData = [
        begin
            MigrationJson = rqm_mgmt_json:migration_to_json(M),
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
    {ok, Status} = rqm_lock:status(),
    {ok, {Migration, QueueStatuses}} = rqm_db:get_queue_migration_status(MigrationId),
    Detectable = orphans_detectable(Status, rqm_db:is_unfinished(Migration)),
    Json = rabbit_json:encode(#{
        migration => begin
            Detail = rqm_mgmt_json:migration_to_json_detail(Migration),
            Detail#{
                orphaned => orphaned(Migration, Detectable),
                failed_by_earlier_version_fix => failed_by_earlier_version_fix(Migration),
                unsafe_failed => unsafe_failed(Migration)
            }
        end,
        queues => [rqm_mgmt_json:queue_status_to_json(Q) || Q <- QueueStatuses]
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

accept_content(ReqData, Context) ->
    accept_content(get_and_validate_vhost(ReqData), ReqData, Context).

accept_content({false, _VHost}, ReqData, ContextArg) ->
    ErrorJson = rabbit_json:encode(#{
        error => bad_request,
        reason => <<"invalid virtual host argument">>
    }),
    rqm_mgmt_reply:bad_request(ErrorJson, ReqData, ContextArg);
accept_content({true, VHost}, ReqData, ContextArg) ->
    do_accept_content(VHost, ReqData, ContextArg).

do_accept_content(VHost, ReqData, {check, Context}) ->
    rqm_mgmt_check:accept_compatibility_check(VHost, ReqData, {check, Context});
do_accept_content(_VHost, ReqData, {check_all_vhosts, Context}) ->
    rqm_mgmt_check:do_accept_compatibility_check(all_vhosts, ReqData, {check_all_vhosts, Context});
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
    case rqm_mgmt_options:parse_migration_options(VHost, ReqData) of
        {ok, Opts0} ->
            start_validated_migration(Opts0, ReqData, {EndpointType, Context});
        {error, Reason} ->
            ErrorJson = rabbit_json:encode(#{error => bad_request, reason => Reason}),
            rqm_mgmt_reply:bad_request(ErrorJson, ReqData, ContextArg)
    end.

start_validated_migration(Opts0, ReqData, {EndpointType, Context}) ->
    % Validation runs once, before the reply; the migration then starts in the
    % background with the validated options (#123).
    case rqm_start:validate_and_start(Opts0) of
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
                reason => rqm_checks_format:format_validation_error(Error),
                problematic_queue_count => rqm_checks_format:unsuitable_queue_count(
                    maps:get(problematic_queues, Details, [])
                )
            }),
            rqm_mgmt_reply:bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, {queue_leaders_imbalanced, _}} = Error ->
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => rqm_checks_format:format_validation_error(Error)
            }),
            rqm_mgmt_reply:bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, {insufficient_disk_space, #{reason := Reason}}} = Error when
            Reason =:= disk_space_unknown; Reason =:= queue_size_unknown
        ->
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => rqm_checks_format:format_validation_error(Error)
            }),
            rqm_mgmt_reply:bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, {insufficient_disk_space, Details}} = Error ->
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => rqm_checks_format:format_validation_error(Error),
                required_free_mb => maps:get(required_free_mb, Details, 0),
                available_for_migration_mb => maps:get(available_for_migration_mb, Details, 0)
            }),
            rqm_mgmt_reply:bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, {no_eligible_queues, Details}} = Error ->
            TotalQueues = maps:get(total, Details, 0),
            UnsuitableQueues = maps:get(unsuitable, Details, 0),
            Message = rqm_checks_format:format_validation_error(Error),
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => Message,
                total_queues => TotalQueues,
                unsuitable_queues => UnsuitableQueues
            }),
            rqm_mgmt_reply:bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, {no_matching_queues, #{specified := Specified}}} = Error ->
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => rqm_checks_format:format_validation_error(Error),
                queue_names => Specified
            }),
            rqm_mgmt_reply:bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error,
            {unsuitable_named_queues, #{
                specified := Specified, unsuitable := Count, not_found := NotFound
            }}} = Error ->
            Reason = rqm_checks_format:format_validation_error(Error),
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => Reason,
                queue_names => Specified,
                unsuitable_queues => Count,
                not_found => NotFound
            }),
            rqm_mgmt_reply:bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, {unsynchronized_queues, QueueNames}} = Error ->
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => rqm_checks_format:format_validation_error(Error),
                unsynchronized_queues => [rqm_mgmt_json:json_text(Name) || Name <- QueueNames]
            }),
            rqm_mgmt_reply:bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, {Unresolved, Migrations}} = Error when
            Unresolved =:= rollback_pending;
            Unresolved =:= unsafe_failed;
            Unresolved =:= orphaned_in_progress
        ->
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => rqm_checks_format:format_validation_error(Error),
                unresolved_ids_key(Unresolved) => [
                    rqm_util:format_migration_id(Id)
                 || {Id, _VHost, _HasSnapshots} <- Migrations
                ]
            }),
            rqm_mgmt_reply:bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, {earlier_migration_work, #{nodes := Nodes, shovels := Shovels}}} = Error ->
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => rqm_checks_format:format_validation_error(Error),
                nodes_with_migration_work => Nodes,
                migration_shovels => [#{vhost => VHost, name => Name} || {VHost, Name} <- Shovels]
            }),
            rqm_mgmt_reply:bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, {too_many_queues, #{queue_count := QueueCount, max_queues := MaxQueues}}} = Error ->
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => rqm_checks_format:format_validation_error(Error),
                queue_count => QueueCount,
                max_queues => MaxQueues
            }),
            rqm_mgmt_reply:bad_request(ErrorJson, ReqData, {EndpointType, Context});
        {error, _} = Error ->
            ErrorJson = rabbit_json:encode(#{
                error => bad_request,
                reason => rqm_checks_format:format_validation_error(Error)
            }),
            rqm_mgmt_reply:bad_request(ErrorJson, ReqData, {EndpointType, Context})
    end.

accept_status_update(MigrationIdUrlEncoded, ReqData, {EndpointType, Context}) ->
    case rqm_util:parse_migration_id(MigrationIdUrlEncoded) of
        {ok, MigrationId} ->
            {ok, Body, ReqData2} = cowboy_req:read_body(ReqData),
            Request = {MigrationId, MigrationIdUrlEncoded},
            status_update(rabbit_json:try_decode(Body), Request, ReqData2, {EndpointType, Context});
        error ->
            rqm_mgmt_reply:not_found_reply(ReqData, {EndpointType, Context})
    end.

status_update(
    {ok, #{<<"status">> := StatusBin}}, {MigrationId, _} = Request, ReqData, HandlerState
) when
    StatusBin =:= <<"rollback_completed">>; StatusBin =:= <<"rollback_skipped">>
->
    To = binary_to_existing_atom(StatusBin),
    rollback_end_reply(
        rqm_rollback:end_rollback(MigrationId, To), To, StatusBin, Request, ReqData, HandlerState
    );
status_update({error, _}, _Request, ReqData, HandlerState) ->
    ErrorJson = rabbit_json:encode(#{error => <<"Invalid JSON">>}),
    rqm_mgmt_reply:bad_request(ErrorJson, ReqData, HandlerState);
status_update({ok, #{<<"status">> := _}}, _Request, ReqData, HandlerState) ->
    ErrorJson = rabbit_json:encode(#{
        error =>
            <<"The only statuses that can be set are 'rollback_completed' and 'rollback_skipped'">>
    }),
    rqm_mgmt_reply:bad_request(ErrorJson, ReqData, HandlerState);
status_update({ok, _}, _Request, ReqData, HandlerState) ->
    ErrorJson = rabbit_json:encode(#{error => <<"Missing 'status' field">>}),
    rqm_mgmt_reply:bad_request(ErrorJson, ReqData, HandlerState).

rollback_end_reply(
    {ok, Change, Migration},
    To,
    StatusBin,
    {_, MigrationIdUrlEncoded},
    ReqData,
    {_, Context} = HandlerState
) ->
    log_rollback_skipped(To, Change, Migration, Context),
    Json = rabbit_json:encode(#{
        updated => Change =:= changed,
        migration_id => MigrationIdUrlEncoded,
        status => StatusBin
    }),
    ReqData2 = cowboy_req:set_resp_body(Json, ReqData),
    {true, ReqData2, HandlerState};
rollback_end_reply({error, not_found}, _To, _StatusBin, _Request, ReqData, HandlerState) ->
    rqm_mgmt_reply:not_found_reply(ReqData, HandlerState);
rollback_end_reply(
    {error, {conflict, Status, Why}},
    To,
    _StatusBin,
    {_, MigrationIdUrlEncoded},
    ReqData,
    HandlerState
) ->
    Reason = rollback_end_conflict_reason(To, Why, Status),
    rqm_mgmt_reply:conflict_reply(Reason, MigrationIdUrlEncoded, Status, ReqData, HandlerState).

accept_interrupt(MigrationIdUrlEncoded, ReqData, {EndpointType, Context}) ->
    case rqm_util:parse_migration_id(MigrationIdUrlEncoded) of
        {ok, MigrationId} ->
            Result = rqm_db:transition_migration_status(MigrationId, [in_progress], interrupted),
            interrupt_reply(Result, MigrationIdUrlEncoded, ReqData, {EndpointType, Context});
        error ->
            rqm_mgmt_reply:not_found_reply(ReqData, {EndpointType, Context})
    end.

interrupt_reply({ok, _Change, _Migration}, MigrationIdUrlEncoded, ReqData, HandlerState) ->
    Json = rabbit_json:encode(#{
        interrupted => true,
        migration_id => MigrationIdUrlEncoded
    }),
    ReqData2 = cowboy_req:set_resp_body(Json, ReqData),
    {true, ReqData2, HandlerState};
interrupt_reply({error, not_found}, _MigrationIdUrlEncoded, ReqData, HandlerState) ->
    rqm_mgmt_reply:not_found_reply(ReqData, HandlerState);
interrupt_reply({error, {conflict, Status}}, MigrationIdUrlEncoded, ReqData, HandlerState) ->
    Reason = conflict_reason(Status, in_progress, "interrupted"),
    rqm_mgmt_reply:conflict_reply(Reason, MigrationIdUrlEncoded, Status, ReqData, HandlerState).

%% The key of the start's 400 that lists the unresolved migrations.
unresolved_ids_key(rollback_pending) -> rollback_pending_migration_ids;
unresolved_ids_key(unsafe_failed) -> unsafe_failed_migration_ids;
unresolved_ids_key(orphaned_in_progress) -> orphaned_migration_ids.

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
    rqm_util:unicode_format(
        "The migration is ~ts. Only a migration that is rollback_pending, in_progress "
        "or interrupted, a failed unsafe migration, or one an earlier plugin version left "
        "unfinished and this version marked failed, can be marked rollback_skipped.",
        [Status]
    );
rollback_end_conflict_reason(rollback_completed, unsafe, _Status) ->
    <<
        "The migration is unsafe: it took no snapshots, so it cannot have been rolled back. "
        "Mark it rollback_skipped instead."
    >>;
rollback_end_conflict_reason(rollback_completed, _Why, Status) ->
    rqm_util:unicode_format(
        "The migration is ~ts. Only a migration that is rollback_pending, or one "
        "left in_progress or interrupted by a snapshot restore, or one an earlier "
        "plugin version left unfinished and this version marked failed, can be "
        "marked rollback_completed.",
        [Status]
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
            skipped_snapshots_warning(rqm_prep_snapshots:has_restorable_snapshots(Snapshots))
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
    %% As rqm_checks_unresolved:orphans_detectable/1 with the lock held: the
    %% status says no migration runs.
    rqm_checks_unresolved:orphans_detectable(true);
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

%% A failed unsafe migration that refuses later starts until it is marked
%% rollback_skipped (#561).
unsafe_failed(#queue_migration{id = Id, status = failed}) ->
    rqm_db:is_unresolved_unsafe(Id);
unsafe_failed(#queue_migration{}) ->
    false.

conflict_reason(Status, Required, Action) ->
    rqm_util:unicode_format(
        "The migration is ~ts. Only a migration that is ~ts can be ~ts.",
        [Status, Required, Action]
    ).

get_and_validate_vhost(ReqData) ->
    VHost1 =
        case cowboy_req:binding(vhost, ReqData) of
            undefined ->
                <<"/">>;
            VHost0 when is_binary(VHost0) ->
                VHost0
        end,
    {rqm_util:is_valid_utf8(VHost1), VHost1}.
