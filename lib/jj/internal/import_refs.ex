defmodule JJ.Internal.ImportRefs do
  @moduledoc false
  alias JJ.{Bookmark, Conflict}
  alias JJ.Git.Import
  alias JJ.Internal.{GitRefs, Graph}

  @doc "Captures all identities and reference values at one operation."
  @spec inventory(JJ.View.t()) :: JJ.result(map())
  def inventory(view) do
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

  @doc "Computes the observed changes of an import or a fetch."
  @spec report(JJ.View.t(), map(), JJ.View.t()) :: JJ.result(Import.t())
  def report(view, previous, final) do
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
end
