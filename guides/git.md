# Bookmarks, tags and Git transport

A jj operation, the backing Git store and a remote server can each advance
independently. Keep their preconditions distinct. Local jj edits change a
view. Import observes Git. Export updates the backing Git store. Push
sends exactly the requested targets to an explicit endpoint.

Both local exports preserve the symbolic default branch of the bare
store. When you explicitly delete that branch, `HEAD` keeps its name
and becomes unborn. An already detached `HEAD` remains detached.
Jujutsu 0.48 can detach the branch during export. JJ checks the exact
intermediate value under Git's `HEAD.lock` before reattaching it.
If the operation is interrupted, inspect `HEAD` as well as the individual
refs. An unexpected value or a competing lock can leave the export
incomplete. The library never overwrites a different selection.

## Local references

`JJ.Bookmark.list/1` and `JJ.Git.Tag.list/1` return local and remote
records, including tracking state, added targets and removed targets.
Use `{:tag, "v1"}`, `{:bookmark, "main", "origin"}` or
`{:tag, "v1", "origin"}` as selectors. The special `"git"` remote is
jj's record of local Git refs.

* `JJ.Bookmark.set/4` creates or fast-forwards a local bookmark.
  `JJ.Git.Tag.set/4` creates a tag. To move a tag supply its current
  peeled commit ID in `:expected_target`.
* Both modules provide `rename`, `delete`, `track`, `untrack` and
  `resolve`. These native edits return an operation ID. Pass
  `:expected_operation` to bind a decision to the view you inspected.
  Rename and delete also accept `:expected_target`.
* Tracking merges the selected remote target into the local name.
  Check the local record for divergence. Resolve it explicitly by
  selecting a commit. Untracking leaves the local name intact.

## Selective local export

A selective export uses a complete pair of manifests. The desired
`:bookmarks` and `:tags` maps use short names and typed commit IDs.
`:expected_refs` uses full Git names and the reviewed **previous** IDs.
A `nil` desired value requests deletion. A `nil` previous value requires
the ref to be absent. An exact old target authorizes replacement.
The following exports a new bookmark and tag, after a reviewer approved
that both Git names were free.

```elixir
{:ok, source} = JJ.Revision.resolve(repo, {:bookmark, "review"})
{:ok, op} =
  JJ.Git.Tag.set(repo, "v1", {:commit, source.commit_id}, expected_operation: source.operation)

{:ok, report} =
  JJ.Git.export_selected(repo,
    bookmarks: %{"review" => source.commit_id},
    tags: %{"v1" => source.commit_id},
    expected_refs: %{"refs/heads/review" => nil, "refs/tags/v1" => nil},
    expected_operation: op
  )
```

Use `JJ.Git.refs/1` for the live Git values. Inspect the intended targets
independently. Passing fresh observations without review defeats the
purpose of a precondition. `JJ.Git.import_refs/2` brings external changes
into jj. Unimported changes to selected refs block export. Selected refs
must be direct commit targets. Existing annotated tags retain their Git
object IDs in the snapshot and cannot be selected for replacement.

The native adapter asks jj-lib to export only those names. Compare
`report.changes` with the approved transition. Any unexpected change to
an ordinary Git ref, including an unselected ref, fails verification.
The private `refs/jj/` namespace is excluded. A partial export can move
some refs before a lock or other error stops it.

The shared `JJ.Git.export_refs/2` API has a different contract. It exports
every eligible local bookmark. Its optional `:expected_refs` asserts the
entire desired set of **short** bookmark names. Pending tag changes,
deletions, unresolved refs or pending remote updates block that export.

## Optional transport

Transport requires an isolated writable native store, the C adapter
compiled with the package, and Git 2.56.1. The embedded library never
starts jj. `JJ.capabilities(repo).remote_transport` reports the store and
adapter capability. The executable is checked at the time of the call.
Use only trusted endpoints and app-owned stores. The URL stays in your
application. Choose one endpoint per remote name.

```elixir
{:ok, remote} = JJ.Git.Remote.new("origin", absolute_path_to_bare_git_repo)
{:ok, repo} = JJ.Git.clone(remote, empty_path, bookmarks: ["main"])
{:ok, before} = JJ.Git.remote_refs(repo, remote, bookmarks: ["main"])
{:ok, report} = JJ.Git.fetch(repo, remote, bookmarks: ["main"], track: true)
```

Clone creates a private store, fetches and tracks the named branches or
tags. A working-copy checkout remains explicit. Fetch accepts up to
256 exact names across `:bookmarks` and `:tags`. Newly fetched names
are untracked unless `track: true` is supplied. Previously tracked names
continue to merge. Fetching a missing name fails without pruning.
A completed download can precede a failed jj import. Preserve the error
and check both stores. An interrupted clone can leave an initialized
workspace.

`JJ.Git.push/3` uses the selective export format with the remote's old
values. Push checks for conflicted ancestry and stale targets, then asks
Git for an atomic update with an explicit lease for each ref. A lease
can authorize a non-fast-forward update or deletion. The server must
support atomic push. A successful result includes the selected remote
refs observed before and after. The local operation stays unchanged.
Use fetch to update tracking state.

```elixir
{:ok, tip} = JJ.Revision.resolve(repo, {:bookmark, "main"})
{:ok, named} =
  JJ.Bookmark.set(repo, "review", {:commit, tip.commit_id}, expected_operation: tip.operation)
JJ.Git.push(repo, remote,
  bookmarks: %{"review" => tip.commit_id},
  expected_refs: %{"refs/heads/review" => nil},
  expected_operation: named.operation
)
```

Use an absolute filesystem path, an HTTPS URL or an SSH URL. Only the
selected protocol is enabled for each request. Git runs noninteractively
with isolated global settings and hooks disabled. Avoid URLs containing
credentials. Use a trusted `git_executable` wrapper to provide any
authentication required by your environment. No user credential helper
or SSH agent environment is forwarded by the adapter. For a timeout or
an uncertain push, inspect the remote before another attempt.
