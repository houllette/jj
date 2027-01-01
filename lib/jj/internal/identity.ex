defmodule JJ.Internal.Identity do
  @moduledoc false

  alias JJ.Internal.Result
  alias JJ.Repository

  # A device/inode tuple can be recycled immediately after rm -rf. Only
  # init owns a new metadata directory. Opening an existing store stays read-only.
  @marker ".jj/repo/jj-elixir-id"
  @generation_bytes 32

  @doc "Assigns a stable local generation once, after verifying a newly initialized store."
  @spec initialize(Repository.t()) :: JJ.result(Repository.t())
  def initialize(repo) do
    marker = Path.join(repo.root, @marker)
    nonce = :crypto.strong_rand_bytes(@generation_bytes)

    # Check the unmarked scope from discovery before writing. Verify the
    # same directories and our exact generation together after the write.
    with {:ok, dirs} <- directories(repo),
         true <- repo.id == scope_id(dirs, {:unmarked, repo.root}),
         :ok <- File.write(marker, nonce, [:exclusive, :sync]),
         marked = %{repo | id: scope_id(dirs, nonce)},
         :ok <- check(marked) do
      {:ok, marked}
    else
      _ -> Result.error(:init, :unsafe_destination, :after, outcome: :applied)
    end
  end

  @doc "Binds the primary workspace and both store directories to local filesystem identities."
  @spec read(Repository.t()) :: {:ok, binary()} | {:error, JJ.Error.t()}
  def read(repo) do
    with {:ok, dirs} <- directories(repo),
         {:ok, scope} <- generation(repo.root) do
      {:ok, scope_id(dirs, scope)}
    else
      _ -> Result.error(:open, :not_repository)
    end
  end

  defp scope_id({workspace, jj, git}, scope) do
    :crypto.hash(:sha256, :erlang.term_to_binary({workspace, jj, git, scope}))
  end

  defp directories(repo) do
    store = Path.join(repo.root, ".jj/repo/store")

    with {:ok, "git"} <- File.read(Path.join(store, "type")),
         {:ok, target} <- File.read(Path.join(store, "git_target")),
         true <- Result.text?(target),
         {:ok, workspace} <- directory(repo.root),
         {:ok, jj} <- directory(Path.dirname(store)),
         {:ok, git} <- directory(repo.git_dir),
         {:ok, ^git} <- directory(Path.expand(target, store)) do
      {:ok, {workspace, jj, git}}
    else
      _ -> :error
    end
  end

  @doc "Checks for a replaced workspace or backing store before using a handle."
  @spec check(Repository.t()) :: :ok | {:error, JJ.Error.t()}
  def check(%Repository{id: expected} = repo) do
    case read(repo) do
      {:ok, ^expected} -> :ok
      _ -> Result.error(:operation, :not_repository, :before)
    end
  end

  @doc "Compares directory identities across different path spellings."
  @spec same?(Path.t(), Path.t()) :: boolean()
  def same?(left, right) do
    case directory(left) do
      {:ok, id} -> directory(right) == {:ok, id}
      _ -> false
    end
  end

  defp generation(root) do
    marker = Path.join(root, @marker)

    case File.lstat(marker) do
      {:error, :enoent} -> {:ok, {:unmarked, root}}
      {:ok, %{type: :regular}} -> read_generation(marker)
      _ -> :error
    end
  end

  defp read_generation(marker) do
    # Check the bytes actually read, including one extra byte to catch oversized markers.
    case File.open(marker, [:read, :binary, :raw], &:file.read(&1, @generation_bytes + 1)) do
      {:ok, {:ok, nonce}} when byte_size(nonce) == @generation_bytes -> {:ok, nonce}
      _ -> :error
    end
  end

  defp directory(path) do
    case File.stat(path) do
      {:ok, %{type: :directory} = stat} ->
        {:ok, {stat.major_device, stat.minor_device, stat.inode}}

      _ ->
        :error
    end
  end
end
