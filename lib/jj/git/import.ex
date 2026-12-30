defmodule JJ.Git.Import do
  @moduledoc """
  Observed local import. `changes` maps `{name, remote}` to the old and new
  bookmark values. `tag_changes` does the same for tags, using peeled
  targets. `identities` records the observed change ID for each
  referenced commit on either side. An amended Git commit can have a new
  change ID. No correspondence is inferred. `unmatched` names local Git
  branches whose observed tracking targets disagree after import.
  `conflicts` holds local bookmark conflicts. Check `tags` for absent or
  divergent tag sides.
  """

  alias JJ.{Bookmark, ChangeId, CommitId, Conflict, OperationId}

  @enforce_keys [
    :before_operation,
    :after_operation,
    :bookmarks,
    :tags,
    :tag_changes,
    :changes,
    :identities,
    :conflicts,
    :unmatched
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          before_operation: OperationId.t(),
          after_operation: OperationId.t(),
          bookmarks: [Bookmark.t()],
          tags: [JJ.Git.Tag.t()],
          tag_changes: %{
            {String.t(), String.t() | nil} => {JJ.Git.Tag.t() | nil, JJ.Git.Tag.t() | nil}
          },
          changes: %{{String.t(), String.t() | nil} => {Bookmark.t() | nil, Bookmark.t() | nil}},
          identities: %{CommitId.t() => ChangeId.t()},
          conflicts: [Conflict.t()],
          unmatched: [String.t()]
        }
end
