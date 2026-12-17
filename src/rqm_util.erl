%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

-module(rqm_util).

-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").

-define(MIGRATION_ID_CLOCK, {?MODULE, migration_id_clock}).
%% The reason given to the client connections a migration closes.
-define(CLOSE_REASON, "rqm: preparation").

%% Public API
-export([
    has_ha_policy/1,
    migration_eligibility/1,
    has_all_mirrors_synchronized/1,
    filter_by_queue_names/2,
    base64url_encode/1,
    base64url_decode/1,
    add_base64_padding/1,
    generate_migration_id/0,
    init_migration_id_clock/0,
    format_migration_id/1,
    format_display_id/2,
    has_restorable_snapshots/1,
    parse_migration_id/1,
    to_unicode/1,
    unicode_format/2,
    suspend_non_http_listeners/0,
    suspend_each_non_http_listener/0,
    close_all_client_connections/0,
    local_client_connections/0,
    resume_non_http_listeners/1,
    resume_all_non_http_listeners/0,
    format_iso8601_utc/0,
    is_valid_utf8/1,
    plugin_version/0
]).

has_ha_policy(Q) ->
    case rabbit_policy:effective_definition(Q) of
        EffectivePolicies when is_list(EffectivePolicies) ->
            proplists:lookup(<<"ha-mode">>, EffectivePolicies) =/= none;
        _ ->
            false
    end.

%% @doc Whether a migration moves this queue: a durable, non-exclusive
%% classic queue with an HA policy. Exclusive queues can match an HA policy
%% but are never mirrored, and quorum queues must be durable. Every
%% pre-migration check and the migration worker use this, through
%% rqm_checks:select_migration_queues/3. Returns the reason a queue is not
%% migrated.
-spec migration_eligibility(amqqueue:amqqueue()) ->
    ok | {error, not_classic | transient | exclusive | no_ha_policy}.
migration_eligibility(Q) ->
    Rules = [
        {not_classic, fun(Q0) -> amqqueue:get_type(Q0) =:= rabbit_classic_queue end},
        {transient, fun amqqueue:is_durable/1},
        {exclusive, fun(Q0) -> amqqueue:get_exclusive_owner(Q0) =:= none end},
        {no_ha_policy, fun has_ha_policy/1}
    ],
    case lists:search(fun({_Reason, Rule}) -> not Rule(Q) end, Rules) of
        {value, {Reason, _Rule}} -> {error, Reason};
        false -> ok
    end.

%% @doc Check if all mirrors of a mirrored classic queue are synchronized
%% Returns true if all mirror nodes have synchronized replicas, false otherwise
-spec has_all_mirrors_synchronized(amqqueue:amqqueue()) -> boolean().
has_all_mirrors_synchronized(Q) ->
    case amqqueue:get_type(Q) of
        rabbit_classic_queue ->
            % Get all mirror pids (synchronized mirrors)
            SyncMirrorPids = amqqueue:get_sync_slave_pids(Q),
            % Get all mirror nodes where the queue should be running
            AllMirrorPids = amqqueue:get_slave_pids(Q),
            % All mirrors are synchronized if sync count equals total count
            length(SyncMirrorPids) =:= length(AllMirrorPids);
        _ ->
            % Non-classic queues are considered synchronized by default
            true
    end.

%% =============================================================================
%% URL-safe base64 encoding functions
%% =============================================================================
%% These functions implement RFC 4648 Section 5 - Base 64 Encoding with URL and Filename Safe Alphabet

%% @doc Encode binary data using URL-safe base64 encoding
%% Replaces '+' with '-', '/' with '_', and removes padding '='
-spec base64url_encode(binary()) -> binary().
base64url_encode(Data) ->
    % Standard base64 encode, then replace characters and remove padding
    Encoded = base64:encode(Data),
    % Replace + with -, / with _, and remove padding =
    NoPadding = binary:replace(Encoded, <<"=">>, <<>>, [global]),
    Step1 = binary:replace(NoPadding, <<"+">>, <<"-">>, [global]),
    binary:replace(Step1, <<"/">>, <<"_">>, [global]).

%% @doc Decode URL-safe base64 encoded data
%% Reverses the URL-safe encoding: '-' to '+', '_' to '/', and adds padding if needed
-spec base64url_decode(binary()) -> binary().
base64url_decode(Data) ->
    % Reverse character replacements and add padding if needed
    Step1 = binary:replace(Data, <<"-">>, <<"+">>, [global]),
    Step2 = binary:replace(Step1, <<"_">>, <<"/">>, [global]),
    PaddedData = add_base64_padding(Step2),
    base64:decode(PaddedData).

%% @doc Add appropriate padding to base64 data
%% Base64 requires padding to make the length a multiple of 4
-spec add_base64_padding(binary()) -> binary().
add_base64_padding(Data) ->
    case byte_size(Data) rem 4 of
        % No padding needed
        0 -> Data;
        % Invalid base64 length
        1 -> error(invalid_base64_length);
        % Add 2 padding characters
        2 -> <<Data/binary, "==">>;
        % Add 1 padding character
        3 -> <<Data/binary, "=">>
    end.

%% @doc Format migration ID using URL-safe base64 encoding
-spec format_migration_id({integer(), atom()}) -> binary().
format_migration_id({Timestamp, Node}) ->
    MigrationId = {Timestamp, Node},
    base64url_encode(term_to_binary(MigrationId)).

%% @doc A readable name for a migration: its vhost, start time (UTC) and node.
-spec format_display_id({integer(), atom()}, binary()) -> binary().
format_display_id({Timestamp, Node}, VHost) ->
    {{Year, Month, Day}, {Hour, Minute, Second}} =
        calendar:system_time_to_universal_time(Timestamp, millisecond),
    NodeStr = atom_to_list(Node),
    list_to_binary(
        io_lib:format(
            "~s (~4..0w-~2..0w-~2..0w ~2..0w:~2..0w:~2..0w) on ~s",
            [VHost, Year, Month, Day, Hour, Minute, Second, NodeStr]
        )
    ).

%% @doc Whether a migration's recorded snapshots can be restored from. In
%% snapshot mode none, each node's entry is a <<"none">> placeholder.
-spec has_restorable_snapshots(undefined | [tuple()]) -> boolean().
has_restorable_snapshots(undefined) ->
    false;
has_restorable_snapshots(Snapshots) ->
    lists:any(fun(Snapshot) -> element(2, Snapshot) =/= <<"none">> end, Snapshots).

%% @doc Return a new migration id: a millisecond timestamp and this node.
%% The timestamp never repeats on a node while it runs, so two starts whose
%% checks end in the same millisecond get different ids (#212). When ids are
%% asked for faster than one per millisecond, the timestamp runs ahead of the
%% clock until the clock catches up.
-spec generate_migration_id() -> {integer(), atom()}.
generate_migration_id() ->
    {next_migration_timestamp(migration_id_clock()), node()}.

%% @doc Create the clock behind generate_migration_id/0 unless it exists.
%% The application calls this when it starts, so the clock exists before any
%% migration can start; generate_migration_id/0 also creates it if needed.
-spec init_migration_id_clock() -> ok.
init_migration_id_clock() ->
    _ = migration_id_clock(),
    ok.

migration_id_clock() ->
    case persistent_term:get(?MIGRATION_ID_CLOCK, undefined) of
        undefined ->
            %% Create it under a lock on this node, so two first callers
            %% cannot each create a clock.
            global:trans(
                {?MIGRATION_ID_CLOCK, self()},
                fun() ->
                    case persistent_term:get(?MIGRATION_ID_CLOCK, undefined) of
                        undefined ->
                            Clock = atomics:new(1, [{signed, true}]),
                            ok = persistent_term:put(?MIGRATION_ID_CLOCK, Clock),
                            Clock;
                        Clock ->
                            Clock
                    end
                end,
                [node()]
            );
        Clock ->
            Clock
    end.

next_migration_timestamp(Clock) ->
    Last = atomics:get(Clock, 1),
    Next = max(erlang:system_time(millisecond), Last + 1),
    case atomics:compare_exchange(Clock, 1, Last, Next) of
        ok -> Next;
        _ -> next_migration_timestamp(Clock)
    end.

%% @doc Parse a URL-encoded migration ID string back to the original tuple
%% Returns {ok, MigrationId} or error if the input is invalid
%% The ID comes from a request URL, so decode it with `safe', which refuses a
%% term that would create an atom. The node of any stored migration is already
%% an atom here.
-spec parse_migration_id(binary()) -> {ok, {integer(), atom()}} | error.
parse_migration_id(UrlEncoded) ->
    try
        Decoded = uri_string:percent_decode(UrlEncoded),
        Bin = base64url_decode(Decoded),
        case binary_to_term(Bin, [safe]) of
            {Timestamp, Node} = MigrationId when is_integer(Timestamp), is_atom(Node) ->
                {ok, MigrationId};
            _ ->
                error
        end
    catch
        _:_ -> error
    end.

%% @doc Format string using io_lib:format and convert to Unicode binary
%% This function combines io_lib:format/2 with unicode:characters_to_binary/1
%% to ensure proper Unicode handling and consistent binary output
-spec to_unicode(string() | binary()) -> binary().
to_unicode(Arg) ->
    unicode:characters_to_binary(Arg).

%% @doc Format string using io_lib:format and convert to Unicode binary
%% This function combines io_lib:format/2 with unicode:characters_to_binary/1
%% to ensure proper Unicode handling and consistent binary output
-spec unicode_format(string(), [term()]) -> binary().
unicode_format(Format, Args) ->
    unicode:characters_to_binary(io_lib:format(Format, Args)).

%% =============================================================================
%% Listener management functions for EBS snapshot preparation
%% =============================================================================

%% @doc Suspend all listeners except HTTP and HTTPS protocols
%% This function is designed for EBS snapshot preparation where we need to:
%% - Block AMQP connections to ensure data consistency
%% - Keep HTTP API available for monitoring and control
%% Returns {ok, SuspendedListeners} on success, {error, Reason} on failure
-spec suspend_non_http_listeners() -> {ok, [rabbit_types:listener()]} | {error, term()}.
suspend_non_http_listeners() ->
    case suspend_each_non_http_listener() of
        {ok, Listeners} -> {ok, Listeners};
        {error, Error, _Suspended} -> {error, Error}
    end.

%% @doc As suspend_non_http_listeners/0, but a failure also returns the
%% listeners that were suspended before it, so the caller can resume them.
-spec suspend_each_non_http_listener() ->
    {ok, [rabbit_types:listener()]} | {error, term(), [rabbit_types:listener()]}.
suspend_each_non_http_listener() ->
    AllListeners = rabbit_networking:node_client_listeners(node()),
    NonHttpListeners = lists:filter(fun is_non_http_listener/1, AllListeners),

    ?LOG_DEBUG(
        "rqm: suspending ~b non-HTTP listeners for EBS snapshot preparation. "
        "HTTP API will remain available for monitoring.",
        [length(NonHttpListeners)]
    ),

    {Suspended, Result} = lists:foldl(
        fun(Listener, {Suspended0, Result0}) ->
            case suspend_listener_with_logging(Listener, []) of
                [ok] -> {[Listener | Suspended0], Result0};
                [Error] -> {Suspended0, ok_or_first_error(Error, Result0)};
                [] -> {Suspended0, Result0}
            end
        end,
        {[], ok},
        NonHttpListeners
    ),
    case Result of
        ok ->
            ?LOG_DEBUG("rqm: successfully suspended ~b non-HTTP listeners", [
                length(NonHttpListeners)
            ]),
            {ok, NonHttpListeners};
        Error ->
            ?LOG_ERROR("rqm: failed to suspend some non-HTTP listeners: ~p", [Error]),
            {error, Error, lists:reverse(Suspended)}
    end.

%% @doc Close every client connection on this node, whatever its protocol,
%% so that no client can publish to or consume from a migrating queue (#300).
%% AMQP 0-9-1 connections are closed as before. AMQP 1.0, MQTT and Web MQTT,
%% STOMP, Web STOMP and stream connections are closed through their plugins,
%% as each plugin closes them when the node is put into maintenance mode,
%% when the plugin is running. Only the plugins' client connections are
%% closed: shovels and other internal direct connections are left alone.
%% Most protocols close asynchronously; local_client_connections/0 lists
%% those still open. Returns {ok, ConnectionCount}, the connections asked to
%% close.
-spec close_all_client_connections() -> {'ok', non_neg_integer()}.
close_all_client_connections() ->
    Pids = rabbit_networking:local_connections(),
    ok = rabbit_networking:close_connections(Pids, ?CLOSE_REASON),
    Running = running_applications(),
    Others = [
        close_plugin_connections(App, Close, Pids)
     || {App, Close} <- plugin_connection_closers(),
        lists:member(App, Running)
    ],
    {ok, length(Pids) + lists:sum(Others)}.

%% @doc This node's client connections still open, of every protocol that
%% close_all_client_connections/0 closes.
-spec local_client_connections() -> [pid()].
local_client_connections() ->
    Running = running_applications(),
    lists:usort(
        rabbit_networking:local_connections() ++
            rabbit_networking:local_non_amqp_connections() ++
            lists:append([
                list_plugin_connections(App, List)
             || {App, List} <- plugin_connection_lists(),
                lists:member(App, Running)
            ])
    ).

running_applications() ->
    [App || {App, _, _} <- rabbit_misc:which_applications()].

%% The plugins are optional and not dependencies of this one, so their
%% functions are unknown to Dialyzer.
-dialyzer(
    {no_unknown, [
        plugin_connection_closers/0, plugin_connection_lists/0, close_amqp10_connections/1
    ]}
).

%% How each plugin closes its client connections: the calls its handler of
%% the maintenance_connections_closed event makes, for the plugins that have
%% one. Each returns how many connections it asked to close.
plugin_connection_closers() ->
    [
        {rabbitmq_amqp1_0, fun close_amqp10_connections/1},
        %% Web MQTT connections too.
        {rabbitmq_mqtt, fun(_) -> rabbit_mqtt:close_local_client_connections(queue_migration) end},
        {rabbitmq_stomp, fun(_) -> rabbit_stomp:close_all_client_connections(?CLOSE_REASON) end},
        {rabbitmq_web_stomp, fun(_) ->
            rabbit_web_stomp_listener:close_all_client_connections(?CLOSE_REASON)
        end},
        {rabbitmq_stream, fun(_) -> close_stream_connections() end}
    ].

%% The plugins' own connection lists. MQTT, Web MQTT and stream connections
%% are in rabbit_networking:local_non_amqp_connections/0.
plugin_connection_lists() ->
    [
        {rabbitmq_amqp1_0, fun rabbit_amqp1_0:list/0},
        {rabbitmq_stomp, fun rabbit_stomp:list/0},
        {rabbitmq_web_stomp, fun rabbit_web_stomp_listener:list_connections/0}
    ].

close_plugin_connections(App, Close, Amqp091Pids) ->
    try Close(Amqp091Pids) of
        {ok, Count} -> Count
    catch
        Class:Reason ->
            ?LOG_WARNING("rqm: closing ~ts client connections failed: ~tp", [App, {Class, Reason}]),
            0
    end.

list_plugin_connections(App, List) ->
    try
        List()
    catch
        Class:Reason ->
            ?LOG_WARNING("rqm: listing ~ts client connections failed: ~tp", [App, {Class, Reason}]),
            []
    end.

%% rabbit_amqp1_0_reader:shutdown/2 waits for the reader with no timeout, so
%% each is asked from its own process: one stuck reader must not stall the
%% migration. A connection also in rabbit_connections is already closed.
close_amqp10_connections(Amqp091Pids) ->
    Pids = rabbit_amqp1_0:list() -- Amqp091Pids,
    _ = [
        spawn(fun() -> catch rabbit_amqp1_0_reader:shutdown(Pid, ?CLOSE_REASON) end)
     || Pid <- Pids
    ],
    {ok, length(Pids)}.

%% As the management plugin closes a stream connection.
close_stream_connections() ->
    Pids = pg_local:get_members(rabbit_stream_connections),
    _ = [Pid ! {shutdown, ?CLOSE_REASON} || Pid <- Pids],
    {ok, length(Pids)}.

%% @doc Resume previously suspended non-HTTP listeners
%% This function resumes listeners that were suspended by suspend_non_http_listeners/0
%% Takes a list of listeners returned by the suspend function
%% Returns {ok, ResumedListeners} on success, {error, Reason} on failure
-spec resume_non_http_listeners([rabbit_types:listener()]) ->
    {ok, [rabbit_types:listener()]} | {error, term()}.
resume_non_http_listeners(SuspendedListeners) ->
    ?LOG_DEBUG("rqm: resuming ~b previously suspended non-HTTP listeners", [
        length(SuspendedListeners)
    ]),

    Results = lists:foldl(fun resume_listener_with_logging/2, [], SuspendedListeners),
    case lists:foldl(fun ok_or_first_error/2, ok, Results) of
        ok ->
            ?LOG_DEBUG("rqm: successfully resumed ~b non-HTTP listeners", [
                length(SuspendedListeners)
            ]),
            {ok, SuspendedListeners};
        Error ->
            ?LOG_ERROR("rqm: failed to resume some non-HTTP listeners: ~p", [Error]),
            {error, Error}
    end.

%% @doc Resume all non-HTTP listeners on the current node
%% This is a convenience function that doesn't require the original suspended listener list
%% It finds all non-HTTP listeners and attempts to resume them
%% Returns {ok, ResumedListeners} on success, {error, Reason} on failure
-spec resume_all_non_http_listeners() -> {ok, [rabbit_types:listener()]} | {error, term()}.
resume_all_non_http_listeners() ->
    AllListeners = rabbit_networking:node_listeners(node()),
    NonHttpListeners = lists:filter(fun is_non_http_listener/1, AllListeners),
    resume_non_http_listeners(NonHttpListeners).

%% @doc Check if a listener is NOT an HTTP/HTTPS protocol listener
%% Returns true for listeners that should be suspended (non-HTTP protocols)
%% Excludes HTTP, HTTPS, and clustering protocols
-spec is_non_http_listener(rabbit_types:listener()) -> boolean().
is_non_http_listener(#listener{protocol = http}) -> false;
is_non_http_listener(#listener{protocol = https}) -> false;
is_non_http_listener(#listener{protocol = clustering}) -> false;
is_non_http_listener(_) -> true.

%% @doc Suspend a single listener on the current node with detailed logging
%% Returns ok on success, {error, Reason} on failure
-spec suspend_listener_with_logging(rabbit_types:listener(), [term()]) -> [term()].
suspend_listener_with_logging(
    #listener{
        node = Node,
        protocol = Protocol,
        host = Host,
        port = Port,
        ip_address = Addr
    },
    Acc
) when Node =:= node() ->
    RanchRef = rabbit_networking:ranch_ref(Addr, Port),
    case ranch:suspend_listener(RanchRef) of
        ok ->
            ?LOG_DEBUG("rqm: suspended ~p listener on ~s:~p", [Protocol, Host, Port]),
            [ok | Acc];
        Error ->
            ?LOG_WARNING(
                "rqm: failed to suspend ~p listener on ~s:~p: ~p",
                [Protocol, Host, Port, Error]
            ),
            [Error | Acc]
    end;
suspend_listener_with_logging(#listener{node = _OtherNode}, Acc) ->
    Acc.

%% @doc Resume a single listener on the current node with detailed logging
%% Returns ok on success, {error, Reason} on failure
-spec resume_listener_with_logging(rabbit_types:listener(), [term()]) -> [term()].
resume_listener_with_logging(
    #listener{
        node = Node,
        protocol = Protocol,
        host = Host,
        port = Port,
        ip_address = Addr
    },
    Acc
) when Node =:= node() ->
    RanchRef = rabbit_networking:ranch_ref(Addr, Port),
    case ranch:resume_listener(RanchRef) of
        ok ->
            ?LOG_DEBUG("rqm: resumed ~p listener on ~s:~p", [Protocol, Host, Port]),
            [ok | Acc];
        Error ->
            ?LOG_WARNING(
                "queue_migration: failed to resume ~p listener on ~s:~p: ~p",
                [Protocol, Host, Port, Error]
            ),
            [Error | Acc]
    end;
resume_listener_with_logging(#listener{node = _OtherNode}, Acc) ->
    Acc.

%% @doc Helper function to accumulate errors, returning the first error encountered
%% Returns ok if all operations succeeded, or the first error
-spec ok_or_first_error(term(), ok | {error, term()}) -> ok | {error, term()}.
ok_or_first_error(ok, Acc) ->
    Acc;
ok_or_first_error(Error, ok) ->
    Error;
ok_or_first_error(_Error, FirstError) ->
    FirstError.

-spec format_iso8601_utc() -> io_lib:chars().
format_iso8601_utc() ->
    {{Year, Month, Day}, {Hour, Min, Sec}} = calendar:universal_time(),
    % For fractional seconds, you would also need to get milliseconds/microseconds
    % and format them accordingly, e.g., ".sss"
    io_lib:format(
        "~.4.0w-~.2.0w-~.2.0wT~.2.0w-~.2.0w-~.2.0wZ",
        [Year, Month, Day, Hour, Min, Sec]
    ).

%% @doc Return the plugin's application version, i.e. the value baked in
%% from `PROJECT_VERSION' in the Makefile at build time. For a tagged
%% release this is exactly the tag (e.g. <<"1.2.1">>); untagged/dirty
%% builds carry a commit/`+dirty' suffix. Falls back to <<"unknown">> if
%% the application has not been loaded (should not happen at runtime).
-spec plugin_version() -> binary().
plugin_version() ->
    case application:get_key(rabbitmq_queue_migration, vsn) of
        {ok, Vsn} -> to_unicode(Vsn);
        undefined -> <<"unknown">>
    end.

-spec is_valid_utf8(binary()) -> boolean().
is_valid_utf8(<<_C/utf8, Rest/binary>>) ->
    is_valid_utf8(Rest);
is_valid_utf8(<<>>) ->
    true;
is_valid_utf8(_) ->
    false.

-spec filter_by_queue_names([amqqueue:amqqueue()], undefined | [binary()]) ->
    [amqqueue:amqqueue()].
filter_by_queue_names(Queues, undefined) ->
    Queues;
filter_by_queue_names(Queues, QueueNames) when is_list(QueueNames) ->
    %% Pure filter. Callers that see the full cluster-wide queue set are
    %% responsible for warning about specified names that match nothing; a
    %% per-node caller only sees its locally hosted queues, so it cannot tell
    %% "not found anywhere" from "hosted on another node" and must not warn.
    [
        Q
     || Q <- Queues,
        begin
            #resource{name = QName} = amqqueue:get_name(Q),
            lists:member(QName, QueueNames)
        end
    ].
