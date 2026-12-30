# Example modules

* [History](history.exs) pins the current operation, resolves a literal
  bookmark and returns the file conflicts on its tip.
* [Rewrite](rewrite.exs) replays one typed commit in an exclusively owned
  workspace and separates clean, conflicted and incomplete results.

Follow the [usage guide](../guides/examples.md) to load these modules in IEx.
Run `mix test test/examples_test.exs` to exercise them on disposable data.
The source checkout's `test/conformance_test.exs` covers verified export
and an independent Git clone.
