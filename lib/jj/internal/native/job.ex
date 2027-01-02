defmodule JJ.Internal.Native.Job do
  @moduledoc false

  alias JJ.Internal.Native.Nif
  alias JJ.Internal.Result
  alias JJ.{OperationId, Repository}

  @doc "Runs a single request. Only the owner executes the optional patch callback."
  @spec run(Repository.t(), atom(), term(), keyword()) :: JJ.result(term())
  def run(repo, action, request, opts \\ []) do
    options = %{
      root: repo.root,
      author: repo.author || {"JJ", "jj@localhost"},
      git_dir: repo.git_dir,
      immutable_heads: repo.immutable_heads,
      timeout: repo.timeout,
      max_output: Keyword.get(opts, :limit, repo.max_output),
      max_records: repo.max_records,
      max_diagnostics: repo.max_diagnostics
    }

    with {:ok, job} <- start(options, request, repo.cancel),
         {:ok, _} = result <- collect(job, repo.cancel, opts[:sink], [], repo.timeout) do
      result
    else
      {:error, %{} = failure} -> failure(repo, action, opts[:before], failure)
      {:error, reason} -> Result.error(action, reason, :before, before_operation: opts[:before])
    end
  end

  defp start(options, request, cancel) do
    receive do
      {:jj_cancel, ^cancel} when is_reference(cancel) -> {:error, :cancelled}
    after
      0 -> Nif.start(options, request)
    end
  end

  defp collect(job, cancel, sink, chunks, timeout \\ :infinity) do
    receive do
      {^job, :done, {:ok, _}} when chunks != [] ->
        {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}

      {^job, :done, reply} ->
        reply

      {^job, :chunk, data} ->
        resume = is_nil(sink) or consume(job, sink, data) == :cont
        Nif.signal(job, resume)
        collect(job, cancel, sink, if(sink, do: chunks, else: [data | chunks]))

      {:jj_cancel, ^cancel} when is_reference(cancel) ->
        if Nif.withdraw(job), do: {:error, :cancelled}, else: stop(job)
    after
      timeout ->
        # Only queued work can be abandoned immediately. A running worker
        # owns its deadline and sends any evidence of publication.
        if Nif.withdraw(job), do: {:error, :timeout}, else: collect(job, cancel, sink, chunks)
    end
  end

  defp consume(job, sink, data) do
    sink.(data)
  catch
    kind, value ->
      stop(job)
      :erlang.raise(kind, value, __STACKTRACE__)
  end

  # Drain the single outstanding chunk and wait for publication evidence.
  # Returning early could leave a writer running after the caller retries.
  defp stop(job) do
    Nif.signal(job, false)
    # Cancellation is irreversible. Collect a racing chunk without
    # invoking the application callback again.
    collect(job, nil, nil, [])
  end

  defp failure(repo, action, before, error) do
    heads = Enum.map(error.heads, &operation(repo, &1))
    details = if heads == [], do: %{}, else: %{heads: Enum.sort(heads)}

    Result.error(action, error.category, error.phase,
      diagnostics: error.diagnostics,
      details: details,
      outcome: error.outcome,
      before_operation: before,
      after_operation: error.operation_id && operation(repo, error.operation_id)
    )
  end

  defp operation(repo, value) do
    {:ok, id} = OperationId.parse(repo, value)
    id
  end
end
