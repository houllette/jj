# JJ

JJ is a typed Elixir interface to local [Jujutsu](https://docs.jj-vcs.dev/v0.48.0/)
operations on Git-backed repositories. Capture a view, inspect a revision and
its conflicts, replay a change, then check exactly which Git refs moved.
You own the workspace and decide when to write.

## Installation

Add [`jj`](https://hex.pm/packages/jj) to the dependencies in `mix.exs`
and run `mix deps.get`. The public Elixir namespace is `JJ`.

```elixir
{:jj, "~> 0.1.0"}
```

Provide the following tools independently of the package.

| Component | First compatibility tuple |
| --- | --- |
| [jj 0.48.0](https://github.com/jj-vcs/jj/releases/tag/v0.48.0) | Tagged build at `7c41378fabc3603d72c4b77fc3ab77cc0aab1412` |
| [Git 2.56.1](https://www.kernel.org/pub/software/scm/git/git-2.56.1.tar.xz) | SHA-1 object stores |
| Elixir and Erlang/OTP | 1.20.5 and 29.2 |
| Hex for packaging | 2.8.0 |
| [ExCmd](https://github.com/akash-akya/ex_cmd) | 0.18.0, fetched by Mix |
| Build tools | POSIX C11 compiler named `cc` or selected by `CC` |

Use the primary workspace root. Put the executables on `PATH` or pass
`executable: jj_path, git_executable: git_path` to `JJ.open/2` or `JJ.init/2`.
Both verify the exact CLI versions. `JJ.executable/0` only looks up jj on
`PATH`. Compilation builds a small external adapter for ExCmd in the Mix
build directory. It never downloads jj or Git or changes global settings.

The fixture suite has run on macOS 27.2.1 arm64 and Debian trixie arm64
and x86-64 (emulated). CI targets Ubuntu 24.04 arm64 and x86-64.
Windows, other jj and Git versions, SHA-256, secondary workspaces and
detached writes are outside the tested scope. The Hex package includes
exact versions and checksums in `compatibility.json`. With Mix’s default
dependency directory, see `deps/jj/compatibility.json`.

## Read a frozen view

```elixir
with {:ok, repo} <- JJ.open(path, executable: jj_path),
     {:ok, op} <- JJ.Operation.current(repo),
     {:ok, view} <- JJ.Operation.at(repo, op),
     {:ok, tip} <- JJ.Revision.resolve(view, {:bookmark, name}),
     {:ok, conflicts} <- JJ.Conflict.list(view, {:commit, tip.commit_id}) do
  {:ok, %{operation: op, revision: tip, conflicts: conflicts}}
end
```

A live read captures one operation first. Keep a `JJ.View` across related calls,
including before/after comparisons. Reads exclude dirty working files and
avoid automatic head reconciliation and Git ref exchange. Multiple heads yield
`:divergent_operations`. A pinned read never follows a later head. Local
operation IDs neither retain objects nor transfer to another repository.

* `JJ.CommitId.parse/1` checks a complete lowercase 40-digit Git ID.
  `JJ.ChangeId.parse/1` checks a complete 32-letter logical ID.
  `JJ.OperationId.parse/2` binds a 128-digit ID to the local repository.
  Parsing checks representation. Resolution checks the object.
* Use `{:commit, id}`, `{:change, id}` or `{:bookmark, name}`. A local bookmark
  is literal even if its name resembles a revset or another commit ID.
  A singleton lookup distinguishes missing and ambiguous results.
* `JJ.Revset.query(view, {:ancestors, {:commit, id}}, limit: 20)` gives a
  topological page. Check `truncated?`. Direct change or bookmark queries
  can return multiple revisions. Only use `{:expression, text}` with trusted
  jj expressions. It can include hidden revisions.
* `JJ.Bookmark.list/1` separates local names from remote tracking references.
  `JJ.Conflict.bookmarks/1` extracts divergent local refs.
  `JJ.Conflict.list/2` reports file conflicts on one revision.
* `JJ.Diff.between(view, from, to)` returns a bounded Git patch.
  For larger patches pass a synchronous callback to `JJ.Diff.stream/5`.
  It receives binary chunks of at most 16 KiB and returns `:cont` or `:halt`.
  Discard partial output unless the call ends with `{:ok, diff}`.

## Replay a contribution

Use a disposable repository under exclusive ownership. `JJ.init(path)` creates
a private bare store at an empty or absent path. Pass `git_repo: bare_path`
to attach an existing bare store. Initialization can already import refs.
Use `JJ.Git.import_refs/2` after any later external Git change. Inspect
`identities`, `conflicts` and `unmatched` before relying on the import.
Import separates remote tracking names from locals and reports tags and
`tag_changes` separately, with peeled commit targets.
A Git amendment or rebase may change both commit and change IDs.

```elixir
with {:ok, %{conflicts: [], unmatched: []} = imported} <- JJ.Git.import_refs(repo),
     {:ok, before} <- JJ.Operation.at(repo, imported.after_operation),
     {:ok, source} <- JJ.Revision.resolve(before, {:bookmark, source_name}),
     {:ok, base} <- JJ.Revision.resolve(before, {:bookmark, base_name}),
     {:ok, rewrite} <-
       JJ.rebase(repo, {:exact, [{:commit, source.commit_id}]},
         onto: {:commit, base.commit_id},
         expected_operation: before.operation
       ),
     {:ok, after_view} <- JJ.Operation.at(repo, rewrite.after_operation) do
  case rewrite do
    %{complete?: true, conflicted?: false} -> {:review, before, after_view, rewrite}
    %{complete?: true, conflicted?: true} -> {:conflicted, rewrite.conflicts}
    _ -> {:needs_inspection, rewrite}
  end
end
```

The inner tuples are caller decisions. An import with conflicts or unmatched
branches returns its original `{:ok, %JJ.Git.Import{}}` from this example.
A successful rebase can record a conflict. Verify the parent IDs, patch,
expected tree and any affected descendants. Use `before` to read the old
revision. See the [error guide](guides/errors.md) for incomplete mappings.

An exact selection accepts 1–256 unique, contiguous revisions. The library
orders them by ancestry. Moving an interior commit can rewrite unselected
children to fill the gap, even if its own parent stays the same.
`{:root, selector}` includes that revision and its descendants. Merge
descendants, immutable sources, cycles and divergent sources are rejected.
Rebase inspects both complete visible graphs and can exceed the record budget.

## Export local bookmarks

A local set creates or fast-forwards a bookmark. The export covers **all**
eligible local bookmarks. Use a store with only the intended names.
`expected_refs` is a check against the entire local set, with unprefixed
names and typed IDs, including bookmarks moved by rebase. An incomplete
manifest fails before export. The caller supplies the independently reviewed
`approved_refs`, `target_id` and `reviewed_op` in this example.

```elixir
with {:ok, bookmark} <-
       JJ.Bookmark.set(repo, output_name, {:commit, target_id},
         expected_operation: reviewed_op
       ),
     {:ok, exported} <-
       JJ.Git.export_refs(repo,
         expected_operation: bookmark.operation,
         expected_refs: Map.put(approved_refs, output_name, target_id)
       ) do
  Map.fetch!(exported.refs_after, "refs/heads/" <> output_name)
end
```

The pinned jj version can export tags as well. Pending tag creation,
movement or deletion blocks bookmark export. Unchanged annotated tags
keep their original Git objects. Differences between remote bookmarks
and direct Git tracking refs under `refs/remotes/` also stop the export.

Export checks local targets, tracked Git branches and the entire reachable
ancestry of every local bookmark for conflicts. It takes native Git snapshots
of ordinary refs, including tags, before and after the attempt. Private
`refs/jj/` retention refs are excluded. Compare `changes` and `refs_after`
with your intended result. A failed export can already have moved some refs.

## Execution and safety

* `JJ.open/2` never initializes a workspace. `colocate: true` explicitly
  authorizes `JJ.init/2` to create or adopt a Git checkout. Initialization
  can change files, refs and metadata. Colocated and external non-bare
  stores support reads only. A bare store with registered Git worktrees
  is also read-only. `JJ.capabilities/1` reports the probed mode.
* Own both stores exclusively for writes. `expected_operation` is an
  optimistic check across separate commands. The library verifies the
  resulting parent and writer marker, and never retries or rolls back a
  mutation. Graph changes can leave the working copy stale.
* Set `author: {name, email}` for mutations. The default local identity is
  `JJ <jj@localhost>`. Rewrites drop signatures. Executables run without a
  shell, with empty stdin, no pager, isolated user configuration, disabled
  hooks and Git transport protocols. Only use trusted executables, repository
  and workspace configuration, objects and files. This is no sandbox.
* Per-process defaults are `timeout: 15_000` milliseconds, `max_output: 8_388_608`
  bytes and `max_diagnostics: 4096` bytes. The record limit is 10,000.
  Streaming has a separate `max_bytes` budget of 1 GiB. Pass `cancel: ref`
  and send `{:jj_cancel, ref}` to the calling process to cancel. The callback
  runs in that process and must return for it to handle messages.
* The [ExCmd process API](https://ex-cmd.hexdocs.pm/0.18.0/ExCmd.Process.html)
  handles command lifecycle and flow control. The external POSIX adapter
  labels stdout and stderr independently and terminates the child process
  group on timeout or lost ownership. No daemon or in-VM native code is required.

## Development

```sh
mix deps.get --check-locked
mix format --check-formatted
mix format --check-formatted examples/*.exs bench/*.exs
mix compile --warnings-as-errors
mix test --warnings-as-errors
mix plumbline.ci
mix docs --warnings-as-errors
bash ci/consumer.sh
```

Tests print both detected versions and require real executables. Set
`JJ_EXECUTABLE` to an absolute jj path for tests or put jj on `PATH`.
The test helper also accepts an explicitly staged `tmp/tools/jj`.
See [Contributing](CONTRIBUTING.md) for Linux setup and the release
checklist. The [local examples](guides/examples.md) are exercised
in a separate consumer of the unpacked archive.

Read the [backend design](guides/backends.md),
[performance measurements](guides/performance.md) and
[detached operation decision](guides/detached.md). The pinned upstream
references cover [integration](https://docs.jj-vcs.dev/v0.48.0/faq/),
[CLI options](https://docs.jj-vcs.dev/v0.48.0/cli-reference/),
[Git compatibility](https://docs.jj-vcs.dev/v0.48.0/git-compatibility/),
[operation history](https://docs.jj-vcs.dev/v0.48.0/operation-log/),
[conflicts](https://docs.jj-vcs.dev/v0.48.0/conflicts/),
[revsets](https://docs.jj-vcs.dev/v0.48.0/revsets/) and
[templates](https://docs.jj-vcs.dev/v0.48.0/templates/).
