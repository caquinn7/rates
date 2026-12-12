//// Stores a single value in an ETS table, either unnamed or pre-named.

import gleam/option.{type Option}
import gleam/result

/// Identifier of an ETS table (an unnamed table reference or named-table atom)
/// holding a value of the given type.
type TableId(a)

/// Pre-allocated name for a named ETS table. Allocate once at startup and
/// reuse across process restarts so readers keep resolving replacement tables
/// without creating new Erlang atoms on restart.
pub opaque type Name(a) {
  Name(TableId(a))
}

/// ETS table access control controlling which processes may write or delete the
/// store.
pub type Access {
  /// Any process can read. Only the owner can write.
  Protected
  /// Any process can read or write.
  Public
}

/// Shareable handle to a process-owned store for one value.
pub opaque type SingleValueStore(a) {
  SingleValueStore(TableId(a))
}

/// Allocates a unique name for a named store. Call once at startup and reuse
/// across restarts to avoid dynamic Erlang atom allocation.
pub fn new_name(prefix: String) -> Name(a) {
  prefix
  |> create_name
  |> Name
}

/// Creates an empty unnamed store owned by the calling process. Its exit
/// deletes the table. Returns an ETS diagnostic if creation fails.
pub fn new(access: Access) -> Result(SingleValueStore(a), String) {
  access
  |> create_table
  |> result.map(SingleValueStore)
}

/// Creates an empty named store owned by the calling process under `name`.
/// Its exit deletes the table, allowing a replacement process to recreate it
/// under the same name. Returns an ETS diagnostic if creation fails (for
/// example, if a table with `name` already exists).
pub fn new_named(
  name: Name(a),
  access: Access,
) -> Result(SingleValueStore(a), String) {
  let Name(table) = name
  table
  |> create_named_table(access)
  |> result.map(SingleValueStore)
}

/// Returns a lookup handle referencing the named store without creating it.
/// Reads return `Error(Nil)` whenever no table currently exists for `name`,
/// and automatically resolve any replacement table created under `name`.
pub fn named(name: Name(a)) -> SingleValueStore(a) {
  let Name(table) = name
  SingleValueStore(table)
}

/// Stores a value in one write, replacing any previous value.
/// Raises Erlang `badarg` when a protected store is written by a non-owner or
/// when a handle refers to a deleted table.
pub fn write(store: SingleValueStore(a), value: a) -> Nil {
  let SingleValueStore(table) = store
  let _ = insert_value(table, value)
  Nil
}

/// Reads the value directly from any process. Returns `Ok(None)` before
/// the first write and `Error(Nil)` after the table has been deleted.
pub fn read(store: SingleValueStore(a)) -> Result(Option(a), Nil) {
  let SingleValueStore(table) = store
  read_value(table)
}

/// Deletes the ETS table. Call from the owning process when a short-lived
/// store is no longer needed.
pub fn delete(store: SingleValueStore(a)) -> Nil {
  let SingleValueStore(table) = store
  let _ = delete_table(table)
  Nil
}

@external(erlang, "single_value_store_ffi", "create_table")
fn create_table(access: Access) -> Result(TableId(a), String)

@external(erlang, "single_value_store_ffi", "new_name")
fn create_name(prefix: String) -> TableId(a)

@external(erlang, "single_value_store_ffi", "create_named_table")
fn create_named_table(
  name: TableId(a),
  access: Access,
) -> Result(TableId(a), String)

@external(erlang, "single_value_store_ffi", "insert_value")
fn insert_value(table: TableId(a), value: a) -> Bool

@external(erlang, "single_value_store_ffi", "read_value")
fn read_value(table: TableId(a)) -> Result(Option(a), Nil)

@external(erlang, "ets", "delete")
fn delete_table(table: TableId(a)) -> Bool
