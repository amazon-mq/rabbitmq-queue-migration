%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% The compatibility check endpoints, POST /check/:vhost and
%% /check-all-vhosts.
-module(rqm_mgmt_check).

-export([
    accept_compatibility_check/3,
    do_accept_compatibility_check/3
]).

%% Exported for testing
-ifdef(TEST).
-export([
    format_queue_checks/1,
    format_readiness/1,
    compatibility_check_scope/1
]).
-endif.

-include("rqm.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").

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
    case rqm_mgmt_options:parse_options_from_body(ReqData) of
        {ok, OptsMap} ->
            run_compatibility_check(VHost, OptsMap, ReqData, {EndpointType, Context});
        {error, Reason} ->
            ErrorJson = rabbit_json:encode(#{error => bad_request, reason => Reason}),
            rqm_mgmt_reply:bad_request(ErrorJson, ReqData, ContextArg)
    end.

run_compatibility_check(all_vhosts, OptsMap, ReqData, {EndpointType, Context}) ->
    AllVhosts = rabbit_vhost:list(),
    ClusterResults = rqm_checks:cluster_check_results(OptsMap),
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
        vhost => rqm_mgmt_json:json_text(VHost),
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
    #{
        name => rqm_mgmt_json:json_text(Name),
        vhost => rqm_mgmt_json:json_text(VHost),
        compatible => true,
        issues => []
    };
format_queue_result({#resource{name = Name, virtual_host = VHost}, {unsuitable, Issues}}) ->
    #{
        name => rqm_mgmt_json:json_text(Name),
        vhost => rqm_mgmt_json:json_text(VHost),
        compatible => false,
        issues => [format_issue(I) || I <- Issues]
    }.

format_issue({exclusive, Reason}) ->
    #{type => <<"exclusive">>, reason => list_to_binary(Reason)};
format_issue({Type, Reason}) when is_atom(Type), is_list(Reason) ->
    #{type => atom_to_binary(Type, utf8), reason => list_to_binary(Reason)};
format_issue({unsupported_argument, ArgName, Reason}) ->
    #{type => <<"unsupported_argument">>, argument => ArgName, reason => list_to_binary(Reason)}.
