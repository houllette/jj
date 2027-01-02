# Local examples

Start with `iex -S mix` in a source checkout. To exercise embedded writes,
supply an empty or absent path owned by the application.

```elixir
Code.require_file("examples/embedded.exs")
{:ok, review} = JJ.Examples.Embedded.submit(path, "defmodule Example, do: :ok\n")
{review.view.operation, review.entries, review.bytes}
```

The clean-consumer test also runs this example inside an OTP release with
no Git, jj, Rust, C compiler or Mix on `PATH`.

## Inspect or replay an existing contribution

The other examples support either backend.

```elixir
Code.require_file("examples/history.exs")
Code.require_file("examples/rewrite.exs")
```

Supply a workspace root and a literal bookmark name. Use the optional third
argument to select the CLI backend.

```elixir
JJ.Examples.History.inspect_tip(path, name)
JJ.Examples.History.inspect_tip(path, name, backend: :cli, executable: jj_path)
```

For a replay, use an exclusively owned disposable repository. Import external
changes first, inspect all conflicts and unmatched refs, and choose full IDs.

```elixir
{:ok, repo} = JJ.open(path, author: {name, email})
{:ok, %{conflicts: [], unmatched: []}} = JJ.Git.import_refs(repo)
{:ok, source} = JJ.CommitId.parse(source_hex)
{:ok, destination} = JJ.CommitId.parse(destination_hex)
JJ.Examples.Rewrite.replay(repo, source, destination)
```

The replay writes immediately. Its final three-element tuples are caller
decisions. It never exports automatically. The clean-consumer test exercises
both modules and verifies a separate export by cloning with native Git.

## What an exact replay changes

The conformance fixture starts with a library and a caller at M. A1 adds
a function and B1 calls it. A2 implements the function differently. S edits
an unrelated file. The application selects only B1 and uses A2 as the
destination.

```text
Before                         After

M ── A1 ── B1                  M ── A1
├─── A2                        ├─── A2 ── B2
└─── S                         └─── S
```

B2 keeps B1's change ID, has a new commit ID and has A2 as its only parent.
Its diff against A2 adds just the call. S keeps its exact commit ID and
the original pinned view still resolves B1. If A2 also changed the call
incompatibly, the replay succeeds with a recorded conflict on the caller
file. In that case export stops before moving any Git branch.

Run `mix test test/conformance_test.exs` in the source checkout to exercise
both histories and verify the clean result with a fresh Git clone.
