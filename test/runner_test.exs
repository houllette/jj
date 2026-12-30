defmodule JJ.RunnerTest do
  use ExUnit.Case, async: true

  alias JJ.Internal.Runner
  alias JJ.Repository

  import ExUnit.CaptureLog

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    %{repo: %Repository{root: dir, timeout: 3_000, max_diagnostics: 16}}
  end

  test "argv is literal, stdin is closed and the child receives only the allowlist", %{repo: repo} do
    arg = "x; echo oops\n$(touch never) -é"
    assert {:ok, ^arg} = Runner.run(repo, "/usr/bin/printf", ["%s", arg], :echo)
    refute File.exists?(Path.join(repo.root, "never"))
    assert {:ok, ""} = Runner.run(repo, "/bin/cat", [], :read)
    assert {:ok, env} = Runner.run(repo, "/usr/bin/env", [], :env)
    assert env =~ "GIT_ALLOW_PROTOCOL=disabled\n"
    assert env =~ "JJ_CONFIG=/dev/null\n"
    assert env =~ "JJ_EMAIL=jj@localhost\n"
    refute env =~ "SSH_AUTH_SOCK="
    refute env =~ "USER=#{System.get_env("USER")}\n"
  end

  test "stderr is drained independently and retained only up to the diagnostic bound", %{
    repo: repo
  } do
    args = ["-c", "printf '%090000d' 0 >&2; printf content; exit 42"]
    assert {:error, failure} = Runner.run(repo, "/bin/sh", args, :query)
    assert failure.category == :command_failed
    assert failure.exit_status == 42
    assert failure.diagnostics == String.duplicate("0", 16)
    assert failure.details.bytes_received == 7
    refute inspect(failure) =~ failure.diagnostics
    refute inspect(failure) =~ "content"

    assert {:ok, "out"} =
             Runner.run(repo, "/bin/sh", ["-c", "printf private >&2; printf out"], :query)
  end

  test "launch errors, helper loss and nonzero exits preserve certainty", %{repo: repo} do
    assert {:error, %{category: :executable_missing, outcome: :unchanged}} =
             Runner.run(repo, "/missing/binary", [], :write, write: true)

    assert {:error, %{category: :command_failed, exit_status: 127, outcome: :unknown}} =
             Runner.run(repo, "/bin/sh", ["-c", "exit 127"], :write, write: true)

    assert {:error, %{category: :transport_lost, phase: :before}} =
             Runner.run(%{repo | root: "/missing/directory"}, "/bin/echo", [], :read)

    logs =
      capture_log(fn ->
        assert {:error, %{category: :transport_lost, outcome: :unknown}} =
                 Runner.run(repo, "/bin/sh", ["-c", "kill -KILL $PPID"], :write, write: true)
      end)

    refute logs =~ "kill -KILL"
    refute logs =~ repo.root

    assert {:error, %{category: :command_failed, exit_status: 2, outcome: :unknown}} =
             Runner.run(repo, "/bin/sh", ["-c", "exit 2"], :write, write: true)
  end

  test "parallel short-lived commands deliver their final output before exiting", %{repo: repo} do
    results =
      Task.async_stream(
        1..48,
        fn index ->
          value = Integer.to_string(index)
          assert {:ok, ^value} = Runner.run(repo, "/usr/bin/printf", ["%s", value], :echo)
          index
        end,
        max_concurrency: 4,
        timeout: 10_000
      )

    assert Enum.to_list(results) == Enum.map(1..48, &{:ok, &1})
  end

  test "normal output is bounded and interrupted streams never succeed", %{repo: repo} do
    assert {:error, %{category: :output_limit}} =
             Runner.run(repo, "/bin/echo", ["abcd"], :query, limit: 4)

    assert {:ok, "abcd\n"} = Runner.run(repo, "/bin/echo", ["abcd"], :query, limit: 5)

    sink = fn bytes ->
      send(self(), {:received, bytes})
      :cont
    end

    assert {:error, %{category: :command_failed, details: %{bytes_received: 3}}} =
             Runner.run(repo, "/bin/sh", ["-c", "printf abc; exit 23"], :diff, sink: sink)

    assert_received {:received, "abc"}

    assert_raise RuntimeError, "consumer stopped", fn ->
      Runner.run(repo, "/bin/echo", ["x"], :diff, sink: fn _ -> raise "consumer stopped" end)
    end
  end

  test "timeout kills the process group even when the child ignores TERM", %{repo: repo} do
    assert {:error, %{category: :timeout, outcome: :unknown}} =
             Runner.run(%{repo | timeout: 350}, "/bin/sh", tree(), :write, write: true)

    assert_tree_stopped(repo)
  end

  test "a stalled stream consumer cannot turn an expired command into success", %{repo: repo} do
    sink = fn _ ->
      receive do
      after
        1_500 -> :cont
      end
    end

    assert {:error, %{category: :timeout}} =
             Runner.run(%{repo | timeout: 250}, "/bin/echo", ["one"], :diff, sink: sink)
  end

  test "cancellation removes queued output and leaves unrelated caller messages intact", %{
    repo: repo
  } do
    token = make_ref()
    script = "touch ready; until [ -f go ]; do sleep 0.02; done; printf private"

    task =
      Task.async(fn ->
        run =
          Runner.run(%{repo | cancel: token, timeout: 10_000}, "/bin/sh", ["-c", script], :read)

        {run, Process.info(self(), :messages)}
      end)

    eventually(fn -> File.regular?(Path.join(repo.root, "ready")) end)
    :erlang.suspend_process(task.pid)

    try do
      send(task.pid, :keep)
      send(task.pid, {:jj_cancel, token})
      File.touch!(Path.join(repo.root, "go"))

      eventually(fn ->
        {:messages, messages} = Process.info(task.pid, :messages)
        Enum.any?(messages, &match?({_, ?O, "private"}, &1))
      end)
    after
      :erlang.resume_process(task.pid)
    end

    assert {{:error, %{category: :cancelled}}, {:messages, [:keep]}} = Task.await(task)
  end

  test "explicit cancellation terminates hung children", %{repo: repo} do
    token = make_ref()
    task = Task.async(fn -> Runner.run(%{repo | cancel: token}, "/bin/sh", tree(), :read) end)
    wait_for_tree(repo)
    send(task.pid, {:jj_cancel, token})
    assert {:error, %{category: :cancelled}} = Task.await(task)
    assert_tree_stopped(repo)
  end

  test "caller death ends the child group while ExCmd is blocked in a read", %{repo: repo} do
    {pid, ref} = spawn_monitor(fn -> Runner.run(repo, "/bin/sh", tree(), :read) end)
    wait_for_tree(repo)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    assert_tree_stopped(repo)
  end

  defp tree do
    [
      "-c",
      "trap '' TERM; /bin/sleep 30 & printf '%s %s' $$ $! > starting; mv starting pids; wait"
    ]
  end

  defp wait_for_tree(repo) do
    eventually(fn -> File.regular?(Path.join(repo.root, "pids")) end)
  end

  defp assert_tree_stopped(repo) do
    [parent, child] = repo.root |> Path.join("pids") |> File.read!() |> String.split()

    for pid <- [parent, child] do
      eventually(fn ->
        {_, code} = System.cmd("/bin/kill", ["-0", pid], stderr_to_stdout: true)
        code != 0
      end)
    end
  end

  defp eventually(test, attempts \\ 150)
  defp eventually(test, 0), do: assert(test.())

  defp eventually(test, attempts) do
    unless test.() do
      receive do
      after
        15 -> eventually(test, attempts - 1)
      end
    end
  end
end
