# Embedding JJ in an application

Use one writer per repository, including all of its workspaces and its
backing Git store. Keep the repository handle for live work. Pass a
`JJ.View` to components rendering one review, even if a background process
adds a new change. A view pins the operation for each read. It does not
prevent garbage collection.

## From bytes to a review

This example starts in an empty directory. It needs the native library
and no command-line tools. The application authorizes the write against
the operation it inspected.

```elixir
{:ok, repo} = JJ.init(path, author: {"Reviewer", "review@example.org"})
{:ok, op} = JJ.Operation.current(repo)

{:ok, first} =
  JJ.Change.create(repo,
    parents: [:root],
    description: "Record the original submission",
    edits: [{:put, "src/main.ex", "defmodule Example, do: nil\n"}],
    bookmark: "review",
    expected_operation: op
  )

{:ok, original} = JJ.Operation.at(repo, first.after_operation)
{:ok, details} = JJ.Revision.details(original, {:bookmark, "review"})
{:ok, files} = JJ.Tree.list(original, {:commit, first.commit_id})

{:ok, second} =
  JJ.Change.rewrite(repo, {:commit, first.commit_id},
    edits: [{:put, "src/main.ex", "defmodule Example, do: :ok\n"}],
    expected_operation: original.operation
  )

true = first.change_id == second.change_id
{:ok, current} = JJ.Operation.at(repo, second.after_operation)
{:ok, versions} = JJ.Evolution.log(current, {:change, first.change_id})
{:ok, diff} =
  JJ.Diff.interdiff(current, {:commit, first.commit_id}, {:commit, second.commit_id})
{:ok, old_bytes} = JJ.File.read(original, {:bookmark, "review"}, "src/main.ex")
```

`JJ.Revision.details/2` includes the full description, signatures and
timestamps. `JJ.Evolution.log/3` follows recorded predecessors. A Git
amendment may introduce a different change ID. Use exact IDs when
comparing divergent changes. `JJ.Diff.interdiff/4` replays the earlier
change on the new parents for review. It accepts a hidden predecessor
by commit ID. Reads of ordinary revisions require visible targets.

The packaged [embedded example](examples.md) also demonstrates creating
multiple changes in one operation. Replace success matches with explicit
handling of `{:error, %JJ.Error{}}` in a service.

## Compose one write

```elixir
{:ok, receipt} =
  JJ.Transaction.apply(repo, [
    {:create, parents: [{:bookmark, "review"}], edits: [{:put, "README", "v1\n"}]},
    {:create, parents: [{:step, 0}], edits: [{:chmod, "README", true}]},
    {:bookmark, "candidate", {:step, 1}}
  ], expected_operation: current.operation)
```

The selectors refer to the starting view. Step indices count produced
changes from zero. A rewrite or resolution must be the first step.
Use `{:step, n}` to refer to a result in the same plan. Each file path
can occur once per change. Paths use slash-separated, repository-relative
UTF-8 names. Files carry arbitrary bytes. Directory changes are implicit.
A link stores its literal target. A submodule stores a Git commit ID.

JJ publishes at most one operation. A rejected plan can leave unreachable
objects. Neither a checkout nor a Git export is part of this transaction.
See `receipt.changes` for ordered results and `receipt.mapping` for
old commit IDs and the corresponding lists of new IDs.

## Inspect history and files

* `JJ.Revset.query/3` returns a bounded page. Pass a truncated page to
  `JJ.Revset.next(repo, page)`. The cursor retains the query, page size,
  order and original operation. Only use pages constructed by your app.
  Children come first by default. Parents-first reverses each page.
* `JJ.Revset.validate/2` and `JJ.Fileset.validate/2` return parser warnings.
  Errors include bounded diagnostics. Reserve raw expressions for trusted
  input. Literal bookmark and tag names are safe to pass as typed selectors.
* `JJ.Tree.entry/3` distinguishes a file, symlink, submodule, directory,
  missing path or conflict. `JJ.File.stream/5` sends the caller up to
  16 KiB per chunk. Return `:cont` or `:halt`. Only the terminal success
  confirms all bytes arrived.
* `JJ.Diff.entries/4` returns path pairs, modes, binary flags and text
  hunks. Each hunk preserves the source and destination ranges and line
  bytes. Use `interdiff: true` when the base changed.

```elixir
paths = JJ.Fileset.difference(JJ.Fileset.prefix("src"), JJ.Fileset.glob("**/*.tmp"))
query = JJ.Revset.intersection(:mutable, JJ.Revset.files(paths))
{:ok, warnings} = JJ.Revset.validate(repo, query)
{:ok, page} = JJ.Revset.query(repo, query, limit: 25)
```

## Change shape and resolve conflicts

| Intent | Operation and receipt |
| --- | --- |
| Change only the message | `JJ.Change.describe/4` preserves change identity. |
| Copy a change | `JJ.Rewrite.duplicate/3` assigns a new ID. Pass `:onto` to move the copy. |
| Split at file boundaries | `JJ.Rewrite.split/3` takes a `:fileset`. The second part keeps the original ID and bookmarks. |
| Combine changes | `JJ.Rewrite.squash/3` folds into the sole parent or a mutable ancestor selected with `:into`. |
| Move unambiguous hunks to their authors | `JJ.Rewrite.absorb/3` accepts a fileset and optional list of destinations. Inspect `skipped` and the source for leftovers. |
| Drop a change | `JJ.Rewrite.abandon/3` rebases descendants onto the parents. A mapping to an empty list denotes abandonment. |
| Merge | `JJ.Rewrite.merge/3` takes two or more parents and creates a new change. Inspect `conflicted?`. |

Use the returned operation to pin the next inspection. When a file
conflicts, `JJ.Conflict.sides/3` returns the ordered `adds` and `removes`.
A `nil` term is a deletion. Multiple sides are possible. Read a term with
`JJ.File.read(view, selector, path, side: {:add, 0})`. After review,
`JJ.Conflict.resolve(repo, selector, [{:take, path, {:add, 0}}], expected_operation: view.operation)`
selects that term. To supply the merged content, use `{:put, path, bytes}`.
Other unresolved paths stay conflicted. A divergent bookmark has separate
targets and is resolved with `JJ.Bookmark.resolve/4`.

## Inspect and recover operations

`JJ.Operation.log/2` walks operation parents. `JJ.Operation.diff/3`
compares visible change IDs and bookmark and tag targets between two
operations. A key absent on one side has the value `nil`.

A divergent repository can be opened with `on_divergence: :inspect`.
Read `JJ.Operation.heads/1`, inspect each head with `JJ.Operation.at/2`
and compare the heads. After review, pass the exact list to
`JJ.Operation.reconcile/2`. It fails if the set changed.

`JJ.Operation.undo/2` walks single-parent history backwards.
`JJ.Operation.revert/3` applies the inverse of one operation.
`JJ.Operation.restore/3` brings an earlier view forward. Each records
a new operation when the view changes. Tracking state follows the restored
view. Git refs and files on disk stay as they were. Use `JJ.Git.import_refs/2`
to observe subsequent Git changes again before exporting. Restoration refuses to implicitly change the workspace set.
Keep independent backups when you need durable recovery.

## Work with files on disk

History edits leave working files alone. `JJ.Workspace.status/1` scans the
checkout under its working-copy lock. It can store unreferenced blobs and
publishes no operation. Check `changed`, `untracked` and `stale?`.
Use `JJ.Workspace.snapshot/2` to record disk edits. New files above
1 MiB are reported separately unless you raise `:max_new_file_size`.

`JJ.Workspace.checkout/3` creates a child of the target by default.
Pass `edit: true` to edit a mutable target itself. `JJ.Workspace.refresh/2`
brings a clean, stale checkout up to date. Preserve dirty files separately
when the checkout is also stale. Publication and file writes can fail at
different times. Inspect both after an interrupted checkout.

`JJ.Workspace.add(repo, absent_path, name: "reviewer", revision: selector)`
creates a named checkout and returns its handle. The parent directory
must exist. Each workspace has its own operation ID scope. Re-read the
head from the other handle. `JJ.Workspace.list/1` shows the desired
commits. `JJ.Workspace.forget/3` removes another registration while leaving
its files intact. Serialize writes across all workspaces.
