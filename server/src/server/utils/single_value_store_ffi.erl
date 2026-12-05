-module(single_value_store_ffi).
-export([create_table/1, insert_value/2, read_value/1]).

create_table(Access) ->
    ets_table_ffi:create(single_value_store, [set, Access, {read_concurrency, true}]).

insert_value(Table, Value) ->
    ets:insert(Table, {value, Value}).

read_value(Table) ->
    try ets:lookup(Table, value) of
        [] -> {ok, none};
        [{value, Value}] -> {ok, {some, Value}}
    catch
        error:badarg -> {error, nil}
    end.
