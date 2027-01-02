defmodule JJ.NativeWriterTest do
  use ExUnit.Case, async: true

  alias JJ.{Bookmark, Operation, Revision}
  alias JJ.Internal.Native
  alias JJ.TestFixture, as: F

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    f = F.imported(dir)
    {:ok, op} = Operation.current(f.repo)
    {:ok, view} = Operation.at(f.repo, op)
    %{f: f, view: view, op: op}
  end

  test "a deadline can interrupt a writer waiting for the operation lock", %{
    f: f,
    view: view,
    op: op
  } do
    lock = hold_lock(f.repo)
    short = %{view | repository: %{f.repo | timeout: 150}}

    assert {:error, %{category: :timeout, before_operation: ^op, outcome: :unchanged}} =
             Native.mutate(short, {:bookmark_set, "expired", f.a2})

    release(lock)
    assert {:ok, ^op} = Operation.current(f.repo)

    assert {:error, %{category: :missing_revision}} =
             Revision.resolve(f.repo, {:bookmark, "expired"})
  end

  test "cancellation after transaction creation prevents publication", %{f: f, op: op} do
    lock = hold_lock(f.repo)
    token = make_ref()
    caller = writer(f, token)
    send(caller.pid, {:jj_cancel, token})

    assert {:error, %{category: :cancelled, before_operation: ^op, outcome: :unchanged}} =
             Task.await(caller)

    release(lock)
    assert {:ok, ^op} = Operation.current(f.repo)
    assert {:ok, _} = Bookmark.set(f.repo, "allowed", {:commit, f.b1}, expected_operation: op)

    assert {:error, %{category: :missing_revision}} =
             Revision.resolve(f.repo, {:bookmark, "waiting"})
  end

  test "a dead owner cannot publish its pending operation", %{f: f, op: op} do
    lock = hold_lock(f.repo)
    caller = writer(f, nil)
    assert Task.shutdown(caller, :brutal_kill) == nil
    release(lock)

    # A new write at the original head must still be possible. Both writers
    # use the same on-disk lock, so a late publication cannot go unnoticed.
    assert {:ok, %{operation: next}} =
             Bookmark.set(f.repo, "after", {:commit, f.b1}, expected_operation: op)

    assert {:ok, ^next} = Operation.current(f.repo)
    assert {:ok, %{parents: [^op]}} = Native.operation(f.repo, next)

    assert {:error, %{category: :missing_revision}} =
             Revision.resolve(f.repo, {:bookmark, "waiting"})
  end

  test "two prepared transactions cannot both advance the same parent", %{
    f: f,
    view: view,
    op: op
  } do
    lock = hold_lock(f.repo)
    operations = operation_files(f.repo)
    initial = length(File.ls!(operations))

    tasks =
      for name <- ["left", "right"] do
        Task.async(fn -> Native.mutate(view, {:bookmark_set, name, f.b1}) end)
      end

    wait_for_drafts(operations, initial + 2)
    release(lock)
    results = Task.await_many(tasks)
    assert [ok: next] = Enum.filter(results, &match?({:ok, _}, &1))

    assert [
             error: %{
               category: :stale_operation,
               before_operation: ^op,
               after_operation: ^next,
               outcome: :unchanged
             }
           ] =
             Enum.filter(results, &match?({:error, _}, &1))

    assert {:ok, ^next} = Operation.current(f.repo)
  end

  defp writer(f, token) do
    operations = operation_files(f.repo)
    initial = length(File.ls!(operations))

    task =
      Task.async(fn ->
        Bookmark.set(%{f.repo | cancel: token}, "waiting", {:commit, f.a2})
      end)

    wait_for_drafts(operations, initial + 1)
    task
  end

  defp operation_files(repo), do: Path.join(repo.root, ".jj/repo/op_store/operations")

  defp wait_for_drafts(dir, count) do
    assert Enum.any?(1..500, fn _ ->
             Process.sleep(10)
             length(File.ls!(dir)) >= count
           end)
  end

  # Hold jj's actual flock in a separate process. Waiting for a new
  # operation file puts the worker between tx.write and the head update.
  defp hold_lock(repo) do
    program = ~S"""
    open(my $lock, ">>", $ARGV[0]) or die $!;
    flock($lock, 2) or die $!;
    syswrite(STDOUT, "locked");
    sysread(STDIN, my $release, 1);
    """

    path = Path.join(repo.root, ".jj/repo/op_heads/heads/lock")

    port =
      Port.open({:spawn_executable, System.find_executable("perl")}, [
        :binary,
        :exit_status,
        args: ["-e", program, path]
      ])

    assert_receive {^port, {:data, "locked"}}, 5_000
    port
  end

  defp release(port) do
    Port.command(port, "x")
    assert_receive {^port, {:exit_status, 0}}, 5_000
  end

  test "a single tip rebase only needs the affected graph and the destination", %{f: f} do
    steps =
      for n <- 0..63 do
        parent = if n == 0, do: :root, else: {:step, n - 1}
        {:create, parents: [parent], description: "Unrelated history #{n}"}
      end

    assert {:ok, batch} = JJ.Transaction.apply(f.repo, steps)
    last = List.last(batch.changes).commit_id
    r = %{f.repo | max_records: 6}
    assert {:ok, %{truncated?: true}} = JJ.Revset.query(r, :all)

    assert {:ok, %{complete?: true, results: [tip]}} =
             JJ.rebase(r, {:exact, [{:commit, f.b1}]},
               onto: {:commit, f.s},
               expected_operation: batch.after_operation
             )

    assert tip.parent_ids == [f.s]
    assert {:ok, delta} = Operation.diff(r, batch.after_operation, tip.operation)
    assert delta.changes == %{tip.change_id => {[f.b1], [tip.commit_id]}}
    assert {:ok, _} = Revision.resolve(r, {:commit, last})
  end
end
