-module(snapshot_store_ffi).
-export([create_table/0, insert_snapshot/2, read_snapshot/1]).

create_table() ->
    ets_table_ffi:create(market_catalog, [set, protected, {read_concurrency, true}]).

insert_snapshot(Table, Snapshot) ->
    ets:insert(Table, {snapshot, Snapshot}).

read_snapshot(Table) ->
    try ets:lookup(Table, snapshot) of
        [] -> {ok, none};
        [{snapshot, Snapshot}] -> {ok, {some, Snapshot}}
    catch
        error:badarg -> {error, nil}
    end.
