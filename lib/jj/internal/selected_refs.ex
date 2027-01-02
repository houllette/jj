defmodule JJ.Internal.SelectedRefs do
  @moduledoc false
  alias JJ.{Bookmark, CommitId, Repository, View}
  alias JJ.Git.Export
  alias JJ.Internal.{ExportRefs, Extension, GitRefs, Graph, Mutation, Result, Selector}

  @doc "Checks requested local targets and each expected Git value before exporting."
  @spec run(Repository.t(), keyword()) :: JJ.result(Export.t())
  def run(repo, opts) do
    with {:ok, view} <- Mutation.prepare(repo, :export_selected, opts, validators()),
         {:ok, desired} <- plan(view, opts),
         {:ok, snapshot} <- GitRefs.snapshot(repo),
         :ok <- synchronized(view, snapshot, opts[:expected_refs]) do
      expected = snapshot |> Map.merge(desired) |> Map.reject(fn {_, id} -> is_nil(id) end)
      names = Map.keys(Keyword.get(opts, :bookmarks, %{}))
      tags = Map.keys(Keyword.get(opts, :tags, %{}))
      command = {:export_selected, names, tags}

      ExportRefs.local(view, snapshot, expected, fn -> write(view, command) end)
    end
  end

  defp write(view, command) do
    with {:ok, op} <- Extension.write(view, :export_selected, command) do
      {:ok, %{view | operation: op}}
    end
  end

  @doc "Option validators shared with explicit push requests."
  @spec validators() :: keyword()
  def validators, do: [bookmarks: &bookmarks?/1, tags: &manifest?/1, expected_refs: &manifest?/1]

  defp bookmarks?(map), do: manifest?(map) and not Map.has_key?(map, "HEAD")

  defp manifest?(map) when is_map(map) and map_size(map) <= 256 do
    Enum.all?(map, fn {name, id} ->
      Selector.name?(name) and (is_nil(id) or Selector.validate({:commit, id}) == :ok)
    end)
  end

  defp manifest?(_), do: false

  @doc "Requires an explicit, complete lease and checks only the requested ancestry."
  @spec plan(View.t(), keyword()) :: JJ.result(%{String.t() => CommitId.t() | nil})
  def plan(view, opts) do
    desired =
      Map.merge(
        prefixed("refs/heads/", Keyword.get(opts, :bookmarks, %{})),
        prefixed("refs/tags/", Keyword.get(opts, :tags, %{}))
      )

    expected = Keyword.get(opts, :expected_refs, %{})

    with :ok <- lease(desired, expected),
         {:ok, local} <- targets(view, nil),
         :ok <- matches(desired, local, :unexpected_local_target),
         :ok <- clean(view, desired) do
      {:ok, desired}
    end
  end

  defp prefixed(prefix, map), do: Map.new(map, fn {name, id} -> {prefix <> name, id} end)

  defp lease(desired, expected) do
    if map_size(desired) > 0 and MapSet.new(Map.keys(desired)) == MapSet.new(Map.keys(expected)) and
         Enum.all?(desired, fn {name, id} -> id != nil or expected[name] != nil end),
       do: :ok,
       else: reject(:incomplete_manifest)
  end

  defp targets(view, remote) do
    with {:ok, branches} <- Bookmark.list(view), {:ok, tags} <- GitRefs.tags(view) do
      {:ok, Map.merge(index(branches, "refs/heads/", remote), index(tags, "refs/tags/", remote))}
    end
  end

  defp index(refs, prefix, remote) do
    for ref <- refs, ref.remote == remote, ref.state != :absent, into: %{} do
      {prefix <> ref.name, if(ref.state == :normal, do: hd(ref.targets), else: :divergent)}
    end
  end

  defp synchronized(view, snapshot, expected) do
    with :ok <- matches(expected, snapshot, :unexpected_git_ref),
         {:ok, mirror} <- targets(view, "git") do
      matches(expected, mirror, :import_required)
    end
  end

  defp matches(expected, actual, reason) do
    case Enum.find(expected, fn {key, value} -> actual[key] != value end) do
      nil -> :ok
      {name, _} -> reject(reason, %{name: name, actual: actual[name]})
    end
  end

  defp clean(view, desired) do
    desired
    |> Map.values()
    |> Enum.uniq()
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce_while(:ok, fn id, :ok ->
      case check_target(view, id) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp check_target(view, id) do
    selection = {:intersection, {:ancestors, {:commit, id}}, :conflicts}

    with {:ok, page} <- Graph.query(view, selection, limit: 1) do
      cond do
        id.value == String.duplicate("0", 40) -> reject(:root_target)
        page.revisions != [] -> reject(:conflicted_ancestry, %{revision: hd(page.revisions)})
        true -> :ok
      end
    end
  end

  defp reject(reason, facts \\ %{}) do
    Result.error(:export_selected, :export_incomplete, :before,
      details: Map.put(facts, :reason, reason)
    )
  end
end
