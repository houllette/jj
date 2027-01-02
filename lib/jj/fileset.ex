defmodule JJ.Fileset do
  @moduledoc """
  Composable, repository-relative file selections for native tree and diff reads.
  Literal values are quoted. Only pass trusted jj syntax to `{:expression, text}`.
  Paths use slash separators, independently of the caller's working directory.
  """

  alias JJ.Internal.{Extension, Result}

  @type t ::
          :all
          | :none
          | {:path | :prefix | :glob | :expression, String.t()}
          | {:union | :intersection | :difference, t(), t()}

  @doc "Builds an exact file selection."
  @spec path(String.t()) :: t()
  def path(value), do: {:path, value}

  @doc "Matches a file or a directory and everything below it."
  @spec prefix(String.t()) :: t()
  def prefix(value), do: {:prefix, value}

  @doc "Matches a workspace-relative jj glob, including double-star patterns."
  @spec glob(String.t()) :: t()
  def glob(value), do: {:glob, value}

  @doc "Matches either input."
  @spec union(t(), t()) :: t()
  def union(a, b), do: {:union, a, b}

  @doc "Requires both inputs to match."
  @spec intersection(t(), t()) :: t()
  def intersection(a, b), do: {:intersection, a, b}

  @doc "Excludes the second selection from the first."
  @spec difference(t(), t()) :: t()
  def difference(a, b), do: {:difference, a, b}

  @doc "Compiles a typed selection to jj fileset syntax."
  @spec compile(t()) :: JJ.result(String.t())
  def compile(expr) do
    text = render(expr, 0)
    if Result.text?(text), do: {:ok, text}, else: invalid()
  catch
    :invalid_fileset -> invalid()
  end

  defp invalid, do: Result.error(:fileset, :invalid_fileset)
  defp render(_, depth) when depth > 64, do: throw(:invalid_fileset)
  defp render(:all, _), do: "all()"
  defp render(:none, _), do: "none()"

  defp render({op, a, b}, depth) when op in [:union, :intersection, :difference] do
    symbol = %{union: "|", intersection: "&", difference: "~"}[op]

    combined =
      "(" <> render(a, depth + 1) <> ") " <> symbol <> " (" <> render(b, depth + 1) <> ")"

    if byte_size(combined) > 32_768, do: throw(:invalid_fileset), else: combined
  end

  defp render({kind, value}, _) when kind in [:path, :glob, :prefix, :expression] do
    unless Result.text?(value), do: throw(:invalid_fileset)

    case kind do
      :expression ->
        value

      key ->
        %{path: "root-file:", glob: "root-glob:", prefix: "root:"}[key] <> JSON.encode!(value)
    end
  end

  defp render(_, _), do: throw(:invalid_fileset)

  @doc """
  Checks file patterns in this workspace's native parser and returns any
  warnings. Invalid syntax returns `:invalid_fileset` with bounded diagnostics.
  """
  @spec validate(JJ.reader(), t()) :: JJ.result([String.t()])
  def validate(reader, selection) do
    with {:ok, view} <- Extension.view(reader, :fileset),
         {:ok, source} <- compile(selection),
         do: Extension.validate(view, :fileset, source)
  end
end
