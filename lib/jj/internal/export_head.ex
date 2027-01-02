defmodule JJ.Internal.ExportHead do
  @moduledoc false

  alias JJ.{CommitId, View}
  alias JJ.Internal.{Identity, Result}

  # jj detaches even a bare store's HEAD when the branch it names is
  # exported. For an unborn branch it writes refs/jj/root, which Git
  # rejects in fsck. Keep the caller's symbolic default branch intact.
  @doc "Preserves the default branch of an exclusively owned bare Git store."
  @spec run(View.t(), map(), map(), (-> JJ.result(View.t()))) :: JJ.result(View.t())
  def run(_, unchanged, unchanged, write), do: write.()

  def run(view, before, expected, write) do
    path = Path.join(view.repository.git_dir, "HEAD")

    case File.read(path) do
      {:ok, "ref: refs/heads/" <> _ = raw} ->
        "ref: " <> branch = String.trim_trailing(raw, "\n")

        if before[branch] == expected[branch] do
          write.()
        else
          candidate = detached(before[branch])
          finish(view, {path, raw, candidate}, write.())
        end

      {:ok, _} ->
        write.()

      {:error, reason} ->
        Result.error(:export_refs, :export_incomplete, :before,
          details: %{reason: :unreadable_git_head, cause: reason}
        )
    end
  end

  defp detached(nil), do: "ref: refs/jj/root\n"
  defp detached(%CommitId{value: oid}), do: oid <> "\n"

  defp finish(view, plan, {:ok, final} = success) do
    if preserved?(view, plan, true) do
      success
    else
      Result.error(:export_refs, :export_incomplete, :after,
        outcome: if(final == view, do: :unknown, else: :applied),
        before_operation: view.operation,
        after_operation: final.operation,
        details: %{reason: :git_head_changed}
      )
    end
  end

  defp finish(view, plan, {:error, error} = failure) do
    # An uncertain write can still be in progress. Never write HEAD then.
    if preserved?(view, plan, error.outcome == :applied) do
      failure
    else
      {:error, %{error | details: Map.put(error.details, :git_head_changed, true)}}
    end
  end

  defp preserved?(view, {path, original, detached}, allowed) do
    File.read(path) == {:ok, original} or
      (allowed and Identity.check(view.repository) == :ok and replace(path, original, detached))
  end

  # Use Git's exclusive lockfile protocol. Check the exact detachment
  # under the lock. Never remove a lock held by another writer.
  defp replace(path, original, expected) do
    lock = path <> ".lock"

    case File.open(lock, [:exclusive, :write, :binary, :sync], &IO.binwrite(&1, original)) do
      {:ok, written} ->
        if written == :ok and File.read(path) == {:ok, expected} and
             File.rename(lock, path) == :ok do
          true
        else
          File.rm(lock)
          false
        end

      {:error, _} ->
        false
    end
  end
end
