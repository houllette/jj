defmodule JJ.Examples.History do
  @moduledoc "Read one local bookmark and its file conflicts without snapshotting the checkout."

  @spec inspect_tip(Path.t(), String.t(), keyword()) :: JJ.result(map())
  def inspect_tip(path, name, opts \\ []) do
    with {:ok, repo} <- JJ.open(path, opts),
         {:ok, operation} <- JJ.Operation.current(repo),
         {:ok, view} <- JJ.Operation.at(repo, operation),
         {:ok, tip} <- JJ.Revision.resolve(view, {:bookmark, name}),
         {:ok, conflicts} <- JJ.Conflict.list(view, {:commit, tip.commit_id}) do
      {:ok, %{operation: operation, revision: tip, conflicts: conflicts}}
    end
  end
end
