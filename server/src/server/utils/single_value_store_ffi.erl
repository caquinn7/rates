-module(single_value_store_ffi).
-export([
    create_table/1,
    new_name/1,
    create_named_table/2,
    insert_value/2,
    read_value/1
]).

create_table(Access) ->
    ets_table_ffi:create(single_value_store, [set, Access, {read_concurrency, true}]).

new_name(Prefix) ->
    Suffix = integer_to_binary(erlang:unique_integer([positive])),
    binary_to_atom(<<Prefix/binary, "$", Suffix/binary>>, utf8).

create_named_table(Name, Access) ->
    ets_table_ffi:create(Name, [set, named_table, Access, {read_concurrency, true}]).

insert_value(Table, Value) ->
    ets:insert(Table, {value, Value}).

read_value(Table) ->
    try ets:lookup(Table, value) of
        [] -> {ok, none};
        [{value, Value}] -> {ok, {some, Value}}
    catch
        error:badarg -> {error, nil}
    end.
