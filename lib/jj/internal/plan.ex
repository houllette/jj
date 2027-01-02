defmodule JJ.Internal.Plan do
  @moduledoc false

  alias JJ.{CommitId, Revision, Rewrite, View}
  alias JJ.Internal.{Backend, Graph, Native, Result}

  @root String.duplicate("0", 40)
  @type t :: %{
          mode: :exact | :root,
          destination: CommitId.t(),
          all: [Revision.t()],
          selected: [Revision.t()],
          scope: [Revision.t()],
          base: CommitId.t()
        }

  @doc "Resolves the entire request and validates the affected topology before execution."
  @spec prepare(View.t(), Rewrite.selection(), JJ.selector()) :: JJ.result(t())
  def prepare(view, selection, destination) do
    with {:ok, mode, selectors} <- selection(selection),
         {:ok, target} <- Graph.one(view, destination),
         {:ok, ids} <- resolve(view, selectors),
         {:ok, rows} <- scope(view, ids, target.commit_id),
         {:ok, plan} <- plan(rows, mode, ids, target.commit_id),
         :ok <- view.repository.backend.check_paths(view.repository, paths(plan)) do
      {:ok, plan}
    end
  end

  # On native stores the index can restrict preflight to the descendant
  # closure of the requested IDs. CLI inspection keeps its full graph check.
  defp scope(%View{repository: %{backend: Native}} = view, ids, target) do
    query = {:rebase_scope, Enum.map(ids, & &1.value), target.value}
    with {:ok, rows} <- Graph.complete(view, query), do: {:ok, Enum.reverse(rows)}
  end

  defp scope(view, _, _), do: graph(view)

  @doc "Reads the operation delta, retaining evidence of unexpected additions and removals."
  @spec result(t(), View.t(), View.t()) :: JJ.result({t(), [Revision.t()]})
  def result(plan, before, %View{repository: %{backend: Native}} = final) do
    query = {:rebase_delta, before.operation.value, Enum.map(plan.all, & &1.commit_id.value)}

    with {:ok, rows} <- Graph.complete(final, query) do
      {lost, visible} = Enum.split_with(rows, & &1.hidden?)
      {:ok, {%{plan | all: plan.all ++ lost}, Enum.reverse(visible)}}
    end
  end

  def result(plan, _, final) do
    with {:ok, rows} <- graph(final), do: {:ok, {plan, rows}}
  end

  @doc "Requires a complete visible graph in parents-first order."
  @spec graph(View.t()) :: JJ.result([Revision.t()])
  def graph(view) do
    with {:ok, rows} <- Graph.complete(view, :all) do
      ordered = Enum.reverse(rows)

      if closed?(ordered),
        do: {:ok, ordered},
        else: Result.error(:rebase, :decode_failed, :decode)
    end
  end

  defp closed?([%{commit_id: %{value: @root} = root, parent_ids: []} | rest]) do
    Enum.reduce_while(rest, MapSet.new([root]), fn row, seen ->
      if not row.hidden? and row.parent_ids != [] and
           Enum.all?(row.parent_ids, &MapSet.member?(seen, &1)) do
        {:cont, MapSet.put(seen, row.commit_id)}
      else
        {:halt, false}
      end
    end) != false
  end

  defp closed?(_), do: false

  defp selection({:root, selector}), do: {:ok, :root, [selector]}

  defp selection({:exact, selectors}) when is_list(selectors) and length(selectors) in 1..256,
    do: {:ok, :exact, selectors}

  defp selection(_), do: Result.error(:rebase, :invalid_selector)

  defp resolve(view, selectors) do
    Enum.reduce_while(selectors, {:ok, MapSet.new()}, fn selector, {:ok, ids} ->
      case Graph.one(view, selector) do
        {:ok, row} ->
          include(ids, row.commit_id)

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  defp include(ids, id) do
    if MapSet.member?(ids, id),
      do: {:halt, Result.error(:rebase, :invalid_selector)},
      else: {:cont, {:ok, MapSet.put(ids, id)}}
  end

  defp plan(rows, mode, ids, target) do
    chosen = Enum.filter(rows, &MapSet.member?(ids, &1.commit_id))

    if length(chosen) == MapSet.size(ids) and Enum.any?(rows, &(&1.commit_id == target)) do
      scope = descendants(rows, hd(chosen).commit_id)
      selected = if mode == :root, do: scope, else: chosen
      build(mode, target, rows, selected, scope)
    else
      Result.error(:rebase, :decode_failed, :before)
    end
  end

  defp build(mode, target, all, selected, scope) do
    cond do
      Enum.any?(scope, &(&1.commit_id == target)) ->
        reject(:cycle)

      Enum.any?(scope, &(&1.immutable? or length(&1.parent_ids) != 1)) ->
        reject(:merge_or_immutable)

      Enum.any?(scope, & &1.divergent?) ->
        Result.error(:rebase, :ambiguous_revision)

      mode == :exact and not linear?(selected) ->
        reject(:non_linear)

      true ->
        [base] = hd(selected).parent_ids

        {:ok,
         %{
           mode: mode,
           destination: target,
           all: all,
           scope: scope,
           selected: selected,
           base: base
         }}
    end
  end

  defp reject(reason),
    do: Result.error(:rebase, :unsupported_capability, :before, details: %{reason: reason})

  defp descendants(rows, id) do
    {result, _} =
      Enum.reduce(rows, {[], MapSet.new()}, fn row, {acc, seen} = state ->
        if row.commit_id == id or Enum.any?(row.parent_ids, &MapSet.member?(seen, &1)) do
          {[row | acc], MapSet.put(seen, row.commit_id)}
        else
          state
        end
      end)

    Enum.reverse(result)
  end

  defp linear?([_]), do: true

  defp linear?([left, right | rest]),
    do: right.parent_ids == [left.commit_id] and linear?([right | rest])

  defp paths(plan), do: [plan.base, plan.destination | Enum.map(plan.scope, & &1.commit_id)]

  @doc "Reduces the plan to the exact IDs needed by the backend."
  @spec request(t()) :: Backend.write()
  def request(%{mode: :root, selected: [root | _], destination: target}),
    do: {:rebase, :root, [root.commit_id], target}

  def request(%{mode: :exact, selected: selected, destination: target}),
    do: {:rebase, :exact, Enum.map(selected, & &1.commit_id), target}
end
