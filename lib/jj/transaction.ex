defmodule JJ.Transaction do
  @moduledoc """
  A declarative edit plan that publishes at most one jj operation. Steps run
  in order. Selectors resolve in the initial view and follow the rewritten
  commit or rebased descendant during the plan. `{:step, 0}` names the first
  change produced by the plan, independent of bookmark steps.

  Rewrites and resolutions must be first. Use step references when building
  on their results. Failed plans can leave unreachable objects. Git export,
  checkout and network calls always remain separate effects.
  """

  alias JJ.{Change, CommitId, OperationId, Repository}
  alias JJ.Internal.{Decode, EditPlan, Extension, Mutation, Workspace}
  alias JJ.Internal.Native.Job

  @enforce_keys [:before_operation, :after_operation, :changes, :mapping]
  defstruct @enforce_keys ++ [skipped: []]
  @type target :: :root | JJ.selector() | {:step, non_neg_integer()}
  @type step ::
          {:create, keyword()}
          | {:rewrite | :resolve, JJ.selector(), keyword()}
          | {:bookmark, String.t(), target()}
  @type t :: %__MODULE__{
          before_operation: OperationId.t(),
          after_operation: OperationId.t(),
          changes: [Change.t()],
          skipped: [{String.t(), String.t()}],
          mapping: %{CommitId.t() => [CommitId.t()]}
        }

  @doc """
  Publishes the plan under a single operation-head check. Bookmark updates
  require a fast-forward or the directly rewritten target. The full mapping
  lives on the transaction. It is also available on the change when the
  plan produces a single change.

      JJ.Transaction.apply(repo, [
        {:create, parents: [:root], edits: [{:put, "a", "1"}]},
        {:create, parents: [{:step, 0}], edits: [{:put, "b", "2"}]},
        {:bookmark, "main", {:step, 1}}
      ], expected_operation: op)
  """
  @spec apply(Repository.t(), [step()], keyword()) :: JJ.result(t())
  def apply(repo, steps, opts \\ []) do
    with {:ok, view} <- Mutation.prepare(repo, :transaction, opts),
         {:ok, plan} <- EditPlan.compile(view, steps) do
      execute(view, :transaction, {:batch, plan})
    end
  end

  @doc false
  @spec execute(JJ.View.t(), atom(), term()) :: JJ.result(t())
  def execute(view, action, request) do
    repo = view.repository

    with :ok <- Workspace.writable(repo, action),
         {:ok, {op, report}} <-
           Job.run(repo, action, {:mutate, view.operation.value, request}, before: view.operation) do
      {:ok, receipt(view, op, report)}
    end
  end

  defp receipt(view, raw, report) do
    final = Extension.operation(view.repository, raw)

    mapping =
      Map.new(report.mapping, fn {previous, targets} ->
        {Decode.commit!(previous), Enum.map(targets, &Decode.commit!/1)}
      end)

    # Avoid copying the entire descendant mapping once per change when a
    # caller sends a receipt between processes or serializes it.
    change_mapping = if match?([_], report.changes), do: mapping, else: %{}

    changes =
      for c <- report.changes do
        %Change{
          before_operation: view.operation,
          after_operation: final,
          commit_id: Decode.commit!(c.id),
          change_id: Extension.change(c.change),
          parent_ids: Enum.map(c.parents, &Decode.commit!/1),
          conflicted?: c.conflict,
          mapping: change_mapping
        }
      end

    %__MODULE__{
      before_operation: view.operation,
      after_operation: final,
      changes: changes,
      skipped: report.skipped,
      mapping: mapping
    }
  end
end
