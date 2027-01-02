defmodule JJ.TransformTest do
  use ExUnit.Case, async: true
  alias JJ.{Change, Fileset, Operation, Revision, Rewrite, Tree}
  alias JJ.TestFixture, as: F
  @moduletag :tmp_dir
  @main {:bookmark, "main"}

  test "split, squash and abandon retain the intended bytes and update children", %{tmp_dir: dir} do
    r = F.repo(dir)
    {:ok, a} = Change.create(r, parents: [:root], edits: [{:put, "base", "base\n"}])

    {:ok, b} =
      Change.create(r,
        parents: [{:commit, a.commit_id}],
        edits: [{:put, "a", "A"}, {:put, "b", "B"}],
        bookmark: "main"
      )

    {:ok, c} = Change.create(r, parents: [@main], edits: [{:put, "c", "C"}], bookmark: "tip")
    {:ok, old} = Operation.at(r, c.after_operation)
    assert {:error, %{category: :empty_selection}} = Rewrite.split(r, @main, fileset: :all)

    assert {:ok, split} =
             Rewrite.split(r, @main,
               fileset: Fileset.path("a"),
               first_description: "one",
               second_description: "two",
               expected_operation: c.after_operation
             )

    [one, two] = split.changes
    assert split.mapping[b.commit_id] == [one.commit_id, two.commit_id]
    assert [tip] = split.mapping[c.commit_id]
    assert {:ok, %{commit_id: ^tip}} = Revision.resolve(r, {:bookmark, "tip"})
    assert two.parent_ids == [one.commit_id]
    assert two.change_id == b.change_id
    assert {:ok, "A"} = Tree.read_file(r, {:commit, one.commit_id}, "a")
    assert {:error, %{category: :missing_path}} = Tree.entry(r, {:commit, one.commit_id}, "b")
    assert {:ok, "B"} = Tree.read_file(r, @main, "b")
    assert {:ok, squashed} = Rewrite.squash(r, @main)
    assert [joined] = squashed.changes
    assert squashed.mapping[one.commit_id] == [joined.commit_id]
    assert squashed.mapping[two.commit_id] == [joined.commit_id]
    assert joined.change_id == one.change_id
    assert {:ok, d} = Revision.details(r, @main)
    assert d.description == "one\n\ntwo"
    assert d.commit_id == joined.commit_id
    assert {:ok, %{tree_ids: trees}} = Revision.details(old, @main)
    assert d.tree_ids == trees
    assert {:ok, gone} = Rewrite.abandon(r, @main)
    assert gone.mapping[joined.commit_id] == []
    assert {:ok, "C"} = Tree.read_file(r, {:bookmark, "tip"}, "c")
    assert {:error, %{category: :missing_path}} = Tree.read_file(r, {:bookmark, "tip"}, "a")
    assert {:ok, "A"} = Tree.read_file(old, @main, "a")

    assert {:error, %{category: :stale_operation}} =
             Rewrite.abandon(r, {:bookmark, "tip"}, expected_operation: b.after_operation)
  end

  test "duplicate supports new parents and a merge retains both", %{tmp_dir: dir} do
    f = F.imported(dir)

    assert {:ok, %{changes: [copy]}} =
             Rewrite.duplicate(f.repo, {:commit, f.b1},
               onto: {:bookmark, "destination"},
               description: "copy"
             )

    assert copy.parent_ids == [f.a2]
    refute copy.change_id == f.import.identities[f.b1]

    assert {:ok, "entry\nprint(f())\n"} =
             Tree.read_file(f.repo, {:commit, copy.commit_id}, "caller.txt")

    assert {:ok, %{changes: [same_base]}} = Rewrite.duplicate(f.repo, {:commit, f.b1})
    assert same_base.parent_ids == [f.a1]

    assert {:ok, m} =
             Rewrite.merge(f.repo, [{:commit, copy.commit_id}, {:commit, f.s}], bookmark: "main")

    assert m.parent_ids == [copy.commit_id, f.s]
    refute m.conflicted?
    assert {:ok, "independent\n"} = Tree.read_file(f.repo, @main, "sibling")
    assert {:error, %{category: :invalid_options}} = Rewrite.merge(f.repo, [@main])
    assert {:error, %{category: :invalid_selector}} = Rewrite.squash(f.repo, @main)

    assert {:error, %{category: :invalid_selector}} =
             Rewrite.squash(f.repo, {:commit, f.a1}, into: {:commit, f.s})

    assert {:ok, _} =
             Rewrite.squash(f.repo, {:commit, f.b1},
               into: {:commit, f.a1},
               description: "combined"
             )
  end

  test "absorb uses line ancestry, returns skipped items and respects protection", %{tmp_dir: dir} do
    r = F.repo(dir)

    {:ok, a} =
      Change.create(r,
        parents: [:root],
        edits: [{:put, "a", "one\ntwo\n"}, {:symlink, "link", "old"}],
        bookmark: "base"
      )

    {:ok, b} =
      Change.create(r,
        parents: [{:commit, a.commit_id}],
        edits: [{:put, "a", "one\nnew\n"}, {:symlink, "link", "a"}],
        bookmark: "main"
      )

    assert {:error, %{category: :missing_revision}} =
             Rewrite.absorb(r, @main, into: [{:bookmark, "missing"}])

    assert {:ok, tx} = Rewrite.absorb(r, @main, into: [{:commit, a.commit_id}])
    assert [{"link", _}] = tx.skipped
    assert [new] = tx.mapping[a.commit_id]
    assert {:ok, "one\nnew\n"} = Tree.read_file(r, {:commit, new}, "a")
    assert {:ok, "a"} = Tree.read_file(r, @main, "link")
    assert tx.mapping[b.commit_id] != []
    assert {:ok, noop} = Rewrite.absorb(r, @main, fileset: :none)
    assert noop.before_operation == noop.after_operation
    assert {:ok, protected} = JJ.open(r.root, immutable_heads: "base")

    assert {:error, %{category: :immutable_revision}} =
             Rewrite.abandon(protected, {:bookmark, "base"})

    assert {:error, %{category: :immutable_revision}} =
             Change.describe(protected, {:bookmark, "base"}, "no")
  end
end
