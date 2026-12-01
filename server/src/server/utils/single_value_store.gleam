//// Stores a single value in a protected ETS table.

import gleam/option.{type Option}
import gleam/result

/// Identifier of an unnamed ETS table holding a value of the given type.
type TableId(a)

/// Shareable handle to a process-owned store for one value.
pub opaque type SingleValueStore(a) {
  SingleValueStore(TableId(a))
}

/// Creates an empty store owned by the calling process. The table is deleted
/// when that process exits. Returns an ETS diagnostic if creation fails.
pub fn new() -> Result(SingleValueStore(a), String) {
  result.map(create_table(), SingleValueStore)
}

/// Stores a value in one write, replacing any previous value.
/// Raises Erlang `badarg` if called by a process other than the owner or with
/// a stale handle after the table has been deleted.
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

@external(erlang, "single_value_store_ffi", "create_table")
fn create_table() -> Result(TableId(a), String)

@external(erlang, "single_value_store_ffi", "insert_value")
fn insert_value(table: TableId(a), value: a) -> Bool

@external(erlang, "single_value_store_ffi", "read_value")
fn read_value(table: TableId(a)) -> Result(Option(a), Nil)
