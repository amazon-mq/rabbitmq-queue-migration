%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

-module(rqm_db_queue).

-include("rabbitmq.hrl").

-export([get_all_by_vhost_and_type/2]).

-define(MNESIA_TABLE, rabbit_queue).
-define(MNESIA_DURABLE_TABLE, rabbit_durable_queue).
-define(KHEPRI_WILDCARD_STAR_STAR, #if_path_matches{regex = any}).

-spec get_all_by_vhost_and_type(VHostName, Type) -> [Queue] when
    VHostName :: vhost:name(),
    Type :: atom(),
    Queue :: amqqueue:amqqueue().
get_all_by_vhost_and_type(VHostName, Type) ->
    Pattern = pattern_match_on_name_and_type(rabbit_misc:r(VHostName, queue), Type),
    rabbit_khepri:handle_fallback(
        #{
            mnesia => fun() -> get_all_by_pattern_in_mnesia(Pattern) end,
            khepri => fun() -> get_all_by_pattern_in_khepri(Pattern) end
        }
    ).

get_all_by_pattern_in_mnesia(Pattern) ->
    rabbit_db:list_in_mnesia(?MNESIA_TABLE, Pattern).

get_all_by_pattern_in_khepri(Pattern) ->
    rabbit_db:list_in_khepri(
        khepri_queues_path() ++
            [
                rabbit_khepri:if_has_data([
                    ?KHEPRI_WILDCARD_STAR_STAR, #if_data_matches{pattern = Pattern}
                ])
            ]
    ).

-spec pattern_match_on_name_and_type(Name, Type) -> Pattern when
    Name :: rabbit_amqqueue:name() | ets:match_pattern(),
    Type :: atom(),
    Pattern :: amqqueue_pattern().
pattern_match_on_name_and_type(Name, Type) ->
    #amqqueue{name = Name, type = Type, _ = '_'}.

khepri_queues_path() ->
    [?MODULE, queues].
