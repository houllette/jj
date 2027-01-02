defmodule JJ.Internal.Workspace do
  @moduledoc false

  alias JJ.Internal.{Capabilities, Identity, Result}
  alias JJ.{Operation, Repository}

  @type mode :: :internal | :external | :colocated | :adopt

  @doc "Creates the requested workspace with the validated Git store."
  @callback create(Repository.t(), mode(), Path.t()) :: JJ.result(term())

  @doc "Finds the canonical workspace root and backing Git directory."
  @callback locate(Repository.t()) :: JJ.result({Path.t(), Path.t()})

  @doc "Validates the Git object format and reports whether the repository is bare."
  @callback git_info(Repository.t()) :: JJ.result(boolean())

  @doc "Discovers and validates an existing workspace without initializing it."
  @spec open(module(), Path.t(), keyword()) :: {:ok, Repository.t()} | {:error, JJ.Error.t()}
  def open(backend, path, opts) do
    with {:ok, repo} <- Capabilities.probe(backend, :open, opts),
         {:ok, path} <- absolute(path, :open) do
      discover(%{repo | root: path})
    end
  end

  @doc "Checks the requested destination and verifies the store after initialization."
  @spec init(module(), Path.t(), keyword()) :: {:ok, Repository.t()} | {:error, JJ.Error.t()}
  def init(backend, path, opts) do
    with {:ok, repo} <- Capabilities.probe(backend, :init, opts),
         {:ok, path} <- absolute(path, :init),
         :ok <- safe_destination(path, opts),
         {:ok, mode, target} <- backing(repo, path, opts),
         repo = %{repo | root: path},
         {:ok, _} <- repo.backend.create(repo, mode, target) do
      inspect_init(repo, target)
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
        {:ok, :internal, Path.join(path, ".jj/repo/store/git")}
    end
  end

  defp colocate(repo, dir) do
    if File.dir?(dir) do
      case repo.backend.git_info(%{repo | git_dir: dir}) do
        {:ok, false} -> {:ok, :adopt, dir}
        {:ok, true} -> Result.error(:init, :unsafe_destination)
        {:error, error} -> {:error, %{error | operation: :init}}
      end
    else
      {:ok, :colocated, dir}
    end
  end

  defp existing(repo, source) do
    child = Path.join(source, ".git")
    dir = if File.dir?(child), do: child, else: source

    with {:ok, _} <- repo.backend.git_info(%{repo | git_dir: dir}) do
      {:ok, :external, dir}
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
    repo = %{repo | repo_dir: Identity.repo_dir(repo.root)}

    with :ok <- validate_layout(repo.repo_dir),
         :ok <- Identity.check_config(repo),
         {:ok, {root, git_dir}} <- repo.backend.locate(repo),
         true <- Identity.same?(root, repo.root) do
      verify(%{repo | root: root, git_dir: git_dir, repo_dir: Identity.repo_dir(root)})
    else
      false -> Result.error(:open, :not_repository)
      {:error, _} = error -> error
    end
  end

  defp validate_layout(path) do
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

  defp verify(repo) do
    with {:ok, id} <- Identity.read(repo),
         {:ok, bare?} <- repo.backend.git_info(repo),
         :ok <- verify_heads(%{repo | id: id}) do
      backing = kind(repo)

      features =
        Capabilities.features(bare? and isolated?(%{repo | backing: backing}), repo.backend)

      {:ok, %{repo | id: id, backing: backing, capabilities: features}}
    end
  end

  defp verify_heads(repo) do
    case Operation.current(repo) do
      {:ok, _} -> :ok
      {:error, %{category: :divergent_operations}} when repo.on_divergence == :inspect -> :ok
      {:error, _} = error -> error
    end
  end

  @doc "Rechecks the backing store before a write in case a checkout was attached."
  @spec writable(Repository.t(), atom()) :: :ok | {:error, JJ.Error.t()}
  def writable(repo, action) do
    with :ok <- Identity.check_config(repo) do
      writable_store(repo, action)
    end
  end

  defp writable_store(repo, action) do
    case repo.backend.git_info(repo) do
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

  defp kind(repo) do
    cond do
      Identity.same?(repo.git_dir, Path.join(repo.root, ".git")) -> :colocated
      Identity.same?(repo.git_dir, Path.join(repo.repo_dir, "store/git")) -> :internal
      true -> :external
    end
  end
end
