defmodule JJ.Rewrite do
  @moduledoc """
  Evidence from one rebase. `selected` holds original revisions in
  parents-first order. `results` holds confirmed replacements in that order.
  `mapping` includes verified descendants moved to fill a hole.
  `affected_descendants` holds their new revisions.

  A no-op has equal operation IDs and identity mappings. When `complete?`
  is false, inspect `unresolved`. `conflicted?` is true for observed conflicts,
  false only for a complete clean correspondence, and nil when uncertain.
  Export checks ancestry separately.
  """

  alias JJ.{CommitId, Conflict, OperationId, Revision}

  @enforce_keys [
    :before_operation,
    :after_operation,
    :mode,
    :destination,
    :selected,
    :results,
    :mapping,
    :affected_descendants,
    :unresolved,
    :complete?,
    :conflicted?,
    :conflicts
  ]
  defstruct @enforce_keys

  @type selection :: {:exact, [JJ.selector()]} | {:root, JJ.selector()}
  @type reason ::
          :missing
          | :divergent
          | :multiple
          | :emptied
          | :parent_mismatch
          | :unverified_parent
          | :missing_sibling
          | :unexpected_revision
  @type issue :: %{old: CommitId.t() | nil, reason: reason(), candidates: [CommitId.t()]}
  @type t :: %__MODULE__{
          before_operation: OperationId.t(),
          after_operation: OperationId.t(),
          mode: :root | :exact,
          destination: CommitId.t(),
          selected: [Revision.t()],
          results: [Revision.t()],
          mapping: %{CommitId.t() => CommitId.t()},
          affected_descendants: [Revision.t()],
          unresolved: [issue()],
          complete?: boolean(),
          conflicted?: boolean() | nil,
          conflicts: [Conflict.t()]
        }
end
