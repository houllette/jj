defmodule JJ.Internal.Selector do
  @moduledoc false

  alias JJ.{ChangeId, CommitId}
  alias JJ.Internal.Result

  @doc "Checks a typed selector before lookup in any backend."
  @spec validate(term()) :: :ok | {:error, JJ.Error.t()}
  def validate({:commit, %CommitId{value: value} = id}) do
    if CommitId.parse(value) == {:ok, id}, do: :ok, else: invalid()
  end

  def validate({:change, %ChangeId{value: value} = id}) do
    if ChangeId.parse(value) == {:ok, id}, do: :ok, else: invalid()
  end

  def validate({kind, name}) when kind in [:bookmark, :tag],
    do: if(name?(name), do: :ok, else: invalid())

  def validate({kind, name, remote}) when kind in [:bookmark, :tag],
    do: if(name?(name) and name?(remote), do: :ok, else: invalid())

  def validate(_), do: invalid()

  @doc "Checks a bookmark name against Git reference restrictions."
  @spec name?(term()) :: boolean()
  def name?(name) do
    Result.text?(name) and name != "@" and not String.ends_with?(name, ".") and
      not String.contains?(name, ["..", "@{", "\\", "[", "?", "*", ":", "^", "~"]) and
      not Regex.match?(~r/[\x00-\x20\x7F]/, name) and
      Enum.all?(String.split(name, "/"), &component?/1)
  end

  defp component?(s),
    do: s != "" and not String.starts_with?(s, ".") and not String.ends_with?(s, ".lock")

  defp invalid, do: Result.error(:resolve, :invalid_selector)
end
