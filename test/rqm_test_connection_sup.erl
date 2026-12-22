%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% A stand-in for a ranch connection supervisor, such as
%% rabbit_connection_sup, whose one child traps exits as a reader does, for
%% unit_SUITE (#331).

-module(rqm_test_connection_sup).

-behaviour(supervisor).

-export([start/0, start_reader/0, init/1]).

%% Starts the supervisor unlinked, and returns it and its reader.
start() ->
    Self = self(),
    Starter = spawn(fun() ->
        {ok, Sup} = supervisor:start_link(?MODULE, []),
        true = unlink(Sup),
        [{reader, Reader, worker, _}] = supervisor:which_children(Sup),
        Self ! {?MODULE, Sup, Reader}
    end),
    receive
        {?MODULE, Sup, Reader} -> {Sup, Reader}
    after 5000 -> error({not_started, Starter})
    end.

start_reader() ->
    {ok,
        proc_lib:spawn_link(fun() ->
            process_flag(trap_exit, true),
            reader_loop()
        end)}.

%% Ignores its supervisor's exit, as a reader blocked in authentication does.
reader_loop() ->
    receive
        _ -> reader_loop()
    end.

init([]) ->
    {ok,
        {#{strategy => one_for_one, intensity => 0, period => 1}, [
            #{id => reader, start => {?MODULE, start_reader, []}, restart => temporary}
        ]}}.
