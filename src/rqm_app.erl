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
%% `{error, _}`, or the body raises) while the broker is booting, the
%% failure is logged and start/2 starts a supervisor with no children
%% instead, from this module's supervisor init/1, and returns `{ok, Pid}`
%% for it. The application then
%% counts as started, so the broker keeps running, but rqm_init_state is not.
%% start/2 records the failure in a persistent_term (?START_FAILURE_KEY),
%% cleared by a successful start and by stop/1, so every HTTP route returns
%% 503 with status `failed` and the error (rqm_mgmt:service_available/2,
%% rqm_init_state:start_failure_detail/0), the readiness check reports this
%% node `failed`, and a migration start on another node is refused by its
%% plugin readiness check. Recovery is `rabbitmq-plugins
%% disable rabbitmq_queue_migration` followed by `rabbitmq-plugins enable
%% rabbitmq_queue_migration`.
%%
%% Once the broker has booted, for example on `rabbitmq-plugins enable`,
%% start/2 returns `{error, Reason}` instead: the command then fails with
%% `could_not_start` and the node keeps running, so the operator sees the
%% failure and can enable the plugin again once its cause is fixed.
%%
%% `ignore` is not a valid return from an application's start/2: the
%% application master reports it as `bad_return` and the application fails
%% to start. At broker boot RabbitMQ then stops the node; on
%% `rabbitmq-plugins enable` the command fails with `could_not_start`.

-module(rqm_app).

-include("rqm.hrl").
-include_lib("kernel/include/logger.hrl").

-behaviour(application).
-behaviour(supervisor).

-export([start/2, stop/1]).

-export([init/1]).

-spec start(application:start_type(), term()) ->
    {ok, pid()} | {error, term()}.
start(_Type, _StartArgs) ->
    StartedAt = erlang:system_time(millisecond),
    _ = persistent_term:erase(?START_FAILURE_KEY),
    case start_plugin() of
        {ok, Pid} ->
            {ok, Pid};
        {failed, Reason} ->
            start_failed(broker_booting(), StartedAt, Reason)
    end.

start_failed(true, StartedAt, Reason) ->
    start_unavailable(StartedAt, Reason);
start_failed(false, _StartedAt, Reason) ->
    {error, Reason}.

-spec stop(term()) -> ok.
stop(_State) ->
    _ = persistent_term:erase(?START_FAILURE_KEY),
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
                {failed, rqm_sup_ignored};
            {error, Reason} ->
                ?LOG_ERROR(
                    "rqm: rqm_sup:start_link/0 returned {error, ~tp}",
                    [Reason]
                ),
                {failed, Reason}
        end
    catch
        Class:CaughtReason:Stack ->
            ?LOG_ERROR(
                "rqm: application start raised ~tp:~tp~n~tp",
                [Class, CaughtReason, Stack]
            ),
            {failed, {Class, CaughtReason}}
    end.

%% Whether the broker is still booting: plugins are started in its
%% postlaunch phase, before it reports ready. If that cannot be told,
%% assume it is, so that the node keeps running.
broker_booting() ->
    try
        rabbit:is_booting()
    catch
        _:_ -> true
    end.

%% The failure is recorded before the supervisor starts, so that no request
%% in between sees the plugin as only busy.
start_unavailable(StartedAt, Reason) ->
    ok = persistent_term:put(?START_FAILURE_KEY, #{
        started_at => StartedAt,
        failed_at => erlang:system_time(millisecond),
        error => Reason
    }),
    case supervisor:start_link(?MODULE, unavailable) of
        {ok, Pid} ->
            ?LOG_ERROR(
                "rqm: the plugin failed to start and is unavailable; the "
                "broker keeps running. To retry, run `rabbitmq-plugins "
                "disable rabbitmq_queue_migration` then `rabbitmq-plugins "
                "enable rabbitmq_queue_migration`."
            ),
            {ok, Pid};
        {error, SupReason} ->
            _ = persistent_term:erase(?START_FAILURE_KEY),
            ?LOG_ERROR(
                "rqm: could not start the plugin's empty supervisor: ~tp",
                [SupReason]
            ),
            {error, SupReason}
    end.
