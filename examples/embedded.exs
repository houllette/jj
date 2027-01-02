defmodule JJ.Examples.Embedded do
  @moduledoc """
  Store an application-supplied submission and review its changes without
  checking out a file. The application owns the new workspace exclusively.
  """

  alias JJ.{Diff, Operation, Transaction, Tree}

  @doc "Creates an empty base, the submission and its bookmark in one operation."
  @spec submit(Path.t(), binary()) :: JJ.result(map())
  def submit(path, bytes) do
    plan = [
      {:create, parents: [:root], description: "Start review"},
      {:create,
       parents: [{:step, 0}],
       edits: [{:put, "src/main.ex", bytes}],
       description: "Submit implementation",
       bookmark: "review"}
    ]

    with {:ok, repo} <- JJ.init(path),
         {:ok, start} <- Operation.current(repo),
         {:ok, result} <- Transaction.apply(repo, plan, expected_operation: start),
         [base, tip] = result.changes,
         {:ok, view} <- Operation.at(repo, result.after_operation),
         {:ok, changes} <- Diff.entries(view, {:commit, base.commit_id}, {:bookmark, "review"}),
         {:ok, content} <- Tree.read_file(view, {:commit, tip.commit_id}, "src/main.ex") do
      {:ok, %{view: view, tip: tip, entries: changes, bytes: content}}
    end
  end
end
