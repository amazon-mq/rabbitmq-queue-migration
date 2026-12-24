%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

-module(rqm_shovel).

-include("rqm.hrl").

-include_lib("kernel/include/logger.hrl").
-include_lib("rabbit/include/amqqueue.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").

%% How long to wait for the dynamic shovel supervisor's children.
-ifdef(TEST).
-define(CHILDREN_TIMEOUT_MS, 500).
-else.
-define(CHILDREN_TIMEOUT_MS, ?THIRTY_SECONDS_MS).
-endif.

-export([
    create_and_verify/3,
    verify_started/2,
    build_definition/4,
    cleanup/2,
    stop_if_running/2,
    stop_if_running_here/2,
    running_dynamic_shovels/0
]).

-ifdef(TEST).
-export([create_with_retry/4]).
-endif.

%% @doc Create shovel and verify it starts, with retry logic
-spec create_and_verify(binary(), binary(), list()) -> ok.
create_and_verify(VHost, ShovelName, ShovelDef) ->
    ok = create_with_retry(VHost, ShovelName, ShovelDef, 10),
    verify_first_attempt(VHost, ShovelName, ShovelDef).

verify_first_attempt(VHost, ShovelName, ShovelDef) ->
    handle_verify_result(
        verify_started(VHost, ShovelName, 10, 500),
        VHost,
        ShovelName,
        ShovelDef,
        first_attempt
    ).

handle_verify_result(ok, _VHost, _ShovelName, _ShovelDef, _Attempt) ->
    ok;
handle_verify_result(
    {error, shovel_not_started}, VHost, ShovelName, ShovelDef, first_attempt
) ->
    ?LOG_WARNING("rqm: shovel ~ts failed to start, retrying with longer timeout", [ShovelName]),
    cleanup(ShovelName, VHost),
    ok = create_with_retry(VHost, ShovelName, ShovelDef, 10),
    handle_verify_result(
        verify_started(VHost, ShovelName, 20, 500),
        VHost,
        ShovelName,
        ShovelDef,
        second_attempt
    );
handle_verify_result({error, shovel_not_started}, _VHost, ShovelName, _ShovelDef, second_attempt) ->
    ?LOG_ERROR("rqm: shovel ~ts failed to start after retry", [ShovelName]),
    error({shovel_not_started, ShovelName}).

%% @doc Create a shovel with retry logic for transient failures
-spec create_with_retry(binary(), binary(), list(), non_neg_integer()) -> ok.
create_with_retry(_VHost, ShovelName, _ShovelDef, 0) ->
    ?LOG_ERROR("rqm: failed to create shovel ~ts after all retries", [ShovelName]),
    error({shovel_creation_failed, ShovelName});
create_with_retry(VHost, ShovelName, ShovelDef, Retries) ->
    case
        in_own_process(fun() ->
            rabbit_runtime_parameters:set(
                VHost, <<"shovel">>, ShovelName, ShovelDef, ?RQM_ACTING_USER
            )
        end)
    of
        ok ->
            ok;
        {'EXIT', Reason} ->
            ?LOG_WARNING(
                "rqm: exception creating shovel ~ts: ~tp, retrying (~p attempts left)",
                [ShovelName, Reason, Retries - 1]
            ),
            timer:sleep(1000),
            %% No retry follows the last attempt; the caller's cleanup clears it.
            ok = maybe_clear_after_failed_start(VHost, ShovelName, Retries - 1),
            create_with_retry(VHost, ShovelName, ShovelDef, Retries - 1);
        Other ->
            ?LOG_WARNING(
                "rqm: unexpected result creating shovel ~ts: ~tp, retrying (~p attempts left)",
                [ShovelName, Other, Retries - 1]
            ),
            timer:sleep(1000),
            create_with_retry(VHost, ShovelName, ShovelDef, Retries - 1)
    end.

%% set/5 stores the parameter before it starts the shovel, and setting a stored
%% parameter to the same value starts nothing. Clear what a raise left behind,
%% so that the retry starts the shovel (#223).
maybe_clear_after_failed_start(_VHost, _ShovelName, 0) ->
    ok;
maybe_clear_after_failed_start(VHost, ShovelName, _RetriesLeft) ->
    case
        in_own_process(fun() ->
            rabbit_runtime_parameters:clear(VHost, <<"shovel">>, ShovelName, ?RQM_ACTING_USER)
        end)
    of
        ok ->
            ok;
        {error_string, _} = NotStored ->
            ?LOG_DEBUG("rqm: clearing shovel ~ts after a failed start: ~tp", [ShovelName, NotStored]),
            ok;
        Other ->
            ?LOG_WARNING(
                "rqm: could not clear shovel ~ts after a failed start, so its retry may not "
                "start it: ~tp",
                [ShovelName, Other]
            ),
            ok
    end.

%% @doc Build shovel definition for message migration
-spec build_definition(binary(), binary(), non_neg_integer(), binary()) -> list().
build_definition(SourceQueueName, DestQueueName, MessageCount, VHost) ->
    SrcDestUri = <<"amqp:///", (encode_vhost(VHost))/binary>>,
    Prefetch = calculate_prefetch(MessageCount),
    [
        {<<"src-uri">>, SrcDestUri},
        {<<"dest-uri">>, SrcDestUri},
        {<<"src-queue">>, SourceQueueName},
        {<<"dest-queue">>, DestQueueName},
        {<<"ack-mode">>, <<"on-confirm">>},
        {<<"src-delete-after">>, <<"never">>},
        {<<"prefetch-count">>, Prefetch}
    ].

%% Percent-encode every byte of the vhost name except the URI unreserved
%% characters. amqp_uri decodes only %XX sequences, so a vhost such as
%% "my vhost" must not have its space written as "+", which quote_plus does.
-spec encode_vhost(binary()) -> binary().
encode_vhost(VHost) ->
    <<<<(encode_vhost_byte(B))/binary>> || <<B>> <= VHost>>.

encode_vhost_byte(B) when
    (B >= $A andalso B =< $Z) orelse
        (B >= $a andalso B =< $z) orelse
        (B >= $0 andalso B =< $9) orelse
        B =:= $- orelse B =:= $. orelse B =:= $_ orelse B =:= $~
->
    <<B>>;
encode_vhost_byte(B) ->
    <<$%, (hex_digit(B bsr 4)), (hex_digit(B band 16#0F))>>.

hex_digit(N) when N < 10 -> $0 + N;
hex_digit(N) -> $A + N - 10.

-spec calculate_prefetch(non_neg_integer()) -> pos_integer().
calculate_prefetch(MessageCount) ->
    MaxPrefetch = rqm_config:shovel_prefetch_count(),
    if
        %% Each is kept within 1..MaxPrefetch: a prefetch of 0 means no
        %% limit (#310).
        MessageCount =< 128 ->
            min(MaxPrefetch, max(1, MessageCount div 4));
        MessageCount =< 500 ->
            max(1, MaxPrefetch div 2);
        true ->
            MaxPrefetch
    end.

%% @doc Verify that a shovel actually started and is running
-spec verify_started(binary(), binary()) -> ok | {error, shovel_not_started}.
verify_started(VHost, ShovelName) ->
    verify_started(VHost, ShovelName, 10, 500).

-spec verify_started(binary(), binary(), non_neg_integer(), non_neg_integer()) ->
    ok | {error, shovel_not_started}.
verify_started(_VHost, ShovelName, 0, _Delay) ->
    ?LOG_ERROR("rqm: shovel ~ts never started after all attempts", [ShovelName]),
    {error, shovel_not_started};
verify_started(VHost, ShovelName, Attempts, Delay) ->
    ShovelFullName = {VHost, ShovelName},
    case rabbit_shovel_status:lookup(ShovelFullName) of
        not_found ->
            ?LOG_DEBUG("rqm: shovel ~ts not found in status, retrying (~p attempts left)", [
                ShovelName, Attempts - 1
            ]),
            timer:sleep(Delay),
            verify_started(VHost, ShovelName, Attempts - 1, Delay);
        StatusProplist ->
            Info = proplists:get_value(info, StatusProplist),
            case Info of
                %% `rabbit_shovel_status:info()` has `starting` as a bare atom.
                starting ->
                    ?LOG_DEBUG("rqm: shovel ~ts verified in state starting", [ShovelName]),
                    ok;
                {State, _Opts} when State =:= starting; State =:= running ->
                    ?LOG_DEBUG("rqm: shovel ~ts verified in state ~p", [ShovelName, State]),
                    ok;
                {State, _Opts} ->
                    ?LOG_ERROR("rqm: shovel ~ts in unexpected state ~p", [ShovelName, State]),
                    {error, shovel_not_started};
                _ ->
                    %% The status entry exists but is not yet populated with a
                    %% state tuple. This is normal immediately after the shovel is
                    %% declared; it becomes available within a poll or two.
                    ?LOG_DEBUG(
                        "rqm: shovel ~ts status not ready yet, retrying (~p attempts left)", [
                            ShovelName, Attempts - 1
                        ]
                    ),
                    timer:sleep(Delay),
                    verify_started(VHost, ShovelName, Attempts - 1, Delay)
            end
    end.

%% @doc Clean up a migration shovel. Never raises.
-spec cleanup(binary(), binary()) -> ok.
cleanup(ShovelName, VHost) ->
    case lookup_for_cleanup(VHost, ShovelName) of
        not_found ->
            ?LOG_ERROR(
                "rqm: shovel ~ts not found during cleanup - this indicates a problem",
                [ShovelName]
            ),
            stop_if_running(VHost, ShovelName);
        _FoundOrUnknown ->
            case
                in_own_process(fun() ->
                    rabbit_runtime_parameters:clear(
                        VHost, <<"shovel">>, ShovelName, ?RQM_ACTING_USER
                    )
                end)
            of
                ok ->
                    ?LOG_DEBUG("rqm: cleaned up shovel ~ts", [ShovelName]),
                    ok;
                {'EXIT', {noproc, _}} ->
                    ?LOG_DEBUG("rqm: shovel ~ts already cleaned up (noproc)", [ShovelName]),
                    stop_if_cleared_but_running(VHost, ShovelName);
                {'EXIT', Reason} ->
                    ?LOG_WARNING("rqm: exception cleaning up shovel ~ts: ~tp", [
                        ShovelName, Reason
                    ]),
                    stop_if_cleared_but_running(VHost, ShovelName);
                Other ->
                    ?LOG_WARNING("rqm: unexpected result cleaning up shovel ~ts: ~tp", [
                        ShovelName, Other
                    ]),
                    stop_if_cleared_but_running(VHost, ShovelName)
            end
    end.

%% cleanup/2 runs in after clauses, so it must not raise (#269). A lookup
%% that raises cannot tell whether the parameter exists, so the clear is
%% still tried: a shovel left declared would go on moving messages.
lookup_for_cleanup(VHost, ShovelName) ->
    try
        rabbit_runtime_parameters:lookup(VHost, <<"shovel">>, ShovelName)
    catch
        Class:Reason ->
            ?LOG_WARNING("rqm: could not look up shovel ~ts during cleanup: ~tp:~tp", [
                ShovelName, Class, Reason
            ]),
            unknown
    end.

%% clear/4 deletes the parameter before it stops the shovel, so a clear that
%% raised can leave the shovel running with no parameter (#214).
stop_if_cleared_but_running(VHost, ShovelName) ->
    case catch rabbit_runtime_parameters:lookup(VHost, <<"shovel">>, ShovelName) of
        not_found -> stop_if_running(VHost, ShovelName);
        _ -> ok
    end.

%% @doc Stop a migration shovel that has no parameter, if one is running.
%% A shovel whose parameter was deleted first can still be running, and
%% clearing a missing parameter stops nothing (#214). Whether it runs is
%% decided by the dynamic shovel supervisor's children, which its status
%% table, holding stale entries and emptied by a restart, cannot tell. Never
%% raises; takes the shovel lock and logs only when a child exists.
%%
%% The supervisor is mirrored: its children are listed, and stopped, from
%% any node it runs on. If it is not running on this node, as after it
%% crashed here and another node restarted this node's shovels, the stop
%% runs on another node where it does (#249).
-spec stop_if_running(binary(), binary()) -> ok.
stop_if_running(VHost, ShovelName) ->
    case stop_if_running_here(VHost, ShovelName) of
        ok ->
            ok;
        no_supervisor ->
            stop_from_other_node(VHost, ShovelName, rabbit_nodes:list_running() -- [node()])
    end.

stop_from_other_node(_VHost, ShovelName, []) ->
    ?LOG_WARNING(
        "rqm: could not tell whether shovel ~ts, which has no parameter, is running: "
        "no node runs the dynamic shovel supervisor",
        [ShovelName]
    );
stop_from_other_node(VHost, ShovelName, [Node | Rest]) ->
    try
        erpc:call(
            Node, ?MODULE, stop_if_running_here, [VHost, ShovelName], 2 * ?CHILDREN_TIMEOUT_MS
        )
    of
        ok -> ok;
        no_supervisor -> stop_from_other_node(VHost, ShovelName, Rest)
    catch
        error:{erpc, timeout} ->
            %% The stop may still be running there, for example waiting for
            %% the shovel lock; a second one elsewhere would race it.
            ?LOG_WARNING(
                "rqm: stopping shovel ~ts from node ~tp did not finish in time; "
                "it may still be stopping",
                [ShovelName, Node]
            );
        Class:Reason ->
            ?LOG_WARNING(
                "rqm: could not stop shovel ~ts from node ~tp: ~tp:~tp",
                [ShovelName, Node, Class, Reason]
            ),
            stop_from_other_node(VHost, ShovelName, Rest)
    end.

%% stop_if_running/2 through this node's shovel supervisor. Returns
%% no_supervisor if it is not running here.
-spec stop_if_running_here(binary(), binary()) -> ok | no_supervisor.
stop_if_running_here(VHost, ShovelName) ->
    Name = {VHost, ShovelName},
    case
        with_timeout(
            fun() -> mirrored_supervisor:which_children(rabbit_shovel_dyn_worker_sup_sup) end,
            ?CHILDREN_TIMEOUT_MS
        )
    of
        {ok, Children} when is_list(Children) ->
            case [Pid || {Id, Pid, _, _} <- Children, is_pid(Pid), child_of(Id, Name)] of
                [] ->
                    ok;
                [_ | _] ->
                    stop_running_child(Name)
            end;
        {'EXIT', {Reason, _}} when
            Reason =:= noproc;
            Reason =:= normal;
            Reason =:= shutdown;
            Reason =:= killed;
            Reason =:= nodedown;
            element(1, Reason) =:= shutdown;
            element(1, Reason) =:= nodedown
        ->
            %% As mirrored_supervisor takes a supervisor that is gone, or
            %% going.
            no_supervisor;
        Failed ->
            ?LOG_WARNING(
                "rqm: could not tell whether shovel ~ts, which has no parameter, is running: ~tp",
                [ShovelName, Failed]
            ),
            ok
    end.

%% A dynamic shovel's child id; 3.13 also uses a temporary form.
%% The dynamic shovels running anywhere in the cluster, as {VHost, Name}, or
%% unknown if this node's shovel supervisor does not answer.
-spec running_dynamic_shovels() -> {ok, [{binary(), binary()}]} | unknown.
running_dynamic_shovels() ->
    case
        with_timeout(
            fun() -> mirrored_supervisor:which_children(rabbit_shovel_dyn_worker_sup_sup) end,
            ?CHILDREN_TIMEOUT_MS
        )
    of
        {ok, Children} when is_list(Children) ->
            {ok,
                lists:usort([
                    Key
                 || {Id, Pid, _, _} <- Children,
                    is_pid(Pid),
                    {VHost, Name} = Key <- [shovel_key(Id)],
                    is_binary(VHost),
                    is_binary(Name)
                ])};
        _ ->
            unknown
    end.

shovel_key({_, {_, _} = Key}) -> Key;
shovel_key({_, _} = Key) -> Key;
shovel_key(_) -> undefined.

child_of(Name, Name) -> true;
child_of({_, Name}, Name) -> true;
child_of(_, _) -> false.

stop_running_child(Name = {_, ShovelName}) ->
    case in_own_process(fun() -> rabbit_shovel_dyn_worker_sup_sup:stop_child(Name) end) of
        ok ->
            ?LOG_WARNING("rqm: stopped shovel ~ts, which had no parameter", [ShovelName]);
        Other ->
            ?LOG_WARNING(
                "rqm: could not stop shovel ~ts, which has no parameter: ~tp",
                [ShovelName, Other]
            )
    end,
    ok.

%% Run Fun in a process of its own, killed if it takes longer than Timeout.
with_timeout(Fun, Timeout) ->
    Caller = self(),
    Ref = make_ref(),
    {Pid, MRef} = spawn_monitor(fun() -> Caller ! {Ref, catch Fun()} end),
    receive
        {Ref, Result} ->
            erlang:demonitor(MRef, [flush]),
            case Result of
                {'EXIT', _} -> Result;
                _ -> {ok, Result}
            end;
        {'DOWN', MRef, process, Pid, Reason} ->
            {'EXIT', Reason}
    after Timeout ->
        exit(Pid, kill),
        receive
            {'DOWN', MRef, process, Pid, _} -> ok
        end,
        %% Its result can have arrived just before it was killed.
        receive
            {Ref, _} -> ok
        after 0 -> ok
        end,
        timeout
    end.

%% The shovel plugin takes a cluster-wide lock, shared by every dynamic shovel,
%% in the calling process to start or stop a shovel, and does not release it
%% if the call raises, as the 3.13 mirrored_supervisor race makes it do. A
%% process that catches the raise and carries on, as a migration child does,
%% then blocks every shovel start and stop in the cluster (#211). Run such
%% calls in a short-lived process instead, so that a lock left behind is
%% released when it exits. It is linked, so that a caller that is killed
%% still takes the call with it; a raise is caught and returned as
%% {'EXIT', Reason}, as `catch` would, so it never reaches the link. The
%% caller must not trap exits.
-spec in_own_process(fun(() -> Result)) -> Result | {'EXIT', term()}.
in_own_process(Fun) ->
    Caller = self(),
    Ref = make_ref(),
    _ = spawn_link(fun() -> Caller ! {Ref, catch Fun()} end),
    receive
        {Ref, Result} -> Result
    end.
