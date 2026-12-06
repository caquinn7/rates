-module(process_test_ffi).
-export([monitored_processes/1, monitoring_processes/1, linked_processes/1, mailbox_size/1, has_process_down/2, owned_ets_tables/0]).

monitored_processes(Pid) ->
    {monitors, Monitors} = process_info(Pid, monitors),
    [Target || {process, Target} <- Monitors, is_pid(Target)].

monitoring_processes(Pid) ->
    {monitored_by, Monitors} = process_info(Pid, monitored_by),
    [Monitor || Monitor <- Monitors, is_pid(Monitor)].

linked_processes(Pid) ->
    {links, Links} = process_info(Pid, links),
    [Target || Target <- Links, is_pid(Target)].

mailbox_size(Pid) ->
    {message_queue_len, Size} = process_info(Pid, message_queue_len),
    Size.

has_process_down(Pid, Target) ->
    case process_info(Pid, messages) of
        {messages, Messages} ->
            lists:any(fun
                ({'DOWN', _, process, Exited, _}) -> Exited =:= Target;
                (_) -> false
            end, Messages);
        undefined -> false
    end.

owned_ets_tables() ->
    lists:sort([Table || Table <- ets:all(), ets:info(Table, owner) =:= self()]).
