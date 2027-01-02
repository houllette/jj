defmodule JJ.WorkspaceTest do
  use ExUnit.Case, async: true
  alias JJ.{Bookmark, Change, Operation, Tree, Workspace}
  alias JJ.TestFixture, as: F
  @moduletag :tmp_dir
  @main {:bookmark, "main"}

  setup %{tmp_dir: dir} do
    repo = F.repo(dir)

    {:ok, base} =
      Change.create(repo, parents: [:root], bookmark: "main", edits: [{:put, "a", "hello\n"}])

    %{repo: repo, base: base}
  end

  test "status is observational, snapshots record bytes, checkout protects unsaved changes", %{
    repo: r,
    base: base
  } do
    assert {:ok, checked} = Workspace.checkout(r, @main, expected_operation: base.after_operation)
    assert checked.commit_id != base.commit_id
    file = Path.join(r.root, "a")
    assert File.read!(file) == "hello\n"
    File.write!(file, "changed\n")
    File.write!(Path.join(r.root, "b"), "new")
    {:ok, head} = Operation.current(r)
    assert {:ok, %{changed: ["a", "b"], stale?: false}} = Workspace.status(r)
    assert {:ok, ^head} = Operation.current(r)

    assert {:error, %{category: :dirty_workspace, outcome: :unchanged}} =
             Workspace.checkout(r, @main)

    assert {:error, %{category: :dirty_workspace}} = Workspace.refresh(r)
    assert File.read!(file) == "changed\n"
    assert {:ok, snap} = Workspace.snapshot(r, max_new_file_size: 1)
    assert snap.untracked == ["b"]
    assert {:ok, "changed\n"} = Tree.read_file(r, {:commit, snap.commit_id}, "a")
    assert {:ok, %{changed: ["b"]}} = Workspace.snapshot(r)
    assert {:ok, %{changed: []}} = Workspace.status(r)
    assert {:ok, idle} = Workspace.snapshot(r)
    assert idle.before_operation == idle.after_operation
    assert {:ok, edited} = Workspace.checkout(r, @main, edit: true)
    assert edited.commit_id == base.commit_id
    assert {:ok, _} = Change.rewrite(r, @main, edits: [{:put, "a", "fresh\n"}])
    assert {:ok, %{stale?: true}} = Workspace.status(r)
    assert {:error, %{category: :stale_workspace}} = Workspace.snapshot(r)
    assert {:ok, %{stale?: false}} = Workspace.refresh(r)
    assert File.read!(file) == "fresh\n"
  end

  test "named workspaces use a common head and independent checkout locks", %{
    repo: r,
    tmp_dir: dir
  } do
    path = Path.join(dir, "review")
    {:ok, op} = Operation.current(r)
    {:ok, old} = Operation.at(r, op)
    assert {:ok, child} = Workspace.add(r, path, name: "review", revision: @main)
    assert {:ok, ^child} = JJ.open(path, F.options())
    alias_path = Path.join(dir, "alias")
    File.ln_s!(path, alias_path)

    for {repo, inside} <- [{child, r.root}, {r, path}, {r, alias_path}] do
      nested = Path.join(inside, "nested")

      assert {:error, %{category: :unsafe_destination, outcome: :unchanged}} =
               Workspace.add(repo, nested, name: "nested", revision: @main)

      refute File.exists?(nested)
    end

    assert F.jj(child, ["workspace", "list"]) =~ "review"
    assert File.read!(Path.join(child.root, "a")) == "hello\n"
    refute File.exists?(Path.join(r.root, "a"))
    assert {:ok, %{"review" => id, "default" => _} = all} = Workspace.list(child)
    assert {:ok, ^all} = Workspace.list(r)
    assert {:ok, initial} = Workspace.list(old)
    refute Map.has_key?(initial, "review")
    assert {:error, %{category: :unsupported_capability}} = Workspace.status(old)
    assert {:error, %{category: :stale_operation}} = Operation.at(child, op)
    {:ok, primary} = Operation.current(r)
    assert {:ok, _} = Bookmark.set(child, "checkout", {:commit, id})

    assert {:error, %{category: :stale_operation}} =
             Workspace.snapshot(r, expected_operation: primary)

    File.write!(Path.join(child.root, "a"), "independent\n")
    assert {:ok, %{name: "review"}} = Workspace.snapshot(child)
    assert {:ok, "independent\n"} = Tree.read_file(r, {:bookmark, "checkout"}, "a")
    assert {:ok, cli} = JJ.open(path, F.options(backend: :cli))
    assert {:ok, _} = Operation.current(cli)
    assert {:error, %{category: :unsupported_capability}} = Workspace.status(cli)
    assert {:error, %{category: :unsupported_capability}} = Workspace.snapshot(cli)
    assert {:error, %{category: :missing_workspace}} = Workspace.forget(r, "default")
    assert {:ok, _} = Workspace.forget(r, "review")
    assert File.read!(Path.join(child.root, "a")) == "independent\n"
    assert {:error, %{category: :missing_workspace}} = Workspace.status(child)
  end

  test "destination checks reject existing and nested paths", %{repo: r, tmp_dir: dir} do
    assert {:error, %{category: :unsafe_destination}} =
             Workspace.add(r, dir, name: "copy", revision: @main)

    assert {:error, %{category: :unsafe_destination}} =
             Workspace.add(r, Path.join(r.root, "bad"), name: "copy", revision: @main)

    assert {:error, %{category: :unsafe_destination}} =
             Workspace.add(r, Path.join(dir, "missing/review"), name: "copy", revision: @main)

    assert {:error, %{category: :invalid_options}} = Workspace.add(r, dir, revision: @main)

    assert {:error, %{category: :invalid_options}} =
             Workspace.add(r, dir, name: "../unsafe", revision: @main)

    assert {:error, %{category: :invalid_options}} = Workspace.forget(r, "")
  end

  test "snapshots preserve protected revisions and refresh refuses stale dirty files", %{
    repo: r,
    base: base
  } do
    assert {:ok, _} = Workspace.checkout(r, @main, edit: true)
    {:ok, protected} = JJ.open(r.root, immutable_heads: "main")
    disk = Path.join(r.root, "a")
    File.write!(disk, "snapshot\n")
    assert {:ok, saved} = Workspace.snapshot(protected)
    refute saved.commit_id == base.commit_id
    assert {:ok, "hello\n"} = Tree.read_file(protected, @main, "a")
    assert {:ok, "snapshot\n"} = Tree.read_file(protected, {:commit, saved.commit_id}, "a")

    {:ok, change} =
      Change.rewrite(protected, {:commit, saved.commit_id}, edits: [{:put, "a", "in store\n"}])

    File.write!(disk, "my edits\n")
    assert {:ok, %{stale?: true, changed: ["a"]}} = Workspace.status(protected)

    assert {:error, %{category: :dirty_workspace, outcome: :unchanged}} =
             Workspace.refresh(protected)

    assert File.read!(disk) == "my edits\n"
    assert {:ok, change.after_operation} == Operation.current(protected)
  end
end
