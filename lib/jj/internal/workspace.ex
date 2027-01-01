defmodule JJ.Internal.Workspace do
  @moduledoc false

  alias JJ.Internal.{Capabilities, Commands, Identity, Result}
  alias JJ.{Operation, Repository}

  @doc "Discovers and validates an existing primary workspace without initializing it."
  @spec open(Path.t(), keyword()) :: {:ok, Repository.t()} | {:error, JJ.Error.t()}
  def open(path, opts) do
    with {:ok, repo} <- Capabilities.probe(:open, opts),
         {:ok, path} <- absolute(path, :open) do
      discover(%{repo | root: path})
    end
  end

  @doc "Checks the requested destination and verifies the store after initialization."
  @spec init(Path.t(), keyword()) :: {:ok, Repository.t()} | {:error, JJ.Error.t()}
  def init(path, opts) do
    with {:ok, repo} <- Capabilities.probe(:init, opts),
         {:ok, path} <- absolute(path, :init),
         :ok <- safe_destination(path, opts),
         {:ok, flags, target} <- backing(repo, path, opts),
         {:ok, _} <-
           Commands.jj(repo, :init, ["git", "init"] ++ flags ++ ["--", path], :init, write: true) do
      inspect_init(%{repo | root: path}, target)
    end
  end

  defp absolute(path, op) do
    if Result.text?(path), do: {:ok, Path.expand(path)}, else: Result.error(op, :invalid_options)
  end

  defp safe_destination(path, opts) do
    case {File.lstat(path), File.ls(path)} do
      {{:error, :enoent}, _} ->
        :ok

      {{:ok, %{type: :directory}}, {:ok, []}} ->
        :ok

      {{:ok, %{type: :directory}}, {:ok, files}} ->
        if opts[:colocate] == true and ".git" in files and ".jj" not in files and
             File.dir?(Path.join(path, ".git")) do
          :ok
        else
          Result.error(:init, :unsafe_destination)
        end

      _ ->
        Result.error(:init, :unsafe_destination)
    end
  end

  defp backing(repo, path, opts) do
    cond do
      opts[:colocate] && opts[:git_repo] ->
        Result.error(:init, :invalid_options)

      opts[:colocate] ->
        colocate(repo, Path.join(path, ".git"))

      opts[:git_repo] ->
        existing(repo, Path.expand(opts[:git_repo]))

      true ->
        {:ok, ["--no-colocate", "--object-hash=sha1"], Path.join(path, ".jj/repo/store/git")}
    end
  end

  defp colocate(repo, dir) do
    if File.dir?(dir) do
      case git_info(%{repo | git_dir: dir}) do
        {:ok, false} -> {:ok, ["--colocate"], dir}
        {:ok, true} -> Result.error(:init, :unsafe_destination)
        {:error, error} -> {:error, %{error | operation: :init}}
      end
    else
      {:ok, ["--colocate", "--object-hash=sha1"], dir}
    end
  end

  defp existing(repo, source) do
    child = Path.join(source, ".git")
    dir = if File.dir?(child), do: child, else: source

    with {:ok, _} <- git_info(%{repo | git_dir: dir}) do
      {:ok, ["--git-repo=" <> dir], dir}
    end
  end

  defp inspect_init(repo, target) do
    case discover(repo) do
      {:ok, handle} ->
        if Identity.same?(target, handle.git_dir),
          do: Identity.initialize(handle),
          else: Result.error(:init, :unsafe_destination, :after, outcome: :applied)

      {:error, error} ->
        {:error, %{error | operation: :init, phase: :after, outcome: :applied}}
    end
  end

  defp discover(repo) do
    with :ok <- validate_layout(repo.root),
         {:ok, root} <- location(repo, "workspace"),
         true <- Identity.same?(root, repo.root),
         {:ok, git_dir} <- location(repo, "git") do
      verify(%{repo | root: root, git_dir: git_dir})
    else
      false -> Result.error(:open, :not_repository)
      {:error, _} = error -> error
    end
  end

  defp validate_layout(root) do
    path = Path.join(root, ".jj/repo")

    cond do
      not File.dir?(path) ->
        Result.error(:open, :not_repository)

      File.read(Path.join(path, "store/type")) != {:ok, "git"} ->
        Result.error(:open, :unsupported_capability)

      File.read(Path.join(path, "op_heads/type")) != {:ok, "simple_op_heads_store"} ->
        Result.error(:open, :unsupported_capability)

      true ->
        :ok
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

  defp verify(repo) do
    with {:ok, id} <- Identity.read(repo),
         {:ok, bare?} <- git_info(repo),
         {:ok, _} <- Operation.current(%{repo | id: id}) do
      backing = kind(repo)
      features = Capabilities.features(bare? and isolated?(%{repo | backing: backing}))
      {:ok, %{repo | id: id, backing: backing, capabilities: features}}
    end
  end

  @doc "Rechecks the backing store before a write in case a checkout was attached."
  @spec writable(Repository.t(), atom()) :: :ok | {:error, JJ.Error.t()}
  def writable(repo, action) do
    case git_info(repo) do
      {:ok, bare?} ->
        if bare? and isolated?(repo),
          do: :ok,
          else: Result.error(action, :unsupported_capability, :before)

      {:error, error} ->
        {:error, %{error | operation: action, phase: :before}}
    end
  end

  # A bare Git store can still have linked worktrees. Treat even a stale
  # registration as an attached checkout until its owner handles it.
  defp isolated?(repo) do
    repo.backing != :colocated and
      File.ls(Path.join(repo.git_dir, "worktrees")) in [{:error, :enoent}, {:ok, []}]
  end

  defp git_info(repo) do
    case Commands.git(repo, ["rev-parse", "--show-object-format", "--is-bare-repository"], :open) do
      {:ok, "sha1\ntrue\n"} -> {:ok, true}
      {:ok, "sha1\nfalse\n"} -> {:ok, false}
      {:ok, _} -> Result.error(:open, :unsupported_capability)
      {:error, %{category: :command_failed}} -> Result.error(:open, :not_repository)
      {:error, _} = error -> error
    end
  end

  defp kind(repo) do
    cond do
      Identity.same?(repo.git_dir, Path.join(repo.root, ".git")) -> :colocated
      Identity.same?(repo.git_dir, Path.join(repo.root, ".jj/repo/store/git")) -> :internal
      true -> :external
    end
  end
end
