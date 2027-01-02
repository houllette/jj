defmodule JJ.Internal.Transform do
  @moduledoc false
  alias JJ.{Fileset, Transaction}
  alias JJ.Internal.{Extension, Mutation, Result}

  @doc "Resolves rewrite inputs in one view before entering the transaction."
  @spec run(JJ.Repository.t(), atom(), JJ.selector(), keyword()) :: JJ.result(Transaction.t())
  def run(repo, op, selector, opts) do
    with {:ok, view} <- Mutation.prepare(repo, :rewrite, opts, validators(op)),
         {:ok, {_, source}} <- Extension.revision(view, selector, :rewrite),
         {:ok, request} <- request(view, op, opts) do
      Transaction.execute(view, op, {:transform, source.value, request})
    end
  end

  defp validators(:abandon), do: []
  defp validators(:duplicate), do: [onto: &is_tuple/1, description: &message?/1]
  defp validators(:squash), do: [into: &is_tuple/1, description: &message?/1]

  defp validators(:split),
    do: [
      fileset: fn _ -> true end,
      first_description: &message?/1,
      second_description: &message?/1
    ]

  defp validators(:absorb),
    do: [into: &(is_list(&1) and length(&1) in 1..256), fileset: fn _ -> true end]

  defp message?(s), do: s == "" or Result.text?(s)

  defp request(_, :abandon, _), do: {:ok, :abandon}

  defp request(view, op, opts) when op in [:squash, :duplicate] do
    dest = if op == :squash, do: opts[:into], else: opts[:onto]
    with {:ok, target} <- resolve(view, dest), do: {:ok, {op, target, opts[:description]}}
  end

  defp request(_, :split, opts) do
    with {:ok, spec} <- Fileset.compile(opts[:fileset]) do
      {:ok, {:split, spec, Keyword.get(opts, :first_description, ""), opts[:second_description]}}
    end
  end

  defp request(view, :absorb, opts) do
    with {:ok, spec} <- Fileset.compile(Keyword.get(opts, :fileset, :all)),
         {:ok, targets} <- destinations(view, opts[:into]) do
      {:ok, {:absorb, spec, targets}}
    end
  end

  defp destinations(_, nil), do: {:ok, nil}

  defp destinations(view, selectors) do
    Enum.reduce_while(selectors, {:ok, []}, fn sel, {:ok, ids} ->
      case Extension.revision(view, sel, :rewrite) do
        {:ok, {_, id}} -> {:cont, {:ok, [id.value | ids]}}
        error -> {:halt, error}
      end
    end)
  end

  defp resolve(_, nil), do: {:ok, nil}

  defp resolve(view, sel) do
    with {:ok, {_, id}} <- Extension.revision(view, sel, :rewrite), do: {:ok, id.value}
  end
end
