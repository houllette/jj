defmodule JJ.ParityTest do
  use ExUnit.Case, async: true, parameterize: [%{backend: :native}, %{backend: :cli}]
  alias JJ.{Bookmark, Diff, Git, Operation, Revision, Revset}
  alias JJ.TestFixture, as: F
  setup {F, :use_backend}
  @moduletag :tmp_dir

  test "dangling HEAD is omitted, packed branches and chained symbolic targets survive", %{
    tmp_dir: dir
  } do
    f = F.imported(dir)
    F.git(f.git, ["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/missing"])
    F.git(f.git, ["symbolic-ref", "refs/notes/first", "refs/heads/source"])
    F.git(f.git, ["symbolic-ref", "refs/notes/second", "refs/notes/first"])
    F.git(f.git, ["pack-refs", "--all"])
    F.point(f.git, "added", f.a2)
    assert {:ok, report} = Git.import_refs(f.repo)
    assert report.changes[{"added", nil}] |> elem(1) |> Map.fetch!(:targets) == [f.a2]
    assert {:ok, _} = Bookmark.set(f.repo, "review", {:commit, f.b1})
    assert {:ok, exported} = Git.export_refs(f.repo)

    assert exported.refs_after["refs/notes/second"] ==
             {:symbolic, "refs/heads/source", f.b1.value}

    refute Map.has_key?(exported.refs_after, "refs/remotes/origin/HEAD")
    assert F.git(f.git, ["rev-parse", "refs/heads/review"]) == f.b1.value <> "\n"
  end

  test "existing dirty and unborn checkouts are snapshotted once without overwriting files", %{
    tmp_dir: dir
  } do
    for kind <- [:unborn, :dirty, :staged] do
      dest = Path.join(dir, Atom.to_string(kind))
      File.mkdir!(dest)
      git = fn args -> F.run!("git", args, cd: dest) end
      git.(["init", "-q", "-b", "main"])
      tracked = Path.join(dest, "tracked")

      if kind != :unborn do
        File.write!(tracked, "base\n")
        git.(["add", "tracked"])
        git.(["commit", "-qm", "base"])
      end

      File.write!(tracked, "added\n")
      if kind == :staged, do: git.(["add", "tracked"])
      File.write!(Path.join(dest, "untracked"), "hello\n")
      File.write!(Path.join(dest, "ignore"), "skip\n")
      File.write!(Path.join(dest, ".git/info/exclude"), "ignore\n")
      assert {:ok, repo} = JJ.init(dest, F.options(colocate: true))
      assert {:ok, %{revisions: [wc]}} = Revset.query(repo, {:expression, "@"})
      refute wc.empty?
      [parent] = wc.parent_ids
      assert {:ok, patch} = Diff.between(repo, {:commit, parent}, {:commit, wc.commit_id})
      assert patch.patch =~ "+hello"
      assert patch.patch =~ "+added"
      refute patch.patch =~ "+skip"
      assert git.(["status", "--porcelain"]) =~ " A untracked"
      if kind == :staged, do: assert(git.(["show", ":tracked"]) == "added\n")
      assert File.read!(tracked) == "added\n"
      File.write!(tracked, "later\n")
      assert {:ok, %{revisions: [^wc]}} = Revset.query(repo, {:expression, "@"})
    end
  end

  test "shared JSON records count escaped UTF-8 bytes and framing towards max_output", %{
    tmp_dir: dir
  } do
    f = F.imported(dir)

    for budget <- [512, 1024, 1500, 2000] do
      assert {:error, %{category: :output_limit}} =
               Revset.query(%{f.repo | max_output: budget}, :all)
    end

    assert {:ok, page} = Revset.query(%{f.repo | max_output: 2500}, :all)
    assert length(page.revisions) == 7
  end

  test "application protections are added to built-ins and checked for descendants", %{
    tmp_dir: dir
  } do
    f = F.imported(dir)
    assert {:ok, repo} = JJ.open(f.repo.root, F.options(immutable_heads: "source"))
    assert {:ok, %{immutable?: true}} = Revision.resolve(repo, {:commit, f.b1})
    assert {:ok, %{immutable?: true}} = Revision.resolve(repo, {:commit, f.a1})
    assert {:ok, %{immutable?: false}} = Revision.resolve(repo, {:commit, f.a2})

    assert {:error, %{category: :unsupported_capability, outcome: :unchanged}} =
             JJ.rebase(repo, {:exact, [{:commit, f.b1}]}, onto: {:commit, f.a2})

    assert {:ok, f.import.after_operation} == Operation.current(repo)
  end

  test "implicit policy is never migrated or silently ignored, including after open", %{
    tmp_dir: dir
  } do
    f = F.imported(dir)

    for name <-
          ~w(.jj/repo/config-id .jj/repo/config.toml .jj/workspace-config-id .jj/workspace-config.toml) do
      path = Path.join(f.repo.root, name)

      bytes =
        if String.ends_with?(name, "id"),
          do: String.duplicate("a", 20),
          else: "[revset-aliases]\n'immutable_heads()' = 'source'\n"

      File.write!(path, bytes)

      assert {:error,
              %{category: :unsupported_capability, details: %{reason: :repository_config}}} =
               JJ.open(f.repo.root, F.options())

      assert {:error, %{category: :unsupported_capability, outcome: :unchanged}} =
               JJ.rebase(f.repo, {:exact, [{:commit, f.b1}]}, onto: {:commit, f.a2})

      assert File.read!(path) == bytes
      File.rm!(path)
      assert Operation.current(f.repo) == {:ok, f.import.after_operation}
    end
  end

  test "symbolic cycles and chains beyond Git's lookup depth are omitted", %{tmp_dir: dir} do
    f = F.imported(dir)

    Enum.reduce(1..6, "refs/heads/source", fn n, target ->
      name = "refs/notes/depth#{n}"
      F.git(f.git, ["symbolic-ref", name, target])
      name
    end)

    F.git(f.git, ["symbolic-ref", "refs/notes/loop-a", "refs/notes/loop-b"])
    F.git(f.git, ["symbolic-ref", "refs/notes/loop-b", "refs/notes/loop-a"])
    assert {:ok, refs} = Git.refs(f.repo)
    assert refs["refs/notes/depth4"] == {:symbolic, "refs/heads/source", f.b1.value}

    for ref <- ~w(depth5 depth6 loop-a loop-b),
        do: refute(Map.has_key?(refs, "refs/notes/" <> ref))

    path = Path.join(f.git, "refs/notes/missing-object")
    File.write!(path, String.duplicate("a", 40) <> "\n")
    assert {:error, %{outcome: :unchanged}} = Git.refs(f.repo)
  end

  test "creating and advancing a bare default branch leaves Git HEAD attached", %{tmp_dir: dir} do
    r = F.repo(dir)
    git = r.git_dir
    F.git(git, ["symbolic-ref", "HEAD", "refs/heads/ship"])
    {:ok, native} = JJ.open(r.root)

    for {parent, text} <- [{:root, "one"}, {{:bookmark, "ship"}, "two"}] do
      assert {:ok, change} =
               JJ.Change.create(native,
                 parents: [parent],
                 edits: [{:put, "readme", text}],
                 bookmark: "ship"
               )

      assert {:ok, exported} = Git.export_refs(r, expected_operation: change.after_operation)
      assert exported.refs_after["refs/heads/ship"] == change.commit_id
      assert F.git(git, ["symbolic-ref", "HEAD"]) == "refs/heads/ship\n"
      assert F.git(git, ["show", "HEAD:readme"]) == text
      F.git(git, ["fsck", "--full"])
    end

    checkout = Path.join(dir, "ordinary")
    F.run!("git", ["clone", "--no-local", "-q", git, checkout])
    assert File.read!(Path.join(checkout, "readme")) == "two"
  end
end
