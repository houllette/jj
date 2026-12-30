defmodule JJ.Internal.Identity do
  @moduledoc false

  alias JJ.Internal.Result
  alias JJ.Repository

  @doc "Binds the primary workspace and both store directories to local filesystem identities."
  @spec read(Repository.t()) :: {:ok, binary()} | {:error, JJ.Error.t()}
  def read(repo) do
    store = Path.join(repo.root, ".jj/repo/store")

    with {:ok, "git"} <- File.read(Path.join(store, "type")),
         {:ok, target} <- File.read(Path.join(store, "git_target")),
         true <- Result.text?(target),
         {:ok, workspace} <- directory(repo.root),
         {:ok, jj} <- directory(Path.dirname(store)),
         {:ok, git} <- directory(repo.git_dir),
         {:ok, ^git} <- directory(Path.expand(target, store)) do
      {:ok, :erlang.term_to_binary({workspace, jj, git})}
    else
      _ -> Result.error(:open, :not_repository)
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

  defp directory(path) do
    case File.stat(path) do
      {:ok, %{type: :directory} = stat} ->
        {:ok, {stat.major_device, stat.minor_device, stat.inode}}

      _ ->
        :error
    end
  end
end
