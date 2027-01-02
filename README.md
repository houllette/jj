# JJ

JJ embeds [Jujutsu](https://docs.jj-vcs.dev/v0.48.0/) in Elixir applications
through Rustler. Give it file bytes, create and review changes, resolve
conflicts, and exchange Git refs. Local operations use `jj-lib` directly
without a `jj` or `git` executable.

## Create a change

Start with an absent or empty path owned by your application. This example
writes the change and its bookmark in one operation. It leaves the working
files untouched.

```elixir
{:ok, repo} = JJ.init(path, author: {"Dev", "dev@example.org"})
{:ok, op} = JJ.Operation.current(repo)

{:ok, change} =
  JJ.Change.create(repo,
    parents: [:root],
    edits: [{:put, "lib/app.ex", "defmodule App, do: :ok\n"}],
    description: "Start the application",
    bookmark: "main",
    expected_operation: op
  )

{:ok, view} = JJ.Operation.at(repo, change.after_operation)
JJ.Tree.read_file(view, {:bookmark, "main"}, "lib/app.ex")
```

The [embedding guide](guides/embedding.md) follows a submission through
review, recovery and checkout. The [Git guide](guides/git.md) explains
local exports and optional transport.

| Application task | Public API |
| --- | --- |
| Read or stream exact bytes and conflict sides | `JJ.Tree`, `JJ.File`, `JJ.Conflict` |
| Create changes or publish a multi-step edit | `JJ.Change`, `JJ.Transaction` |
| Query and page through a frozen graph | `JJ.Revision`, `JJ.Revset`, `JJ.Fileset` |
| Review hunks, interdiffs and predecessors | `JJ.Diff`, `JJ.Evolution` |
| Rebase, split, squash, absorb, duplicate, abandon or merge | `JJ.rebase/3`, `JJ.Rewrite` |
| Compare, undo, restore or reconcile operations | `JJ.Operation` |
| Inspect, snapshot and check out named workspaces | `JJ.Workspace` |
| Manage bookmarks, tags, exports and remotes | `JJ.Bookmark`, `JJ.Git.Tag`, `JJ.Git`, `JJ.Git.Remote` |

## Installation

Add [`jj`](https://hex.pm/packages/jj) to the dependencies in `mix.exs`
and run `mix deps.get`. The public Elixir namespace is `JJ`.

```elixir
{:jj, "~> 0.2.0"}
```

Use the exact root of the primary or a named workspace. Both constructors default to `backend: :native`.

```elixir
{:ok, repo} = JJ.init(new_path)
{:ok, same_repo} = JJ.open(repo.root)
```

Release targets cover macOS and Linux on arm64 and x86-64. Linux requires
glibc 2.34 or newer.
At compile time RustlerPrecompiled fetches the native library for the target
and verifies it against the checksums in the Hex package. The library travels
with an OTP release. A source checkout builds locally with Cargo, Rust and a
C toolchain. See [backend setup](guides/backends.md) for source builds and
CLI-only installations.

**Upgrading from 0.1** · To keep using the CLI, opt in when opening or
initializing the workspace. Only that backend accepts `:executable` and
`:git_executable`. There is no automatic fallback.

```elixir
JJ.open(path, backend: :cli)
JJ.init(new_path, backend: :cli, executable: jj_path, git_executable: git_path)
```

The CLI adapter needs a POSIX C11 compiler at build time and checks for
[jj 0.48.0](https://github.com/jj-vcs/jj/releases/tag/v0.48.0) and
[Git 2.56.1](https://www.kernel.org/pub/software/scm/git/git-2.56.1.tar.xz)
at runtime. `JJ.executable/0` remains a `PATH` lookup for jj.
Both backends target SHA-1 stores and Jujutsu 0.48.0. Tests use Elixir 1.20.5
and OTP 29.2. Windows, SHA-256 and detached writes are outside the
supported scope. Exact versions are in `compatibility.json`. The CLI path
retains the shared workflow. New native features report
`:unsupported_capability` on CLI handles. Check `JJ.capabilities(repo)`
and the [backend matrix](guides/backends.md#capabilities).

## Read a frozen view

```elixir
with {:ok, repo} <- JJ.open(path),
     {:ok, op} <- JJ.Operation.current(repo),
     {:ok, view} <- JJ.Operation.at(repo, op),
     {:ok, tip} <- JJ.Revision.resolve(view, {:bookmark, name}),
     {:ok, conflicts} <- JJ.Conflict.list(view, {:commit, tip.commit_id}) do
  {:ok, %{operation: op, revision: tip, conflicts: conflicts}}
end
```

A live graph read captures one operation first. Keep a `JJ.View` across related calls,
including before/after comparisons. Graph reads exclude dirty working files and
avoid automatic head reconciliation and Git ref exchange. Multiple heads yield
`:divergent_operations`. Use `JJ.open(path, on_divergence: :inspect)` and
`JJ.Operation.heads/1` to inspect them. A pinned read never follows a later head. Local
operation IDs neither retain objects nor transfer to another repository.

* `JJ.CommitId.parse/1` checks a complete lowercase 40-digit Git ID.
  `JJ.ChangeId.parse/1` checks a complete 32-letter logical ID.
  `JJ.OperationId.parse/2` binds a 128-digit ID to the local repository.
  Parsing checks representation. Resolution checks the object.
* Use `{:commit, id}`, `{:change, id}`, `{:bookmark, name}` or `{:tag, name}`. A local bookmark
  is literal even if its name resembles a revset or another commit ID.
  A singleton lookup distinguishes missing and ambiguous results.
* `JJ.Revset.query(view, {:ancestors, {:commit, id}}, limit: 20)` gives a
  topological page. Pass truncated pages to `JJ.Revset.next(repo, page)`. Direct change or bookmark queries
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
Native rebase inspects the destination, selected descendants and the change
in visibility between operations. CLI rebase inspects both visible graphs.
A full ref inventory and the required revision rows must fit their budgets.

## Export approved targets

Use `JJ.Git.export_selected/2` on native stores to exchange just the
reviewed names. This example requires `main` to be absent in Git.

```elixir
JJ.Git.export_selected(repo,
  bookmarks: %{"main" => change.commit_id},
  expected_refs: %{"refs/heads/main" => nil},
  expected_operation: change.after_operation
)
```

To fetch or push, opt in with a `JJ.Git.Remote`. Transport uses an
external Git executable and the process adapter. See the [Git guide](guides/git.md)
for exact leases, tracking, deletion and partial effects.

### All-bookmark export on either backend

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
  snapshots eligible existing files and can update the Git index, refs and
  metadata. Colocated and external non-bare
  stores support reads only. A bare store with registered Git worktrees
  is also read-only. `JJ.capabilities/1` reports the probed mode.
* Both backends isolate user settings. Workspaces with implicit jj
  repository or workspace configuration are refused with
  `:unsupported_capability` and `details.reason == :repository_config`.
  On application-owned stores, `immutable_heads: "review"` adds a trusted
  revset to the built-in protections. Supply it on every open.
* Own both stores exclusively for writes. `expected_operation` is an
  optimistic check. Native writes recheck the parent under jj's operation
  head lock. CLI writes verify the resulting parent and writer marker.
  No mutation is retried or rolled back. Graph changes can leave the
  working copy stale.
* Set `author: {name, email}` for mutations. The default local identity is
  `JJ <jj@localhost>`. Rewrites drop signatures. Use trusted repositories,
  configuration, objects and files. Native code runs inside the BEAM VM.
  A fatal native fault can bring down the VM. The optional CLI adapter
  runs trusted executables in separate processes.
* Per-request defaults are `timeout: 15_000` milliseconds, `max_output: 8_388_608`
  bytes and `max_diagnostics: 4096` bytes. The record limit is 10,000.
  Streaming has a separate `max_bytes` budget of 1 GiB. Pass `cancel: ref`
  and send `{:jj_cancel, ref}` to the calling process to cancel. The callback
  runs in that process and must return for it to handle messages. Native
  cancellation is cooperative. An in-progress library call can exceed the
  deadline. One public operation can make several backend requests.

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
