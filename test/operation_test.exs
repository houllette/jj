defmodule JJ.OperationTest do
  use ExUnit.Case, async: true, parameterize: [%{backend: :native}, %{backend: :cli}]

  setup {JJ.TestFixture, :use_backend}

  alias JJ.{Bookmark, ChangeId, CommitId, Git, Operation, OperationId, Revision, Revset}
  alias JJ.TestFixture, as: F

  @moduletag :tmp_dir

  doctest ChangeId
  doctest CommitId

  test "the primary root, store, executable and initial operation are checked", %{tmp_dir: dir} do
    repo = F.repo(dir)
    assert repo.backing == :internal
    assert repo.version == "0.48.0"
    assert repo.git_version == if(repo.backend == JJ.Internal.CLI, do: "2.56.1", else: nil)
    assert JJ.capabilities(repo).pinned_reads
    refute JJ.capabilities(repo).detached
    refute inspect(repo) =~ repo.root
    refute inspect(repo) =~ "fixture@example.invalid"

    link = Path.join(dir, "symlink")
    File.ln_s!(repo.root, link)
    assert {:ok, ^repo} = JJ.open(link, F.options())
    assert {:ok, op} = Operation.current(repo)
    refute inspect(op) =~ "repository_id"
    assert {:ok, ^op} = OperationId.parse(repo, op.value)
    assert byte_size(op.value) == 128
    assert {:ok, view} = Operation.at(repo, op)
    assert {:ok, %{operation: ^op, revisions: [root]}} = Revset.query(view, :root)
    assert root.parent_ids == []
    assert root.commit_id.value == String.duplicate("0", 40)
    assert {:ok, ^root} = Revision.resolve(view, {:change, root.change_id})
    assert {:error, %{category: :invalid_selector}} = Operation.at(repo, op.value)
    assert {:error, %{category: :invalid_selector}} = Operation.current(view)
    assert {:error, %{category: :invalid_selector}} = OperationId.parse(repo, "bad")
    other = F.repo(Path.join(dir, "elsewhere"))
    assert {:error, %{category: :stale_operation}} = Operation.at(other, op)
    assert {:error, %{category: :stale_operation}} = Operation.at(repo, %{op | value: "@"})

    assert {:error, %{category: :command_failed}} =
             Operation.at(repo, %{op | value: String.duplicate("a", 128)})

    assert {:error, %{category: :unsupported_capability}} = Git.import_refs(view)
  end

  test "unusual workspace names and nonexistent full IDs do not change selector semantics", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "-workspace with \"quotes\"\n雪")
    assert {:ok, repo} = JJ.init(path, F.options())
    assert {:ok, ^repo} = JJ.open(path, F.options())
    assert {:ok, id} = CommitId.parse(String.duplicate("a", 40))
    assert {:ok, change} = ChangeId.parse(String.duplicate("k", 32))

    for selector <- [{:commit, id}, {:change, change}] do
      assert {:error, %{category: :missing_revision}} = Revision.resolve(repo, selector)
      assert {:error, %{category: :missing_revision}} = Revset.query(repo, selector)
    end
  end

  test "missing binaries, bad versions and absent roots cause no implicit initialization", %{
    tmp_dir: dir
  } do
    missing = Path.join(dir, "absent")

    assert {:error, %{category: :executable_missing}} =
             JJ.open(dir, backend: :cli, executable: missing)

    assert {:error, %{category: :executable_missing}} =
             JJ.init(missing, F.options(backend: :cli, git_executable: missing))

    assert {:error, %{category: :unsupported_version}} =
             JJ.open(dir, backend: :cli, executable: "/bin/echo")

    assert {:error, %{category: :not_repository}} = JJ.open(missing, F.options())
    refute File.exists?(missing)
    assert {:error, %{category: :not_repository}} = JJ.init(missing, F.options(git_repo: missing))
    refute File.exists?(missing)
    assert {:error, %{category: :invalid_options}} = JJ.open("", F.options())

    for opts <- [
          nil,
          [:oops],
          [author: :bad],
          [author: {"name\nother", "invalid"}],
          [author: {"name", "<invalid>"}],
          [author: {"  ", "invalid"}],
          [backend: :other],
          [backend: :cli, backend: :native],
          [backend: :native, backend: :cli],
          [backend: :cli, executable: ""],
          [executable: "jj"],
          [backend: :native, git_executable: "git"],
          [timeout: 0],
          [max_output: -1],
          [max_records: 0],
          [max_diagnostics: nil],
          [timeout: 10, timeout: 20],
          [colocate: false]
        ] do
      assert {:error, %{category: :invalid_options}} = JJ.open(dir, opts)
    end

    assert {:error, %{category: :invalid_options}} =
             JJ.init(missing, F.options(colocate: true, git_repo: dir))
  end

  test "colocation verifies an existing checkout before creating metadata", %{tmp_dir: dir} do
    F.run!("git", ["init", "-q", "--object-format=sha256", dir])

    assert {:error, %{category: :unsupported_capability, operation: :init, outcome: :unchanged}} =
             JJ.init(dir, F.options(colocate: true))

    refute File.exists?(Path.join(dir, ".jj"))
    child = Path.join(dir, "unsafe")
    F.bare(Path.join(child, ".git"))
    assert {:error, %{category: :unsafe_destination}} = JJ.init(child, F.options(colocate: true))
    refute File.exists?(Path.join(child, ".jj"))
  end

  test "an external checkout and a changed bare setting both prevent mutations", %{tmp_dir: dir} do
    worktree = Path.join(dir, "external")
    F.run!("git", ["init", "-q", "--initial-branch=example", worktree])
    File.write!(Path.join(worktree, "dirty"), "keep")
    repo = F.repo(dir, git_repo: worktree)
    assert repo.backing == :external
    refute JJ.capabilities(repo).import_refs
    assert {:error, %{category: :unsupported_capability}} = Git.import_refs(repo)
    assert File.read!(Path.join(worktree, "dirty")) == "keep"

    writable = F.repo(Path.join(dir, "another"))
    {:ok, op} = Operation.current(writable)
    F.git(writable.git_dir, ["config", "core.bare", "false"])

    assert {:error, %{category: :unsupported_capability, phase: :before, outcome: :unchanged}} =
             Git.import_refs(writable)

    assert {:ok, ^op} = Operation.current(writable)
  end

  test "initialization refuses to adopt, replace, or follow a destination symlink", %{
    tmp_dir: dir
  } do
    root = Path.join(dir, "new")
    File.mkdir!(root)
    link = Path.join(dir, "alias")
    File.ln_s!(root, link)
    assert {:error, %{category: :unsafe_destination}} = JJ.init(link, F.options())
    assert {:ok, repo} = JJ.init(root, F.options(colocate: true))
    assert repo.backing == :colocated
    assert {:error, %{category: :unsafe_destination}} = JJ.init(root, F.options(colocate: true))
    File.write!(Path.join(dir, "user-file"), "safe")
    assert {:error, %{category: :unsafe_destination}} = JJ.init(dir, F.options())
    assert File.read!(Path.join(dir, "user-file")) == "safe"
  end

  test "colocated reads neither snapshot dirty files nor import Git ref changes", %{tmp_dir: dir} do
    F.run!("git", ["init", "--initial-branch=sample", "-q", dir])
    path = Path.join(dir, "data")
    File.write!(path, "recorded")
    F.run!("git", ["add", "--", "data"], cd: dir)
    F.run!("git", ["commit", "-qm", "base"], cd: dir)
    assert {:ok, repo} = JJ.init(dir, F.options(colocate: true))
    refute JJ.capabilities(repo).rebase
    assert {:ok, old} = Operation.current(repo)
    File.write!(path, "unrecorded")
    F.run!("git", ["branch", "later"], cd: dir)
    assert {:ok, reopened} = JJ.open(dir, F.options())
    assert {:ok, view} = Operation.at(reopened, old)
    assert {:ok, revision} = Revision.resolve(view, {:bookmark, "sample"})
    assert {:error, %{category: :missing_revision}} = Revision.resolve(repo, {:bookmark, "later"})
    assert {:ok, []} = JJ.Conflict.list(repo, {:commit, revision.commit_id})
    assert {:error, %{category: :unsupported_capability}} = Git.import_refs(repo)
    assert {:error, %{category: :unsupported_capability}} = Git.export_refs(repo)

    assert {:error, %{category: :unsupported_capability}} =
             Bookmark.set(repo, "b", {:bookmark, "sample"})

    assert {:ok, ^old} = Operation.current(repo)
    assert File.read!(path) == "unrecorded"
  end

  test "divergent operation heads are returned intact, and a pinned view stays readable", %{
    tmp_dir: dir
  } do
    repo = F.repo(dir)
    {:ok, op} = Operation.current(repo)
    {:ok, view} = Operation.at(repo, op)

    for name <- ["left", "right"] do
      F.jj(repo, ["--at-operation=" <> op.value, "bookmark", "set", "-r", "@", name])
    end

    assert {:error, %{category: :divergent_operations, details: %{heads: heads}}} =
             Operation.current(repo)

    assert length(heads) == 2
    assert {:error, %{category: :divergent_operations}} = JJ.open(repo.root, F.options())
    assert {:error, %{category: :divergent_operations}} = Git.import_refs(repo)
    assert {:ok, []} = Bookmark.list(view)
    assert {:error, %{details: %{heads: ^heads}}} = Operation.current(repo)
    for head <- heads, do: assert({:ok, _} = Operation.at(repo, head))
  end
end
