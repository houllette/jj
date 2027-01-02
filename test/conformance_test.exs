defmodule JJ.ConformanceTest do
  use ExUnit.Case, async: true, parameterize: [%{backend: :native}, %{backend: :cli}]

  setup {JJ.TestFixture, :use_backend}

  alias JJ.{Bookmark, Conflict, Diff, Git, Operation, Revision, Revset}
  alias JJ.TestFixture, as: F

  @moduletag :tmp_dir

  test "only B1 moves to A2, and a fresh Git clone sees the expected parent, tree and bytes", %{
    tmp_dir: dir
  } do
    %{repo: repo, b1: b1, a2: a2, a1: a1, s: sibling} = f = F.imported(dir)
    assert f.import.conflicts == []
    assert f.import.unmatched == []
    assert f.import.changes[{"source", nil}] |> elem(1) |> Map.fetch!(:targets) == [b1]
    assert {:ok, start} = Operation.current(repo)
    assert {:ok, old} = Operation.at(repo, start)
    assert {:ok, source} = Revision.resolve(old, {:bookmark, "source"})
    assert source.commit_id == b1
    assert source.parent_ids == [a1]
    assert source.change_id == f.import.identities[b1]

    assert {:ok, rewrite} =
             JJ.rebase(repo, {:exact, [{:commit, b1}]},
               onto: {:commit, a2},
               expected_operation: start
             )

    assert rewrite.complete?
    refute rewrite.conflicted?
    assert rewrite.before_operation == start
    refute rewrite.after_operation == start
    assert [new] = rewrite.results
    assert new.change_id == source.change_id
    assert new.parent_ids == [a2]
    refute new.commit_id == b1
    assert rewrite.mapping == %{b1 => new.commit_id}
    assert rewrite.affected_descendants == []
    assert {:ok, frozen} = Operation.at(repo, rewrite.after_operation)
    assert {:ok, ^source} = Revision.resolve(old, {:commit, b1})
    assert {:ok, ^source} = Revision.resolve(old, {:bookmark, "source"})
    assert {:error, %{category: :missing_revision}} = Revision.resolve(frozen, {:commit, b1})
    assert {:ok, %{commit_id: ^sibling}} = Revision.resolve(frozen, {:bookmark, "sibling"})
    assert {:ok, ^new} = Revision.resolve(frozen, {:change, source.change_id})
    assert {:ok, []} = Conflict.list(frozen, {:commit, new.commit_id})
    assert {:ok, diff} = Diff.between(frozen, {:commit, a2}, {:commit, new.commit_id})
    assert diff.operation == rewrite.after_operation
    assert diff.patch =~ "+print(f())"
    refute diff.patch =~ "library.txt"

    assert {:ok, bookmark} = Bookmark.set(repo, "reviewed", {:commit, new.commit_id})
    assert bookmark.targets == [new.commit_id]

    expected = %{
      "source" => new.commit_id,
      "reviewed" => new.commit_id,
      "sibling" => sibling,
      "destination" => a2
    }

    assert {:ok, exported} =
             Git.export_refs(repo,
               expected_refs: expected,
               expected_operation: bookmark.operation
             )

    assert exported.changes == %{
             "refs/heads/source" => {b1, new.commit_id},
             "refs/heads/reviewed" => {nil, new.commit_id}
           }

    assert {:ok, %{changes: unchanged}} = Git.export_refs(repo)
    assert unchanged == %{}
    assert F.git(f.git, ["rev-parse", "refs/heads/sibling"]) == sibling.value <> "\n"

    assert F.git(f.git, ["rev-list", "-n1", "--parents", "refs/heads/reviewed"]) ==
             "#{new.commit_id.value} #{a2.value}\n"

    clone = Path.join(dir, "ordinary")
    F.run!("git", ["clone", "-q", "--no-local", "-b", "reviewed", f.git, clone])
    assert F.run!("git", ["rev-parse", "HEAD"], cd: clone) == new.commit_id.value <> "\n"
    assert F.run!("git", ["rev-parse", "HEAD^"], cd: clone) == a2.value <> "\n"

    assert F.run!("git", ["rev-parse", "HEAD^{tree}"], cd: clone) ==
             F.git(f.git, ["rev-parse", new.commit_id.value <> "^{tree}"])

    assert Enum.sort(File.ls!(clone) -- [".git"]) == Enum.sort(Map.keys(f.expected))
    for {file, content} <- f.expected, do: assert(File.read!(Path.join(clone, file)) == content)
    assert {:ok, ^source} = Revision.resolve(old, {:commit, b1})
  end

  test "a recorded file conflict is a successful rewrite and prevents Git export", %{tmp_dir: dir} do
    f = F.imported(dir, :conflict)

    assert {:ok, result} =
             JJ.rebase(f.repo, {:exact, [{:bookmark, "source"}]},
               onto: {:bookmark, "destination"}
             )

    assert result.complete?
    assert result.conflicted?
    assert [new] = result.results
    assert new.parent_ids == [f.a2]
    assert [%Conflict{kind: :file, path: "caller.txt"} = conflict] = result.conflicts
    assert conflict.revision == new.commit_id
    assert {:ok, [^conflict]} = Conflict.list(f.repo, {:commit, new.commit_id})

    assert {:error,
            %{
              category: :export_incomplete,
              outcome: :unchanged,
              details: %{reason: :conflicted_ancestry}
            }} = Git.export_refs(f.repo)

    assert F.git(f.git, ["rev-parse", "refs/heads/source"]) == f.b1.value <> "\n"
    assert {:ok, %{revisions: [^new]}} = Revset.query(f.repo, {:expression, "conflicts()"})
  end
end
