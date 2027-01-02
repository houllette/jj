defmodule JJ.NativeQueueTest do
  # This test deliberately occupies all native workers.
  use ExUnit.Case, async: false

  alias JJ.Internal.Native
  alias JJ.Operation
  alias JJ.TestFixture, as: F

  @tag :tmp_dir
  test "waiting requests can expire or cancel without waiting for a free worker", %{tmp_dir: dir} do
    f = F.imported(dir)
    assert {:ok, op} = Operation.current(f.repo)
    assert {:ok, view} = Operation.at(f.repo, op)
    owner = self()

    sink = fn _ ->
      send(owner, :ready)

      receive do
        :release -> :cont
      end
    end

    streams =
      for _ <- 1..16 do
        Task.async(fn -> Native.diff(view, f.a1, f.b1, sink: sink) end)
      end

    try do
      for _ <- streams, do: assert_receive(:ready, 5_000)
      token = make_ref()
      queued = Task.async(fn -> Operation.current(%{f.repo | cancel: token}) end)
      expired = Task.async(fn -> Operation.current(%{f.repo | timeout: 50}) end)

      assert nil == Task.yield(queued, 100)
      send(queued.pid, {:jj_cancel, token})

      assert {:ok, {:error, %{category: :cancelled, outcome: :unchanged}}} =
               Task.yield(queued, 2_000)

      assert {:ok, {:error, %{category: :timeout, outcome: :unchanged}}} =
               Task.yield(expired, 2_000)
    after
      for stream <- streams, do: send(stream.pid, :release)
    end

    for result <- Task.await_many(streams) do
      assert {:ok, bytes} = result
      assert bytes > 0
    end

    assert {:ok, ^op} = Operation.current(f.repo)
  end
end
