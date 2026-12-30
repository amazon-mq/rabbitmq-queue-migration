%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% The request body of a start or compatibility check, and the migration
%% options it gives.
-module(rqm_mgmt_options).

-export([
    parse_migration_options/2,
    parse_options_from_body/1
]).

%% Exported for testing
-ifdef(TEST).
-export([
    parse_all_options/2,
    decode_body/1,
    maybe_parse_json_body/2
]).
-endif.

-include("rqm.hrl").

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
        <<"set_default_queue_type">>,
        <<"mode">>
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
        fun parse_set_default_queue_type/2,
        fun parse_mode/2
    ],
    Parsed = lists:foldl(
        fun
            (Parser, {ok, Opts}) -> Parser(Json, Opts);
            (_Parser, {error, _} = Error) -> Error
        end,
        {ok, Opts0},
        Parsers
    ),
    check_parsed(Parsed).

%% The options that must agree, checked as rqm:start/1's are.
check_parsed({ok, Opts} = Parsed) ->
    case rqm_validation:check_options(Opts) of
        ok -> Parsed;
        {error, {invalid_option, Reason}} -> {error, Reason}
    end;
check_parsed({error, _} = Error) ->
    Error.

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
            queue_names_option(lists:all(fun is_binary/1, Names), Names, Opts);
        _ ->
            invalid_option(<<"queue_names">>, <<"must be a list of queue names">>)
    end.

queue_names_option(true, Names, Opts) ->
    QueueNames = [rqm_util:to_unicode(N) || N <- Names],
    {ok, Opts#{queue_names => QueueNames}};
queue_names_option(false, _Names, _Opts) ->
    invalid_option(<<"queue_names">>, <<"must be a list of strings">>).

parse_tolerance(Json, Opts) ->
    case maps:get(<<"tolerance">>, Json, undefined) of
        undefined ->
            {ok, Opts};
        V when is_number(V), V >= ?MIN_TOLERANCE_PERCENT, V =< ?MAX_TOLERANCE_PERCENT ->
            {ok, Opts#{tolerance => float(V)}};
        _ ->
            invalid_option(<<"tolerance">>, <<"must be a number between 0.0 and 100.0">>)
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

parse_mode(Json, Opts) ->
    case maps:get(<<"mode">>, Json, undefined) of
        undefined -> {ok, Opts};
        <<"safe">> -> {ok, Opts#{mode => safe}};
        <<"unsafe">> -> {ok, Opts#{mode => unsafe}};
        _ -> invalid_option(<<"mode">>, <<"must be \"safe\" or \"unsafe\"">>)
    end.

invalid_option(Option, Detail) ->
    {error, <<"Invalid value for option '", Option/binary, "': ", Detail/binary>>}.
