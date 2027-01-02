defmodule JJ.Internal.History do
  @moduledoc false
  alias JJ.{Bookmark, Operation, Repository, View}
  alias JJ.Internal.{Decode, Extension, GitRefs, Graph, Mutation, Native, Result, Workspace}
  alias JJ.Internal.Native.Job

  @doc "Runs a bounded walk from the pinned operation."
  @spec walk(View.t(), atom(), keyword(), (pos_integer() -> term())) ::
          JJ.result({list(), boolean()})
  def walk(view, action, opts, build) do
    repo = view.repository

    with :ok <- Result.options(opts, [limit: &(&1 in 1..repo.max_records)], action) do
      count = Keyword.get(opts, :limit, min(repo.max_records, 100))
      Job.run(repo, action, {:history, view.operation.value, build.(count)})
    end
  end

  @doc "Reads the desired checkout IDs at the supplied operation."
  @spec workspaces(View.t()) :: JJ.result(map())
  def workspaces(view) do
    with {:ok, rows} <-
           Job.run(view.repository, :workspaces, {:history, view.operation.value, :workspaces}) do
      {:ok, Map.new(rows, fn {name, id} -> {name, Decode.commit!(id)} end)}
    end
  end

  @doc "Compares visible change identities and live reference values at two pinned operations."
  @spec diff(View.t(), View.t()) :: JJ.result(map())
  def diff(left, right) do
    with {:ok, changes} <- changes(left, right),
         {:ok, bookmarks} <- references(left, right, &Bookmark.list/1),
         {:ok, tags} <- references(left, right, &GitRefs.tags/1) do
      {:ok,
       %{
         before_operation: left.operation,
         after_operation: right.operation,
         changes: changes,
         bookmarks: bookmarks,
         tags: tags
       }}
    end
  end

  defp references(left, right, list) do
    with {:ok, before} <- list.(left), {:ok, after_refs} <- list.(right) do
      {:ok, GitRefs.differences(index(before), index(after_refs))}
    end
  end

  defp changes(%View{repository: %{backend: Native} = repo} = left, right) do
    query = {:history, left.operation.value, {:delta, right.operation.value}}

    with {:ok, rows} <- Job.run(repo, :operation_diff, query) do
      {:ok,
       Map.new(rows, fn {change, a, b} ->
         {Extension.change(change), {targets(a), targets(b)}}
       end)}
    end
  end

  defp changes(left, right) do
    with {:ok, a} <- Graph.complete(left, :all), {:ok, b} <- Graph.complete(right, :all) do
      {:ok, GitRefs.differences(group(a), group(b))}
    end
  end

  defp group(revisions) do
    revisions
    |> Enum.group_by(& &1.change_id, & &1.commit_id)
    |> Map.new(fn {id, ids} -> {id, Enum.sort(ids)} end)
  end

  defp targets([]), do: nil
  defp targets(ids), do: Enum.map(ids, &Decode.commit!/1)

  defp index(refs) do
    Map.new(refs, fn r ->
      {{r.name, r.remote}, Map.take(r, [:state, :targets, :removed_targets, :tracked?])}
    end)
  end

  @doc "Restores a single scoped operation or undoes the latest local operation."
  @spec restore(Repository.t(), atom(), term(), keyword()) :: JJ.result(JJ.OperationId.t())
  def restore(repo, action, op, opts) do
    with {:ok, view} <- Mutation.prepare(repo, :restore, opts),
         {:ok, command} <- restore_request(repo, action, op) do
      Extension.write(view, action, {:history, command})
    end
  end

  defp restore_request(_, :undo, _), do: {:ok, :undo}

  defp restore_request(repo, action, op) do
    with {:ok, _} <- Operation.at(repo, op), do: {:ok, {action, op.value}}
  end

  @doc "Only the reviewed operation heads can be reconciled."
  @spec reconcile(Repository.t(), [JJ.OperationId.t()]) :: JJ.result(JJ.OperationId.t())
  def reconcile(%Repository{backend: Native} = repo, reviewed)
      when is_list(reviewed) and length(reviewed) > 1 do
    with {:ok, current} <- Operation.heads(repo),
         true <- Enum.sort(reviewed) == current,
         :ok <- Workspace.writable(repo, :reconcile),
         {:ok, id} <- Job.run(repo, :reconcile, {:reconcile, Enum.map(current, & &1.value)}) do
      {:ok, Extension.operation(repo, id)}
    else
      false -> Result.error(:reconcile, :stale_operation, :before)
      {:error, _} = failure -> failure
    end
  end

  def reconcile(_, _), do: Result.error(:reconcile, :unsupported_capability)
end
