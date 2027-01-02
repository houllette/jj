defmodule JJ.Git do
  @moduledoc """
  Local ref exchange and optional Git transport. Only calls with an explicit
  `JJ.Git.Remote` use a network or filesystem endpoint. Only isolated,
  bare stores are writable. Own the repository exclusively and retain the
  observed operation and Git ref IDs.
  """

  alias JJ.Git.{Export, Import, Remote}
  alias JJ.Internal.{ExportRefs, GitRefs, ImportRefs, Mutation, SelectedRefs, Transport}
  alias JJ.Repository

  @doc """
  Imports local Git changes and reports bookmark targets, tags and change IDs.
  Ref conflicts are successful observations. Inspect `unmatched` before
  relying on any tracking target. Accepts `expected_operation: op`.
  """
  @spec import_refs(Repository.t(), keyword()) :: JJ.result(Import.t())
  def import_refs(repo, opts \\ []) do
    with {:ok, view} <- Mutation.prepare(repo, :import_refs, opts),
         {:ok, previous} <- ImportRefs.inventory(view),
         {:ok, final} <- Mutation.execute(view, :import_refs) do
      Mutation.inspected(view, final, :import_refs, ImportRefs.report(view, previous, final))
    end
  end

  @doc """
  Exports **all** local bookmarks, rejecting deleted or divergent targets,
  conflicted ancestry, pending tag edits, changes to remote tracking refs
  and stale Git tracking state before execution.
  `expected_refs: %{name => commit_id}` optionally asserts the entire local
  set. It cannot narrow jj's export. `expected_operation: op` checks the head.

  Export preserves the bare store's default branch. It can move multiple
  Git refs. A failed export or unexpected ref movement
  returns an error with available before/after evidence. Never retries or
  restores the store. Use an exclusively owned disposable store.
  """
  @spec export_refs(Repository.t(), keyword()) :: JJ.result(Export.t())
  defdelegate export_refs(repo, opts \\ []), to: ExportRefs, as: :run

  @doc """
  Observes the current Git refs, excluding private jj retention refs.
  This is a live Git observation, independent of any jj operation or view.
  """
  @spec refs(Repository.t()) :: JJ.result(Export.refs())
  def refs(%Repository{} = repo) do
    with :ok <- repo.backend.check_identity(repo), do: GitRefs.snapshot(repo)
  end

  @doc """
  Exports only the selected local bookmarks and lightweight tags on native stores.
  Supply the **desired** local targets in `:bookmarks` and/or `:tags`. Include
  exactly those full Git names and their **previous** values in `:expected_refs`.
  Use `nil` for an absent ref on either side. The previous state must agree
  with jj's imported Git tracking state. Symbolic and annotated refs cannot
  be selected. Unselected refs are verified unchanged after the attempt.

      JJ.Git.export_selected(repo,
        bookmarks: %{"review" => commit_id},
        tags: %{"obsolete" => nil},
        expected_refs: %{"refs/heads/review" => nil, "refs/tags/obsolete" => old_id},
        expected_operation: operation
      )

  Own the Git store exclusively. A multi-ref export can have partial effects.
  Check the returned snapshots on failure before deciding how to proceed.
  """
  @spec export_selected(Repository.t(), keyword()) :: JJ.result(Export.t())
  defdelegate export_selected(repo, opts), to: SelectedRefs, as: :run

  @doc """
  Reads the requested branch and tag names at an explicit endpoint.
  Supply `bookmarks: ["main"]` or `tags: ["v1"]`. Absent names are omitted.
  The result uses full Git names. Annotated tags retain their object IDs.
  """
  @spec remote_refs(Repository.t(), Remote.t(), keyword()) :: JJ.result(Export.refs())
  defdelegate remote_refs(repo, remote, opts), to: Transport, as: :refs

  @doc """
  Fetches named branches and tags into remote tracking refs. No wildcards or pruning.
  `track: true` also merges them into their local names. Previously tracked refs
  continue to merge. Check the report for conflicts. Accepts `expected_operation`.
  Git can finish downloading before a jj write fails. No automatic retry occurs.
  """
  @spec fetch(Repository.t(), Remote.t(), keyword()) :: JJ.result(Import.t())
  defdelegate fetch(repo, remote, opts), to: Transport

  @doc """
  Initializes an isolated native store and fetches the named branches and tags
  with tracking enabled. Pass native `JJ.init/2` options under `:init`.
  Use `JJ.Workspace.checkout/3` explicitly to write files. A failed fetch
  leaves the initialized store available for inspection.
  """
  @spec clone(Remote.t(), Path.t(), keyword()) :: JJ.result(Repository.t())
  defdelegate clone(remote, path, opts), to: Transport

  @doc """
  Pushes explicit local targets under atomic, per-ref Git leases. Uses the
  manifest format of `export_selected/2` with remote values in `:expected_refs`.
  An exact lease authorizes a non-fast-forward replacement or deletion.
  The report covers only selected remote refs. The local operation and
  tracking state stay pinned. Fetch again to import remote changes.
  """
  @spec push(Repository.t(), Remote.t(), keyword()) :: JJ.result(Export.t())
  defdelegate push(repo, remote, opts), to: Transport
end
