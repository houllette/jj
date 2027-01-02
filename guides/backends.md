# Backend design

`JJ.open/2` and `JJ.init/2` select a backend once. All views, queries and
writes use the implementation in that handle. Open a fresh handle to change
backends. The library never retries a request through the other backend.

```elixir
{:ok, native} = JJ.open(path)
{:ok, ^native} = JJ.open(path, backend: :native)
{:ok, cli} = JJ.open(path, backend: :cli)
```

## Native installation

The default embeds [jj-lib 0.48.0](https://docs.rs/jj-lib/0.48.0/jj_lib/)
and jj-frontend using Rustler. RustlerPrecompiled selects a NIF 2.16 asset
from the matching GitHub release at dependency compilation time. The
supported targets are `aarch64-apple-darwin`, `x86_64-apple-darwin`,
`aarch64-unknown-linux-gnu`
and `x86_64-unknown-linux-gnu`. The Linux builds require glibc 2.34 or
newer and `libgcc_s.so.1`. The Hex archive supplies the checksums,
Cargo lockfile and native sources. A deployed OTP release includes the
compiled library and needs neither an asset download nor command-line tools.

Source checkouts without a checksum manifest build the NIF locally.
To rebuild a Hex dependency from source, add the following to the consuming
application's `config/config.exs` and run `mix deps.compile jj --force`.
Use Rust and Cargo (tested with 1.101.0) and a C toolchain. The first
build needs access to the locked crates or a populated Cargo cache.

```elixir
import Config
config :rustler_precompiled, :force_build, jj: true
```

For offline builds, see the [RustlerPrecompiled cache options](https://hexdocs.pm/rustler_precompiled/RustlerPrecompiled.html).
An unavailable or invalid asset is a build error. If the NIF cannot load
at runtime, a native open or init reports `:unsupported_capability`.

## CLI installation

The opt-in CLI adapter checks jj 0.48.0 and Git 2.56.1. Put them on `PATH`
or supply paths with `backend: :cli`. Native calls reject either path option
with `:invalid_options`. A POSIX C11 compiler (`cc` or `CC`) builds the small
process adapter when available. A missing adapter or executable returns
`:executable_missing` on the CLI path.

To exclude the NIF entirely, set the following at compile time and recompile
the dependency. This also works for installations that only want subprocess
isolation. Continue to pass `backend: :cli` at each constructor. The default
still requests native and returns `:unsupported_capability` in this build.

```elixir
import Config
config :jj, :build_native, false
```

```elixir
JJ.open(path, backend: :cli, executable: jj_path, git_executable: git_path)
```

## Capabilities

Check `JJ.capabilities(repo)` on a newly opened handle. Both adapters support
the 0.1 workflow. A native-only request on the CLI adapter returns
`:unsupported_capability`. The adapters use the same public IDs, records
and error structure. They have different execution and cancellation costs.

| Feature | Native | CLI |
| --- | --- | --- |
| Pinned reads, revision resolution, paged revsets, fileset revsets and operation comparisons | Yes | Yes |
| File conflict paths, bookmark and tag listings, Git patches and streaming | Yes | Yes |
| Local Git import, all-bookmark export, fast-forward set and guarded rebase | Writable | Writable |
| Tree and file access, full revision details, ordered conflict terms | Yes | No |
| Tree and diff filters, parser validation, structured diffs, interdiffs and evolution | Yes | No |
| Operation log, workspace inventory and explicit status | Yes | No |
| Authoring, conflict resolution, transactions and rewrite operations | Writable | No |
| Undo, revert, restore, reconcile, snapshots, checkout and named workspace creation | Writable | No |
| Bookmark lifecycle, tag edits and selective local export | Writable | No |
| Explicit remote fetch, push, clone and ref inspection | Writable with process adapter and Git | No |

Writable handles require an isolated bare backing store with no registered
Git worktrees. Colocated and external non-bare stores support reads after
initialization. Discovery and mutation check the store independently.

### Shared policy and limits

* Both adapters isolate ambient jj settings. Existing
  `.jj/repo/config-id`, `.jj/repo/config.toml`, `.jj/workspace-config-id`
  or `.jj/workspace-config.toml` cause `:unsupported_capability` with
  `details.reason == :repository_config`. This prevents an implicit
  migration or a silent change in immutability policy. Preserve those
  settings. Use a dedicated app-owned store when policy cannot be shared.
* On isolated handles `immutable_heads: revset` adds a trusted expression
  to jj's built-ins. Its ancestors are also protected. This is a handle
  option. Pass the same policy on each open.
* `colocate: true` explicitly adopts eligible files and can change the Git
  index. It records a snapshot even for a dirty checkout. Subsequent
  ordinary reads exclude changes to working files.
* Shared revision, operation and ref rows use the byte size of their
  newline-framed JSON representation for `max_output`. Git observations
  preserve annotated tag object IDs and report the final name of a
  symbolic chain. A dangling symbolic name is omitted.
* Rebase uses jj's index on native stores to inspect the selected closure
  and the operation delta. CLI uses a full inventory. A CLI continuation
  must refetch preceding rows. Record, byte and timeout budgets apply to
  each request, so one backend may reach a limit earlier.

## Which layer owns what?

| Shared Elixir code | Backend responsibility |
| --- | --- |
| Validate typed selectors, reject prefixes, resolve endpoints once | Open the requested physical store and check its identity |
| Pin related reads and check operation scope | Return the exact requested operation or report divergent heads |
| Enforce singleton lookup, ordering and truncation | Evaluate a typed query at that operation, including a lookahead row |
| Plan the rewrite and reject unsupported graphs | Apply one validated request and identify its operation or report uncertainty |
| Compare identities, parent lists, affected descendants and siblings | Preserve ordered parents, logical IDs, paths and recorded conflict evidence |
| Decide export eligibility, reject pending tag edits and verify observed changes | Read actual Git refs independently of jj's tracking state |
| Surface errors with both observed operation IDs | Enforce output limits, monitor deadlines, cancel work and bound diagnostics |

The adapter receives requests such as
`{:range, start_id, finish_id}` and
`{:rebase, :exact, [old_id], destination_id}`. All IDs are complete structs.
The explicit `{:expression, text}` query and `:immutable_heads` accept trusted revset syntax.
Even import inventory and export ancestry have their own typed requests.
The private **JJ.Internal.Backend** behaviour keeps these requests independent
of the transport. The native adapter passes owned values across the NIF
boundary and returns typed records and binary patch chunks. No borrowed
repository, transaction or lock escapes into an Elixir result. The CLI
adapter translates requests into argument vectors, fixed templates and
newline-framed JSON.

## Writes and failure evidence

Native reads load a specific operation. Live reads inspect the head set
without invoking automatic reconciliation. A mutation starts a jj-lib
transaction at the expected operation, prepares the new operation, then
rechecks the parent under the simple operation-head store's advisory lock
before publishing. A successful write supplies its operation ID directly.
Git export takes the lock before updating any refs. Git effects and jj
publication are separate steps. See the [error guide](errors.md) before
acting on an interrupted or partial export.

A CLI write checks the head again, supplies a unique operation user and
observes the head afterwards. A direct child with the expected marker
establishes attribution. A successful no-op retains the initial operation.
This check cannot prevent interference from another writer. If the process
ends ambiguously, the adapter reports the available evidence without retrying.

## Execution boundaries

Rustler decodes requests on a dirty CPU scheduler. Up to 16 native workers
run repository jobs. Up to 256 requests can wait in the queue. An overloaded
queue fails before execution with `:transport_lost`. Queued jobs can be
cancelled or expire without waiting for a free worker. Workers exit when
the queue empties. Each job monitors its caller and checks for cancellation
and deadline expiry between calls, during traversal and while waiting for
the publication lock. A running library operation may exceed the deadline.
The caller waits for a final result, including any write evidence.

File and patch streaming waits for an acknowledgement for every chunk, so a slow
callback occupies a worker. Return promptly and avoid waiting for another
stream from the callback. Output budgets bound returned data. Computing
diffs can still materialize file contents and hunks in native memory.
Native code shares the VM process. A fatal fault can terminate the VM.

The native adapter builds a private settings stack with the pinned default
revset aliases. It uses gix for independent Git observations. A local
override of `jj-git-backend` uses the same isolated Git opening mode for
jj's own store, avoiding changes to the VM's process environment. See
`native/jj_nif/vendor/README.md` for upstream sources and the exact change.

The [ExCmd process API](https://ex-cmd.hexdocs.pm/0.18.0/ExCmd.Process.html)
manages the CLI adapter. Its POSIX helper separates stdout and stderr and
terminates the child process group on timeout or lost ownership. Executables
run without a shell, with empty stdin, no pager, isolated user configuration,
disabled hooks and disabled Git transports. Explicit remote operations
enable only the protocol requested by the caller. See [Git transport](git.md).

## Workspace identity and disposal

Device and inode numbers may be reused immediately after a workspace is
deleted. On successful initialization, `JJ.init/2` creates the
32-byte `.jj/repo/jj-elixir-id` file once. The handle binds that generation
to the observed workspace, jj and Git directories. Reopening the same store
preserves the binding. Reinitializing a disposable workspace gives the new
store a distinct binding even if all three directories reuse their old inodes.
Keep this file with the workspace. It is local metadata, outside Git history.

Initialization rechecks the directories before creating the marker and
verifies them together with its contents afterward. These checks are not
atomic. Keep exclusive ownership until initialization returns. A failed
check after jj creates the store can leave files behind.

`JJ.open/2` leaves unmarked workspaces untouched, including those created
by the jj CLI or by JJ 0.1.0 from Hex. For those workspaces the resolved
root path and filesystem identities provide a best-effort scope. Discard
those handles before removing a store.
Treat the ID as opaque, keep exclusive ownership during mutation, and reopen
handles across adapter upgrades. To rebind a saved operation to a known
workspace, use `JJ.OperationId.parse/2` and verify it with `JJ.Operation.at/2`.

A named workspace has its own checkout, operation ID scope and
`.jj/repo` pointer to the common store. The generation file belongs to
that shared store. Guard writes with the operation observed through the
workspace that will perform them.

## Conformance

The in-memory backend in `test/support/backend_helper.exs` checks the boundary.
The real Git fixture in `test/conformance_test.exs` remains the acceptance
test for each production implementation. `test/native_test.exs` compares
both adapters on the same operation, including hidden revisions, Git refs,
materialized conflicts and patch bytes. The [measurements](performance.md)
use the same public API for both backends.
