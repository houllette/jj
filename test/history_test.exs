defmodule JJ.HistoryTest do
  use ExUnit.Case, async: true
  alias JJ.{Bookmark, Change, Evolution, Git, Operation, Revision, Tree}
  alias JJ.TestFixture, as: F
  @moduletag :tmp_dir
  @main {:bookmark, "main"}

  test "a logical change retains its recorded versions and the operation log preserves earlier views",
       %{tmp_dir: dir} do
    r = F.repo(dir)

    {:ok, v1} =
      Change.create(r,
        parents: [:root],
        description: "v1",
        edits: [{:put, "x", "a"}],
        bookmark: "main"
      )

    {:ok, v2} = Change.rewrite(r, @main, description: "v2", edits: [{:put, "x", "b"}])
    {:ok, v3} = Change.describe(r, @main, "v3")
    assert {:ok, %{operations: [latest, prior], truncated?: true}} = Operation.log(r, limit: 2)
    assert latest.id == v3.after_operation
    assert latest.parents == [prior.id]
    assert prior.id == v2.after_operation
    assert latest.start_time <= latest.end_time
    assert {:ok, %{versions: versions, truncated?: false}} = Evolution.log(r, @main)
    assert Enum.map(versions, & &1.revision.description) == ["v3", "v2", "v1"]
    assert Enum.at(versions, 1).predecessors == [v1.commit_id]
    assert hd(versions).operation == v3.after_operation
    assert {:ok, %{truncated?: true}} = Evolution.log(r, @main, limit: 1)
    assert {:error, %{category: :invalid_options}} = Operation.log(r, limit: 0)
    assert {:ok, delta} = Operation.diff(r, v1.after_operation, v3.after_operation)
    assert {:ok, cli} = JJ.open(r.root, F.options(backend: :cli))
    assert {:ok, ^delta} = Operation.diff(cli, v1.after_operation, v3.after_operation)
    assert delta.changes[v1.change_id] == {[v1.commit_id], [v3.commit_id]}
    assert {before_ref, after_ref} = delta.bookmarks[{"main", nil}]
    assert before_ref.targets == [v1.commit_id]
    assert after_ref.targets == [v3.commit_id]
    assert {:ok, op} = Operation.undo(r, expected_operation: latest.id)
    assert op != prior.id
    assert {:ok, %{description: "v2"}} = Revision.details(r, @main)
    assert {:ok, _} = Operation.undo(r, expected_operation: op)
    assert {:ok, "a"} = Tree.read_file(r, @main, "x")
    assert {:ok, _} = Operation.restore(r, v3.after_operation)
    assert {:ok, "b"} = Tree.read_file(r, @main, "x")
    assert {:ok, %{description: "v3"}} = Revision.details(r, @main)

    assert {:error, %{category: :stale_operation}} =
             Operation.restore(r, v1.after_operation, expected_operation: op)

    foreign = F.repo(Path.join(dir, "other"))

    assert {:error, %{category: :stale_operation}} =
             Operation.restore(foreign, v3.after_operation)
  end

  test "selective inverse leaves unrelated bookmarks and exported Git refs intact", %{
    tmp_dir: dir
  } do
    f = F.imported(dir)
    assert {:ok, a} = Bookmark.set(f.repo, "one", {:commit, f.a1})
    assert {:ok, _} = Bookmark.set(f.repo, "two", {:commit, f.b1})
    assert {:ok, _} = Git.export_refs(f.repo)
    assert {:ok, _} = Operation.revert(f.repo, a.operation)
    assert {:error, %{category: :missing_revision}} = Revision.resolve(f.repo, {:bookmark, "one"})
    assert {:ok, _} = Revision.resolve(f.repo, {:bookmark, "two"})
    assert String.trim(F.git(f.git, ["rev-parse", "refs/heads/one"])) == f.a1.value
  end

  test "a fresh handle inspects divergent heads and reconciles only the reviewed set", %{
    tmp_dir: dir
  } do
    r = F.repo(dir)
    {:ok, base} = Operation.current(r)

    for name <- ["left", "right"] do
      F.jj(r, ["--at-operation=" <> base.value, "bookmark", "set", "-r", "@", name])
    end

    assert {:error, %{category: :divergent_operations}} = JJ.open(r.root)
    assert {:ok, handle} = JJ.open(r.root, on_divergence: :inspect)
    assert {:ok, [first, second] = heads} = Operation.heads(handle)

    assert {:ok, %{changes: changes, bookmarks: changed}} = Operation.diff(handle, first, second)
    assert changes == %{}
    assert map_size(changed) == 2

    for id <- heads do
      assert {:ok, view} = Operation.at(handle, id)
      assert {:ok, [_]} = Bookmark.list(view)
    end

    assert {:error, %{category: :stale_operation}} = Operation.reconcile(handle, [first, base])
    assert {:error, %{category: :unsupported_capability}} = Operation.reconcile(handle, [first])

    assert {:error, %{category: :not_repository}} =
             Operation.reconcile(%{handle | id: "stale"}, heads)

    assert {:ok, new} = Operation.reconcile(handle, [second, first])
    assert {:ok, [^new]} = Operation.heads(handle)
    assert {:ok, %{operations: [record | _]}} = Operation.log(handle)
    assert Enum.sort(record.parents) == heads
    assert {:ok, refs} = Bookmark.list(handle)
    assert Enum.map(refs, & &1.name) == ["left", "right"]
    assert {:error, %{category: :ambiguous_operation}} = Operation.undo(handle)
    assert {:error, %{category: :invalid_selector}} = Operation.heads(nil)
  end

  test "restored tracking state can import an export again", %{tmp_dir: dir} do
    for action <- [:undo, :restore, :revert] do
      r = F.repo(Path.join(dir, Atom.to_string(action)))
      {:ok, c} = Change.create(r, parents: [:root], bookmark: "main")
      {:ok, exported} = Git.export_refs(r)
      assert exported.refs_after["refs/heads/main"] == c.commit_id

      case action do
        :undo -> assert {:ok, _} = Operation.undo(r)
        :restore -> assert {:ok, _} = Operation.restore(r, c.after_operation)
        :revert -> assert {:ok, _} = Operation.revert(r, exported.after_operation)
      end

      assert {:ok, %{"refs/heads/main" => id}} = Git.refs(r)
      assert id == c.commit_id
      assert {:ok, %{unmatched: []}} = Git.import_refs(r)

      assert {:ok, _} =
               Git.export_selected(r,
                 bookmarks: %{"main" => c.commit_id},
                 expected_refs: %{"refs/heads/main" => c.commit_id}
               )
    end
  end
end
