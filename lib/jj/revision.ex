defmodule JJ.Revision do
  @moduledoc """
  A revision observed at `operation`. Parents are in commit order and
  `bookmarks` contains local names only. The summary contains up to 256
  bytes of the first description line, ending at a UTF-8 character boundary.
  Conflict paths are repository-relative.
  """

  alias JJ.{ChangeId, CommitId, OperationId}
  alias JJ.Internal.Decode
  alias JJ.Internal.Extension
  alias JJ.Internal.Graph

  @enforce_keys [
    :operation,
    :commit_id,
    :change_id,
    :parent_ids,
    :conflicted?,
    :conflict_paths,
    :summary,
    :author,
    :bookmarks,
    :empty?,
    :hidden?,
    :divergent?,
    :immutable?
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          operation: OperationId.t(),
          commit_id: CommitId.t(),
          change_id: ChangeId.t(),
          parent_ids: [CommitId.t()],
          conflicted?: boolean(),
          conflict_paths: [String.t()],
          summary: String.t(),
          author: String.t(),
          bookmarks: [String.t()],
          empty?: boolean(),
          hidden?: boolean(),
          divergent?: boolean(),
          immutable?: boolean()
        }

  defmodule Details do
    @moduledoc """
    Full metadata at a pinned operation. Signature timestamps use Unix milliseconds
    and offsets use minutes east of UTC. Tree IDs include all terms of a merge.
    """
    @type signature :: %{
            name: String.t(),
            email: String.t(),
            timestamp: integer(),
            offset: integer()
          }
    defstruct [
      :operation,
      :commit_id,
      :change_id,
      :parent_ids,
      :description,
      :author,
      :committer,
      :signed?,
      :conflicted?,
      :tree_ids
    ]

    @type t :: %__MODULE__{
            operation: JJ.OperationId.t(),
            commit_id: JJ.CommitId.t(),
            change_id: JJ.ChangeId.t(),
            parent_ids: [JJ.CommitId.t()],
            description: String.t(),
            author: signature(),
            committer: signature(),
            signed?: boolean(),
            conflicted?: boolean(),
            tree_ids: [String.t()]
          }
  end

  @doc "Returns the complete description, signatures, parents and tree identities on native."
  @spec details(JJ.reader(), JJ.selector()) :: JJ.result(Details.t())
  def details(reader, selector) do
    with {:ok, {view, id}} <- Extension.revision(reader, selector, :details),
         {:ok, row} <- Extension.read(view, :details, {:details, id.value}) do
      {:ok, decode_details(row, view.operation)}
    end
  end

  @doc false
  @spec decode_details(map(), OperationId.t()) :: Details.t()
  def decode_details(row, op) do
    %Details{
      operation: op,
      commit_id: Decode.commit!(row.id),
      change_id: Extension.change(row.change),
      parent_ids: Enum.map(row.parents, &Decode.commit!/1),
      description: row.description,
      author: row.author,
      committer: row.committer,
      signed?: row.signed,
      conflicted?: row.conflict,
      tree_ids: row.tree_ids
    }
  end

  @doc """
  Looks up one visible revision by `{:commit, id}`, `{:change, id}`, or
  `{:bookmark, name}`. Missing and hidden targets yield `:missing_revision`.
  A divergent change or conflicted bookmark yields `:ambiguous_revision`.
  A raw string or a prefix yields `:invalid_selector`.
  """
  @spec resolve(JJ.reader(), JJ.selector()) :: JJ.result(t())
  defdelegate resolve(reader, selector), to: Graph, as: :one
end
