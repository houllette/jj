defmodule JJ.Internal.Expressions do
  @moduledoc false
  alias JJ.Internal.{Backend, Result}

  @doc "Renders a validated, fully resolved backend selection."
  @spec expression(Backend.query()) :: String.t()
  def expression(:all), do: "all()"
  def expression(:root), do: "root()"
  def expression(:export_ancestry), do: "ancestors(bookmarks())"

  def expression(:import_targets) do
    ~S'bookmarks() | remote_bookmarks(remote=glob:"*") | tags() | remote_tags(remote=glob:"*")'
  end

  def expression({:expression, text}), do: text
  def expression({:range, start, finish}), do: "#{commit(start)}::#{commit(finish)}"

  def expression({kind, id}) when kind in [:ancestors, :descendants],
    do: "#{kind}(#{commit(id)})"

  def expression({:commit, id}), do: visible(commit(id))
  def expression({:change, id}), do: visible("change_id(#{id.value})")
  def expression({:bookmark, name}), do: visible("bookmarks(exact:#{JSON.encode!(name)})")

  defp visible(expr), do: "(#{expr}) & ancestors(visible_heads())"
  defp commit(id), do: "commit_id(#{id.value})"

  @doc "Compiles one compositional operator, quoting typed inputs."
  @spec compose(JJ.Revset.selection(), (term() -> JJ.result(String.t()))) :: JJ.result(String.t())
  def compose(:working_copy, _), do: {:ok, "@"}

  def compose(atom, _) when atom in [:none, :bookmarks, :tags, :conflicts, :mutable, :immutable],
    do: {:ok, "#{atom}()"}

  def compose({:files, set}, _) do
    with {:ok, expr} <- JJ.Fileset.compile(set), do: {:ok, "files(#{expr})"}
  end

  def compose({k, s}, render) when k in [:heads, :roots, :parents, :children] do
    with {:ok, value} <- render.(s), do: {:ok, "#{k}(#{value})"}
  end

  def compose({k, a, b}, render) when k in [:union, :intersection, :difference] do
    with {:ok, left} <- render.(a), {:ok, right} <- render.(b) do
      symbol = %{union: "|", intersection: "&", difference: "~"}[k]
      {:ok, "(#{left}) #{symbol} (#{right})"}
    end
  end

  def compose(_, _), do: Result.error(:query, :invalid_selector)
end
