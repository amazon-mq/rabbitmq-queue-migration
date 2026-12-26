%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

-module(rqm_util).

-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").

%% How many queue names a refusal lists before it counts the rest.
-define(MAX_LISTED_QUEUES, 20).

-define(MIGRATION_ID_CLOCK, {?MODULE, migration_id_clock}).
%% The reason given to the client connections a migration closes.
-define(CLOSE_REASON, "rqm: preparation").
%% How client connections are closed and waited for (#300).
-ifdef(TEST).
-define(CLOSE_TIMEOUT_MS, 1000).
-define(QUIET_MS, 50).
-define(AMQP10_GRACE_MS, 100).
-define(POLL_MS, 20).
-else.
-define(CLOSE_TIMEOUT_MS, 10000).
-define(QUIET_MS, 1000).
-define(AMQP10_GRACE_MS, 5000).
-define(POLL_MS, 100).
-endif.
-define(APPLICATIONS_TIMEOUT_MS, 5000).
%% How long the connections killed under the suspended listeners are waited
%% for, and how long a connection supervisor is given to list its children
%% (#331).
-ifdef(TEST).
-define(LISTENER_KILL_WAIT_MS, 1000).
-else.
-define(LISTENER_KILL_WAIT_MS, 5000).
-endif.
-define(CHILDREN_TIMEOUT_MS, 5000).

-type client_connection() :: {atom(), pid()}.

%% Public API
-export([
    has_ha_policy/1,
    has_policy_key/2,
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
    parse_migration_id/1,
    to_unicode/1,
    unicode_format/2,
    term_text/1,
    reason_text/1,
    node_list/1,
    queue_list/1,
    capped_queue_list/1,
    datetime_text/1,
    suspend_non_http_listeners/0,
    suspend_each_non_http_listener/0,
    close_local_client_connections/0,
    close_and_list_client_connections/0,
    local_client_connections/0,
    close_client_connections/1,
    close_listener_connections/2,
    resume_non_http_listeners/1,
    resume_all_non_http_listeners/0,
    format_iso8601_utc/0,
    is_valid_utf8/1,
    plugin_version/0
]).

has_ha_policy(Q) ->
    has_policy_key(Q, <<"ha-mode">>).

%% @doc Whether the queue's effective policy definition sets Key.
-spec has_policy_key(amqqueue:amqqueue(), binary()) -> boolean().
has_policy_key(Q, Key) ->
    case rabbit_policy:effective_definition(Q) of
        EffectivePolicies when is_list(EffectivePolicies) ->
            proplists:lookup(Key, EffectivePolicies) =/= none;
        _ ->
            false
    end.

%% @doc Whether a migration moves this queue: a durable, non-exclusive
%% classic queue with an HA policy. Exclusive queues can match an HA policy
%% but are never mirrored, and quorum queues must be durable. Every
%% pre-migration check and the migration worker use this, through
%% rqm_checks_queue_set:select_migration_queues/3. Returns the reason a queue is not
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
    DateTime = calendar:system_time_to_universal_time(Timestamp, millisecond),
    StartedAt = datetime_text(DateTime),
    NodeStr = atom_to_list(Node),
    list_to_binary(io_lib:format("~s (~s) on ~s", [VHost, StartedAt, NodeStr])).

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

%% @doc A term as text, printed with ~tp.
-spec term_text(term()) -> binary().
term_text(Term) ->
    unicode_format("~tp", [Term]).

%% @doc An error reason as text. A reason already recorded as text, a binary,
%% is returned as it is; any other term is printed with ~tp.
-spec reason_text(term()) -> binary().
reason_text(Reason) when is_binary(Reason) ->
    Reason;
reason_text(Reason) ->
    term_text(Reason).

%% @doc Node names as text, separated by ", ".
-spec node_list([node()]) -> unicode:chardata().
node_list(Nodes) ->
    lists:join(", ", [atom_to_list(N) || N <- Nodes]).

%% @doc Queue names as text, as rabbit_misc:rs/1 gives each, separated by ", ".
-spec queue_list([rabbit_types:r(queue)]) -> unicode:chardata().
queue_list(Resources) ->
    lists:join(", ", [rabbit_misc:rs(R) || R <- Resources]).

%% @doc As queue_list/1, naming at most ?MAX_LISTED_QUEUES queues and
%% counting the rest, so that a refusal stays readable for many queues (#317).
-spec capped_queue_list([rabbit_types:r(queue)]) -> unicode:chardata().
capped_queue_list(Resources) when length(Resources) =< ?MAX_LISTED_QUEUES ->
    queue_list(Resources);
capped_queue_list(Resources) ->
    {Listed, Rest} = lists:split(?MAX_LISTED_QUEUES, Resources),
    [queue_list(Listed), unicode_format(" and ~b more", [length(Rest)])].

%% @doc A date and time as YYYY-MM-DD HH:MM:SS.
-spec datetime_text(calendar:datetime()) -> binary().
datetime_text({{Year, Month, Day}, {Hour, Minute, Second}}) ->
    unicode_format(
        "~4..0w-~2..0w-~2..0w ~2..0w:~2..0w:~2..0w",
        [Year, Month, Day, Hour, Minute, Second]
    ).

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
%% and wait for them to go, so that no client can publish to or consume from
%% a migrating queue (#300). AMQP 0-9-1, AMQP 1.0, MQTT and Web MQTT, STOMP,
%% Web STOMP and stream connections are closed, those of a plugin only while
%% it runs. Only client connections are closed: shovels and other internal
%% direct connections are left alone.
%%
%% Most protocols close asynchronously, so the connections are listed again
%% every POLL_MS, and any new one is closed too, until none has been seen for
%% QUIET_MS, or until CLOSE_TIMEOUT_MS has passed. A connection asked to close
%% counts as open until its process has exited. An AMQP 1.0 reader still alive
%% AMQP10_GRACE_MS after it was asked to close is killed, which also stops its
%% sessions. A listing that fails leaves the result unverified.
%%
%% Returns how many connections were asked to close, and whether every one was
%% seen to close.
-spec close_local_client_connections() -> {non_neg_integer(), boolean()}.
close_local_client_connections() ->
    {Asked, AllClosed} = close_and_list_client_connections(),
    {length(Asked), AllClosed}.

%% @doc As close_local_client_connections/0, but returns the connection
%% processes it asked to close, for close_listener_connections/2.
-spec close_and_list_client_connections() -> {[pid()], boolean()}.
close_and_list_client_connections() ->
    Start = now_ms(),
    close_local_client_connections(#{
        deadline => Start + ?CLOSE_TIMEOUT_MS,
        asked => #{},
        logged => #{},
        quiet_since => undefined
    }).

close_local_client_connections(#{deadline := Deadline, asked := Asked0} = State0) ->
    Now = now_ms(),
    {Listed, Failures} = local_client_connections(),
    Logged = log_listing_failures(Failures, maps:get(logged, State0)),
    New = [Conn || {_Protocol, Pid} = Conn <- Listed, not maps:is_key(Pid, Asked0)],
    ok = close_client_connections(New),
    Asked1 = maps:merge(Asked0, maps:from_list([{Pid, {Protocol, Now}} || {Protocol, Pid} <- New])),
    ok = kill_lingering_amqp10_readers(Asked1, Now),
    Open = lists:usort(
        [Pid || {_Protocol, Pid} <- Listed] ++
            [Pid || Pid := _ <- Asked1, is_process_alive(Pid)]
    ),
    State1 = State0#{asked := Asked1, logged := Logged},
    QuietSince = maps:get(quiet_since, State0),
    case {Open, Failures} of
        {[], []} when QuietSince =/= undefined, Now - QuietSince >= ?QUIET_MS ->
            {maps:keys(Asked1), true};
        {[], []} when Now >= Deadline ->
            {maps:keys(Asked1), true};
        {[], []} ->
            timer:sleep(?POLL_MS),
            State2 = State1#{quiet_since := quiet_since(QuietSince, Now)},
            close_local_client_connections(State2);
        _ when Now >= Deadline ->
            log_still_open(Open, Asked1, Failures),
            {maps:keys(Asked1), false};
        _ ->
            timer:sleep(?POLL_MS),
            State2 = State1#{quiet_since := undefined},
            close_local_client_connections(State2)
    end.

quiet_since(undefined, Now) -> Now;
quiet_since(Since, _Now) -> Since.

now_ms() ->
    erlang:monotonic_time(millisecond).

%% Each failing protocol's listing is logged once per preparation.
log_listing_failures(Failures, Logged) ->
    lists:foldl(
        fun({Protocol, Reason}, Acc) ->
            case maps:is_key(Protocol, Acc) of
                true ->
                    Acc;
                false ->
                    ?LOG_WARNING(
                        "rqm: listing ~ts client connections failed: ~tp", [Protocol, Reason]
                    ),
                    Acc#{Protocol => true}
            end
        end,
        Logged,
        Failures
    ).

log_still_open(Open, Asked, Failures) ->
    Counts = lists:foldl(
        fun(Pid, Acc) ->
            Protocol =
                case Asked of
                    #{Pid := {P, _}} -> P;
                    #{} -> unknown
                end,
            maps:update_with(Protocol, fun(N) -> N + 1 end, 1, Acc)
        end,
        #{},
        Open
    ),
    ?LOG_WARNING(
        "rqm: client connections still open by protocol: ~tp; protocols not listed: ~tp",
        [Counts, [Protocol || {Protocol, _} <- Failures]]
    ).

%% An AMQP 1.0 reader leaves rabbit_amqp10_connections as soon as it starts
%% closing, and then waits for the client to close its socket, which a hung
%% client never does. Killing the reader stops its connection's supervision
%% tree, sessions included.
kill_lingering_amqp10_readers(Asked, Now) ->
    _ = [
        exit(Pid, kill)
     || Pid := {amqp10, AskedAt} <- Asked,
        Now - AskedAt >= ?AMQP10_GRACE_MS,
        is_process_alive(Pid)
    ],
    ok.

%% @doc This node's client connections, of every protocol that
%% close_local_client_connections/0 closes, and the protocols whose
%% connections could not be listed.
-spec local_client_connections() -> {[client_connection()], [{atom(), term()}]}.
local_client_connections() ->
    Running = running_applications(),
    Results = [
        {Protocol, list_connections(Protocol)}
     || {App, Protocols} <- client_protocols(),
        is_running(App, Running),
        Protocol <- Protocols
    ],
    {
        [{Protocol, Pid} || {Protocol, {ok, Pids}} <- Results, Pid <- Pids],
        [{Protocol, Reason} || {Protocol, {error, Reason}} <- Results]
    }.

%% @doc Ask each connection to close, without waiting for it.
-spec close_client_connections([client_connection()]) -> ok.
close_client_connections(Connections) ->
    lists:foreach(fun close_client_connection/1, Connections).

%% The protocols each application serves. Web MQTT connections are MQTT
%% connections, listed and closed with them.
client_protocols() ->
    [
        {rabbit, [amqp091]},
        {rabbitmq_amqp1_0, [amqp10]},
        {rabbitmq_mqtt, [mqtt]},
        {rabbitmq_stomp, [stomp]},
        {rabbitmq_web_stomp, [web_stomp]},
        {rabbitmq_stream, [stream]}
    ].

is_running(rabbit, _Running) ->
    true;
is_running(App, {ok, Apps}) ->
    lists:member(App, Apps);
is_running(App, error) ->
    %% Every plugin is tried; one not loaded has nothing to list.
    code:is_loaded(plugin_module(App)) =/= false.

running_applications() ->
    try application:which_applications(?APPLICATIONS_TIMEOUT_MS) of
        Apps -> {ok, [App || {App, _, _} <- Apps]}
    catch
        exit:Reason ->
            ?LOG_WARNING(
                "rqm: running applications not known, trying every plugin: ~tp", [Reason]
            ),
            error
    end.

plugin_module(rabbitmq_amqp1_0) -> rabbit_amqp1_0;
plugin_module(rabbitmq_mqtt) -> rabbit_mqtt;
plugin_module(rabbitmq_stomp) -> rabbit_stomp;
plugin_module(rabbitmq_web_stomp) -> rabbit_web_stomp_listener;
plugin_module(rabbitmq_stream) -> rabbit_stream.

%% The plugins are optional and not dependencies of this one, so their
%% functions are unknown to Dialyzer.
-dialyzer({no_unknown, [list_protocol_connections/1, close_client_connection/1]}).

list_connections(Protocol) ->
    try
        {ok, list_protocol_connections(Protocol)}
    catch
        Class:Reason -> {error, {Class, Reason}}
    end.

list_protocol_connections(amqp091) ->
    rabbit_networking:local_connections();
list_protocol_connections(amqp10) ->
    rabbit_amqp1_0:list();
list_protocol_connections(mqtt) ->
    %% The list rabbit_mqtt:close_local_client_connections/1 closes, and the
    %% MQTT and Web MQTT connections registered as non-AMQP connections. On a
    %% cluster that tracks client ids in Ra, the first comes from the Ra
    %% collector, which returns none when its query times out and raises when
    %% no server answers (#330). Stream connections, the only others
    %% registered, join their own group first.
    NonAmqp = rabbit_networking:local_non_amqp_connections(),
    Stream = pg_local:get_members(rabbit_stream_connections),
    lists:usort(collector_mqtt_connections() ++ (NonAmqp -- Stream));
list_protocol_connections(stomp) ->
    ranch_connections([stomp, 'stomp/ssl'], [rabbit_stomp_reader]);
list_protocol_connections(web_stomp) ->
    ranch_connections(['http/web-stomp', 'https/web-stomp'], [cowboy_clear, cowboy_tls]);
list_protocol_connections(stream) ->
    pg_local:get_members(rabbit_stream_connections).

collector_mqtt_connections() ->
    try
        rabbit_mqtt:local_connection_pids()
    catch
        Class:Reason ->
            ?LOG_WARNING(
                "rqm: MQTT connections not listed by rabbit_mqtt, using the registered ones: "
                "~tp:~tp",
                [Class, Reason]
            ),
            []
    end.

%% The connection processes under this node's listeners of these protocols.
%% Each ranch connection is a supervisor whose child with one of ChildIds is
%% the connection. The listener's ranch ref is the one its listeners are
%% suspended by. A connection supervisor that is shutting down is skipped.
ranch_connections(Protocols, ChildIds) ->
    lists:append([
        connection_child(ConnSup, ChildIds)
     || #listener{node = Node, protocol = Protocol} = Listener <-
            rabbit_networking:node_client_listeners(node()),
        Node =:= node(),
        lists:member(Protocol, Protocols),
        ConnSup <- ranch_connection_sups(Listener)
    ]).

%% A listener that shares another address's ranch listener lists nothing of
%% its own: that listener's record lists its connections (#323).
ranch_connection_sups(Listener) ->
    case ranch_call(fun(Ref) -> ranch:procs(Ref, connections) end, Listener) of
        shared -> [];
        {error, Reason} -> error(Reason);
        ConnSups -> ConnSups
    end.

connection_child(ConnSup, ChildIds) ->
    try supervisor:which_children(ConnSup) of
        Children -> [Pid || {Id, Pid, _, _} <- Children, lists:member(Id, ChildIds), is_pid(Pid)]
    catch
        exit:_ -> []
    end.

%% Each close is asked without waiting: the AMQP readers' shutdown calls have
%% no timeout and Web STOMP's waits up to five seconds, so each runs in its
%% own process, where a connection that has already gone does no harm.
close_client_connection({amqp091, Pid}) ->
    ?LOG_INFO("rqm: closing connection ~tp because ~tp", [Pid, ?CLOSE_REASON]),
    _ = spawn(fun() -> catch rabbit_reader:shutdown(Pid, ?CLOSE_REASON) end),
    ok;
close_client_connection({amqp10, Pid}) ->
    _ = spawn(fun() -> catch rabbit_amqp1_0_reader:shutdown(Pid, ?CLOSE_REASON) end),
    ok;
close_client_connection({mqtt, Pid}) ->
    %% As the plugin closes them for maintenance: MQTT 5 clients are sent a
    %% DISCONNECT saying the server is shutting down, and Web MQTT clients
    %% are closed with 1001 (going away).
    rabbit_mqtt_reader:close_connection(Pid, maintenance);
close_client_connection({stomp, Pid}) ->
    rabbit_stomp_reader:close_connection(Pid, ?CLOSE_REASON);
close_client_connection({web_stomp, Pid}) ->
    _ = spawn(fun() -> catch rabbit_web_stomp_handler:close_connection(Pid, ?CLOSE_REASON) end),
    ok;
close_client_connection({stream, Pid}) ->
    %% As the management plugin closes a stream connection.
    Pid ! {shutdown, ?CLOSE_REASON},
    ok.

%% @doc Kill every connection still under these listeners of this node, of
%% the client protocols close_local_client_connections/0 closes, wait for
%% them to go, and return how many were killed (#331). Called once the
%% connection wait has ended: a client accepted before its listener was
%% suspended that registers only after it authenticates (MQTT, Web MQTT,
%% AMQP 1.0) can still be authenticating then, and the wait does not see it.
%% Ranch lists each connection the listener accepted, registered or not.
%%
%% Such a client is closed without a protocol close. A connection the wait
%% asked to close, one of Asked, is left to finish closing, so that, for
%% example, an MQTT client's Will is still published. Most ranch connection
%% processes are supervisors whose reader traps exits, so the reader and the
%% supervisor's other children are killed too. Other listeners, such as
%% Prometheus', keep their connections, as before. A listener whose
%% connections cannot be listed is logged and skipped, and a connection still
%% running after LISTENER_KILL_WAIT_MS is logged.
-spec close_listener_connections([rabbit_types:listener()], [pid()]) -> non_neg_integer().
close_listener_connections(Listeners, Asked) ->
    AskedSet = maps:from_keys(Asked, true),
    Trees = [
        Tree
     || #listener{node = Node, protocol = Protocol} = Listener <- Listeners,
        Node =:= node(),
        lists:member(Protocol, client_listener_protocols()),
        Proc <- listener_connection_procs(Listener),
        Tree <- [connection_tree(Proc)],
        not lists:any(fun(Pid) -> is_map_key(Pid, AskedSet) end, Tree)
    ],
    Pids = lists:append(Trees),
    MRefs = maps:from_list([{erlang:monitor(process, Pid), Pid} || Pid <- Pids]),
    _ = [exit(Pid, kill) || Pid <- Pids],
    case await_killed(MRefs, now_ms() + ?LISTENER_KILL_WAIT_MS) of
        [] ->
            ok;
        Left ->
            ?LOG_WARNING(
                "rqm: ~b connection processes on the suspended listeners still running", [
                    length(Left)
                ]
            )
    end,
    length(Trees).

%% A ranch connection process, and, if it is a supervisor, its children.
connection_tree(Proc) ->
    case is_supervisor(Proc) of
        true -> [Proc | supervisor_children(Proc)];
        false -> [Proc]
    end.

is_supervisor(Pid) ->
    case erlang:process_info(Pid, dictionary) of
        {dictionary, Dict} ->
            case lists:keyfind('$initial_call', 1, Dict) of
                {_, {supervisor, _, _}} -> true;
                _ -> false
            end;
        undefined ->
            false
    end.

supervisor_children(Sup) ->
    try gen_server:call(Sup, which_children, ?CHILDREN_TIMEOUT_MS) of
        Children -> [Pid || {_, Pid, _, _} <- Children, is_pid(Pid)]
    catch
        exit:_ -> []
    end.

await_killed(MRefs, _Deadline) when map_size(MRefs) =:= 0 ->
    [];
await_killed(MRefs, Deadline) ->
    receive
        {'DOWN', MRef, process, _, _} when is_map_key(MRef, MRefs) ->
            await_killed(maps:remove(MRef, MRefs), Deadline)
    after max(0, Deadline - now_ms()) ->
        _ = [erlang:demonitor(MRef, [flush]) || MRef <- maps:keys(MRefs)],
        maps:values(MRefs)
    end.

%% The listener protocols of the client connections that
%% close_local_client_connections/0 closes; AMQP 1.0 shares AMQP's listeners.
client_listener_protocols() ->
    [
        amqp,
        'amqp/ssl',
        mqtt,
        'mqtt/ssl',
        'http/web-mqtt',
        'https/web-mqtt',
        stomp,
        'stomp/ssl',
        'http/web-stomp',
        'https/web-stomp',
        stream,
        'stream/ssl'
    ].

listener_connection_procs(#listener{protocol = Protocol, port = Port} = Listener) ->
    try ranch_call(fun(Ref) -> ranch:procs(Ref, connections) end, Listener) of
        shared ->
            [];
        {error, Reason} ->
            log_listener_connections_unknown(Protocol, Port, Reason),
            [];
        Procs ->
            Procs
    catch
        Class:Reason ->
            log_listener_connections_unknown(Protocol, Port, {Class, Reason}),
            []
    end.

log_listener_connections_unknown(Protocol, Port, Reason) ->
    ?LOG_WARNING(
        "rqm: could not list the connections of the ~tp listener on port ~b: ~tp",
        [Protocol, Port, Reason]
    ).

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
    } = Listener,
    Acc
) when Node =:= node() ->
    case ranch_call(fun ranch:suspend_listener/1, Listener) of
        ok ->
            ?LOG_DEBUG("rqm: suspended ~p listener on ~s:~p", [Protocol, Host, Port]),
            [ok | Acc];
        shared ->
            ?LOG_WARNING(
                "rqm: not suspending ~p listener on ~tp:~p on its own: it shares the ranch "
                "listener of another address",
                [Protocol, Addr, Port]
            ),
            Acc;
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
    } = Listener,
    Acc
) when Node =:= node() ->
    case ranch_call(fun ranch:resume_listener/1, Listener) of
        ok ->
            ?LOG_DEBUG("rqm: resumed ~p listener on ~s:~p", [Protocol, Host, Port]),
            [ok | Acc];
        shared ->
            ?LOG_WARNING(
                "rqm: not resuming ~p listener on ~tp:~p on its own: it shares the ranch "
                "listener of another address",
                [Protocol, Addr, Port]
            ),
            Acc;
        Error ->
            ?LOG_WARNING(
                "queue_migration: failed to resume ~p listener on ~s:~p: ~p",
                [Protocol, Host, Port, Error]
            ),
            [Error | Acc]
    end;
resume_listener_with_logging(#listener{node = _OtherNode}, Acc) ->
    Acc.

%% Calls Fun with Listener's ranch ref. A node can record a listener that has
%% no ranch listener of its own: Web MQTT and Web STOMP with no `ip' set record
%% one for every address of a dual-stack host, but start one ranch listener for
%% all of them, under the first address's ref. Ranch raises badarg for a ref it
%% does not know. Such a listener returns shared when another recorded
%% listener of the same protocol and port has a ranch listener, which the
%% caller handles through that listener's own record. Any other unknown ref
%% returns {error, {unknown_ranch_ref, Ref}}, and a badarg for a ref ranch does
%% know is raised (#323).
ranch_call(Fun, #listener{ip_address = Addr, port = Port} = Listener) ->
    RanchRef = rabbit_networking:ranch_ref(Addr, Port),
    try
        Fun(RanchRef)
    catch
        error:badarg:Stack ->
            case is_known_ranch_ref(RanchRef) of
                true ->
                    erlang:raise(error, badarg, Stack);
                false ->
                    case shares_known_ranch_listener(Listener) of
                        true -> shared;
                        false -> {error, {unknown_ranch_ref, RanchRef}}
                    end
            end
    end.

shares_known_ranch_listener(#listener{
    node = Node, protocol = Protocol, ip_address = Addr, port = Port
}) ->
    lists:any(
        fun(#listener{node = N, protocol = P, ip_address = A, port = Pt}) ->
            N =:= Node andalso P =:= Protocol andalso Pt =:= Port andalso A =/= Addr andalso
                is_known_ranch_ref(rabbit_networking:ranch_ref(A, Pt))
        end,
        rabbit_networking:node_client_listeners(Node)
    ).

is_known_ranch_ref(RanchRef) ->
    try
        lists:keymember(RanchRef, 1, ranch_server:get_listener_sups())
    catch
        error:badarg -> false
    end.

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
