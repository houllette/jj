defmodule JJ.Examples.Rewrite do
  @moduledoc "Replay one contribution in a caller-owned, disposable workspace."

  alias JJ.{CommitId, Repository, Rewrite, View}

  @spec replay(Repository.t(), CommitId.t(), CommitId.t()) ::
          {:ok | :conflicted | :needs_inspection, View.t(), Rewrite.t()} | {:error, JJ.Error.t()}
  def replay(repo, source, destination) do
    with {:ok, start} <- JJ.Operation.current(repo),
         {:ok, rewrite} <-
           JJ.rebase(repo, {:exact, [{:commit, source}]},
             onto: {:commit, destination},
             expected_operation: start
           ),
         {:ok, view} <- JJ.Operation.at(repo, rewrite.after_operation) do
      case rewrite do
        %{complete?: true, conflicted?: false} -> {:ok, view, rewrite}
        %{complete?: true, conflicted?: true} -> {:conflicted, view, rewrite}
        _ -> {:needs_inspection, view, rewrite}
      end
    end
  end
end
