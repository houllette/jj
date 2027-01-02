defmodule JJ.Internal.Runner do
  @moduledoc false

  alias ExCmd.Process, as: Command
  alias JJ.Internal.Result
  alias JJ.Repository

  @type output :: {:ok, binary() | non_neg_integer()} | {:error, JJ.Error.t()}

  @doc "Executes an argument vector through ExCmd with bounded output and cancellation."
  @spec run(Repository.t(), Path.t(), [binary()], atom(), keyword()) :: output()
  def run(repo, executable, args, operation, opts \\ []) do
    caller = self()
    cmd = command(repo, executable, args, opts)
    reply_to = Process.alias()
    {pid, ref} = spawn_monitor(fn -> execute(caller, reply_to, cmd, repo.root, repo.timeout) end)

    state = %{
      operation: operation,
      outcome: if(opts[:write], do: :unknown, else: :unchanged),
      limit: Keyword.get(opts, :limit, repo.max_output),
      diagnostic_limit: repo.max_diagnostics,
      sink: opts[:sink],
      cancel: repo.cancel,
      diagnostics: "",
      output: [],
      size: 0
    }

    try do
      collect(pid, ref, state)
    after
      Process.unalias(reply_to)
      Process.exit(pid, :shutdown)
      Process.demonitor(ref, [:flush])

      # Cancellation can win a race with an already queued reply. The
      # acknowledgement protocol permits at most one outstanding frame.
      receive do
        {^pid, _, _} -> :ok
      after
        0 -> :ok
      end
    end
  end

  # ExCmd extends the inherited environment. Start the adapter with an
  # empty environment so no inherited Git or jj settings reach the command.
  defp command(repo, executable, args, opts) do
    {name, email} = repo.author || {"JJ", "jj@localhost"}
    adapter = Application.app_dir(:jj, "priv/jj_exec")

    [
      "/usr/bin/env",
      "-i",
      "PATH=/usr/bin:/bin",
      "HOME=/dev/null",
      "LANG=C",
      "LC_ALL=C",
      "TZ=UTC",
      "JJ_CONFIG=/dev/null",
      "JJ_USER=" <> name,
      "JJ_EMAIL=" <> email,
      "JJ_OP_USERNAME=" <> Keyword.get(opts, :marker, "jj"),
      "JJ_OP_HOSTNAME=local",
      "JJ_EDITOR=/usr/bin/false",
      "PAGER=cat",
      "GIT_CONFIG_NOSYSTEM=1",
      "GIT_CONFIG_GLOBAL=/dev/null",
      "GIT_CONFIG_COUNT=1",
      "GIT_CONFIG_KEY_0=core.hooksPath",
      "GIT_CONFIG_VALUE_0=/dev/null",
      "GIT_TERMINAL_PROMPT=0",
      "GIT_OPTIONAL_LOCKS=0",
      "GIT_NO_LAZY_FETCH=1",
      "GIT_NO_REPLACE_OBJECTS=1",
      "GIT_ALLOW_PROTOCOL=" <> Keyword.get(opts, :protocol, "disabled"),
      adapter,
      Integer.to_string(repo.timeout),
      executable | args
    ]
  end

  # ExCmd links its owner to the command. Isolate that link from callers
  # and monitor the caller even while a synchronous read is blocked.
  defp execute(caller, reply_to, cmd, cwd, timeout) do
    worker = self()
    spawn_link(fn -> watch(caller, worker, timeout) end)

    case Command.start_link(cmd, cd: cwd, stderr: :disable) do
      {:ok, process} -> read(process, reply_to)
      {:error, _} -> exit(:start_failed)
    end
  end

  defp watch(caller, worker, timeout) do
    Process.monitor(caller)
    Process.monitor(worker)

    receive do
      {:DOWN, _, :process, ^caller, _} -> Process.exit(worker, :shutdown)
      {:DOWN, _, :process, ^worker, _} -> :ok
    after
      timeout + 1_000 -> Process.exit(worker, {:shutdown, :timeout})
    end
  end

  defp read(process, reply_to) do
    <<length::32>> = exact(process, 4, "")
    true = length in 1..16_385

    case exact(process, length, "") do
      <<tag, bytes::binary>> when tag in [?E, ?O] ->
        send(reply_to, {self(), tag, bytes})

        receive do
          :continue ->
            with :ok <- Command.write(process, <<1>>), do: read(process, reply_to)
        end

      terminal ->
        # The final frame ends the acknowledgement protocol. Closing stdin
        # after EOF races ExCmd's exit notification on short-lived commands.
        with :ok <- Command.close_stdin(process),
             :eof <- Command.read(process),
             {:ok, 0} <- Command.await_exit(process) do
          send(reply_to, {self(), :done, terminal})
        end
    end
  end

  defp exact(_, 0, acc), do: acc

  defp exact(process, n, acc) do
    case Command.read(process, n) do
      {:ok, bytes} -> exact(process, n - byte_size(bytes), acc <> bytes)
      _ -> exit(:shutdown)
    end
  end

  defp collect(pid, ref, %{cancel: cancel} = state) do
    receive do
      {^pid, ?E, bytes} ->
        keep = min(byte_size(bytes), state.diagnostic_limit - byte_size(state.diagnostics))
        next(pid, ref, %{state | diagnostics: state.diagnostics <> binary_part(bytes, 0, keep)})

      {^pid, ?O, bytes} ->
        consume(bytes, pid, ref, state)

      {^pid, :done, terminal} ->
        finish(terminal, state)

      {:DOWN, ^ref, :process, _, {:shutdown, :timeout}} ->
        failure(state, :timeout)

      {:DOWN, ^ref, :process, _, :start_failed} ->
        Result.error(state.operation, :transport_lost, :before)

      {:DOWN, ^ref, :process, _, _} ->
        failure(state, :transport_lost)

      {:jj_cancel, ^cancel} when is_reference(cancel) ->
        failure(state, :cancelled)
    end
  end

  defp consume(bytes, pid, ref, state) do
    size = state.size + byte_size(bytes)

    cond do
      size > state.limit -> failure(state, :output_limit)
      is_nil(state.sink) -> next(pid, ref, %{state | size: size, output: [bytes | state.output]})
      state.sink.(bytes) == :cont -> next(pid, ref, %{state | size: size})
      true -> failure(state, :cancelled)
    end
  end

  defp next(pid, ref, state) do
    send(pid, :continue)
    collect(pid, ref, state)
  end

  defp finish(<<?X, 0>>, %{sink: nil} = state),
    do: {:ok, state.output |> Enum.reverse() |> IO.iodata_to_binary()}

  defp finish(<<?X, 0>>, state), do: {:ok, state.size}
  defp finish(<<?X, status>>, state), do: failure(state, :command_failed, status)
  defp finish(<<?T>>, state), do: failure(state, :timeout)
  defp finish(<<?F>>, state), do: failure(%{state | outcome: :unchanged}, :executable_missing)

  defp failure(state, category, status \\ nil) do
    Result.error(state.operation, category, :execute,
      exit_status: status,
      diagnostics: state.diagnostics,
      outcome: state.outcome,
      details: %{bytes_received: state.size}
    )
  end
end
