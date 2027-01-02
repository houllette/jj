defmodule JJ.ReviewTest do
  use ExUnit.Case, async: true
  alias JJ.{Bookmark, Change, Diff, Fileset, Operation, Revset}
  alias JJ.TestFixture, as: F
  @moduletag :tmp_dir

  test "a continuation remains tied to the same operation and repository", %{tmp_dir: dir} do
    f = F.imported(dir)
    {:ok, cli} = JJ.open(f.repo.root, F.options(backend: :cli))
    {:ok, all} = Revset.query(f.repo, :all)
    {:ok, start} = Revset.query(f.repo, :all, limit: 2)
    refute inspect(start) =~ "cursor"

    assert {:error, %{category: :invalid_selector}} =
             Revset.next(f.repo, %{start | order: :parents_first})

    {:ok, _} = Bookmark.set(f.repo, "subsequent", {:commit, f.a1})
    {:ok, other} = JJ.init(Path.join(dir, "other"))
    assert {:error, %{category: :stale_operation}} = Revset.next(other, start)
    assert {:error, %{category: :output_limit}} = Revset.next(%{cli | max_records: 2}, start)

    for r <- [f.repo, cli] do
      assert {:ok, two} = Revset.next(r, start)
      assert {:ok, three} = Revset.next(r, two)
      assert {:ok, last} = Revset.next(r, three)
      refute last.truncated?
      assert {:error, %{category: :invalid_selector}} = Revset.next(r, last)
      assert all.revisions == Enum.flat_map([start, two, three, last], & &1.revisions)
      assert last.operation == start.operation
    end
  end

  test "composed revsets quote literal names and combine filesets", %{tmp_dir: dir} do
    f = F.imported(dir)
    {:ok, cli} = JJ.open(f.repo.root, F.options(backend: :cli))
    {:ok, _} = Bookmark.set(f.repo, "all()", {:commit, f.b1})
    a = Revset.union({:bookmark, "all()"}, :none)
    b = Revset.intersection(a, Revset.files(Fileset.glob("caller.*")))

    for r <- [f.repo, cli] do
      assert {:ok, %{revisions: [row]}} =
               Revset.query(r, Revset.difference({:heads, b}, :conflicts))

      assert row.commit_id == f.b1
      assert {:ok, %{revisions: [wc]}} = Revset.query(r, :working_copy)
      assert wc.empty?
      assert {:ok, %{revisions: []}} = Revset.query(r, Revset.intersection(:mutable, :immutable))
    end

    assert {:error, %{category: :invalid_selector}} =
             Revset.query(f.repo, Enum.reduce(1..70, :all, fn _, s -> {:roots, s} end))
  end

  test "structured path diffs preserve bytes, modes, binary files and line positions", %{
    tmp_dir: dir
  } do
    r = F.repo(dir)

    {:ok, c} =
      Change.create(r, parents: [:root], edits: [{:put, "src/a", "old\n"}, {:put, "remove", "x"}])

    from = {:commit, c.commit_id}

    {:ok, t} =
      Change.create(r,
        parents: [from],
        edits: [{:put, "src/a", "new", true}, {:put, "image", <<0, 255>>}, {:delete, "remove"}]
      )

    to = {:commit, t.commit_id}
    assert {:ok, [image, removed, updated]} = Diff.entries(r, from, to)
    assert image.kind == :added and image.binary? and image.hunks == []
    assert removed.kind == :removed and removed.new_mode == nil
    assert updated.kind == :modified and updated.new_mode == "100755"

    assert [%{old_start: 1, new_start: 1, lines: [{:removed, "old\n"}, {:added, "new"}]}] =
             updated.hunks

    assert {:ok, [^updated]} = Diff.entries(r, from, to, context: 0, fileset: {:prefix, "src"})
    assert {:error, %{category: :invalid_options}} = Diff.entries(r, from, to, context: -1)
    assert {:error, %{category: :output_limit}} = Diff.entries(%{r | max_records: 1}, from, to)
  end

  test "interdiff compares patches across a rebase, including hidden predecessors", %{
    tmp_dir: dir
  } do
    f = F.imported(dir)
    before = {:commit, f.b1}
    {:ok, %{results: [moved]}} = JJ.rebase(f.repo, {:exact, [before]}, onto: {:commit, f.a2})

    assert {:ok, %{bytes: 0, patch: ""}} =
             Diff.interdiff(f.repo, before, {:commit, moved.commit_id})

    {:ok, edited} =
      Change.rewrite(f.repo, {:bookmark, "source"}, edits: [{:put, "caller.txt", "adjusted\n"}])

    {:ok, op} = Operation.current(f.repo)
    assert {:ok, delta} = Diff.interdiff(f.repo, before, {:bookmark, "source"})
    assert delta.to == edited.commit_id
    assert delta.patch =~ "+adjusted"
    refute delta.patch =~ "library.txt"

    assert {:ok, [%{to: "caller.txt"}]} =
             Diff.entries(f.repo, before, {:bookmark, "source"}, interdiff: true)

    assert {:ok, ^op} = Operation.current(f.repo)
  end

  test "validation reports parser diagnostics without loading a revision page", %{tmp_dir: dir} do
    r = F.repo(dir)
    assert {:ok, []} = Revset.validate(r, :all)
    assert {:ok, []} = Fileset.validate(r, Fileset.glob("src/*.ex"))
    assert {:ok, [warning]} = Revset.validate(r, {:expression, "diff_contains('x')"})
    assert warning =~ "deprecated"

    assert {:error, %{category: :invalid_fileset, diagnostics: files}} =
             Fileset.validate(r, {:expression, "bad("})

    assert files =~ "1:5"

    assert {:error, %{category: :invalid_revset, diagnostics: revisions}} =
             Revset.validate(r, {:expression, "bad("})

    assert revisions =~ "1:5"

    assert {:error, %{category: :invalid_revset, diagnostics: symbol}} =
             Revset.validate(%{r | max_diagnostics: 30}, {:expression, "absent_name"})

    assert byte_size(symbol) == 30

    assert {:error, %{category: :output_limit}} =
             Revset.validate(%{r | max_diagnostics: 30}, {:expression, "diff_contains('x')"})

    expr = Enum.reduce(1..25, :all, fn _, acc -> Fileset.union(acc, acc) end)
    assert {:error, %{category: :invalid_fileset}} = Fileset.compile(expr)
    assert {:ok, cli} = JJ.open(r.root, F.options(backend: :cli))
    assert {:error, %{category: :unsupported_capability}} = Revset.validate(cli, :all)
  end
end
