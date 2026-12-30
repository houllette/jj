defmodule JJ.ChangeId do
  @moduledoc "Logical jj identity. Multiple visible revisions can share a change ID."

  alias JJ.Internal.Result

  @enforce_keys [:value]
  defstruct [:value]

  @type t :: %__MODULE__{value: String.t()}

  @doc """
  Parses a full 32-letter change ID in jj's reverse hexadecimal alphabet.

      iex> JJ.ChangeId.parse(String.duplicate("z", 32))
      {:ok, %JJ.ChangeId{value: "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"}}
  """
  @spec parse(String.t()) :: {:ok, t()} | {:error, JJ.Error.t()}
  def parse(value) do
    if is_binary(value) and Regex.match?(~r/\A[k-z]{32}\z/, value) do
      {:ok, %__MODULE__{value: value}}
    else
      Result.error(:change_id, :invalid_selector)
    end
  end
end
