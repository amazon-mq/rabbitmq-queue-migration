%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% @doc Plugin initialisation state machine.
%%
%% Holds the plugin's init status across boot and exposes it via gen_server
%% calls for use by the HTTP layer (rqm_mgmt:service_available/2). The
%% state machine is:
%%
%%     initializing --(schema setup ok)--> ready
%%     initializing --(attempts exhausted)--> failed
%%
%% While `initializing` or `failed`, callers see `service_available/2`
%% return false and the plugin's HTTP routes return 503 with a JSON body
%% built from `status_detail/0`.
%%
%% Schema setup (rabbit_table:create + rabbit_table:wait) runs in
%% handle_info/2 so that init/1 returns immediately and never blocks the
%% supervisor. Each failed attempt schedules the next via send_after/3
%% (NOT the gen_server timeout mechanism, which is cancelled by any
%% incoming message and is therefore unreliable in the presence of
%% management-UI polling for status).
%%
%% Each attempt, once the tables are ready, also runs the one-time fix of
%% migrations left unfinished by an earlier plugin version
%% (rqm_db:fail_unfinished_from_earlier_version/0), before the plugin reports
%% `ready`, so no migration can start on this node until the fix has run on
%% the cluster. Later starts find its marker and change nothing. Its marker
%% table is created only while every cluster node is running and connected
%% (marker_table_creatable/0). A fix that
%% fails is retried like a failed schema setup, and the plugin stays
%% `initializing`, then `failed`; the broker keeps running either way.
%%
%% Recovery from `failed` is by `rabbitmq-plugins disable
%% rabbitmq_queue_migration` followed by `rabbitmq-plugins enable
%% rabbitmq_queue_migration`. There is no in-process retry endpoint.

-module(rqm_init_state).

-behaviour(gen_server).

-include("rqm.hrl").
-include_lib("kernel/include/logger.hrl").

%% Public API
-export([
    start_link/0,
    status/0,
    status_detail/0,
    start_failure_detail/0
]).

%% gen_server callbacks
-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-record(state, {
    status :: initializing | ready | failed,
    attempts = 0 :: non_neg_integer(),
    started_at :: integer(),
    failed_at :: undefined | integer(),
    last_error :: undefined | term()
}).

-define(ATTEMPT_MSG, attempt).

%%----------------------------------------------------------------------------
%% Public API
%%----------------------------------------------------------------------------

-spec start_link() -> {ok, pid()} | ignore | {error, term()}.
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% @doc Returns the current init state.
-spec status() -> initializing | ready | failed.
status() ->
    gen_server:call(?MODULE, status).

%% @doc Returns the current init state wrapped in `{ok, _}`. The payload
%% is `ready` when the plugin is ready, or `{not_ready, Map}` where `Map`
%% is a JSON-shaped map describing the `initializing` or `failed` state,
%% suitable for use as the body of a 503 response.
-spec status_detail() -> {ok, ready | {not_ready, map()}}.
status_detail() ->
    gen_server:call(?MODULE, status_detail).

%% @doc When the plugin failed to start at broker boot (rqm_app), this
%% server is not running. Returns the 503 body for that failure, a `failed`
%% state for a single start attempt, or `undefined` if no failure is
%% recorded. Does not call the server. The 503 body is sent before the
%% caller is authorised, so its error is a fixed text: the reason, which can
%% hold any internal term, is only in the broker log.
-spec start_failure_detail() -> undefined | map().
start_failure_detail() ->
    case persistent_term:get(?START_FAILURE_KEY, undefined) of
        #{started_at := StartedAt, failed_at := FailedAt} ->
            Detail = build_status_detail(#state{
                status = failed,
                attempts = 1,
                started_at = StartedAt,
                failed_at = FailedAt
            }),
            Detail#{
                max_attempts => 1,
                error =>
                    <<
                        "The plugin failed to start; the broker log has the reason, before an "
                        "'rqm: the plugin failed to start and is unavailable' entry"
                    >>
            };
        undefined ->
            undefined
    end.

%%----------------------------------------------------------------------------
%% gen_server callbacks
%%----------------------------------------------------------------------------

init([]) ->
    State = #state{
        status = initializing,
        attempts = 0,
        started_at = erlang:system_time(millisecond)
    },
    %% Kick off the first attempt asynchronously so init/1 returns
    %% immediately. The message is in our own mailbox before the
    %% gen_server starts processing, so it will be the first message
    %% handled.
    self() ! ?ATTEMPT_MSG,
    {ok, State}.

handle_call(status, _From, State = #state{status = S}) ->
    {reply, S, State};
handle_call(status_detail, _From, State = #state{status = ready}) ->
    {reply, {ok, ready}, State};
handle_call(status_detail, _From, State) ->
    {reply, {ok, {not_ready, build_status_detail(State)}}, State};
handle_call(_Request, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(?ATTEMPT_MSG, State = #state{status = initializing, attempts = N}) when
    N < ?INIT_RETRY_ATTEMPTS
->
    case setup() of
        ok ->
            ?LOG_INFO(
                "rqm: tables ready (attempt ~tp/~tp)",
                [N + 1, ?INIT_RETRY_ATTEMPTS]
            ),
            %% Before reporting ready, so that no migration starts meanwhile
            %% (#434).
            ok = rqm_prep_snapshots:recover_pending(),
            {noreply, State#state{status = ready}};
        {error, Reason} ->
            ?LOG_WARNING(
                "rqm: schema setup attempt ~tp/~tp failed: ~tp",
                [N + 1, ?INIT_RETRY_ATTEMPTS, Reason]
            ),
            schedule_next_attempt(),
            {noreply, State#state{
                attempts = N + 1,
                last_error = Reason
            }}
    end;
handle_info(?ATTEMPT_MSG, State = #state{status = initializing}) ->
    %% Attempts exhausted. Move to terminal `failed` state. Recovery
    %% requires plugin disable/enable.
    ?LOG_ERROR(
        "rqm: schema setup failed after ~tp attempts; plugin entering "
        "`failed` state. Last error: ~tp. To retry, run "
        "`rabbitmq-plugins disable rabbitmq_queue_migration` then "
        "`rabbitmq-plugins enable rabbitmq_queue_migration`.",
        [?INIT_RETRY_ATTEMPTS, State#state.last_error]
    ),
    {noreply, State#state{
        status = failed,
        failed_at = erlang:system_time(millisecond)
    }};
handle_info(?ATTEMPT_MSG, State) ->
    %% Stray attempt message after we have already reached a terminal
    %% state. Ignore.
    {noreply, State};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%%----------------------------------------------------------------------------
%% Internal
%%----------------------------------------------------------------------------

schedule_next_attempt() ->
    erlang:send_after(?INIT_RETRY_INTERVAL_MS, self(), ?ATTEMPT_MSG),
    ok.

setup() ->
    case marker_table_creatable() of
        ok ->
            schema_set_up(try_setup_schema());
        {error, _} = Error ->
            Error
    end.

schema_set_up(ok) ->
    fail_unfinished_from_earlier_version();
schema_set_up({error, _} = Error) ->
    Error.

%% The marker table is created only while every cluster node is running and
%% connected. Two sides of a partition that each created it would each give
%% it their own table cookie, and Mnesia could not merge them afterwards.
%% Until then the attempt fails and is retried like any other.
marker_table_creatable() ->
    case lists:member(queue_migration_meta, mnesia:system_info(tables)) of
        true ->
            ok;
        false ->
            cluster_whole(rqm_checks_cluster:check_cluster_partitions())
    end.

cluster_whole({ok, _RunningNodes}) ->
    ok;
cluster_whole({error, Reason}) ->
    {error, {marker_table_not_created, Reason}}.

fail_unfinished_from_earlier_version() ->
    Result =
        try
            rqm_db:fail_unfinished_from_earlier_version()
        catch
            _:Reason0 -> {error, Reason0}
        end,
    case Result of
        {ok, already_done} ->
            ok;
        {ok, {failed, []}} ->
            ?LOG_INFO("rqm: no migration was left unfinished by an earlier plugin version"),
            ok;
        {ok, {failed, Ids}} ->
            ?LOG_WARNING(
                "rqm: marked failed ~b migration(s) left unfinished by an earlier plugin "
                "version: ~ts",
                [length(Ids), lists:join(", ", [format_id(Id) || Id <- Ids])]
            ),
            ok;
        {error, Reason} ->
            {error, {earlier_version_fix_failed, Reason}}
    end.

format_id({_, _} = Id) ->
    rqm_util:format_migration_id(Id);
format_id(Id) ->
    rqm_util:term_text(Id).

%% The copy type this node holds the plugin's tables in, as RabbitMQ does for
%% its own tables (rabbit_table:ensure_local_copies/1): a disc copy on a disc
%% node, a RAM copy on a RAM node, which cannot hold a disc copy (#391). As in
%% rabbit_mnesia:node_type/0, a node is a disc node when no disc node is known.
local_copy_type(DiscNodes) ->
    case DiscNodes =:= [] orelse lists:member(node(), DiscNodes) of
        true -> disc_copies;
        false -> ram_copies
    end.

%% The copies a table is created with, if this node creates it. A table
%% created on a RAM node also gets a disc copy on every running disc node, so
%% that its records are never held in memory only, and none is created while
%% no disc node runs (a RAM node could not load the tables then anyway). A RAM node cannot hold a disc copy: naming one makes the
%% creation fail with bad_type on every node (#389).
creation_copies(disc_copies, _RunningDisc) ->
    [{disc_copies, [node()]}];
creation_copies(ram_copies, RunningDisc) ->
    ram_node_creation_copies(RunningDisc).

%% The marker table is created with a disc copy on every running disc node,
%% so that the one-time fix's marker is on every disc node from the start.
meta_creation_copies(disc_copies, RunningDisc) ->
    [{disc_copies, lists:usort([node() | RunningDisc])}];
meta_creation_copies(ram_copies, RunningDisc) ->
    ram_node_creation_copies(RunningDisc).

ram_node_creation_copies([]) ->
    error(no_running_disc_node);
ram_node_creation_copies(RunningDisc) ->
    [{disc_copies, RunningDisc}, {ram_copies, [node()]}].

try_setup_schema() ->
    try
        ?LOG_DEBUG("rqm: setting up schema"),
        DiscNodes = rabbit_mnesia:cluster_nodes(disc),
        RunningDisc = lists:usort([
            N
         || N <- rabbit_nodes:list_running(), lists:member(N, DiscNodes)
        ]),
        LocalCopyType = local_copy_type(DiscNodes),
        Tables = [
            {queue_migration,
                [
                    {record_name, queue_migration},
                    {attributes, record_info(fields, queue_migration)},
                    {type, set}
                ] ++ creation_copies(LocalCopyType, RunningDisc)},
            {queue_migration_status,
                [
                    {record_name, queue_migration_status},
                    {attributes, record_info(fields, queue_migration_status)},
                    {type, ordered_set}
                ] ++ creation_copies(LocalCopyType, RunningDisc)},
            %% A node that joins later adds its copy below.
            {queue_migration_meta,
                [
                    {record_name, queue_migration_meta},
                    {attributes, record_info(fields, queue_migration_meta)},
                    {type, set}
                ] ++ meta_creation_copies(LocalCopyType, RunningDisc)}
        ],
        lists:foreach(
            fun({Table, Def}) ->
                ok = rabbit_table:create(Table, Def),
                %% rabbit_table:create/2 is a no-op on any node other than
                %% the one that first created the table (already_exists ->
                %% ok), so the copies in Def are only placed by the node
                %% that creates the table. Each node must add its own local
                %% replica so the tables are present on all cluster members.
                ok = rabbit_table:ensure_table_copy(Table, node(), LocalCopyType)
            end,
            Tables
        ),
        TableNames = [queue_migration, queue_migration_status, queue_migration_meta],
        ok = rabbit_table:wait(TableNames)
    catch
        _:Reason ->
            {error, Reason}
    end.

build_status_detail(#state{
    status = S,
    attempts = A,
    started_at = Started,
    failed_at = Failed,
    last_error = Err
}) ->
    Base = #{
        status => atom_to_binary(S),
        version => rqm_util:plugin_version(),
        attempts => A,
        max_attempts => ?INIT_RETRY_ATTEMPTS,
        started_at => format_ts(Started)
    },
    Base1 =
        case Failed of
            undefined -> Base;
            _ -> Base#{failed_at => format_ts(Failed)}
        end,
    %% rqm_mgmt:service_available/2 sends this body before the caller is
    %% authorised, so it points to the broker log, which has the setup
    %% error, rather than carrying the error itself (#388).
    case S =:= failed andalso Err =/= undefined of
        true -> Base1#{error => setup_failed_error()};
        false -> Base1
    end.

format_ts(Millis) when is_integer(Millis) ->
    rqm_util:to_unicode(
        calendar:system_time_to_rfc3339(
            Millis,
            [{unit, millisecond}, {offset, "Z"}]
        )
    ).

setup_failed_error() ->
    rqm_util:unicode_format(
        "Table setup failed; the broker log has the last error, in an "
        "'rqm: schema setup failed after ~b attempts' entry",
        [?INIT_RETRY_ATTEMPTS]
    ).
