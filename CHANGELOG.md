# Changelog

## Unreleased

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
