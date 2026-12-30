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
  complete patch. A callback exception propagates after child cleanup.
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
end
