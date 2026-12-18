%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% @doc Plugin application callback module.
%%
%% start/2 is intentionally kept thin: it calls rqm_config:setup_defaults/0
%% (idempotent application:set_env calls), creates the migration id clock
%% (rqm_util:init_migration_id_clock/0) and starts rqm_sup. All Mnesia
%% table setup is handled asynchronously by rqm_init_state under rqm_sup,
%% so this module never blocks on broker boot.
%%
%% If any of that fails (rqm_sup:start_link/0 returns `ignore` or
%% `{error, _}`, or the body raises), the failure is logged and start/2
%% starts a supervisor with no children instead, from this module's
%% supervisor init/1, and returns `{ok, Pid}` for it. The application then
%% counts as started, so the broker keeps running, but rqm_init_state is not,
%% so every HTTP route returns 503 with status `unavailable`
%% (rqm_mgmt:service_available/2) and a migration start on another node is
%% refused by its plugin readiness check. `ignore` is not a valid return
%% from an application's start/2: the application master reports it as
%% `bad_return`, the application fails to start and RabbitMQ stops the
%% node. Recovery is `rabbitmq-plugins disable rabbitmq_queue_migration`
%% followed by `rabbitmq-plugins enable rabbitmq_queue_migration`.

-module(rqm_app).

-include_lib("kernel/include/logger.hrl").

-behaviour(application).
-behaviour(supervisor).

-export([start/2, stop/1]).

-export([init/1]).

-spec start(application:start_type(), term()) ->
    {ok, pid()} | {error, term()}.
start(_Type, _StartArgs) ->
    case start_plugin() of
        {ok, Pid} ->
            {ok, Pid};
        failed ->
            start_unavailable()
    end.

-spec stop(term()) -> ok.
stop(_State) ->
    ok.

%% The supervisor started when the plugin fails to start. It has no
%% children.
-spec init(unavailable) ->
    {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init(unavailable) ->
    {ok, {#{strategy => one_for_one}, []}}.

start_plugin() ->
    try
        ok = rqm_config:setup_defaults(),
        ok = rqm_util:init_migration_id_clock(),
        case rqm_sup:start_link() of
            {ok, Pid} ->
                {ok, Pid};
            ignore ->
                ?LOG_ERROR("rqm: rqm_sup:start_link/0 returned `ignore`"),
                failed;
            {error, Reason} ->
                ?LOG_ERROR(
                    "rqm: rqm_sup:start_link/0 returned {error, ~tp}",
                    [Reason]
                ),
                failed
        end
    catch
        Class:CaughtReason:Stack ->
            ?LOG_ERROR(
                "rqm: application start raised ~tp:~tp~n~tp",
                [Class, CaughtReason, Stack]
            ),
            failed
    end.

start_unavailable() ->
    case supervisor:start_link(?MODULE, unavailable) of
        {ok, Pid} ->
            ?LOG_ERROR(
                "rqm: the plugin failed to start and is unavailable; the "
                "broker keeps running. To retry, run `rabbitmq-plugins "
                "disable rabbitmq_queue_migration` then `rabbitmq-plugins "
                "enable rabbitmq_queue_migration`."
            ),
            {ok, Pid};
        {error, Reason} ->
            ?LOG_ERROR(
                "rqm: could not start the plugin's empty supervisor: ~tp",
                [Reason]
            ),
            {error, Reason}
    end.
