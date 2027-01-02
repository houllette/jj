defmodule JJ.GraphTest do
  use ExUnit.Case, async: true, parameterize: [%{backend: :native}, %{backend: :cli}]

  setup {JJ.TestFixture, :use_backend}

  alias JJ.{Bookmark, ChangeId, CommitId, Conflict, Diff, Git, Operation, Revision, Revset}
  alias JJ.TestFixture, as: F

  @moduletag :tmp_dir

  test "literal bookmark names are distinct from expressions and identifiers", %{tmp_dir: dir} do
    f = F.imported(dir)
    names = ["all()", "-option", "é/qt\"e", String.slice(f.a2.value, 0, 12), f.a2.value]

    for name <- names do
      assert {:ok, %{name: ^name}} = Bookmark.set(f.repo, name, {:commit, f.b1})
      assert {:ok, revision} = Revision.resolve(f.repo, {:bookmark, name})
      assert revision.commit_id == f.b1
    end

    assert {:ok, revision} = Revision.resolve(f.repo, {:commit, f.a2})
    assert revision.summary == "A2"
    assert {:ok, %{revisions: [_, _ | _]}} = Revset.query(f.repo, {:expression, "all()"})
    assert {:ok, %{revisions: []}} = Revset.query(f.repo, {:expression, "none()"})
    assert {:error, %{category: :command_failed}} = Revset.query(f.repo, {:expression, "bad("})
    assert {:error, %{category: :missing_revision}} = Revset.query(f.repo, {:bookmark, "missing"})

    assert {:error, %{category: :missing_revision}} =
             Conflict.list(f.repo, {:bookmark, "missing"})
  end

  test "invalid and forged identifiers are rejected before command construction", %{tmp_dir: dir} do
    repo = F.repo(dir)
    assert {:error, _} = CommitId.parse("abc")
    assert {:error, _} = ChangeId.parse("zz")

    selectors = [
      "@",
      :all,
      {:expression, "@"},
      {:commit, "abc"},
      {:change, "zzz"},
      {:commit, %CommitId{value: "a) | all()"}},
      {:change, %ChangeId{value: "zz"}}
    ]

    for selector <- selectors do
      assert {:error, %{category: :invalid_selector}} = Revision.resolve(repo, selector)
    end

    for name <- [
          "",
          nil,
          "a\0b",
          "x\nbad",
          "bad..",
          ".start",
          "a.lock",
          "a/b.lock",
          "a.*",
          "bad name",
          "tail/",
          "a:b",
          <<255>>
        ] do
      assert {:error, %{category: :invalid_selector}} = Bookmark.set(repo, name, {:bookmark, "a"})
    end

    assert {:error, %{category: :invalid_selector}} = Revset.query(repo, {:expression, ""})
    assert {:error, %{category: :invalid_selector}} = Revset.query(repo, "all()")
    assert {:error, %{category: :invalid_selector}} = Revset.query("bad", :all)
  end

  test "limits signal truncation, ordering is reproducible and range endpoints must exist", %{
    tmp_dir: dir
  } do
    f = F.imported(dir)
    {:ok, op} = Operation.current(f.repo)
    {:ok, view} = Operation.at(f.repo, op)
    assert {:ok, page} = Revset.query(view, {:ancestors, {:commit, f.b1}}, limit: 2)
    assert page.truncated?
    assert Enum.map(page.revisions, & &1.commit_id) == [f.b1, f.a1]

    assert {:ok, reversed} =
             Revset.query(view, {:range, {:commit, f.a1}, {:commit, f.b1}}, order: :parents_first)

    refute reversed.truncated?
    assert reversed.revisions == Enum.reverse(page.revisions)
    assert {:ok, %{revisions: same}} = Revset.query(view, {:descendants, {:commit, f.a1}})
    assert same == page.revisions

    assert {:error, %{category: :missing_revision}} =
             Revset.query(view, {:ancestors, {:bookmark, "absent"}})

    for options <- [[limit: 0], [limit: 100_000], [order: :unknown], [limit: 1, limit: 2]] do
      assert {:error, %{category: :invalid_options}} = Revset.query(view, :all, options)
    end

    assert {:error, %{category: :output_limit}} = Bookmark.list(%{f.repo | max_records: 1})
  end

  test "diff preserves unusual UTF-8 bytes and streams beyond the collection bound", %{
    tmp_dir: dir
  } do
    repo = F.repo(dir)
    name = "-line \n雪.txt"
    content = String.duplicate("wide line with a space\n", 10_000)
    left = F.commit(repo.git_dir, "left", %{name => "old\n"})
    right = F.commit(repo.git_dir, "right", %{name => content}, [left])
    F.point(repo.git_dir, "head", right)
    assert {:ok, _} = Git.import_refs(repo)
    a = {:commit, left}
    b = {:commit, right}
    assert {:ok, full} = Diff.between(repo, a, b)
    assert full.patch =~ "雪.txt"
    assert full.patch =~ "+wide line with a space"
    refute inspect(full) =~ "wide line"
    limited = %{repo | max_output: 1024}
    assert {:error, %{category: :output_limit}} = Diff.between(limited, a, b)
    output = Path.join(dir, "patch")

    sink = fn bytes ->
      assert byte_size(bytes) <= 16_384
      File.write!(output, bytes, [:append])
      :cont
    end

    assert {:ok, stream} = Diff.stream(limited, a, b, sink)
    assert stream.patch == nil
    assert stream.bytes == byte_size(full.patch)
    assert File.read!(output) == full.patch
    assert {:error, %{category: :cancelled}} = Diff.stream(repo, a, b, fn _ -> :halt end)
    assert {:error, %{category: :output_limit}} = Diff.stream(repo, a, b, sink, max_bytes: 1)
    assert {:error, %{category: :invalid_options}} = Diff.stream(repo, a, b, :invalid)
    assert {:error, %{category: :invalid_options}} = Diff.stream(repo, a, b, sink, max_bytes: -1)
  end

  test "conflicted filenames retain embedded newlines, spaces, Unicode and leading hyphens", %{
    tmp_dir: dir
  } do
    repo = F.repo(dir)
    git = repo.git_dir
    path = "-name with space\n雪.txt"
    base = F.commit(git, "base", %{path => "base\n"})
    left = F.commit(git, "left", %{path => "left\n"}, [base])
    right = F.commit(git, "right", %{path => "right\n"}, [base])
    F.point(git, "left", left)
    F.point(git, "right", right)
    assert {:ok, _} = Git.import_refs(repo)
    assert {:ok, rewrite} = JJ.rebase(repo, {:exact, [{:commit, left}]}, onto: {:commit, right})
    assert rewrite.complete? and rewrite.conflicted?
    assert [%Conflict{kind: :file, path: ^path} = file] = rewrite.conflicts
    assert {:ok, [^file]} = Conflict.list(repo, {:commit, file.revision})
  end

  test "invalid UTF-8 in a Git tree is detected without parsing backend errors", %{tmp_dir: dir} do
    repo = F.repo(dir)
    id = F.commit(repo.git_dir, "raw", %{<<"raw-", 255>> => "raw"})
    F.point(repo.git_dir, "raw", id)
    assert {:ok, _} = Git.import_refs(repo)
    {:ok, root} = CommitId.parse(String.duplicate("0", 40))

    assert {:error, %{category: :unsupported_path_encoding}} =
             Diff.between(repo, {:commit, root}, {:commit, id})

    assert {:ok, original} = Operation.current(repo)
    destination = F.commit(repo.git_dir, "valid", %{"ok" => "text"})
    F.point(repo.git_dir, "valid", destination)
    assert {:ok, %{after_operation: start}} = Git.import_refs(repo, expected_operation: original)

    assert {:error, %{category: :unsupported_path_encoding, outcome: :unchanged}} =
             JJ.rebase(repo, {:root, {:commit, id}}, onto: {:commit, destination})

    assert {:ok, ^start} = Operation.current(repo)
  end
end
