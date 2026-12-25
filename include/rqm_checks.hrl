%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

%% Shared by the migration check modules. Include after rqm.hrl.

%% How long a check waits for one node or queue to answer. A healthy node or
%% queue answers these calls in milliseconds; this only bounds a hung one.
%% QUEUE_ASK_MARGIN_MS is how much longer than one call the disk check waits
%% for all of its queues to report (#254).
-ifdef(TEST).
-define(CHECK_CALL_TIMEOUT_MS, 500).
-define(QUEUE_ASK_MARGIN_MS, 500).
-else.
-define(CHECK_CALL_TIMEOUT_MS, ?THIRTY_SECONDS_MS).
-define(QUEUE_ASK_MARGIN_MS, 5000).
-endif.

%% How long a check waits for a node to report a status of its own (the
%% shovel supervisor, the plugin), in TEST builds too.
-define(STATUS_CALL_TIMEOUT_MS, 5000).
