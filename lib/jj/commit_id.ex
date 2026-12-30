defmodule JJ.CommitId do
  @moduledoc "Exact Git object identity. The current adapter supports SHA-1 stores."

  alias JJ.Internal.Result

  @enforce_keys [:value]
  defstruct [:value, format: :sha1]

  @type t :: %__MODULE__{value: String.t(), format: :sha1}

  @doc """
  Parses a full lowercase Git commit ID without performing a lookup.

      iex> JJ.CommitId.parse(String.duplicate("a", 40))
      {:ok, %JJ.CommitId{value: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", format: :sha1}}
  """
  @spec parse(String.t()) :: {:ok, t()} | {:error, JJ.Error.t()}
  def parse(value) do
    if is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value) do
      {:ok, %__MODULE__{value: value}}
    else
      Result.error(:commit_id, :invalid_selector)
    end
  end
end
