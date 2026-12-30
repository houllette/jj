defmodule JJ.View do
  @moduledoc """
  Immutable read context at a full, repository-scoped operation ID.

  Reads exclude unsnapshotted files. The view does not keep objects alive
  across garbage collection. Create one with `JJ.Operation.at/2`.
  """
  @enforce_keys [:repository, :operation]
  defstruct [:repository, :operation]

  @type t :: %__MODULE__{repository: JJ.Repository.t(), operation: JJ.OperationId.t()}
end
