-module(pair_store_ffi).
-export([create_table/0]).

create_table() ->
    ets_table_ffi:create(kraken_pairs, [set, protected, {read_concurrency, true}]).
