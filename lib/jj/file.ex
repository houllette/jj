defmodule JJ.File do
  @moduledoc """
  Byte-preserving reads at pinned revisions. Symlinks yield their target text.
  Use `side: {:add, n}` or `side: {:remove, n}` for a conflicted file.
  Reading a deletion returns `:missing_path`. A regular read of a conflict
  returns `:conflicted_path`.
  """
  alias JJ.Internal.{Extension, Result}

  @doc "Reads metadata for one path."
  @spec stat(JJ.reader(), JJ.selector(), String.t()) :: JJ.result(JJ.Tree.Entry.t())
  defdelegate stat(reader, selector, path), to: JJ.Tree, as: :entry

  @doc "Collects file contents subject to the repository's max_output."
  @spec read(JJ.reader(), JJ.selector(), String.t(), keyword()) :: JJ.result(binary())
  def read(reader, selector, path, opts \\ []) do
    with :ok <- Result.options(opts, [side: &side?/1], :file),
         {:ok, bytes} <- load(reader, selector, path, opts, []) do
      {:ok, if(bytes == 0, do: "", else: bytes)}
    end
  end

  @doc "Delivers at most 16 KiB per call. Returns the verified byte count. max_bytes defaults to 1 GiB."
  @spec stream(JJ.reader(), JJ.selector(), String.t(), (binary() -> :cont | :halt), keyword()) ::
          JJ.result(non_neg_integer())
  def stream(reader, selector, path, sink, opts \\ []) do
    with true <- is_function(sink, 1),
         :ok <-
           Result.options(opts, [side: &side?/1, max_bytes: &(&1 in 1..1_073_741_824)], :file) do
      load(reader, selector, path, opts,
        sink: sink,
        limit: Keyword.get(opts, :max_bytes, 1_073_741_824)
      )
    else
      _ -> Result.error(:file, :invalid_options)
    end
  end

  defp load(reader, selector, path, opts, job) do
    with :ok <- JJ.Tree.validate_path(path),
         {:ok, {view, id}} <- Extension.revision(reader, selector, :file) do
      Extension.read(
        view,
        :file,
        {:file, id.value, path, Keyword.get(opts, :side, :resolved)},
        job
      )
    end
  end

  defp side?({op, n}) when op in [:add, :remove] and n in 0..1_000_000, do: true
  defp side?(_), do: false
end
