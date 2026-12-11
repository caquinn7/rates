//// Stores a single value in an unnamed ETS table.

import gleam/option.{type Option}
import gleam/result

/// Identifier of an unnamed ETS table holding a value of the given type.
type TableId(a)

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

/// Creates an empty store owned by the calling process. Its exit deletes the table.
/// Returns an ETS diagnostic if creation fails.
pub fn new(access: Access) -> Result(SingleValueStore(a), String) {
  result.map(create_table(access), SingleValueStore)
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

@external(erlang, "single_value_store_ffi", "insert_value")
fn insert_value(table: TableId(a), value: a) -> Bool

@external(erlang, "single_value_store_ffi", "read_value")
fn read_value(table: TableId(a)) -> Result(Option(a), Nil)

@external(erlang, "ets", "delete")
fn delete_table(table: TableId(a)) -> Bool
