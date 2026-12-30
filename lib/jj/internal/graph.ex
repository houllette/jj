defmodule JJ.Internal.Graph do
  @moduledoc false

  alias JJ.{Bookmark, Revision, Revset, View}
  alias JJ.Internal.{Backend, Operations, Result, Selector}

  @doc "Requires a single visible result and checks for a deleted side of a bookmark conflict."
  @spec one(JJ.reader(), JJ.selector()) :: JJ.result(Revision.t())
  def one(reader, selector) do
    with :ok <- Selector.validate(selector),
         {:ok, view} <- Operations.pin(reader),
         {:ok, expected} <- bookmark_target(view, selector),
         {:ok, revisions} <- fetch(view, selector, 2) do
      case revisions do
        [] when expected != nil ->
          Result.error(:resolve, :decode_failed, :decode)

        [] ->
          Result.error(:resolve, :missing_revision)

        [%{commit_id: id}] when expected != nil and expected != id ->
          Result.error(:resolve, :decode_failed, :decode)

        [%{divergent?: true}] when elem(selector, 0) == :change ->
          Result.error(:resolve, :ambiguous_revision)

        [revision] ->
          {:ok, revision}

        _ ->
          Result.error(:resolve, :ambiguous_revision)
      end
    end
  end

  defp bookmark_target(view, {:bookmark, name}) do
    with {:ok, refs} <- Bookmark.list(view) do
      case Enum.find(refs, &(&1.remote == nil and &1.name == name)) do
        %{state: :divergent} -> Result.error(:resolve, :ambiguous_revision)
        %{state: :normal, targets: [id]} -> {:ok, id}
        _ -> Result.error(:resolve, :missing_revision)
      end
    end
  end

  defp bookmark_target(_, _), do: {:ok, nil}

  @doc "Captures the operation before evaluating and limiting a selection."
  @spec query(JJ.reader(), Revset.selection(), keyword()) :: JJ.result(Revset.t())
  def query(reader, selection, opts) do
    with {:ok, view} <- Operations.pin(reader),
         :ok <- options(opts, view.repository.max_records),
         {:ok, request, require_match} <- prepare(view, selection) do
      limit = Keyword.get(opts, :limit, min(view.repository.max_records, 100))
      order = Keyword.get(opts, :order, :children_first)

      case fetch(view, request, limit + 1) do
        {:ok, []} when request in [:all, :root] -> Result.error(:query, :decode_failed, :decode)
        {:ok, []} when require_match -> Result.error(:query, :missing_revision)
        {:ok, rows} -> {:ok, page(view, rows, limit, order)}
        {:error, _} = error -> error
      end
    end
  end

  @doc "Refuses to use a truncated query as input to a mutation."
  @spec complete(View.t(), Backend.inventory()) :: JJ.result([Revision.t()])
  def complete(view, inventory) do
    max = view.repository.max_records

    with {:ok, rows} <- fetch(view, inventory, max + 1) do
      if length(rows) <= max, do: {:ok, rows}, else: Result.error(:query, :output_limit, :decode)
    end
  end

  defp options(options, max) do
    Result.options(
      options,
      [
        limit: &(is_integer(&1) and &1 > 0 and &1 <= max),
        order: &(&1 in [:children_first, :parents_first])
      ],
      :query
    )
  end

  defp page(view, rows, limit, order) do
    {selected, extra} = Enum.split(rows, limit)
    revisions = if order == :parents_first, do: Enum.reverse(selected), else: selected

    %Revset{
      operation: view.operation,
      revisions: revisions,
      truncated?: extra != [],
      order: order
    }
  end

  defp fetch(view, selection, n) do
    with {:ok, rows} <- view.repository.backend.revisions(view, selection, n) do
      valid = Enum.all?(rows, &(&1.operation == view.operation and matches?(selection, &1)))

      if valid and Enum.uniq_by(rows, & &1.commit_id) == rows,
        do: {:ok, rows},
        else: Result.error(:query, :decode_failed, :decode)
    end
  end

  defp matches?(:import_targets, _), do: true
  defp matches?({:expression, _}, _), do: true
  defp matches?(_, %{hidden?: true}), do: false
  defp matches?({:commit, id}, row), do: row.commit_id == id
  defp matches?({:change, id}, row), do: row.change_id == id
  defp matches?({:bookmark, name}, row), do: name in row.bookmarks
  defp matches?(:root, row), do: row.parent_ids == []
  defp matches?(_, _), do: true

  defp prepare(_, :all), do: {:ok, :all, false}
  defp prepare(_, :root), do: {:ok, :root, true}

  defp prepare(_, {:expression, text}) do
    if Result.text?(text),
      do: {:ok, {:expression, text}, false},
      else: Result.error(:query, :invalid_selector)
  end

  defp prepare(view, {kind, selector}) when kind in [:ancestors, :descendants] do
    with {:ok, revision} <- one(view, selector) do
      {:ok, {kind, revision.commit_id}, true}
    end
  end

  defp prepare(view, {:range, from, to}) do
    with {:ok, start} <- one(view, from), {:ok, finish} <- one(view, to) do
      {:ok, {:range, start.commit_id, finish.commit_id}, false}
    end
  end

  defp prepare(_, selector) do
    with :ok <- Selector.validate(selector), do: {:ok, selector, true}
  end
end
