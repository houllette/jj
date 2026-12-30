defmodule JJ.Internal.Paths do
  @moduledoc false

  alias JJ.{CommitId, Repository}
  alias JJ.Internal.{Commands, Result}

  @root String.duplicate("0", 40)

  @doc "Checks native Git tree names without quoting or newline splitting."
  @spec check(Repository.t(), [CommitId.t()]) :: :ok | {:error, JJ.Error.t()}
  def check(repo, ids) do
    ids
    |> Enum.uniq()
    |> Enum.reduce_while(:ok, fn id, _ ->
      case inspect_paths(repo, id) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp inspect_paths(_, %CommitId{value: @root}), do: :ok

  defp inspect_paths(repo, id) do
    with {:ok, bytes} <- Commands.git(repo, ["ls-tree", "-rz", "--name-only", id.value], :paths) do
      cond do
        not String.valid?(bytes) -> Result.error(:paths, :unsupported_path_encoding, :before)
        bytes == "" or String.ends_with?(bytes, <<0>>) -> :ok
        true -> Result.error(:paths, :decode_failed, :decode)
      end
    end
  end
end
