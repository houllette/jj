defmodule JJ.OperationId do
  @moduledoc "A full operation ID, meaningful only within its originating repository."

  alias JJ.Internal.Result
  alias JJ.Repository

  @derive {Inspect, only: [:value]}
  @enforce_keys [:value, :repository_id]
  defstruct [:value, :repository_id]

  @type t :: %__MODULE__{value: String.t(), repository_id: binary()}

  @doc """
  Checks the 128-digit representation and attaches local scope.
  Use `JJ.Operation.at/2` to verify that the operation still exists.
  """
  @spec parse(Repository.t(), String.t()) :: {:ok, t()} | {:error, JJ.Error.t()}
  def parse(%Repository{id: id}, value) do
    if is_binary(value) and Regex.match?(~r/\A[0-9a-f]{128}\z/, value) do
      {:ok, %__MODULE__{value: value, repository_id: id}}
    else
      Result.error(:operation_id, :invalid_selector)
    end
  end
end
