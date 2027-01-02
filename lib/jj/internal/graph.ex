defmodule JJ.Internal.Graph do
  @moduledoc false

  alias JJ.{Bookmark, Revision, Revset, View}
  alias JJ.Internal.{Backend, Expressions, Extension, GitRefs, Operations, Result, Selector}

  @doc "Requires a single visible result and checks for a deleted side of a bookmark conflict."
  @spec one(JJ.reader(), JJ.selector()) :: JJ.result(Revision.t())
  def one(reader, selector) do
    with :ok <- Selector.validate(selector),
         {:ok, view} <- Operations.pin(reader),
         {:ok, selector} <- normalize(view, selector),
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

  defp normalize(view, {:tag, name}), do: normalize(view, {:tag, name, nil})

  defp normalize(view, {kind, name, remote}) do
    records = if kind == :tag, do: GitRefs.tags(view), else: Bookmark.list(view)

    with {:ok, refs} <- records do
      case Enum.find(refs, &(&1.remote == remote and &1.name == name)) do
        %{state: :divergent} -> Result.error(:resolve, :ambiguous_revision)
        %{state: :normal, targets: [id]} -> {:ok, {:commit, id}}
        _ -> Result.error(:resolve, :missing_revision)
      end
    end
  end

  defp normalize(_view, selector), do: {:ok, selector}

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
        {:ok, rows} -> {:ok, page(view, rows, limit, order, selection, 0)}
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

  @doc "Continues from the original operation even if the live head has changed."
  @spec next(JJ.Repository.t(), Revset.t()) :: JJ.result(Revset.t())
  def next(repo, %Revset{
        operation: op,
        cursor: {op, order, selection, limit, offset},
        order: order,
        truncated?: true
      })
      when offset in 1..4_294_967_295 do
    with {:ok, view} <- JJ.Operation.at(repo, op),
         :ok <- options([limit: limit, order: order], repo.max_records),
         {:ok, request, _} <- prepare(view, selection),
         {:ok, rows} <- fetch(view, request, {limit + 1, offset}) do
      {:ok, page(view, rows, limit, order, selection, offset)}
    end
  end

  def next(_, _), do: Result.error(:query, :invalid_selector)

  defp page(view, rows, limit, order, selection, offset) do
    {selected, extra} = Enum.split(rows, limit)
    revisions = if order == :parents_first, do: Enum.reverse(selected), else: selected

    %Revset{
      operation: view.operation,
      revisions: revisions,
      truncated?: extra != [],
      cursor: if(extra != [], do: {view.operation, order, selection, limit, offset + limit}),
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

  defp matches?({:rebase_delta, _, _}, _), do: true
  defp matches?(:import_targets, _), do: true
  defp matches?({:expression, _}, _), do: true
  defp matches?(_, %{hidden?: true}), do: false
  defp matches?({:commit, id}, row), do: row.commit_id == id
  defp matches?({:change, id}, row), do: row.change_id == id
  defp matches?({:bookmark, name}, row), do: name in row.bookmarks
  defp matches?(:root, row), do: row.parent_ids == []
  defp matches?(_, _), do: true

  defp prepare(view, s), do: prepare(view, s, 0)
  defp prepare(_, _, depth) when depth > 64, do: Result.error(:query, :invalid_selector)
  defp prepare(_, :all, _), do: {:ok, :all, false}
  defp prepare(_, :root, _), do: {:ok, :root, true}

  defp prepare(_, {:expression, text}, _) do
    if Result.text?(text),
      do: {:ok, {:expression, text}, false},
      else: Result.error(:query, :invalid_selector)
  end

  defp prepare(view, {kind, selector}, _) when kind in [:ancestors, :descendants] do
    with {:ok, revision} <- one(view, selector) do
      {:ok, {kind, revision.commit_id}, true}
    end
  end

  defp prepare(view, {:range, from, to}, _) do
    with {:ok, start} <- one(view, from), {:ok, finish} <- one(view, to) do
      {:ok, {:range, start.commit_id, finish.commit_id}, false}
    end
  end

  defp prepare(view, selector, _) when elem(selector, 0) in [:commit, :change, :bookmark, :tag] do
    with :ok <- Selector.validate(selector),
         {:ok, resolved} <- normalize(view, selector),
         do: {:ok, resolved, true}
  end

  defp prepare(view, selection, depth) do
    render = fn input ->
      with {:ok, request, _} <- prepare(view, input, depth + 1),
           do: {:ok, Expressions.expression(request)}
    end

    with {:ok, text} <- Expressions.compose(selection, render) do
      prepare(view, {:expression, text}, depth)
    end
  end

  @doc "Resolves inputs before invoking the native parser."
  @spec validate(JJ.reader(), Revset.selection()) :: JJ.result([String.t()])
  def validate(reader, selection) do
    with {:ok, view} <- Extension.view(reader, :revset),
         {:ok, request, _} <- prepare(view, selection),
         do: Extension.validate(view, :revset, Expressions.expression(request))
  end
end
