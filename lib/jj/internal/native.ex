defmodule JJ.Internal.Native do
  @moduledoc false
  @behaviour JJ.Internal.Backend
  @behaviour JJ.Internal.Workspace

  alias JJ.Internal.{Backend, Decode, Identity, Workspace}
  alias JJ.Internal.Native.Job
  alias JJ.OperationId

  @impl true
  def open(path, options), do: Workspace.open(__MODULE__, path, options)

  @impl true
  def init(path, options), do: Workspace.init(__MODULE__, path, options)

  @impl true
  def create(repo, mode, target), do: Job.run(repo, :init, {:init, mode, target})

  @impl true
  def locate(repo), do: Job.run(repo, :open, :locate)

  @impl true
  def git_info(repo), do: Job.run(repo, :open, :git_info)

  @impl true
  defdelegate check_identity(repo), to: Identity, as: :check

  @impl true
  def operation(repo, at) do
    pin = if at == :current, do: nil, else: at.value

    with {:ok, record} <- Job.run(repo, :operation, {:operation, pin}) do
      Decode.operation(record, repo)
    end
  end

  @impl true
  def revisions(view, query, n) when is_integer(n), do: revisions(view, query, {n, 0})

  def revisions(view, query, {n, offset}) do
    request = {:revisions, view.operation.value, selection(query), n, offset}

    with {:ok, rows} <- Job.run(view.repository, :query, request) do
      Decode.records(rows, n, :query, &Decode.revision!(&1, view.operation))
    end
  end

  defp selection({:range, from, to}), do: {:range, from.value, to.value}
  defp selection({kind, %{value: id}}), do: {kind, id}
  defp selection(query), do: query

  @impl true
  def bookmarks(view), do: refs(view, :bookmarks, &Decode.bookmark!(&1, view.operation))

  @impl true
  def tags(view), do: refs(view, :tags, &Decode.tag!(&1, view.operation))

  defp refs(view, kind, decode) do
    with {:ok, rows} <- Job.run(view.repository, kind, {kind, view.operation.value}) do
      Decode.records(rows, view.repository.max_records, kind, decode)
    end
  end

  @impl true
  def git_refs(repo) do
    with {:ok, refs} <- Job.run(repo, :git_refs, :git_refs) do
      {:ok,
       Map.new(refs, fn {name, id, type, sym} ->
         {name, Decode.git_target(type, Decode.commit!(id), sym)}
       end)}
    end
  end

  @impl true
  def check_paths(repo, ids) do
    request = {:check_paths, Enum.map(Enum.uniq(ids), & &1.value)}
    with {:ok, _} <- Job.run(repo, :paths, request), do: :ok
  end

  @impl true
  def diff(view, from, to, opts) do
    request = {:diff, view.operation.value, from.value, to.value}

    case Job.run(view.repository, :diff, request, opts) do
      {:ok, 0} when opts == [] -> {:ok, ""}
      result -> result
    end
  end

  @impl true
  def mutate(view, request) do
    repo = view.repository
    action = Backend.action(request)
    write = {:mutate, view.operation.value, write(request)}

    with :ok <- Workspace.writable(repo, action),
         {:ok, id} <- Job.run(repo, action, write, before: view.operation) do
      OperationId.parse(repo, id)
    end
  end

  defp write({:rebase, mode, ids, target}),
    do: {:rebase, mode, Enum.map(ids, & &1.value), target.value}

  defp write({:bookmark_set, name, id}), do: {:bookmark_set, name, id.value}
  defp write(request), do: request
end
