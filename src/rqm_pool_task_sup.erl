%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% @doc The supervisor of an rqm_pool's task processes (#301).
%%
%% Each task is a temporary child, started by the pool when one of its slots
%% is free and never restarted. The tasks belong to this supervisor rather
%% than to the pool, so that they outlive a crash of the pool, which adopts
%% them again when it restarts, and so that a shutdown of the plugin always
%% ends them: each running task is asked to stop, and killed if it is still
%% running after ?TASK_SHUTDOWN_MS.

-module(rqm_pool_task_sup).

-behaviour(supervisor).

-export([start_link/1, start_task/1]).

-export([init/1]).

-ifdef(TEST).
-export([task_shutdown_ms/0]).
-endif.

-ifdef(TEST).
-define(TASK_SHUTDOWN_MS, 500).
-else.
-define(TASK_SHUTDOWN_MS, 5000).
-endif.

-spec start_link(atom()) -> {ok, pid()} | {error, term()}.
start_link(Name) when is_atom(Name) ->
    supervisor:start_link({local, Name}, ?MODULE, []).

%% Runs Fun in a new process linked to this supervisor. The process sets
%% worker_pool_worker, as a worker_pool worker does: see rqm_pool.
-spec start_task(fun(() -> term())) -> {ok, pid()}.
start_task(Fun) ->
    {ok,
        proc_lib:spawn_link(fun() ->
            put(worker_pool_worker, true),
            Fun()
        end)}.

-ifdef(TEST).
task_shutdown_ms() ->
    ?TASK_SHUTDOWN_MS.
-endif.

init([]) ->
    %% Temporary children are never restarted, so the restart limit never
    %% applies.
    SupFlags = #{strategy => simple_one_for_one, intensity => 0, period => 1},
    Task = #{
        id => rqm_pool_task,
        start => {?MODULE, start_task, []},
        restart => temporary,
        shutdown => ?TASK_SHUTDOWN_MS,
        type => worker,
        modules => [?MODULE]
    },
    {ok, {SupFlags, [Task]}}.
