defmodule JJ.Internal.Mutation do
  @moduledoc false

  alias JJ.{Error, Operation, OperationId, Repository, View}
  alias JJ.Internal.{Backend, Operations, Result}

  @doc "Validates the requested capability, write options and expected operation."
  @spec prepare(Repository.t(), atom(), keyword(), keyword()) :: JJ.result(View.t())
  def prepare(repo, action, opts, validators \\ [])

  def prepare(%Repository{} = repo, action, opts, validators) do
    allowed = [expected_operation: &is_struct(&1, OperationId)] ++ validators

    with :ok <- Result.options(opts, allowed, action),
         true <- Map.fetch!(repo.capabilities, action),
         {:ok, view} <- Operations.pin(repo) do
      expected(view, Keyword.get(opts, :expected_operation, view.operation), action)
    else
      false -> Result.error(action, :unsupported_capability)
      {:error, error} -> {:error, %{error | operation: action}}
    end
  end

  def prepare(_, action, _, _), do: Result.error(action, :unsupported_capability)

  defp expected(%View{operation: op} = view, op, _), do: {:ok, view}

  defp expected(view, _, action),
    do: Result.error(action, :stale_operation, :before, before_operation: view.operation)

  @doc "Rechecks the selected head immediately before a single typed write."
  @spec execute(View.t(), Backend.write()) :: JJ.result(View.t())
  def execute(%View{repository: repo} = view, request) do
    with {:ok, current} <- Operation.current(repo),
         {:ok, _} <- expected(view, current, Backend.action(request)),
         {:ok, id} <- repo.backend.mutate(view, request) do
      {:ok, %{view | operation: id}}
    end
  end

  @doc "Labels failed follow-up inspections with the outcome and both observed operations."
  @spec inspected(View.t(), View.t(), atom(), JJ.result(term())) :: JJ.result(term())
  def inspected(_, _, _, {:ok, _} = success), do: success

  def inspected(before, final, action, {:error, %Error{} = error}) do
    outcome = if before.operation == final.operation, do: :unchanged, else: :applied

    {:error,
     %{
       error
       | operation: action,
         phase: :after,
         outcome: outcome,
         before_operation: before.operation,
         after_operation: final.operation
     }}
  end
end
