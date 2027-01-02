defmodule JJ.Diff do
  @moduledoc """
  Compares two revisions from one pinned view in jj's Git patch format.
  The result records the observed operation and exact endpoints. A streamed
  result has `patch: nil` and a terminal byte count.
  """
  alias JJ.{CommitId, OperationId}
  alias JJ.Internal.{Graph, Operations, Result}

  @derive {Inspect, except: [:patch]}
  @enforce_keys [:operation, :from, :to, :bytes, :patch]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          operation: OperationId.t(),
          from: CommitId.t(),
          to: CommitId.t(),
          bytes: non_neg_integer(),
          patch: binary() | nil
        }

  @doc """
  Returns a bounded patch or `:output_limit`. Unsnapshotted files are excluded.

      JJ.Diff.between(view, {:commit, parent}, {:commit, child})
  """
  @spec between(JJ.reader(), JJ.selector(), JJ.selector()) :: JJ.result(t())
  def between(reader, from, to), do: compare(reader, from, to, [])

  @doc """
  Calls `sink` synchronously with binary chunks up to 16 KiB. Return `:cont`
  for more, or `:halt` to cancel. Only the terminal `{:ok, diff}` confirms a
  complete patch. A callback exception propagates after the backend stops.
  The separate `:max_bytes` budget defaults to 1 GiB.

      JJ.Diff.stream(view, from, to, fn chunk ->
        IO.binwrite(device, chunk)
        :cont
      end)
  """
  @spec stream(JJ.reader(), JJ.selector(), JJ.selector(), (binary() -> :cont | :halt), keyword()) ::
          JJ.result(t())
  def stream(reader, from, to, sink, opts \\ []) do
    with :ok <- Result.options(opts, [max_bytes: &(&1 in 1..1_073_741_824)], :diff),
         true <- is_function(sink, 1) do
      compare(reader, from, to, sink: sink, limit: Keyword.get(opts, :max_bytes, 1_073_741_824))
    else
      _ -> Result.error(:diff, :invalid_options)
    end
  end

  defp compare(reader, from, to, opts) do
    with {:ok, view} <- Operations.pin(reader),
         {:ok, left} <- Graph.one(view, from),
         {:ok, right} <- Graph.one(view, to),
         :ok <-
           view.repository.backend.check_paths(view.repository, [left.commit_id, right.commit_id]),
         {:ok, output} <-
           view.repository.backend.diff(view, left.commit_id, right.commit_id, opts) do
      {bytes, patch} = if is_binary(output), do: {byte_size(output), output}, else: {output, nil}

      {:ok,
       %__MODULE__{
         operation: view.operation,
         from: left.commit_id,
         to: right.commit_id,
         bytes: bytes,
         patch: patch
       }}
    end
  end

  defmodule Entry do
    @moduledoc """
    A structured path change. Modes are octal strings or nil on a missing
    side. Hunk starts are one-based, with the previous line for an empty
    range. Each line is {kind, raw_bytes} including any line terminator.
    Binary changes carry no text hunks.
    """
    defstruct [:from, :to, :kind, :old_mode, :new_mode, :binary?, :hunks]
    @type line :: {:added | :removed | :context, binary()}
    @type hunk :: %{
            old_start: non_neg_integer(),
            old_count: non_neg_integer(),
            new_start: non_neg_integer(),
            new_count: non_neg_integer(),
            lines: [line()]
          }
    @type t :: %__MODULE__{
            from: String.t(),
            to: String.t(),
            kind: :added | :modified | :removed | :copy | :rename,
            old_mode: String.t() | nil,
            new_mode: String.t() | nil,
            binary?: boolean(),
            hunks: [hunk()]
          }
  end

  alias JJ.Internal.{Extension, Selector}
  alias JJ.Internal.Native.Job

  @doc """
  Reads structured changes with optional `:fileset` and `:context` (0–1000
  lines, default 3). Pass `interdiff: true` to compare the changes themselves.
  """
  @spec entries(JJ.reader(), JJ.selector(), JJ.selector(), keyword()) :: JJ.result([Entry.t()])
  def entries(reader, from, to, opts \\ []) do
    valid = [fileset: fn _ -> true end, context: &(&1 in 0..1000), interdiff: &is_boolean/1]

    with :ok <- Result.options(opts, valid, :diff),
         {:ok, {_, _, _, rows}} <- native_compare(reader, from, to, opts, true) do
      {:ok, Enum.map(rows, &entry/1)}
    end
  end

  @doc """
  Replays the first change on the second change's parents and compares
  the results. An exact commit ID may be a hidden predecessor known to the
  pinned index. Accepts a fileset. No operation or checkout is published.
  """
  @spec interdiff(JJ.reader(), JJ.selector(), JJ.selector(), keyword()) :: JJ.result(t())
  def interdiff(reader, from, to, opts \\ []) do
    with :ok <- Result.options(opts, [fileset: fn _ -> true end], :interdiff),
         {:ok, {view, a, b, bytes}} <-
           native_compare(reader, from, to, [interdiff: true] ++ opts, false) do
      patch = if bytes == 0, do: "", else: bytes

      {:ok,
       %__MODULE__{
         operation: view.operation,
         from: a,
         to: b,
         patch: patch,
         bytes: byte_size(patch)
       }}
    end
  end

  defp entry(row) do
    %Entry{
      from: row.from,
      to: row.to,
      kind: row.kind,
      old_mode: row.old_mode,
      new_mode: row.new_mode,
      binary?: row.binary,
      hunks: row.hunks
    }
  end

  defp native_compare(reader, from, to, opts, structured) do
    interdiff = Keyword.get(opts, :interdiff, false)

    with {:ok, view} <- Extension.view(reader, :diff),
         {:ok, spec} <- JJ.Fileset.compile(Keyword.get(opts, :fileset, :all)),
         {:ok, a} <- endpoint(view, from, interdiff),
         {:ok, b} <- endpoint(view, to, interdiff),
         :ok <- view.repository.backend.check_paths(view.repository, [a, b]) do
      params = %{
        fileset: spec,
        context: Keyword.get(opts, :context, 3),
        interdiff: interdiff,
        structured: structured
      }

      request = {:compare, view.operation.value, a.value, b.value, params}

      with {:ok, result} <- Job.run(view.repository, :diff, request),
           do: {:ok, {view, a, b, result}}
    end
  end

  defp endpoint(_view, {:commit, id} = sel, true) do
    with :ok <- Selector.validate(sel), do: {:ok, id}
  end

  defp endpoint(view, sel, _) do
    with {:ok, rev} <- Graph.one(view, sel), do: {:ok, rev.commit_id}
  end
end
