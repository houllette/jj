defmodule JJ.Internal.Reference do
  @moduledoc false
  alias JJ.{CommitId, OperationId, Repository}
  alias JJ.Internal.{Extension, GitRefs, Graph, Mutation, Result, Selector}

  @doc "Changes a single local name or tracking relationship at a guarded operation."
  @spec edit(Repository.t(), :bookmark | :tag, String.t(), term(), keyword()) ::
          JJ.result(OperationId.t())
  def edit(repo, kind, name, command, opts) do
    action = if kind == :tag, do: :tag_edit, else: :bookmark_edit

    with :ok <- Selector.validate({kind, name}),
         {:ok, view} <- Mutation.prepare(repo, action, opts, validators(command)),
         {:ok, refs} <- list(view, kind),
         {:ok, request} <- plan(view, refs, name, command, opts) do
      Extension.write(view, action, {:reference, kind == :tag, name, request})
    end
  end

  defp validators({:track, _, _}), do: []
  defp validators({:resolve, _}), do: []
  defp validators(_), do: [expected_target: &(Selector.validate({:commit, &1}) == :ok)]

  defp list(view, :tag), do: GitRefs.tags(view)
  defp list(view, :bookmark), do: JJ.Bookmark.list(view)
  defp find(refs, name, remote), do: Enum.find(refs, &(&1.name == name and &1.remote == remote))

  defp plan(_, refs, name, {:track, remote, enabled}, _) do
    cond do
      remote == "git" or not Selector.name?(remote) -> reject(:invalid_remote)
      is_nil(find(refs, name, remote)) -> reject(:missing_remote_ref)
      true -> {:ok, {:track, remote, enabled}}
    end
  end

  defp plan(view, refs, name, {:resolve, selector}, _) do
    case find(refs, name, nil) do
      %{state: :divergent} -> target(view, selector)
      _ -> Result.error(:reference, :not_conflicted)
    end
  end

  defp plan(view, refs, name, command, opts) do
    case find(refs, name, nil) do
      %{state: :divergent} -> Result.error(:reference, :ambiguous_revision)
      %{state: :normal, targets: [id]} -> local(view, refs, id, command, opts)
      _ -> local(view, refs, nil, command, opts)
    end
  end

  defp local(view, refs, id, command, opts) do
    expected = Keyword.get(opts, :expected_target, id)

    cond do
      expected != id ->
        reject(:unexpected_target)

      match?({:set, _}, command) and id != nil and not Keyword.has_key?(opts, :expected_target) ->
        reject(:target_exists)

      match?({:set, _}, command) ->
        target(view, elem(command, 1))

      is_nil(id) ->
        reject(:missing_local_ref)

      command == :delete ->
        {:ok, {:set, nil}}

      true ->
        rename(refs, elem(command, 1))
    end
  end

  defp rename(refs, dest) do
    with :ok <- Selector.validate({:bookmark, dest}) do
      if find(refs, dest, nil), do: reject(:target_exists), else: {:ok, {:rename, dest}}
    end
  end

  defp target(view, selector) do
    with {:ok, %{commit_id: %CommitId{value: raw}}} <- Graph.one(view, selector) do
      if raw == String.duplicate("0", 40), do: reject(:root_target), else: {:ok, {:set, raw}}
    end
  end

  defp reject(reason),
    do: Result.error(:reference, :invalid_selector, :before, details: %{reason: reason})
end
