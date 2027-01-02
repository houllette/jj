defmodule JJ.Internal.EditPlan do
  @moduledoc false

  alias JJ.Internal.{Extension, Result, Selector}
  alias JJ.Tree

  @doc "Validates and resolves an entire transaction against the starting view."
  @spec compile(JJ.View.t(), [JJ.Transaction.step()]) :: JJ.result(list())
  def compile(view, steps) do
    max = view.repository.max_records

    if is_list(steps) and length(steps) in 1..max do
      {plan, _} = Enum.map_reduce(steps, 0, fn step, n -> prepare(view, step, n) end)
      {:ok, List.flatten(plan)}
    else
      Result.error(:transaction, :invalid_options)
    end
  catch
    {:error, _} = failure -> failure
  end

  defp prepare(view, {:create, opts}, n) do
    validate(opts, parents: &(is_list(&1) and length(&1) in 1..256))
    parents = Keyword.get(opts, :parents, [])
    require_value(parents != [])
    ids = Enum.map(parents, &target(view, &1, n))
    step = {:create, ids, edits(view, opts), Keyword.get(opts, :description, "")}
    with_bookmark(step, opts, n)
  end

  defp prepare(view, {op, selector, opts}, 0) when op in [:rewrite, :resolve] do
    validate(opts, [])
    edits = edits(view, opts)
    require_value(edits != [] or (op == :rewrite and Keyword.has_key?(opts, :description)))
    id = object(view, selector)
    step = {:rewrite, id, edits, opts[:description], op == :resolve}
    with_bookmark(step, opts, 0)
  end

  defp prepare(view, {:bookmark, name, t}, n) do
    require_value(Selector.name?(name))
    {[{:bookmark, name, target(view, t, n)}], n}
  end

  defp prepare(_, _, _), do: invalid()

  defp with_bookmark(step, opts, n) do
    case Keyword.fetch(opts, :bookmark) do
      {:ok, name} -> {[step, {:bookmark, name, {:step, n}}], n + 1}
      :error -> {[step], n + 1}
    end
  end

  defp validate(opts, extra) do
    validators = [
      edits: &is_list/1,
      description: &(&1 == "" or Result.text?(&1)),
      bookmark: &Selector.name?/1
    ]

    check(Result.options(opts, validators ++ extra, :transaction))
  end

  defp check(:ok), do: :ok
  defp check(error), do: throw(error)

  defp require_value(true), do: :ok
  defp require_value(false), do: invalid()
  defp invalid, do: throw(Result.error(:transaction, :invalid_options))

  defp target(_, :root, _), do: {:id, String.duplicate("0", 40)}

  defp target(_, {:step, index}, n) when is_integer(index) and index >= 0 and index < n,
    do: {:step, index}

  defp target(view, sel, _), do: {:id, object(view, sel)}

  defp object(view, sel) do
    case Extension.revision(view, sel, :transaction) do
      {:ok, {_, id}} -> id.value
      error -> throw(error)
    end
  end

  defp edits(view, opts) do
    edits = Keyword.get(opts, :edits, [])
    require_value(length(edits) <= view.repository.max_records)

    Enum.map(edits, fn edit ->
      wire = encode(edit)
      check(Tree.validate_path(elem(wire, 1)))
      wire
    end)
  end

  defp encode({:put, p, bytes}) when is_binary(bytes), do: {:put, p, bytes, nil}
  defp encode({:put, _, bytes, mode} = e) when is_binary(bytes) and is_boolean(mode), do: e
  defp encode({:chmod, _, mode} = e) when is_boolean(mode), do: e
  defp encode({:delete, _} = e), do: e

  defp encode({:symlink, _, dest} = e) do
    require_value(Result.text?(dest))
    e
  end

  defp encode({:submodule, p, id}) do
    check(Selector.validate({:commit, id}))
    {:submodule, p, id.value}
  end

  defp encode({:take, _, {op, n}} = e) when op in [:add, :remove] and n in 0..1_000_000, do: e
  defp encode(_), do: invalid()
end
