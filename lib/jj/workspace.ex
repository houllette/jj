defmodule JJ.Workspace do
  @moduledoc """
  Explicit local workspace operations. Ordinary reads remain pinned and
  never snapshot. Workspace mutations require an isolated writable store.

  File updates and operation publication are separate. Check error outcomes
  before retrying. An interrupted checkout or creation can leave files.
  Operation IDs are scoped to the handle's workspace. Open each workspace
  at its own root and obtain its current operation there.
  """

  alias JJ.{CommitId, OperationId, Repository}
  alias JJ.Internal.{Decode, Extension, History, Mutation, Result, Workspace}
  alias JJ.Internal.Native.Job

  @enforce_keys [
    :name,
    :commit_id,
    :before_operation,
    :after_operation,
    :stale?,
    :changed,
    :untracked
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          name: String.t(),
          commit_id: CommitId.t(),
          before_operation: OperationId.t(),
          after_operation: OperationId.t(),
          stale?: boolean(),
          changed: [String.t()],
          untracked: [String.t()]
        }

  @doc "Lists the desired working-copy commit ID of each registered workspace at one operation."
  @spec list(JJ.reader()) :: JJ.result(%{String.t() => CommitId.t()})
  def list(reader) do
    with {:ok, view} <- Extension.view(reader, :workspaces), do: History.workspaces(view)
  end

  @doc """
  Compares disk content with the recorded checkout. Uses jj's snapshot
  scanner under its working-copy lock. May store unreferenced blobs, but
  publishes no operation and changes no tracked files. Ignored files are
  excluded. New files over 1 MiB are reported in `untracked`.
  """
  @spec status(Repository.t()) :: JJ.result(t())
  def status(%Repository{} = repo) do
    with {:ok, view} <- Extension.view(repo, :status), do: inspect_work(view, :status, :status)
  end

  def status(_), do: Result.error(:status, :unsupported_capability)

  @doc """
  Records eligible disk edits in the working-copy revision and rebases
  descendants. The returned changed paths describe the edits just captured.
  Accepts `:max_new_file_size` in bytes, default 1 MiB, and `:expected_operation`.
  """
  @spec snapshot(Repository.t(), keyword()) :: JJ.result(t())
  def snapshot(repo, opts \\ []) do
    with {:ok, view} <- writable(repo, opts, max_new_file_size: &(&1 in 1..1_073_741_824)) do
      inspect_work(view, :snapshot, {:snapshot, Keyword.get(opts, :max_new_file_size, 1_048_576)})
    end
  end

  @doc """
  Checks out a fresh working-copy child of the selected revision. With
  `edit: true`, the selected mutable revision itself becomes editable.
  Refuses dirty or stale workspaces.
  """
  @spec checkout(Repository.t(), JJ.selector(), keyword()) :: JJ.result(t())
  def checkout(repo, selector, opts \\ []) do
    with {:ok, view} <- writable(repo, opts, edit: &is_boolean/1),
         {:ok, {_, id}} <- Extension.revision(view, selector, :checkout) do
      inspect_work(view, :checkout, {:checkout, id.value, Keyword.get(opts, :edit, false)})
    end
  end

  @doc "Updates a clean checkout to the desired working-copy commit after a graph rewrite."
  @spec refresh(Repository.t(), keyword()) :: JJ.result(t())
  def refresh(repo, opts \\ []) do
    with {:ok, view} <- writable(repo, opts, []), do: inspect_work(view, :refresh, :refresh)
  end

  @doc """
  Creates a named, non-colocated workspace at an absent path and returns
  its new handle. Supply a unique `:name` and a parent `:revision` selector.
  The parent directory must exist outside this store and its checkouts.
  No existing destination is reused.
  """
  @spec add(Repository.t(), Path.t(), keyword()) :: JJ.result(Repository.t())
  def add(repo, path, opts) do
    validators = [name: &name?/1, revision: &is_tuple/1]

    with {:ok, view} <- writable(repo, opts, validators),
         true <- Result.text?(path) and Keyword.has_key?(opts, :name),
         {:ok, {_, id}} <- Extension.revision(view, opts[:revision], :workspace_add),
         command = {:add, Path.expand(path), opts[:name], id.value},
         {:ok, op} <- run(view, :workspace_add, command) do
      reopen(view, path, op)
    else
      false -> Result.error(:workspace_add, :invalid_options)
      {:error, _} = error -> error
    end
  end

  @doc "Forgets another workspace by name. Leaves its directory and files intact."
  @spec forget(Repository.t(), String.t(), keyword()) :: JJ.result(OperationId.t())
  def forget(repo, name, opts \\ []) do
    with true <- name?(name),
         {:ok, view} <- writable(repo, opts, []),
         {:ok, op} <- run(view, :workspace_forget, {:forget, name}) do
      {:ok, Extension.operation(repo, op)}
    else
      false -> Result.error(:workspace_forget, :invalid_options)
      {:error, _} = error -> error
    end
  end

  defp name?(n),
    do:
      Result.text?(n) and not String.contains?(n, ["/", "\\", "\r", "\n"]) and
        n not in [".", ".."]

  defp writable(repo, opts, validators) do
    with {:ok, view} <- Mutation.prepare(repo, :workspace_write, opts, validators),
         :ok <- Workspace.writable(repo, :workspace_write),
         do: {:ok, view}
  end

  defp inspect_work(view, action, request) do
    with {:ok, row} <- run(view, action, request) do
      {:ok,
       %__MODULE__{
         name: row.name,
         commit_id: Decode.commit!(row.commit),
         before_operation: view.operation,
         after_operation: Extension.operation(view.repository, row.operation),
         stale?: row.stale,
         changed: row.changed,
         untracked: row.untracked
       }}
    end
  end

  defp run(view, action, request) do
    Job.run(view.repository, action, {:working, view.operation.value, request},
      before: view.operation
    )
  end

  defp reopen(view, path, op) do
    repo = view.repository

    opts =
      for key <- [
            :author,
            :immutable_heads,
            :timeout,
            :max_records,
            :max_output,
            :max_diagnostics,
            :cancel
          ],
          value = Map.get(repo, key),
          not is_nil(value),
          do: {key, value}

    final = %{view | operation: Extension.operation(repo, op)}
    Mutation.inspected(view, final, :workspace_add, JJ.open(path, opts))
  end
end
