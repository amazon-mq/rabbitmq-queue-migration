%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% A supervisor with one child, for rqm_pool_tests.

-module(rqm_pool_tests_sup).

-behaviour(supervisor).

-export([init/1]).

init(ChildSpec) ->
    {ok, {#{strategy => one_for_one, intensity => 0, period => 1}, [ChildSpec]}}.
