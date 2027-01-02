defmodule JJ.Evolution do
  @moduledoc """
  Recorded predecessor history of one change, newest first. This walk includes
  hidden versions, splits and joins. Git imports need not preserve lineage.
  An entry may lack an originating operation when history is incomplete.
  """

  alias JJ.{CommitId, OperationId, Revision}
  alias JJ.Internal.{Decode, Extension, History}

  @enforce_keys [:revision, :operation, :predecessors]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          revision: Revision.Details.t(),
          operation: OperationId.t() | nil,
          predecessors: [CommitId.t()]
        }
  @type page :: %{operation: OperationId.t(), versions: [t()], truncated?: boolean()}

  @doc "Walks predecessor edges at one operation. The default limit is 100."
  @spec log(JJ.reader(), JJ.selector(), keyword()) :: JJ.result(page())
  def log(reader, selector, opts \\ []) do
    with {:ok, {view, id}} <- Extension.revision(reader, selector, :evolution),
         {:ok, {rows, more}} <- History.walk(view, :evolution, opts, &{:evolution, id.value, &1}) do
      versions = Enum.map(rows, &entry(view, &1))
      {:ok, %{operation: view.operation, versions: versions, truncated?: more}}
    end
  end

  defp entry(view, row) do
    %__MODULE__{
      revision: Revision.decode_details(row.details, view.operation),
      operation: row.operation && Extension.operation(view.repository, row.operation),
      predecessors: Enum.map(row.predecessors, &Decode.commit!/1)
    }
  end
end
