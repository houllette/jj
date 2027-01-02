defmodule JJ.NativeTest do
  use ExUnit.Case, async: true

  alias JJ.{Bookmark, Diff, Git, Operation, Revision, Revset}
  alias JJ.Internal.{GitRefs, Native}
  alias JJ.TestFixture, as: F

  @moduletag :tmp_dir

  test "the native dependency pins agree with the release manifest" do
    manifest = "compatibility.json" |> File.read!() |> JSON.decode!()
    native = manifest["native"]
    assert native["jj_lib"] == manifest["jj"]["version"]
    crate = File.read!("native/jj_nif/Cargo.toml")
    lock = File.read!("native/jj_nif/Cargo.lock")
    assert crate =~ ~s(version = "#{Application.spec(:jj, :vsn)}")
    assert crate =~ ~s("nif_version_#{String.replace(native["nif"], ".", "_")}")

    for {package, key} <- [
          {"jj-lib", "jj_lib"},
          {"jj-frontend", "jj_lib"},
          {"jj-git-backend", "jj_lib"},
          {"gix", "gix"},
          {"rustler", "rustler"}
        ] do
      assert lock =~ ~s(name = "#{package}"\nversion = "#{native[key]}")
    end
  end

  test "concurrent readers preserve the selected operation and its ordered bookmarks", %{
    tmp_dir: dir
  } do
    f = F.imported(dir)
    assert {:ok, initial} = Operation.current(f.repo)
    assert {:ok, before} = Operation.at(f.repo, initial)
    assert {:ok, _} = Bookmark.set(f.repo, "zzz", {:commit, f.b1})
    assert {:ok, %{operation: latest}} = Bookmark.set(f.repo, "aaa", {:commit, f.b1})
    assert {:ok, current} = Operation.at(f.repo, latest)

    results =
      Task.async_stream(
        1..64,
        fn n ->
          view = if rem(n, 2) == 0, do: before, else: current
          assert {:ok, ^latest} = Operation.current(f.repo)
          assert {:ok, page} = Revset.query(view, :all)
          tip = Enum.find(page.revisions, &(&1.commit_id == f.b1))
          {tip.operation, tip.bookmarks}
        end,
        max_concurrency: 32,
        timeout: 15_000
      )

    assert Enum.frequencies(results) == %{
             {:ok, {initial, ["source"]}} => 32,
             {:ok, {latest, ["aaa", "source", "zzz"]}} => 32
           }
  end

  test "both implementations read the same operations, revisions and independent refs", %{
    tmp_dir: dir
  } do
    f = F.imported(dir)
    F.git(f.git, ["tag", "-a", "-m", "release", "v1", f.a1.value])
    F.git(f.git, ["symbolic-ref", "refs/remotes/example/HEAD", "refs/heads/source"])

    F.git(f.git, [
      "update-ref",
      "refs/notes/tree",
      String.trim(F.git(f.git, ["rev-parse", "#{f.b1.value}^{tree}"]))
    ])

    assert {:ok, _} = Git.import_refs(f.repo)
    assert {:ok, cli} = JJ.open(f.repo.root, F.options(backend: :cli))
    assert cli.backend == JJ.Internal.CLI
    assert cli.id == f.repo.id
    assert {:ok, op} = Operation.current(cli)
    assert {:ok, native} = Operation.at(f.repo, op)
    assert {:ok, shell} = Operation.at(cli, op)

    assert Native.operation(f.repo, op) == cli.backend.operation(cli, op)
    assert {:ok, refs} = GitRefs.snapshot(f.repo)
    assert {:ok, ^refs} = GitRefs.snapshot(cli)
    assert {:object, "tag", _} = refs["refs/tags/v1"]
    assert {:object, "tree", _} = refs["refs/notes/tree"]
    assert {:symbolic, "refs/heads/source", _} = refs["refs/remotes/example/HEAD"]
    assert {:ok, bookmarks} = Bookmark.list(native)
    assert {:ok, ^bookmarks} = Bookmark.list(shell)
    assert {:ok, tags} = GitRefs.tags(native)
    assert {:ok, ^tags} = GitRefs.tags(shell)

    for query <- [
          :all,
          :root,
          {:expression, "@"},
          {:expression, "immutable()"},
          {:expression, "mutable()"},
          {:expression, ~s'files("library.txt")'}
        ] do
      assert {:ok, page} = Revset.query(native, query)
      assert {:ok, ^page} = Revset.query(shell, query)
    end

    assert {:ok, %{immutable?: true}} = Revision.resolve(native, {:commit, f.a1})
    assert {:ok, _} = Bookmark.set(cli, "later", {:commit, f.b1})
    assert {:ok, ^bookmarks} = Bookmark.list(native)
    assert {:ok, %{commit_id: id}} = Revision.resolve(f.repo, {:bookmark, "later"})
    assert id == f.b1
  end

  test "initial import attaches HEAD and checks out a private workspace", %{tmp_dir: dir} do
    git = F.bare(Path.join(dir, "source.git"))
    id = F.commit(git, "primary", %{"hello" => "existing\n"})
    F.point(git, "fixture", id)
    repo = F.repo(dir, git_repo: git)
    assert File.read!(Path.join(repo.root, "hello")) == "existing\n"
    assert {:ok, %{commit_id: ^id}} = Revision.resolve(repo, {:bookmark, "fixture"})
    assert {:ok, %{revisions: [%{parent_ids: [^id]}]}} = Revset.query(repo, {:expression, "@"})
    assert {:ok, cli} = JJ.open(repo.root, F.options(backend: :cli))
    assert Revset.query(cli, :all) == Revset.query(repo, :all)
  end

  test "native patches match the CLI for copies, modes, symlinks, binary and unterminated lines",
       %{tmp_dir: dir} do
    repo = F.repo(dir)
    source = String.duplicate("unchanged line\n", 15)

    old = %{
      "script" => "command\n",
      "gone" => "removed",
      "rename" => "a file to rename\n",
      "unchanged" => "a file to copy\n",
      "example.ex" => "defmodule Sample do\n" <> source <> "old\nend\n",
      "binary" => <<0, 1, 2>>,
      "link" => {"120000", "script"}
    }

    new = %{
      "script" => {"100755", "command\n"},
      "added\n雪" => "new",
      "renamed" => old["rename"],
      "unchanged" => old["unchanged"],
      "copied" => old["unchanged"],
      "example.ex" => "defmodule Sample do\n" <> source <> "changed\nend\n",
      "binary" => <<0, 3, 4>>,
      "link" => {"120000", "renamed"}
    }

    a = F.commit(repo.git_dir, "old", old)
    b = F.commit(repo.git_dir, "new", new, [a])
    F.point(repo.git_dir, "files", b)
    assert {:ok, _} = Git.import_refs(repo)
    assert {:ok, cli} = JJ.open(repo.root, F.options(backend: :cli))
    assert {:ok, %{patch: ""}} = Diff.between(repo, {:commit, a}, {:commit, a})

    assert {:ok, %{patch: nil, bytes: 0}} =
             Diff.stream(repo, {:commit, a}, {:commit, a}, fn _ -> flunk("empty diff") end)

    for {from, to} <- [{a, b}, {b, a}] do
      assert {:ok, diff} = Diff.between(repo, {:commit, from}, {:commit, to})
      assert {:ok, ^diff} = Diff.between(cli, {:commit, from}, {:commit, to})
      assert diff.patch =~ "No newline at end of file"
      assert diff.patch =~ "Binary files"
      assert diff.patch =~ "old mode"
      assert diff.patch =~ "defmodule Sample"
    end
  end

  test "the CLI reads native conflicts and agrees on materialized bytes and hidden IDs", %{
    tmp_dir: dir
  } do
    f = F.imported(dir, :conflict)

    assert {:ok, %{results: [new]}} =
             JJ.rebase(f.repo, {:root, {:commit, f.b1}}, onto: {:commit, f.a2})

    assert {:ok, cli} = JJ.open(f.repo.root, F.options(backend: :cli))
    assert {:ok, ^new} = Revision.resolve(cli, {:change, new.change_id})
    assert {:ok, diff} = Diff.between(f.repo, {:commit, f.a2}, {:commit, new.commit_id})
    assert {:ok, ^diff} = Diff.between(cli, {:commit, f.a2}, {:commit, new.commit_id})
    query = {:expression, "commit_id(#{f.b1.value})"}
    assert {:ok, %{revisions: [%{hidden?: true}]} = page} = Revset.query(f.repo, query)
    assert {:ok, ^page} = Revset.query(cli, query)
  end

  test "limits and errors preserve typed evidence", %{tmp_dir: dir} do
    f = F.imported(dir)
    repo = f.repo
    assert {:ok, op} = Operation.current(repo)
    assert {:ok, view} = Operation.at(repo, op)
    assert {:error, %{category: :output_limit}} = Operation.current(%{repo | max_output: 1})
    assert {:error, %{category: :output_limit}} = GitRefs.snapshot(%{repo | max_records: 1})

    assert {:error, %{category: :output_limit}} =
             Native.check_paths(%{repo | max_output: 2}, [f.b1])

    assert {:error, error} = Revset.query(%{repo | max_diagnostics: 7}, {:expression, "missing("})
    assert error.category == :command_failed
    assert byte_size(error.diagnostics) in 1..7
    assert {:ok, %{operation: latest}} = Bookmark.set(repo, "next", {:commit, f.b1})

    assert {:error,
            %{
              category: :stale_operation,
              phase: :before,
              before_operation: ^op,
              after_operation: ^latest,
              outcome: :unchanged
            }} =
             Native.mutate(view, {:bookmark_set, "late", f.a2})

    assert {:ok, ^latest} = Operation.current(repo)
  end

  test "stream cancellation, timeouts and callback failures leave no replies behind", %{
    tmp_dir: dir
  } do
    token = make_ref()
    repo = F.repo(dir, cancel: token)
    a = F.commit(repo.git_dir, "old", %{"data" => "old\n"})
    b = F.commit(repo.git_dir, "new", %{"data" => String.duplicate("large line\n", 9_000)}, [a])
    F.point(repo.git_dir, "large", b)
    assert {:ok, _} = Git.import_refs(repo)
    left = {:commit, a}
    right = {:commit, b}
    owner = self()
    send(owner, {:jj_cancel, token})
    assert {:error, %{category: :cancelled, phase: :before}} = Operation.current(repo)

    assert_raise RuntimeError, "callback failed", fn ->
      Diff.stream(repo, left, right, fn _ -> raise "callback failed" end)
    end

    sink = fn chunk ->
      assert self() == owner
      assert byte_size(chunk) == 16_384
      send(owner, {:jj_cancel, token})
      :cont
    end

    assert {:error, %{category: :cancelled}} = Diff.stream(repo, left, right, sink)
    assert {:ok, op} = Operation.current(repo)
    assert {:ok, view} = Operation.at(repo, op)
    short = %{view | repository: %{repo | timeout: 100}}

    assert {:error, %{category: :timeout}} =
             Native.diff(short, a, b,
               sink: fn _ ->
                 Process.sleep(120)
                 :cont
               end
             )

    assert {:ok, ^op} = Operation.current(repo)
    refute_received {_, :done, _}
    refute_received {_, :chunk, _}
  end
end
