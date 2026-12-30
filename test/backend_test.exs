Code.require_file("support/backend_helper.exs", __DIR__)

defmodule JJ.BackendTest do
  use ExUnit.Case, async: true

  alias JJ.{Diff, Git, Operation, Revision, Revset, TestBackend}

  test "the public workflow uses typed backend data without executables or a filesystem" do
    {:ok, repo} = TestBackend.open("memory", [])
    assert {:ok, imported} = Git.import_refs(repo)
    assert {:ok, old} = Operation.at(repo, imported.after_operation)

    assert {:ok, %{revisions: [source, dest], truncated?: true}} =
             Revset.query(old, :all, limit: 2)

    assert {:ok, rewrite} =
             JJ.rebase(repo, {:exact, [{:change, source.change_id}]},
               onto: {:commit, dest.commit_id},
               expected_operation: old.operation
             )

    assert rewrite.complete?
    refute rewrite.conflicted?
    assert [moved] = rewrite.results
    assert rewrite.mapping == %{source.commit_id => moved.commit_id}
    assert moved.parent_ids == [dest.commit_id]
    assert {:ok, ^source} = Revision.resolve(old, {:change, source.change_id})
    assert {:ok, ^moved} = Revision.resolve(repo, {:change, source.change_id})

    assert {:ok, %{patch: "patch"}} =
             Diff.between(repo, {:commit, dest.commit_id}, {:commit, moved.commit_id})

    assert {:ok, %{changes: %{}}} =
             Git.export_refs(repo,
               expected_operation: rewrite.after_operation,
               expected_refs: %{}
             )

    assert {:error, %{category: :stale_operation}} =
             Git.import_refs(repo, expected_operation: old.operation)
  end
end
