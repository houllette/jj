defmodule JJ.Internal.Operations do
  @moduledoc false

  alias JJ.Internal.{Backend, Result}
  alias JJ.{OperationId, Repository, View}

  @doc "Reads an exact operation record after checking store identity and scope."
  @spec read(Repository.t(), :current | OperationId.t()) :: JJ.result(Backend.operation())
  def read(repo, operation) do
    with :ok <- repo.backend.check_identity(repo),
         :ok <- validate(repo, operation) do
      repo.backend.operation(repo, operation)
    end
  end

  @doc "Pins a live read or validates the scope of an existing view."
  @spec pin(JJ.reader()) :: {:ok, View.t()} | {:error, JJ.Error.t()}
  def pin(%Repository{} = repo), do: view(repo, :current)

  def pin(%View{repository: %Repository{} = repo, operation: %OperationId{} = op} = view) do
    with :ok <- repo.backend.check_identity(repo), :ok <- validate(repo, op), do: {:ok, view}
  end

  def pin(_), do: Result.error(:operation, :invalid_selector)

  @doc "Resolves and verifies the operation underlying a new view."
  @spec view(Repository.t(), :current | OperationId.t()) ::
          {:ok, View.t()} | {:error, JJ.Error.t()}
  def view(repo, operation) do
    with {:ok, record} <- read(repo, operation) do
      {:ok, %View{repository: repo, operation: record.id}}
    end
  end

  defp validate(_, :current), do: :ok

  defp validate(repo, %OperationId{value: value} = op) do
    if OperationId.parse(repo, value) == {:ok, op},
      do: :ok,
      else: Result.error(:operation, :stale_operation)
  end
end
