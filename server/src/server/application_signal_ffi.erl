-module(application_signal_ffi).
-behaviour(gen_event).

-export([
    install_sigterm_handler/1,
    uninstall_sigterm_handler/1,
    init/1,
    handle_event/2,
    handle_call/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

%% Replace Erlang's default erl_signal_handler so SIGTERM triggers our orderly
%% root-supervisor shutdown before calling init:stop/1 instead of racing with
%% erl_signal_handler's immediate init:stop/0. All other signals are delegated
%% to erl_signal_handler.
install_sigterm_handler(Callback) ->
    Id = {?MODULE, make_ref()},
    case gen_event:swap_handler(
        erl_signal_server,
        {erl_signal_handler, swap},
        {Id, Callback}
    ) of
        ok ->
            {ok, {swapped, Id}};
        {error, module_not_found} ->
            case gen_event:add_handler(erl_signal_server, Id, Callback) of
                ok -> {ok, {added, Id}};
                {'EXIT', Reason} -> {error, Reason};
                {error, Reason} -> {error, Reason}
            end;
        {'EXIT', Reason} ->
            {error, Reason};
        {error, Reason} ->
            {error, Reason}
    end.

uninstall_sigterm_handler({swapped, Id}) ->
    _ = gen_event:swap_handler(
        erl_signal_server,
        {Id, swap},
        {erl_signal_handler, []}
    ),
    nil;
uninstall_sigterm_handler({added, Id}) ->
    _ = gen_event:delete_handler(erl_signal_server, Id, normal),
    nil.

init({Callback, _PreviousState}) ->
    {ok, Callback};
init(Callback) ->
    {ok, Callback}.

handle_event(sigterm, Callback) ->
    spawn(fun() -> Callback() end),
    {ok, Callback};
handle_event(Signal, Callback) ->
    _ = erl_signal_handler:handle_event(Signal, #{}),
    {ok, Callback}.

handle_call(_Request, Callback) ->
    {ok, ok, Callback}.

handle_info(_Info, Callback) ->
    {ok, Callback}.

terminate(_Reason, _Callback) ->
    ok.

code_change(_OldVsn, Callback, _Extra) ->
    {ok, Callback}.
