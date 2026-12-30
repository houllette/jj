defmodule JJ.TestBackend do
  @moduledoc false
  @behaviour JJ.Internal.Backend

  # A three-node graph in the ExUnit process. No workspace, Git objects,
  # process runner, command arguments or serialized responses.
  alias JJ.{ChangeId, CommitId, OperationId, Repository, Revision}

  @root %CommitId{value: String.duplicate("0", 40)}
  @destination %CommitId{value: String.duplicate("1", 40)}
  @old %CommitId{value: String.duplicate("2", 40)}
  @new %CommitId{value: String.duplicate("3", 40)}
  @base %OperationId{repository_id: "test", value: String.duplicate("1", 128)}
  @result %OperationId{repository_id: "test", value: String.duplicate("2", 128)}

  @impl true
  def open(path, []) do
    {:ok,
     %Repository{
       backend: __MODULE__,
       id: "test",
       root: path,
       backing: :internal,
       capabilities: %{rebase: true, import_refs: true, export_refs: true}
     }}
  end

  @impl true
  def init(path, []), do: open(path, [])

  @impl true
  def check_identity(%{id: "test"}), do: :ok

  @impl true
  def operation(repo, :current), do: operation(repo, Process.get(__MODULE__, @base))
  def operation(_, @base), do: {:ok, %{id: @base, parents: [], user: "fixture"}}
  def operation(_, @result), do: {:ok, %{id: @result, parents: [@base], user: "fixture"}}

  @impl true
  def revisions(view, selection, limit) do
    root = row(view, @root, "z", [])
    destination = row(view, @destination, "k", [@root])

    source =
      case view.operation do
        @base -> row(view, @old, "m", [@root])
        @result -> row(view, @new, "m", [@destination])
      end

    rows = [source, destination, root]

    selected =
      case selection do
        :all -> rows
        {:commit, id} -> Enum.filter(rows, &(&1.commit_id == id))
        {:change, id} -> Enum.filter(rows, &(&1.change_id == id))
        :import_targets -> []
        :export_ancestry -> []
      end

    {:ok, Enum.take(selected, limit)}
  end

  defp row(view, id, change, parents) do
    %Revision{
      operation: view.operation,
      commit_id: id,
      change_id: %ChangeId{value: String.duplicate(change, 32)},
      parent_ids: parents,
      conflicted?: false,
      conflict_paths: [],
      bookmarks: [],
      author: "test",
      summary: "identical summary",
      immutable?: parents == [],
      divergent?: false,
      empty?: false,
      hidden?: false
    }
  end

  @impl true
  def bookmarks(_), do: {:ok, []}

  @impl true
  def tags(_), do: {:ok, []}

  @impl true
  def check_paths(_, _), do: :ok

  @impl true
  def diff(%{operation: @result}, @destination, @new, []), do: {:ok, "patch"}

  @impl true
  def git_refs(_), do: {:ok, %{}}

  @impl true
  def mutate(%{operation: @base}, {:rebase, :exact, [@old], @destination}) do
    Process.put(__MODULE__, @result)
    {:ok, @result}
  end

  def mutate(view, operation) when operation in [:import_refs, :export_refs],
    do: {:ok, view.operation}
end
