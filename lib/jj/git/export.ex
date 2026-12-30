defmodule JJ.Git.Export do
  @moduledoc """
  Verified export. Snapshots use full Git ref names. A change is an
  `{old, new}` pair with `nil` indicating absence. The private jj retention
  namespace is excluded. Unexpected effects produce `:export_incomplete`
  with available snapshots in `error.details`.
  """
  alias JJ.{CommitId, OperationId}

  @enforce_keys [:before_operation, :after_operation, :refs_before, :refs_after, :changes]
  defstruct @enforce_keys

  @type target ::
          CommitId.t() | {:object, String.t(), String.t()} | {:symbolic, String.t(), String.t()}
  @type refs :: %{String.t() => target()}
  @type t :: %__MODULE__{
          before_operation: OperationId.t(),
          after_operation: OperationId.t(),
          refs_before: refs(),
          refs_after: refs(),
          changes: %{String.t() => {target() | nil, target() | nil}}
        }
end
