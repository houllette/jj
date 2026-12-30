defmodule JJ.Internal.GitRefs do
  @moduledoc false

  alias JJ.Internal.Result
  alias JJ.Repository

  @typep ref_record :: JJ.Bookmark.t() | JJ.Git.Tag.t()

  @doc "Checks that each observed name occurs once per namespace in this view."
  @spec check([ref_record()], JJ.View.t(), :bookmarks | :tags) ::
          :ok | {:error, JJ.Error.t()}
  def check(refs, view, kind) do
    if Enum.all?(refs, &(&1.operation == view.operation)) and
         Enum.uniq_by(refs, &{&1.name, &1.remote}) == refs,
       do: :ok,
       else: Result.error(kind, :decode_failed, :decode)
  end

  @doc "Reads all tag records relevant to ref exchange."
  @spec tags(JJ.View.t()) :: JJ.result([JJ.Git.Tag.t()])
  def tags(view) do
    with {:ok, tags} <- view.repository.backend.tags(view),
         :ok <- check(tags, view, :tags) do
      {:ok, tags}
    end
  end

  @doc "Reads an independent snapshot of ordinary refs from the backing store."
  @spec snapshot(Repository.t()) :: JJ.result(JJ.Git.Export.refs())
  def snapshot(repo), do: repo.backend.git_refs(repo)

  @doc "Projects local branch names without the Git namespace prefix."
  @spec heads(map()) :: map()
  def heads(refs) do
    for {"refs/heads/" <> name, target} <- refs, into: %{}, do: {name, target}
  end

  @doc "Projects unambiguous targets for one local or remote namespace."
  @spec targets([ref_record()], String.t() | nil) :: map()
  def targets(refs, remote) do
    for %{name: name, remote: ^remote, state: :normal, targets: [target]} <- refs,
        into: %{},
        do: {name, target}
  end

  @doc "Confirms that every local bookmark is accounted for on the observed revisions."
  @spec consistent?([JJ.Bookmark.t()], [JJ.Revision.t()]) :: boolean()
  def consistent?(bookmarks, revisions) do
    expected =
      for %{remote: nil} = ref <- bookmarks,
          id <- ref.targets,
          id != nil,
          into: MapSet.new(),
          do: {ref.name, id}

    observed =
      for row <- revisions, name <- row.bookmarks, into: MapSet.new(), do: {name, row.commit_id}

    expected == observed
  end

  @doc "Checks that import inventory includes each local and remote bookmark and tag target."
  @spec inventory([JJ.Bookmark.t()], [JJ.Git.Tag.t()], [JJ.Revision.t()]) :: JJ.result(map())
  def inventory(bookmarks, tags, revisions) do
    ids =
      for ref <- bookmarks ++ tags,
          id <- ref.targets,
          id != nil,
          into: MapSet.new(),
          do: id

    if consistent?(bookmarks, revisions) and MapSet.new(revisions, & &1.commit_id) == ids do
      {:ok, Map.new(revisions, &{&1.commit_id, &1.change_id})}
    else
      Result.error(:import_refs, :decode_failed, :decode)
    end
  end

  @doc "Returns the changed entries with both observed values."
  @spec differences(map(), map()) :: map()
  def differences(left, right) do
    for key <- Enum.uniq(Map.keys(left) ++ Map.keys(right)),
        left[key] != right[key],
        into: %{},
        do: {key, {left[key], right[key]}}
  end

  @doc "Lists branches that differ from their imported tracking state."
  @spec unmatched(map(), [JJ.Bookmark.t()]) :: [String.t()]
  def unmatched(snapshot, refs) do
    snapshot |> heads() |> differences(targets(refs, "git")) |> Map.keys() |> Enum.sort()
  end

  @doc "Detects pending changes to Git tracking refs outside the local bookmark namespace."
  @spec remote_changes(map(), [JJ.Bookmark.t()]) :: map()
  def remote_changes(snapshot, refs) do
    # A symbolic remote HEAD follows another branch. Compare the direct refs.
    native =
      for {"refs/remotes/" <> _ = key, target} <- snapshot,
          not match?({:symbolic, _, _}, target),
          into: %{},
          do: {key, target}

    tracked =
      for %{remote: remote, name: name} = ref <- refs,
          remote not in [nil, "git"],
          into: %{} do
        value = if ref.state == :normal, do: hd(ref.targets), else: :unresolved
        {"refs/remotes/" <> remote <> "/" <> name, value}
      end

    differences(native, tracked)
  end
end
