defmodule JJ.Git do
  @moduledoc """
  Explicit local ref exchange with the backing Git store. No network
  operations. Only isolated, bare stores are writable. Own the repository
  exclusively and retain the observed operation and Git ref IDs.
  """

  alias JJ.{Bookmark, Conflict, Repository}
  alias JJ.Git.{Export, Import}
  alias JJ.Internal.{ExportRefs, GitRefs, Graph, Mutation}

  @doc """
  Imports local Git changes and reports bookmark targets, tags and change IDs.
  Ref conflicts are successful observations. Inspect `unmatched` before
  relying on any tracking target. Accepts `expected_operation: op`.
  """
  @spec import_refs(Repository.t(), keyword()) :: JJ.result(Import.t())
  def import_refs(repo, opts \\ []) do
    with {:ok, view} <- Mutation.prepare(repo, :import_refs, opts),
         {:ok, previous} <- inventory(view),
         {:ok, final} <- Mutation.execute(view, :import_refs) do
      Mutation.inspected(view, final, :import_refs, report(view, previous, final))
    end
  end

  defp inventory(view) do
    with {:ok, bookmarks} <- Bookmark.list(view),
         {:ok, tags} <- GitRefs.tags(view),
         {:ok, revisions} <- Graph.complete(view, :import_targets),
         {:ok, identities} <- GitRefs.inventory(bookmarks, tags, revisions) do
      {:ok, %{bookmarks: bookmarks, tags: tags, identities: identities}}
    end
  end

  defp changes(previous, current) do
    index = fn refs -> Map.new(refs, &{{&1.name, &1.remote}, &1}) end

    previous
    |> index.()
    |> GitRefs.differences(index.(current))
    |> Map.reject(fn
      {_, {%{} = old, %{} = new}} -> %{old | operation: new.operation} == new
      _ -> false
    end)
  end

  defp report(view, previous, final) do
    with {:ok, current} <- inventory(final),
         {:ok, snapshot} <- GitRefs.snapshot(view.repository) do
      {:ok,
       %Import{
         before_operation: view.operation,
         after_operation: final.operation,
         changes: changes(previous.bookmarks, current.bookmarks),
         bookmarks: current.bookmarks,
         tag_changes: changes(previous.tags, current.tags),
         tags: current.tags,
         identities: Map.merge(previous.identities, current.identities),
         conflicts: Conflict.bookmarks(current.bookmarks),
         unmatched: GitRefs.unmatched(snapshot, current.bookmarks)
       }}
    end
  end

  @doc """
  Exports **all** local bookmarks, rejecting deleted or divergent targets,
  conflicted ancestry, pending tag edits, changes to remote tracking refs
  and stale Git tracking state before execution.
  `expected_refs: %{name => commit_id}` optionally asserts the entire local
  set. It cannot narrow jj's export. `expected_operation: op` checks the head.

  This may move multiple Git refs. A failed command or unexpected ref movement
  returns an error with available before/after evidence. Never retries or
  restores the store. Use an exclusively owned disposable store.
  """
  @spec export_refs(Repository.t(), keyword()) :: JJ.result(Export.t())
  defdelegate export_refs(repo, opts \\ []), to: ExportRefs, as: :run
end
