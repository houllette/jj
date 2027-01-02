defmodule JJ.Conflict do
  @moduledoc """
  An unresolved file on a revision or an unresolved local bookmark.
  Native file sides are available through `sides/3`. Bookmark sides live
  on the associated `JJ.Bookmark`.
  """

  alias JJ.{Bookmark, CommitId, OperationId, Revision}
  alias JJ.Internal.Result

  @enforce_keys [:kind, :operation]
  defstruct [:kind, :operation, :revision, :path, :bookmark, :sides]

  @type t :: %__MODULE__{
          kind: :file | :bookmark,
          operation: OperationId.t(),
          revision: CommitId.t() | nil,
          path: String.t() | nil,
          bookmark: Bookmark.t() | nil,
          sides: [CommitId.t() | nil] | nil
        }

  @doc "Gets the ordered file additions and removals, including deletions."
  @spec sides(JJ.reader(), JJ.selector(), String.t()) :: JJ.result(JJ.Tree.Entry.t())
  def sides(reader, selector, path) do
    case JJ.Tree.entry(reader, selector, path) do
      {:ok, %{kind: :conflict}} = success -> success
      {:ok, _} -> Result.error(:conflict, :not_conflicted)
      error -> error
    end
  end

  @doc """
  Resolves one or more paths in a single rewrite. Supply normal file edits
  or `{:take, path, {:add, 0}}` to select a particular term. All targeted
  paths must still be conflicted. Other conflicts are preserved.
  """
  @spec resolve(
          JJ.Repository.t(),
          JJ.selector(),
          [JJ.Change.edit() | {:take, String.t(), {:add | :remove, non_neg_integer()}}],
          keyword()
        ) :: JJ.result(JJ.Change.t())
  def resolve(repo, selector, edits, opts \\ []) do
    with :ok <-
           Result.options(
             opts,
             [expected_operation: &is_struct(&1, OperationId)],
             :resolve
           ) do
      JJ.Change.single(repo, {:resolve, selector}, [edits: edits] ++ opts)
    end
  end

  @doc """
  Inspects unresolved file paths on one revision. Only a successful
  `{:ok, []}` proves the absence of file conflicts in the observed revision.
  A conflicted bookmark is an ambiguous selector.
  """
  @spec list(JJ.reader(), JJ.selector()) :: JJ.result([t()])
  def list(reader, selector) do
    with {:ok, revision} <- Revision.resolve(reader, selector), do: {:ok, files(revision)}
  end

  @doc "Returns file conflicts from an already decoded revision without running jj."
  @spec files(Revision.t()) :: [t()]
  def files(%Revision{} = revision) do
    for path <- revision.conflict_paths do
      %__MODULE__{
        kind: :file,
        operation: revision.operation,
        revision: revision.commit_id,
        path: path
      }
    end
  end

  @doc "Returns the local bookmark conflicts from a complete list of references."
  @spec bookmarks([Bookmark.t()]) :: [t()]
  def bookmarks(bookmarks) do
    for %Bookmark{remote: nil, state: :divergent} = ref <- bookmarks do
      %__MODULE__{kind: :bookmark, operation: ref.operation, bookmark: ref, sides: ref.targets}
    end
  end
end
