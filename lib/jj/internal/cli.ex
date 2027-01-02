defmodule JJ.Internal.CLI do
  @moduledoc false
  @behaviour JJ.Internal.Backend
  @behaviour JJ.Internal.Workspace

  alias JJ.Internal.{
    Backend,
    Commands,
    Decode,
    Identity,
    NativeGit,
    Operations,
    Paths,
    Result,
    Workspace
  }

  alias JJ.OperationId

  @impl true
  def open(path, options), do: Workspace.open(__MODULE__, path, options)

  @impl true
  def init(path, options), do: Workspace.init(__MODULE__, path, options)

  @impl true
  def create(repo, mode, target) do
    flags =
      case mode do
        :internal -> ["--no-colocate", "--object-hash=sha1"]
        :colocated -> ["--colocate", "--object-hash=sha1"]
        :adopt -> ["--colocate"]
        :external -> ["--git-repo=" <> target]
      end

    Commands.jj(%{repo | root: "/"}, :init, ["git", "init"] ++ flags ++ ["--", repo.root], :init,
      write: true
    )
  end

  @impl true
  def locate(repo) do
    with {:ok, root} <- location(repo, "workspace"),
         {:ok, git_dir} <- location(repo, "git") do
      {:ok, {root, git_dir}}
    end
  end

  defp location(repo, command) do
    with {:ok, bytes} <- Commands.jj(repo, :root, [command, "root"], :open) do
      path = String.replace_suffix(bytes, "\n", "")

      if Result.text?(path) and String.starts_with?(path, "/") and bytes == path <> "\n" do
        {:ok, path}
      else
        Result.error(:open, :unsupported_path_encoding, :decode)
      end
    end
  end

  @impl true
  def git_info(repo) do
    case Commands.git(repo, ["rev-parse", "--show-object-format", "--is-bare-repository"], :open) do
      {:ok, "sha1\ntrue\n"} -> {:ok, true}
      {:ok, "sha1\nfalse\n"} -> {:ok, false}
      {:ok, _} -> Result.error(:open, :unsupported_capability)
      {:error, %{category: :command_failed}} -> Result.error(:open, :not_repository)
      {:error, _} = error -> error
    end
  end

  @impl true
  defdelegate check_identity(repo), to: Identity, as: :check

  @impl true
  defdelegate check_paths(repo, ids), to: Paths, as: :check

  @impl true
  defdelegate git_refs(repo), to: NativeGit, as: :snapshot

  @impl true
  def operation(repo, at) do
    with {:ok, expected} <- expected_head(repo, at),
         {:ok, bytes} <- Commands.operation(repo, at),
         {:ok, record} <- Decode.operation(bytes, repo) do
      if record.id == expected do
        {:ok, record}
      else
        Result.error(:operation, :stale_operation, :before,
          before_operation: expected,
          after_operation: record.id
        )
      end
    end
  end

  # Check the CLI's authoritative record against the single head observed
  # in this version's simple store. Never ask jj to reconcile several heads.
  defp expected_head(repo, :current) do
    case File.ls(Path.join(repo.repo_dir, "op_heads/heads")) do
      {:ok, names} ->
        ids = for name <- names, {:ok, id} <- [OperationId.parse(repo, name)], do: id

        case ids do
          [id] ->
            {:ok, id}

          [] ->
            Result.error(:operation, :decode_failed, :before)

          many ->
            Result.error(:operation, :divergent_operations, :before,
              details: %{heads: Enum.sort(many)}
            )
        end

      _ ->
        Result.error(:operation, :unsupported_capability)
    end
  end

  defp expected_head(_, %OperationId{} = id), do: {:ok, id}

  @impl true
  def revisions(view, request, {n, offset}) do
    if n + offset <= view.repository.max_records + 1 do
      with {:ok, rows} <- revisions(view, request, n + offset), do: {:ok, Enum.drop(rows, offset)}
    else
      Result.error(:query, :output_limit, :before)
    end
  end

  def revisions(view, request, n) do
    with {:ok, bytes} <- Commands.revisions(view, request, n) do
      Decode.records(bytes, n, :query, &Decode.revision!(&1, view.operation))
    end
  end

  @impl true
  def bookmarks(view) do
    with {:ok, bytes} <- Commands.refs(view, :bookmarks) do
      Decode.records(
        bytes,
        view.repository.max_records,
        :bookmarks,
        &Decode.bookmark!(&1, view.operation)
      )
    end
  end

  @impl true
  def tags(view) do
    with {:ok, bytes} <- Commands.refs(view, :tags) do
      Decode.records(bytes, view.repository.max_records, :tags, &Decode.tag!(&1, view.operation))
    end
  end

  @impl true
  defdelegate diff(view, from, to, opts), to: Commands

  @impl true
  def mutate(view, request) do
    action = Backend.action(request)

    with :ok <- Workspace.writable(view.repository, action) do
      marker = "jj-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      result = Commands.write(view, request, marker)

      observe(
        view,
        action,
        result,
        Operations.read(view.repository, :current),
        marker <> "@local"
      )
    end
  end

  # A successful command need not create an operation. Only a direct child
  # with our invocation marker establishes ownership of a changed head.
  defp observe(view, action, result, {:ok, record}, user) do
    before = view.operation
    owned = record.parents == [before] and record.user == user

    case result do
      {:ok, _} when owned or record.id == before ->
        {:ok, record.id}

      {:ok, _} ->
        Result.error(action, :divergent_operations, :after,
          before_operation: before,
          after_operation: record.id,
          outcome: :unknown
        )

      {:error, error} ->
        outcome = if owned, do: :applied, else: error.outcome

        {:error,
         %{error | before_operation: before, after_operation: record.id, outcome: outcome}}
    end
  end

  defp observe(view, action, {:ok, _}, {:error, error}, _) do
    {:error,
     %{
       error
       | operation: action,
         phase: :after,
         outcome: :unknown,
         before_operation: view.operation
     }}
  end

  defp observe(view, _, {:error, error}, {:error, observation}, _) do
    {:error,
     %{
       error
       | before_operation: view.operation,
         details: Map.put(error.details, :observation, observation)
     }}
  end
end
