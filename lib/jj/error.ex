defmodule JJ.Error do
  @moduledoc """
  A failed call and the evidence available at failure time.

  `outcome` concerns the requested mutation. A write that timed out can have
  taken effect. Inspect the operation IDs and Git refs before deciding what to
  do. Diagnostics and details can contain private repository data. Ordinary
  inspection omits them. CLI and optional Git transport errors can have an `exit_status`.
  No mutation is automatically retried.
  """
  @derive {Inspect, only: [:category, :operation, :phase, :exit_status, :outcome]}
  @enforce_keys [:category, :operation, :phase]
  defstruct [
    :category,
    :operation,
    :phase,
    :exit_status,
    :before_operation,
    :after_operation,
    diagnostics: "",
    details: %{},
    outcome: :unchanged
  ]

  @type category ::
          :executable_missing
          | :unsupported_version
          | :unsupported_capability
          | :not_repository
          | :unsafe_destination
          | :invalid_options
          | :invalid_path
          | :invalid_fileset
          | :invalid_revset
          | :missing_path
          | :conflicted_path
          | :empty_selection
          | :dirty_workspace
          | :stale_workspace
          | :missing_workspace
          | :checkout_incomplete
          | :not_file
          | :not_conflicted
          | :immutable_revision
          | :not_fast_forward
          | :invalid_selector
          | :missing_revision
          | :ambiguous_operation
          | :ambiguous_revision
          | :stale_operation
          | :divergent_operations
          | :timeout
          | :cancelled
          | :output_limit
          | :transport_lost
          | :decode_failed
          | :unsupported_path_encoding
          | :incomplete_mapping
          | :export_incomplete
          | :command_failed
  @type outcome :: :unchanged | :applied | :unknown
  @type t :: %__MODULE__{
          category: category(),
          operation: atom(),
          phase: :validate | :probe | :before | :execute | :decode | :after,
          exit_status: non_neg_integer() | nil,
          diagnostics: binary(),
          outcome: outcome(),
          before_operation: JJ.OperationId.t() | nil,
          after_operation: JJ.OperationId.t() | nil,
          details: map()
        }
end
