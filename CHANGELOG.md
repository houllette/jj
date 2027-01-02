# Changelog

## 0.2.0 · Unreleased

**Breaking change** · `JJ.open/2` and `JJ.init/2` now default to
`backend: :native`. The Rustler NIF embeds `jj-lib` 0.48.0 and uses
Git libraries directly. Both constructors work without a local jj or
Git executable. Use `JJ.open(path, backend: :cli)` or
`JJ.init(path, backend: :cli)` to keep the previous adapter.

Remove `:executable` and `:git_executable` from native calls. If you keep
these options, also pass `backend: :cli`. The native backend leaves both
paths and `git_version` unset. The 0.1 workflow and result types are
shared. Failures never trigger a switch of backend.

### Embedding and review

* Create changes from arbitrary bytes and publish a plan under one
  operation guard with `JJ.Change` and `JJ.Transaction`.
* Read trees, stream files, inspect complete revision metadata and compare
  structured hunks. Review previous versions with `JJ.Evolution` and
  interdiffs. Compose revsets and filesets and collect parse diagnostics.
* Inspect and resolve ordered conflict sides. Split, squash, absorb,
  duplicate, abandon, describe or merge changes.
* Inspect operation history and divergent heads. Compare views, reconcile,
  undo, restore or revert under explicit application control.
* Inspect and snapshot a working copy, check out a revision, refresh a
  stale checkout and manage named workspaces.
* Manage local bookmarks, tracking and typed tags. Export only reviewed
  targets with old and new values. Clone, fetch, list remote refs and
  push through an optional external Git transport.

Native extensions expose capability flags. Both paths support pinned
revset continuations, tag and remote selectors and operation comparisons.
Native rebase now limits revision reads to the affected history, destination
and visibility changes. Precompiled targets include both Mac architectures
and both glibc Linux architectures.

### Compatibility changes

* Both adapters reject implicit repository and workspace policy with
  `:unsupported_capability`. On app-owned stores pass `immutable_heads`
  on each open to extend built-in protections.
* Adopting a Git checkout snapshots eligible dirty files and can update
  the Git index. Inspect and back up the checkout before opting in.
* Git observations omit dangling symbolic names, follow chains to their
  final target and preserve annotated tag objects. Shared rows count
  escaped, newline-framed bytes toward the output budget.
* On bare stores, exports preserve the default branch when creating
  or advancing it, including the first export into an empty Git store.
* The [embedding guide](guides/embedding.md) and [Git guide](guides/git.md)
  describe operation guards, effects and failure handling.

The [backend guide](guides/backends.md) covers precompiled targets, local
builds, CLI-only configuration, worker limits and cooperative cancellation.

`JJ.init/2` now records a local generation in `.jj/repo/jj-elixir-id`.
Reusing a path for a new workspace invalidates old handles and pinned views
even when the filesystem reuses directory identifiers. Reopen handles after
upgrading. `JJ.open/2` leaves older and externally created workspaces
unmarked, so discard their handles before deleting them.

## [0.1.0](https://hex.pm/packages/jj/0.1.0) · 2026-12-30

The initial local adapter supports jj 0.48.0 with Git 2.56.1 on SHA-1 stores.
It adds pinned operation views, typed revision queries, conflict inspection,
bounded and streaming diffs, fast-forward bookmark updates, explicit ref
import and verified all-bookmark export, and conservative rebase reports.
Imports include separate tag and bookmark inventories. Exports reject
pending tag edits, changes to remote tracking refs and writes to stores
with registered Git worktrees.
The private backend contract keeps CLI parsing and process management separate
from typed queries, rewrite verification and ref policy. The ExCmd adapter is
the sole production implementation.

### Migration from the scaffold

`JJ.executable/0` keeps its original behavior. Applications should open a
workspace with `JJ.open/2` to check both binaries. This version requires a
POSIX C compiler at build time and uses ExCmd at runtime. Existing workspaces
are never implicitly initialized. Colocated or non-bare stores support reads
only. Detached operations are experimental and unavailable through the API.
