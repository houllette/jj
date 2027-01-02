defmodule JJ.Operation do
  @moduledoc """
  Local operation history. Reads leave the checkout and concurrent heads
  untouched. A pinned operation is local diagnostic state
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

  defmodule Record do
    @moduledoc "An operation and its ordered parents. Times are Unix milliseconds."
    defstruct [
      :id,
      :parents,
      :description,
      :user,
      :hostname,
      :workspace,
      :snapshot?,
      :start_time,
      :end_time
    ]

    @type t :: %__MODULE__{
            id: JJ.OperationId.t(),
            parents: [JJ.OperationId.t()],
            description: String.t(),
            user: String.t(),
            hostname: String.t(),
            workspace: String.t() | nil,
            snapshot?: boolean(),
            start_time: integer(),
            end_time: integer()
          }
  end

  alias JJ.Internal.{Extension, History}

  @doc """
  Lists the current operation heads without reconciling. Open with
  `on_divergence: :inspect` to inspect a repository with multiple heads.
  Pin each returned ID using `at/2` before reading the graph.
  """
  @spec heads(Repository.t()) :: JJ.result([OperationId.t()])
  def heads(repo) do
    case current(repo) do
      {:ok, id} ->
        {:ok, [id]}

      {:error, %{category: :divergent_operations, details: %{heads: ids}}} ->
        {:ok, Enum.sort(ids)}

      error ->
        error
    end
  end

  @doc "Walks operation ancestors newest first. The default limit is 100."
  @spec log(JJ.reader(), keyword()) ::
          JJ.result(%{
            operation: OperationId.t(),
            operations: [Record.t()],
            truncated?: boolean()
          })
  def log(reader, opts \\ []) do
    with {:ok, view} <- Extension.view(reader, :operation_log),
         {:ok, {rows, more}} <- History.walk(view, :operation_log, opts, &{:log, &1}) do
      records = Enum.map(rows, &record(view.repository, &1))
      {:ok, %{operation: view.operation, operations: records, truncated?: more}}
    end
  end

  defp record(repo, r) do
    %Record{
      id: Extension.operation(repo, r.id),
      parents: Enum.map(r.parents, &Extension.operation(repo, &1)),
      description: r.description,
      user: r.user,
      hostname: r.hostname,
      workspace: r.workspace,
      snapshot?: r.snapshot,
      start_time: r.start,
      end_time: r.end
    }
  end

  @doc """
  Compares visible commit IDs grouped by change and the local and remote
  bookmark and tag inventories. Each changed key maps to {before, after}.
  Native uses the changed portion of the commit graph. The CLI scans the
  full visible graph. Ref inventories and commit rows must fit their budgets.
  """
  @spec diff(Repository.t(), OperationId.t(), OperationId.t()) :: JJ.result(map())
  def diff(repo, from, to) do
    with {:ok, a} <- at(repo, from), {:ok, b} <- at(repo, to), do: History.diff(a, b)
  end

  @doc """
  Restores a prior view, including its tracking state, as a new operation.
  Git refs and checkout files stay untouched. Import again before exporting
  if Git has advanced since the restored view.
  """
  @spec restore(Repository.t(), OperationId.t(), keyword()) :: JJ.result(OperationId.t())
  def restore(repo, operation, opts \\ []), do: History.restore(repo, :restore, operation, opts)

  @doc "Undoes the latest single-parent operation. Consecutive calls continue backwards."
  @spec undo(Repository.t(), keyword()) :: JJ.result(OperationId.t())
  def undo(repo, opts \\ []), do: History.restore(repo, :undo, nil, opts)

  @doc "Applies the inverse of one single-parent operation to the current view."
  @spec revert(Repository.t(), OperationId.t(), keyword()) :: JJ.result(OperationId.t())
  def revert(repo, operation, opts \\ []), do: History.restore(repo, :revert, operation, opts)

  @doc "Merges exactly the reviewed divergent heads. Returns the published operation ID."
  @spec reconcile(Repository.t(), [OperationId.t()]) :: JJ.result(OperationId.t())
  defdelegate reconcile(repo, reviewed), to: History
end
