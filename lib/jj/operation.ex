defmodule JJ.Operation do
  @moduledoc """
  Local operation history. Neither read snapshots the working copy nor
  reconciles concurrent heads. A pinned operation is local diagnostic state
  and can be removed by garbage collection.
  """

  alias JJ.{Error, OperationId, Repository, View}
  alias JJ.Internal.{Operations, Result}

  @doc """
  Resolves the unique operation head, or returns `:divergent_operations`
  with the observed heads in `error.details.heads`.
  """
  @spec current(Repository.t()) :: {:ok, OperationId.t()} | {:error, Error.t()}
  def current(%Repository{} = repo) do
    with {:ok, record} <- Operations.read(repo, :current), do: {:ok, record.id}
  end

  def current(_), do: Result.error(:operation, :invalid_selector)

  @doc """
  Verifies a repository-scoped operation and returns its frozen view.
  A foreign ID yields `:stale_operation`. Missing history can cause a
  `:command_failed` error. There is no fallback to the live head.
  """
  @spec at(Repository.t(), OperationId.t()) :: {:ok, View.t()} | {:error, Error.t()}
  def at(%Repository{} = repo, %OperationId{} = operation), do: Operations.view(repo, operation)
  def at(_, _), do: Result.error(:operation, :invalid_selector)
end
