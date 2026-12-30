Code.require_file("../examples/history.exs", __DIR__)
Code.require_file("../examples/rewrite.exs", __DIR__)

defmodule JJ.ExamplesTest do
  use ExUnit.Case, async: true

  alias JJ.Examples.{History, Rewrite}
  alias JJ.TestFixture, as: F

  @moduletag :tmp_dir

  test "the documented read and clean replay examples run on imported Git work", %{tmp_dir: dir} do
    f = F.imported(dir)
    assert {:ok, history} = History.inspect_tip(f.repo.root, "source", F.options())
    assert history.revision.commit_id == f.b1
    assert history.conflicts == []
    assert {:ok, view, result} = Rewrite.replay(f.repo, f.b1, f.a2)
    assert result.before_operation == history.operation
    assert result.after_operation == view.operation
    assert result.complete?
  end

  test "the replay example distinguishes a recorded conflict", %{tmp_dir: dir} do
    f = F.imported(dir, :conflict)
    assert {:conflicted, _, result} = Rewrite.replay(f.repo, f.b1, f.a2)
    assert result.conflicted?
  end
end
