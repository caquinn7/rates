import exception
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/option.{None, Some}
import server/utils/single_value_store.{Protected, Public}

pub fn store_starts_empty_and_writes_replace_the_value_test() {
  let assert Ok(store) = single_value_store.new(Protected)
  assert single_value_store.read(store) == Ok(None)

  single_value_store.write(store, 1)
  assert single_value_store.read(store) == Ok(Some(1))

  single_value_store.write(store, 2)
  assert single_value_store.read(store) == Ok(Some(2))
}

pub fn protected_store_allows_non_owner_reads_and_rejects_writes_test() {
  let assert Ok(store) = single_value_store.new(Protected)
  single_value_store.write(store, 1)

  let #(read, write) =
    in_other_process(fn() {
      let read = single_value_store.read(store)
      let write = exception.rescue(fn() { single_value_store.write(store, 2) })
      #(read, write)
    })

  assert read == Ok(Some(1))
  let assert Error(exception.Errored(reason)) = write
  assert decode.run(reason, atom.decoder()) == Ok(atom.create("badarg"))
  assert single_value_store.read(store) == Ok(Some(1))
}

pub fn public_store_allows_non_owner_reads_and_writes_test() {
  let assert Ok(store) = single_value_store.new(Public)
  single_value_store.write(store, 1)

  let read =
    in_other_process(fn() {
      single_value_store.write(store, 2)
      single_value_store.read(store)
    })

  assert read == Ok(Some(2))
  assert single_value_store.read(store) == Ok(Some(2))
}

pub fn owner_exit_invalidates_only_its_store_test() {
  let ready = process.new_subject()
  let owner =
    process.spawn(fn() {
      let stop = process.new_subject()
      let assert Ok(store) = single_value_store.new(Public)
      single_value_store.write(store, "original")
      process.send(ready, #(store, stop))
      let assert Ok(Nil) = process.receive(stop, 1000)
      Nil
    })
  let monitor = process.monitor(owner)
  let assert Ok(#(store, stop)) = process.receive(ready, 1000)

  let assert Ok(other_store) = single_value_store.new(Public)
  single_value_store.write(other_store, "other")
  assert single_value_store.read(store) == Ok(Some("original"))

  process.send(stop, Nil)
  let assert Ok(process.Normal) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down.reason })
    |> process.selector_receive(1000)

  assert single_value_store.read(store) == Error(Nil)
  let assert Error(exception.Errored(reason)) =
    exception.rescue(fn() { single_value_store.write(store, "stale") })
  assert decode.run(reason, atom.decoder()) == Ok(atom.create("badarg"))
  assert single_value_store.read(other_store) == Ok(Some("other"))
}

pub fn delete_invalidates_only_the_selected_store_test() {
  let assert Ok(store) = single_value_store.new(Protected)
  let assert Ok(other_store) = single_value_store.new(Protected)
  single_value_store.write(store, "selected")
  single_value_store.write(other_store, "other")

  single_value_store.delete(store)

  assert single_value_store.read(store) == Error(Nil)
  let assert Error(exception.Errored(write_reason)) =
    exception.rescue(fn() { single_value_store.write(store, "stale") })
  assert decode.run(write_reason, atom.decoder()) == Ok(atom.create("badarg"))
  let assert Error(exception.Errored(delete_reason)) =
    exception.rescue(fn() { single_value_store.delete(store) })
  assert decode.run(delete_reason, atom.decoder()) == Ok(atom.create("badarg"))
  assert single_value_store.read(other_store) == Ok(Some("other"))
}

pub fn protected_store_rejects_non_owner_delete_test() {
  let assert Ok(store) = single_value_store.new(Protected)
  single_value_store.write(store, 1)

  let result =
    in_other_process(fn() {
      exception.rescue(fn() { single_value_store.delete(store) })
    })

  let assert Error(exception.Errored(reason)) = result
  assert decode.run(reason, atom.decoder()) == Ok(atom.create("badarg"))
  assert single_value_store.read(store) == Ok(Some(1))
}

pub fn public_store_allows_non_owner_delete_test() {
  let assert Ok(store) = single_value_store.new(Public)
  single_value_store.write(store, 1)

  in_other_process(fn() { single_value_store.delete(store) })

  assert single_value_store.read(store) == Error(Nil)
}

pub fn named_store_handle_resolves_replacement_tables_across_owner_exit_test() {
  let name = single_value_store.new_name("single_value_store_test")
  let handle = single_value_store.named(name)
  assert single_value_store.read(handle) == Error(Nil)

  let ready = process.new_subject()
  let first_owner =
    process.spawn(fn() {
      let stop = process.new_subject()
      let assert Ok(store) = single_value_store.new_named(name, Protected)
      single_value_store.write(store, "first")
      process.send(ready, stop)
      let assert Ok(Nil) = process.receive(stop, 1000)
      Nil
    })
  let first_monitor = process.monitor(first_owner)
  let assert Ok(stop_first) = process.receive(ready, 1000)

  assert single_value_store.read(handle) == Ok(Some("first"))
  assert single_value_store.new_named(name, Protected) != Ok(handle)

  process.send(stop_first, Nil)
  let assert Ok(process.Normal) =
    process.new_selector()
    |> process.select_specific_monitor(first_monitor, fn(down) { down.reason })
    |> process.selector_receive(1000)
  assert single_value_store.read(handle) == Error(Nil)

  let assert Ok(replacement) = single_value_store.new_named(name, Protected)
  use <- exception.defer(fn() { single_value_store.delete(replacement) })
  assert single_value_store.read(handle) == Ok(None)
  single_value_store.write(replacement, "second")
  assert single_value_store.read(handle) == Ok(Some("second"))
}

fn in_other_process(run: fn() -> a) -> a {
  let reply = process.new_subject()
  let _ = process.spawn(fn() { process.send(reply, run()) })
  let assert Ok(value) = process.receive(reply, 1000)
  value
}
