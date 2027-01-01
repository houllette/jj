# Backend design

The v0.1.0 API describes repository operations. Transport details stay behind
the private **JJ.Internal.Backend** behaviour. Each opened handle carries its
implementation. A frozen view retains that same handle. There is no process
registry, runtime backend switch or automatic fallback after a write.

The only shipping backend is **JJ.Internal.CLI**. It invokes jj and Git with
[ExCmd](https://github.com/akash-akya/ex_cmd). A test implementation exercises
the same public workflows with an in-memory graph and no executables.
Callers should treat repository and view structs as immutable handles and use
the public constructors. Backend callbacks are internal to this package.

## Which layer owns what?

| Shared Elixir code | Backend responsibility |
| --- | --- |
| Validate typed selectors, reject prefixes, resolve endpoints once | Open the requested physical store and check its identity |
| Pin related reads and check operation scope | Return the exact requested operation or report divergent heads |
| Enforce singleton lookup, ordering and truncation | Evaluate a typed query at that operation, including a lookahead row |
| Plan the rewrite and reject unsupported graphs | Apply one validated request and identify its operation or report uncertainty |
| Compare identities, parent lists, affected descendants and siblings | Preserve ordered parents, logical IDs, paths and recorded conflict evidence |
| Decide export eligibility, reject pending tag edits and verify observed changes | Read actual Git refs independently of jj's tracking state |
| Surface errors with both observed operation IDs | Bound time and memory, cancel work and keep diagnostics separate |

The adapter receives requests such as
`{:range, start_id, finish_id}` and
`{:rebase, :exact, [old_id], destination_id}`. All IDs are complete structs.
Only the explicit `{:expression, text}` query accepts arbitrary revset syntax.
Even import inventory and export ancestry have their own typed requests.
The CLI adapter translates these into version-specific argument vectors,
fixed templates and newline-framed JSON. No other backend needs to serialize
records or emulate command-line switches.

A CLI write checks the head again, supplies a unique operation user and
observes the head afterwards. A direct child with the expected marker
establishes attribution. A successful no-op retains the initial operation.
This check cannot prevent interference from another writer. If the process
ends ambiguously, the adapter reports the available evidence without retrying.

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

## Adding a jj-lib implementation

The intended next candidate is a Rust implementation using jj-lib. A NIF can
implement the same callbacks if it meets the resource and safety requirements.
No Rust toolchain or native library is needed to use the current adapter.

1. Pin a jj-lib version and match its store and Git format support against the
   compatibility fixtures. Keep version probes and workspace loading inside
   the implementation. Add explicit capabilities for unsupported modes.
2. Implement pinned reads first. Scope any native resources to a handle or
   request. Return ordinary immutable Elixir structs. Keep borrowed native
   data, locks and transactions out of public values.
3. Schedule blocking I/O and expensive graph work away from normal BEAM
   schedulers. Bound queued chunks, stop when the caller leaves, and test
   cancellation before, during and after a commit. Preserve the stream's
   terminal success requirement. Evaluate native fault containment separately.
4. Check the expected parent inside the write transaction where possible.
   Return its full committed operation ID directly. The CLI writer marker is
   specific to the CLI. Preserve `:unknown` when a commit cannot be attributed.
5. Run the same public conformance suite in separate disposable repositories,
   including divergent changes, dirty workspaces, conflict paths, uncertain
   outcomes and fresh Git clones. Compare graph structure, typed identities
   and bytes with each run's inputs. Independently generated operation IDs
   can differ between stores.
6. Compare measured latency, memory, scheduler impact and packaging cost on
   the supported platforms before changing the default. If an in-VM
   implementation cannot provide safe isolation, the same callbacks allow
   an external Rust helper.

The in-memory backend in `test/support/backend_helper.exs` checks the boundary.
The real Git fixture in `test/conformance_test.exs` remains the acceptance
test for each production implementation.
