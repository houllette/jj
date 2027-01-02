defmodule JJ.Internal.ExportRefs do
  @moduledoc false

  alias JJ.{Bookmark, CommitId, Conflict, Repository}
  alias JJ.Git.Export
  alias JJ.Internal.{ExportHead, GitRefs, Graph, Mutation, Result, Selector}

  @doc "Checks the entire export set and compares native Git observations after the attempt."
  @spec run(Repository.t(), keyword()) :: JJ.result(Export.t())
  def run(repo, opts) do
    with {:ok, view} <- Mutation.prepare(repo, :export_refs, opts, expected_refs: &manifest?/1),
         {:ok, bookmarks} <- Bookmark.list(view),
         {:ok, tags} <- GitRefs.tags(view),
         :ok <- synchronized_tags(tags),
         {:ok, snapshot} <- GitRefs.snapshot(repo),
         {:ok, targets} <- validate(bookmarks, snapshot, opts),
         :ok <- clean(view, bookmarks, targets) do
      expected =
        Map.merge(snapshot, Map.new(targets, fn {name, id} -> {"refs/heads/" <> name, id} end))

      local(view, snapshot, expected, fn -> Mutation.execute(view, :export_refs) end)
    end
  end

  # jj also exports tags. A bookmark export must not create, move or delete
  # them. Compare peeled IDs so an unchanged annotated tag stays eligible.
  defp synchronized_tags(tags) do
    relevant = Enum.filter(tags, &(&1.remote in [nil, "git"]))
    local = GitRefs.targets(relevant, nil)
    tracked = GitRefs.targets(relevant, "git")

    if Enum.all?(relevant, &(&1.state == :normal)) and local == tracked,
      do: :ok,
      else: reject(:pending_tags, %{tags: relevant})
  end

  defp manifest?(map) when is_map(map) do
    Enum.all?(map, fn
      {name, %CommitId{value: value} = id} ->
        Selector.name?(name) and CommitId.parse(value) == {:ok, id}

      _ ->
        false
    end)
  end

  defp manifest?(_), do: false

  defp validate(bookmarks, snapshot, opts) do
    local = Enum.filter(bookmarks, &is_nil(&1.remote))
    targets = GitRefs.targets(local, nil)
    unmatched = GitRefs.unmatched(snapshot, bookmarks)
    remote_changes = GitRefs.remote_changes(snapshot, bookmarks)

    cond do
      length(local) != map_size(targets) or not Enum.all?(targets, &exportable?/1) ->
        reject(:unresolved_bookmarks, %{bookmarks: local})

      unmatched != [] ->
        reject(:import_required, %{unmatched: unmatched})

      map_size(remote_changes) > 0 ->
        reject(:pending_remote_refs, %{remote_changes: remote_changes})

      Keyword.get(opts, :expected_refs, targets) != targets ->
        reject(:unexpected_bookmarks, %{actual: targets})

      true ->
        {:ok, targets}
    end
  end

  defp exportable?({name, id}) do
    Selector.name?(name) and name != "HEAD" and id.value != String.duplicate("0", 40)
  end

  defp clean(view, bookmarks, targets) do
    with {:ok, revisions} <- Graph.complete(view, :export_ancestry) do
      ids = MapSet.new(revisions, & &1.commit_id)
      conflicts = Enum.flat_map(revisions, &Conflict.files/1)
      parents = Enum.flat_map(revisions, & &1.parent_ids)

      cond do
        conflicts != [] ->
          reject(:conflicted_ancestry, %{conflicts: conflicts})

        not GitRefs.consistent?(bookmarks, revisions) or
            not Enum.all?(Map.values(targets) ++ parents, &MapSet.member?(ids, &1)) ->
          reject(:incomplete_ancestry, %{})

        true ->
          :ok
      end
    end
  end

  defp reject(reason, facts) do
    Result.error(:export_refs, :export_incomplete, :before,
      details: Map.put(facts, :reason, reason)
    )
  end

  @doc "Runs an export on a private bare store and verifies the result."
  @spec local(JJ.View.t(), map(), map(), (-> JJ.result(JJ.View.t()))) :: JJ.result(Export.t())
  def local(view, before, expected, write) do
    result = ExportHead.run(view, before, expected, write)
    verify(view, result, before, expected, GitRefs.snapshot(view.repository))
  end

  @doc "Verifies the observed effects of a guarded all-ref or selective export."
  @spec verify(JJ.View.t(), JJ.result(JJ.View.t()), map(), map(), JJ.result(map())) ::
          JJ.result(Export.t())
  def verify(view, {:ok, final}, before, expected, {:ok, actual}) do
    facts = evidence(before, expected, actual)

    if actual == expected do
      {:ok,
       %Export{
         before_operation: view.operation,
         after_operation: final.operation,
         refs_before: before,
         refs_after: actual,
         changes: facts.changes
       }}
    else
      outcome = if final == view, do: :unknown, else: :applied

      Result.error(:export_refs, :export_incomplete, :after,
        outcome: outcome,
        before_operation: view.operation,
        after_operation: final.operation,
        details: facts
      )
    end
  end

  def verify(view, {:ok, final}, before, expected, {:error, error}) do
    outcome = if final == view, do: :unknown, else: :applied

    {:error,
     %{
       error
       | operation: :export_refs,
         phase: :after,
         outcome: outcome,
         before_operation: view.operation,
         after_operation: final.operation,
         details: %{refs_before: before, expected: expected}
     }}
  end

  def verify(_, {:error, error}, before, expected, observed) do
    facts =
      case observed do
        {:ok, actual} -> evidence(before, expected, actual)
        {:error, reason} -> %{refs_before: before, expected: expected, inspection: reason}
      end

    {:error, %{error | details: Map.merge(error.details, facts)}}
  end

  defp evidence(before, expected, actual) do
    %{
      refs_before: before,
      refs_after: actual,
      expected: expected,
      changes: GitRefs.differences(before, actual),
      unexpected: GitRefs.differences(expected, actual)
    }
  end
end
