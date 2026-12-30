defmodule JJ.Git.Tag do
  @moduledoc """
  A local or remote tag observed during ref import. Targets are peeled
  commit IDs. An annotated Git tag's own object ID remains distinct in
  the native ref snapshots on `JJ.Git.Export`. Absent or divergent targets
  can include a deleted side represented by `nil`.

  The package does not edit tags. Pending tag changes prevent bookmark
  export because jj would export those changes in the same command.
  """
  alias JJ.{CommitId, OperationId}

  @enforce_keys [:operation, :name, :remote, :state, :targets, :removed_targets, :tracked?]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          operation: OperationId.t(),
          name: String.t(),
          remote: String.t() | nil,
          state: :absent | :normal | :divergent,
          targets: [CommitId.t() | nil],
          removed_targets: [CommitId.t() | nil],
          tracked?: boolean()
        }
end
