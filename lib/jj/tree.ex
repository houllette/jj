defmodule JJ.Tree do
  @moduledoc """
  Reads committed trees without consulting the checkout. Requires the native backend.
  Use `list/3` for a recursive, fileset-filtered inventory and `entry/3` for a
  literal file or directory. A conflict keeps its ordered added and removed sides.
  """

  alias JJ.Internal.{Extension, Result}

  defmodule Entry do
    @moduledoc """
    A tree path at one revision. Blob, tree and submodule IDs are raw hex.
    On conflicts, each side is an entry or `nil` for deletion. Side indices start at zero.
    """
    defstruct [
      :operation,
      :commit_id,
      :path,
      :kind,
      :object_id,
      executable?: false,
      adds: [],
      removes: []
    ]

    @type t :: %__MODULE__{
            operation: JJ.OperationId.t(),
            commit_id: JJ.CommitId.t(),
            path: String.t(),
            kind: :file | :directory | :symlink | :submodule | :conflict,
            object_id: String.t() | nil,
            executable?: boolean(),
            adds: [t() | nil],
            removes: [t() | nil]
          }
  end

  @doc "Lists all matching leaf entries. Exceeding either request budget returns an error."
  @spec list(JJ.reader(), JJ.selector(), keyword()) :: JJ.result([Entry.t()])
  def list(reader, selector, opts \\ []) do
    with :ok <- Result.options(opts, [fileset: fn _ -> true end], :tree),
         {:ok, spec} <- JJ.Fileset.compile(Keyword.get(opts, :fileset, :all)),
         {:ok, {view, id}} <- Extension.revision(reader, selector, :tree),
         {:ok, rows} <- Extension.read(view, :tree, {:entries, id.value, spec}) do
      {:ok, Enum.map(rows, &decode(&1, view.operation, id))}
    end
  end

  @doc "Reads metadata for a literal path, returning :missing_path when absent."
  @spec entry(JJ.reader(), JJ.selector(), String.t()) :: JJ.result(Entry.t())
  def entry(reader, selector, path) do
    with :ok <- validate_path(path),
         {:ok, {view, id}} <- Extension.revision(reader, selector, :tree),
         {:ok, [row]} <- Extension.read(view, :tree, {:entry, id.value, path}) do
      {:ok, decode(row, view.operation, id)}
    end
  end

  @doc "Reads raw file bytes or the literal target of a symlink without dereferencing it."
  @spec read_file(JJ.reader(), JJ.selector(), String.t(), keyword()) :: JJ.result(binary())
  defdelegate read_file(reader, selector, path, opts \\ []), to: JJ.File, as: :read

  @doc "Streams file bytes to a callback with backpressure. See JJ.File.stream/5."
  @spec stream_file(
          JJ.reader(),
          JJ.selector(),
          String.t(),
          (binary() -> :cont | :halt),
          keyword()
        ) :: JJ.result(non_neg_integer())
  defdelegate stream_file(reader, selector, path, sink, opts \\ []), to: JJ.File, as: :stream

  @doc false
  @spec validate_path(term()) :: :ok | {:error, JJ.Error.t()}
  def validate_path(path) do
    if Result.text?(path) and
         Enum.all?(
           String.split(path, "/"),
           &(String.downcase(&1) not in ["", ".", "..", ".git", ".jj"])
         ) do
      :ok
    else
      Result.error(:tree, :invalid_path)
    end
  end

  defp decode(row, op, id) do
    base = %Entry{operation: op, commit_id: id, path: row.path}

    if row.resolved do
      value(row.resolved, base)
    else
      %{
        base
        | kind: :conflict,
          adds: Enum.map(row.adds, &value(&1, base)),
          removes: Enum.map(row.removes, &value(&1, base))
      }
    end
  end

  defp value(nil, _), do: nil

  defp value({kind, oid, executable}, entry),
    do: %{entry | kind: kind, object_id: oid, executable?: executable}
end
