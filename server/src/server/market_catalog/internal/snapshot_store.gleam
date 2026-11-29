//// Stores the latest catalog snapshot as one row in a protected ETS table.

import gleam/option.{type Option}
import gleam/result

/// Identifier of an unnamed ETS table storing one snapshot of the given type.
type TableId(snapshot)

/// Shareable handle to a catalog's snapshot table.
pub opaque type SnapshotStore(snapshot) {
  SnapshotStore(TableId(snapshot))
}

/// Creates an empty store owned by the calling process. The table is deleted
/// when that process exits. Returns an ETS diagnostic if creation fails.
pub fn new() -> Result(SnapshotStore(snapshot), String) {
  result.map(create_table(), SnapshotStore)
}

/// Replaces the entire snapshot in one write. Only the owner can publish.
pub fn publish(store: SnapshotStore(snapshot), snapshot: snapshot) -> Nil {
  let SnapshotStore(table) = store
  let _ = insert_snapshot(table, snapshot)
  Nil
}

/// Reads the snapshot directly from any process. Returns `Ok(None)` before
/// the first publication and `Error(Nil)` after the table has been deleted.
pub fn read(store: SnapshotStore(snapshot)) -> Result(Option(snapshot), Nil) {
  let SnapshotStore(table) = store
  read_snapshot(table)
}

@external(erlang, "snapshot_store_ffi", "create_table")
fn create_table() -> Result(TableId(snapshot), String)

@external(erlang, "snapshot_store_ffi", "insert_snapshot")
fn insert_snapshot(table: TableId(snapshot), snapshot: snapshot) -> Bool

@external(erlang, "snapshot_store_ffi", "read_snapshot")
fn read_snapshot(table: TableId(snapshot)) -> Result(Option(snapshot), Nil)
