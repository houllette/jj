defmodule JJ.Internal.Rewrite do
  @moduledoc false

  alias JJ.{Bookmark, Conflict, Repository, Revision, View}
  alias JJ.Internal.{Mutation, Plan, Result}
  alias JJ.Rewrite, as: Report

  @doc "Runs one planned rebase and inspects the resulting view."
  @spec rebase(Repository.t(), Report.selection(), keyword()) :: JJ.result(Report.t())
  def rebase(repo, selection, opts) do
    with {:ok, view} <- Mutation.prepare(repo, :rebase, opts, onto: fn _ -> true end),
         {:ok, destination} <- Keyword.fetch(opts, :onto),
         {:ok, plan} <- Plan.prepare(view, selection, destination),
         {:ok, final} <- Mutation.execute(view, Plan.request(plan)) do
      Mutation.inspected(view, final, :rebase, inspect_result(view, final, plan))
    else
      :error -> Result.error(:rebase, :invalid_options)
      {:error, error} -> {:error, %{error | operation: :rebase}}
    end
  end

  defp inspect_result(view, final, plan) do
    with {:ok, {plan, rows}} <- Plan.result(plan, view, final),
         {:ok, bookmarks} <- Bookmark.list(final) do
      {:ok, compare(plan, view, final, rows, bookmarks)}
    end
  end

  @doc "Builds correspondences from full change identities and confirmed parents."
  @spec compare(Plan.t(), View.t(), View.t(), [Revision.t()], [Bookmark.t()]) :: Report.t()
  def compare(plan, view, final, rows, bookmarks) do
    selected = MapSet.new(plan.selected, & &1.commit_id)
    by_change = Enum.group_by(rows, & &1.change_id)

    {mapping, problems} =
      Enum.reduce(plan.scope, {%{}, []}, fn row, {mapping, problems} ->
        parent = expected_parent(row, plan, selected, mapping)
        candidates = Map.get(by_change, row.change_id, [])

        case identify(row, parent, candidates) do
          {:ok, id} -> {Map.put(mapping, row.commit_id, id), problems}
          reason -> {mapping, [issue(row.commit_id, reason, candidates) | problems]}
        end
      end)

    by_id = Map.new(rows, &{&1.commit_id, &1})
    unresolved = Enum.reverse(problems) ++ differences(plan, rows, by_id)
    scope = MapSet.new(plan.scope, & &1.change_id)
    changed = Enum.filter(rows, &MapSet.member?(scope, &1.change_id))
    conflicts = Enum.flat_map(changed, &Conflict.files/1) ++ Conflict.bookmarks(bookmarks)

    descendants =
      Enum.reject(plan.scope, fn row ->
        MapSet.member?(selected, row.commit_id) or mapping[row.commit_id] == row.commit_id
      end)

    %Report{
      before_operation: view.operation,
      after_operation: final.operation,
      mode: plan.mode,
      destination: plan.destination,
      selected: plan.selected,
      results: observed(plan.selected, mapping, by_id),
      mapping: mapping,
      affected_descendants: observed(descendants, mapping, by_id),
      unresolved: unresolved,
      complete?: unresolved == [],
      conflicts: conflicts,
      conflicted?: if(unresolved == [] or conflicts != [], do: conflicts != [], else: nil)
    }
  end

  defp expected_parent(row, plan, selected, mapping) do
    [parent] = row.parent_ids

    cond do
      row.commit_id == hd(plan.selected).commit_id -> plan.destination
      MapSet.member?(selected, row.commit_id) -> mapping[parent]
      MapSet.member?(selected, parent) -> plan.base
      true -> mapping[parent]
    end
  end

  defp identify(_, _, []), do: :missing
  defp identify(_, _, [_, _ | _]), do: :multiple
  defp identify(_, _, [%{divergent?: true}]), do: :divergent
  defp identify(_, nil, _), do: :unverified_parent
  defp identify(%{empty?: false}, _, [%{empty?: true}]), do: :emptied
  defp identify(_, parent, [%{parent_ids: [parent], commit_id: id}]), do: {:ok, id}
  defp identify(_, _, _), do: :parent_mismatch

  defp differences(plan, rows, by_id) do
    original = MapSet.new(plan.all, & &1.commit_id)
    affected = MapSet.new(plan.scope, & &1.commit_id)
    affected_changes = MapSet.new(plan.scope, & &1.change_id)

    missing =
      for row <- plan.all,
          not MapSet.member?(affected, row.commit_id),
          not Map.has_key?(by_id, row.commit_id),
          do: issue(row.commit_id, :missing_sibling, [])

    extra =
      for row <- rows,
          not MapSet.member?(original, row.commit_id),
          not MapSet.member?(affected_changes, row.change_id),
          do: issue(nil, :unexpected_revision, [row])

    missing ++ extra
  end

  defp issue(id, reason, candidates) do
    %{old: id, reason: reason, candidates: Enum.map(candidates, & &1.commit_id)}
  end

  defp observed(originals, mapping, by_id) do
    for old <- originals, id = mapping[old.commit_id], do: Map.fetch!(by_id, id)
  end
end
