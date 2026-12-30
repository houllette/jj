defmodule JJ.Revision do
  @moduledoc """
  A revision observed at `operation`. Parents are in commit order and
  `bookmarks` contains local names only. The summary is the first 256
  characters of the first description line. Conflict paths are repository-relative.
  """

  alias JJ.{ChangeId, CommitId, OperationId}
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

  @doc """
  Looks up one visible revision by `{:commit, id}`, `{:change, id}`, or
  `{:bookmark, name}`. Missing and hidden targets yield `:missing_revision`.
  A divergent change or conflicted bookmark yields `:ambiguous_revision`.
  A raw string or a prefix yields `:invalid_selector`.
  """
  @spec resolve(JJ.reader(), JJ.selector()) :: JJ.result(t())
  defdelegate resolve(reader, selector), to: Graph, as: :one
end
