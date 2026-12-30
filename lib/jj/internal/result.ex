defmodule JJ.Internal.Result do
  @moduledoc false

  alias JJ.Error

  @doc "Creates a tagged error without exposing diagnostics in ordinary inspection."
  @spec error(atom(), Error.category(), atom(), keyword()) :: {:error, Error.t()}
  def error(operation, category, phase \\ :validate, fields \\ []) do
    {:error, struct!(%Error{category: category, operation: operation, phase: phase}, fields)}
  end

  @doc "Validates unique keyword options and every allowed value."
  @spec options(term(), keyword(), atom()) :: :ok | {:error, Error.t()}
  def options(options, validators, operation) do
    checks = Map.new(validators)

    if Keyword.keyword?(options) and Enum.uniq_by(options, &elem(&1, 0)) == options and
         Enum.all?(options, fn {key, value} ->
           Map.get(checks, key, fn _ -> false end).(value)
         end) do
      :ok
    else
      error(operation, :invalid_options)
    end
  end

  @doc "Checks a bounded nonempty UTF-8 argument without embedded NUL bytes."
  @spec text?(term()) :: boolean()
  def text?(value) do
    is_binary(value) and byte_size(value) in 1..32_768 and String.valid?(value) and
      not String.contains?(value, <<0>>)
  end
end
