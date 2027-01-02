defmodule JJ.Internal.Extension do
  @moduledoc false

  alias JJ.Internal.{Graph, Native, Operations, Result, Workspace}
  alias JJ.Internal.Native.Job
  alias JJ.{Repository, View}

  @doc "Checks native support before doing any repository work."
  @spec view(JJ.reader(), atom()) :: JJ.result(View.t())
  def view(%Repository{backend: Native} = repo, _action), do: Operations.pin(repo)

  def view(%View{repository: %Repository{backend: Native}} = view, _action),
    do: Operations.pin(view)

  def view(_, action), do: Result.error(action, :unsupported_capability, :before)

  @doc "Pins and resolves exactly one visible object in the native store."
  @spec revision(JJ.reader(), JJ.selector(), atom()) :: JJ.result({View.t(), JJ.CommitId.t()})
  def revision(reader, selector, action) do
    with {:ok, view} <- view(reader, action),
         {:ok, revision} <- Graph.one(view, selector),
         :ok <- check_paths(view, revision.commit_id, action) do
      {:ok, {view, revision.commit_id}}
    end
  end

  # Point reads only visit the requested path. jj-lib reports invalid UTF-8
  # in every tree it actually visits. Keep whole-tree checks for mutations.
  defp check_paths(_, _, kind) when kind in [:file, :tree, :details, :evolution], do: :ok
  defp check_paths(view, id, _), do: Native.check_paths(view.repository, [id])

  @doc "Dispatches a typed read at one immutable operation."
  @spec read(View.t(), atom(), term(), keyword()) :: JJ.result(term())
  def read(view, action, request, opts \\ []) do
    Job.run(view.repository, action, {:read, view.operation.value, request}, opts)
  end

  @doc "Decodes a scoped operation from an owned NIF result."
  @spec operation(Repository.t(), String.t()) :: JJ.OperationId.t()
  def operation(repo, raw) do
    {:ok, id} = JJ.OperationId.parse(repo, raw)
    id
  end

  @doc "Decodes a change identifier from a native result."
  @spec change(String.t()) :: JJ.ChangeId.t()
  def change(raw) do
    {:ok, id} = JJ.ChangeId.parse(raw)
    id
  end

  @doc "Executes a native write with the existing operation guard and attribution."
  @spec write(View.t(), atom(), term()) :: JJ.result(JJ.OperationId.t())
  def write(view, action, command) do
    repo = view.repository

    with :ok <- Workspace.writable(repo, action),
         {:ok, id} <-
           Job.run(repo, action, {:mutate, view.operation.value, command}, before: view.operation) do
      {:ok, operation(repo, id)}
    end
  end

  @doc "Collects bounded parser warnings in the context of an exact operation."
  @spec validate(View.t(), :fileset | :revset, String.t()) :: JJ.result([String.t()])
  def validate(view, kind, source) do
    request = {:validate, view.operation.value, kind == :fileset, source}
    Job.run(view.repository, kind, request)
  end
end
