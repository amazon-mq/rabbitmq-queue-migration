%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% The HTTP API's error replies.
-module(rqm_mgmt_reply).

-export([
    bad_request/3,
    conflict_reply/5,
    not_found_reply/2
]).

bad_request(ErrorJson, ReqData, {EndpointType, Context}) ->
    ReqData2 = cowboy_req:set_resp_body(ErrorJson, ReqData),
    ReqData3 = cowboy_req:reply(400, #{<<"content-type">> => <<"application/json">>}, ReqData2),
    {stop, ReqData3, {EndpointType, Context}}.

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
