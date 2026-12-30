defmodule JJ.Conflict do
  @moduledoc """
  An unresolved file on a revision or an unresolved local bookmark.
  File sides are unavailable in this adapter. Bookmark sides are available
  on the associated `JJ.Bookmark`.
  """

  alias JJ.{Bookmark, CommitId, OperationId, Revision}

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
