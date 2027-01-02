defmodule JJ.ContentTest do
  use ExUnit.Case, async: true
  alias JJ.{Change, Conflict, Fileset, Git, Operation, Revision, Transaction, Tree}
  alias JJ.TestFixture, as: F
  @moduletag :tmp_dir
  @main {:bookmark, "main"}

  test "an application can start empty, author arbitrary bytes, stream and export", %{
    tmp_dir: dir
  } do
    repo = F.repo(dir)
    assert JJ.capabilities(repo).transaction
    {:ok, op} = Operation.current(repo)
    {:ok, initial} = Operation.at(repo, op)
    bytes = :binary.copy(<<0, 255, 1>>, 20_000)
    text = "Overview\n\n" <> String.duplicate("é", 900)

    edits = [
      {:put, "src/data", bytes, true},
      {:put, "src/empty", ""},
      {:symlink, "link", "src/data"},
      {:put, "other", "x"}
    ]

    assert {:ok, c} =
             Change.create(repo,
               parents: [:root],
               edits: edits,
               description: text,
               bookmark: "main",
               expected_operation: op
             )

    assert c.before_operation == op
    assert [root] = c.parent_ids
    assert root.value == String.duplicate("0", 40)
    refute File.exists?(Path.join(repo.root, "src"))
    assert {:ok, d} = Revision.details(repo, @main)
    assert d.description == text
    assert d.commit_id == c.commit_id
    assert d.author.email == "fixture@example.invalid"
    assert is_integer(d.committer.timestamp)
    refute d.signed?
    assert {:ok, ^bytes} = Tree.read_file(repo, @main, "src/data")
    assert {:ok, ""} = JJ.File.read(repo, @main, "src/empty")
    assert {:ok, "src/data"} = JJ.File.read(repo, @main, "link")
    assert {:ok, %{kind: :directory}} = Tree.entry(repo, @main, "src")
    assert {:ok, %{executable?: true}} = JJ.File.stat(repo, @main, "src/data")
    assert {:ok, %{kind: :symlink}} = Tree.entry(repo, @main, "link")
    assert {:error, %{category: :not_file}} = JJ.File.read(repo, @main, "src")
    assert {:error, %{category: :missing_path}} = Tree.entry(repo, @main, "missing")
    assert {:error, %{category: :missing_revision}} = Tree.list(initial, @main)
    assert {:ok, entries} = Tree.list(repo, @main)
    assert Enum.map(entries, & &1.path) == ~w(link other src/data src/empty)

    spec =
      Fileset.intersection(
        Fileset.union(Fileset.prefix("src"), Fileset.path("other")),
        Fileset.difference(Fileset.glob("src/*"), Fileset.path("src/empty"))
      )

    assert {:ok, [%{path: "src/data"}]} = Tree.list(repo, @main, fileset: spec)
    assert {:ok, []} = Tree.list(repo, @main, fileset: :none)
    assert {:ok, []} = Tree.list(repo, @main, fileset: {:expression, "none()"})

    assert {:error, %{category: :invalid_fileset}} =
             Tree.list(repo, @main, fileset: {:expression, "bad("})

    assert {:error, %{category: :output_limit}} = Tree.list(%{repo | max_records: 2}, @main)
    small = %{repo | max_output: 1024}
    assert {:error, %{category: :output_limit}} = JJ.File.read(small, @main, "src/data")

    sink = fn chunk ->
      assert byte_size(chunk) <= 16_384
      send(self(), {:bytes, chunk})
      :cont
    end

    assert {:ok, 60_000} = Tree.stream_file(small, @main, "src/data", sink)

    body =
      for _ <- 1..4, into: <<>> do
        assert_received {:bytes, data}
        data
      end

    assert body == bytes

    assert {:error, %{category: :cancelled}} =
             JJ.File.stream(repo, @main, "src/data", fn _ -> :halt end)

    assert {:error, %{category: :output_limit}} =
             JJ.File.stream(repo, @main, "src/data", sink, max_bytes: 20)

    assert {:ok, _} = Git.export_refs(repo)
    assert F.git(repo.git_dir, ["show", "refs/heads/main:src/data"]) == bytes
    assert F.git(repo.git_dir, ["ls-tree", "main", "src/data"]) =~ "100755"
  end

  test "a batch creates one operation, rewrites retain change IDs and rebase children", %{
    tmp_dir: dir
  } do
    repo = F.repo(dir)
    {:ok, op} = Operation.current(repo)

    plan = [
      {:create, parents: [:root], edits: [{:put, "a", "hello"}], bookmark: "first"},
      {:create, parents: [{:step, 0}], edits: [{:put, "b", "second"}]},
      {:bookmark, "main", {:step, 1}}
    ]

    assert {:ok, %{changes: [a, b]} = tx} = Transaction.apply(repo, plan, expected_operation: op)
    assert b.parent_ids == [a.commit_id]
    assert {:ok, %{parents: [^op]}} = repo.backend.operation(repo, :current)
    {:ok, old} = Operation.at(repo, tx.after_operation)

    assert {:error, %{category: :stale_operation}} =
             Change.describe(repo, @main, "wrong", expected_operation: op)

    assert {:ok, new} = Change.describe(repo, {:bookmark, "first"}, "first revision")
    assert new.change_id == a.change_id
    assert new.mapping[a.commit_id] == [new.commit_id]
    assert [child] = new.mapping[b.commit_id]
    assert {:ok, %{commit_id: ^child}} = Revision.resolve(repo, @main)

    assert {:ok, changed} =
             Change.rewrite(repo, @main,
               edits: [{:delete, "a"}, {:chmod, "b", true}, {:submodule, "vendor", a.commit_id}]
             )

    assert changed.change_id == b.change_id
    assert {:ok, %{kind: :submodule}} = Tree.entry(repo, @main, "vendor")
    assert {:ok, %{executable?: true}} = Tree.entry(repo, @main, "b")
    assert {:ok, "hello"} = JJ.File.read(old, @main, "a")
    assert {:error, %{category: :missing_path}} = JJ.File.read(repo, @main, "a")
    assert {:ok, nop} = Change.describe(repo, @main, "")
    assert nop.after_operation == changed.after_operation

    assert {:ok, child2} =
             Change.create(repo, parents: [@main], edits: [{:put, "b", "next"}], bookmark: "main")

    assert child2.parent_ids == [changed.commit_id]
    assert {:ok, %{executable?: true}} = Tree.entry(repo, @main, "b")
  end

  test "failure after a valid edit or bookmark leaves no partial publication", %{tmp_dir: dir} do
    f = F.imported(dir)
    start = f.import.after_operation
    first = {:create, parents: [:root], bookmark: "temporary"}

    for {step, reason} <- [
          {{:create, parents: [:root], edits: [{:delete, "absent"}]}, :missing_path},
          {{:create, parents: [:root], edits: [{:put, "a", ""}, {:put, "a/b", ""}]},
           :invalid_path},
          {{:create, parents: [:root], edits: [{:put, ".git/config", "bad"}]}, :invalid_path},
          {{:bookmark, "source", {:step, 0}}, :not_fast_forward},
          {{:create, parents: [{:step, 2}]}, :invalid_selector},
          {{:create, parents: [{:bookmark, "unknown"}]}, :missing_revision},
          {{:create, parents: []}, :invalid_options},
          {{:create, parents: [:root], edits: [{:put, "a", :bad}]}, :invalid_options},
          {{:create, parents: [:root], edits: [{:symlink, "a", ""}]}, :invalid_options},
          {{:create, parents: [:root], description: nil}, :invalid_options},
          {{:arbitrary, []}, :invalid_options}
        ] do
      assert {:error, %{category: ^reason, outcome: :unchanged}} =
               Transaction.apply(f.repo, [first, step])

      assert {:ok, ^start} = Operation.current(f.repo)
    end

    assert {:error, %{category: :missing_revision}} =
             Revision.resolve(f.repo, {:bookmark, "temporary"})

    assert {:error, %{category: :invalid_options}} = Transaction.apply(f.repo, [])
    assert {:error, %{category: :invalid_options}} = Change.create(f.repo, :invalid)
    assert {:error, %{category: :invalid_options}} = Change.rewrite(f.repo, {:commit, f.b1}, [])
    assert {:error, %{category: :invalid_options}} = JJ.File.stream(f.repo, @main, "foo", nil)

    assert {:error, %{category: :invalid_options}} =
             JJ.File.read(f.repo, @main, "foo", side: {:add, -1})

    assert {:error, %{category: :invalid_fileset}} = Fileset.compile({:path, <<255>>})
    assert {:error, %{category: :invalid_fileset}} = Fileset.compile(:oops)

    assert {:error, %{category: :invalid_fileset}} =
             Fileset.compile({:glob, String.duplicate("x", 32_768)})

    assert {:error, %{category: :invalid_fileset}} =
             Fileset.compile(Enum.reduce(1..70, :all, fn _, acc -> Fileset.union(acc, :none) end))

    assert {:ok, cli} = JJ.open(f.repo.root, F.options(backend: :cli))
    refute JJ.capabilities(cli).tree
    assert {:error, %{category: :unsupported_capability}} = Tree.list(cli, @main)
    assert {:error, %{category: :unsupported_capability}} = Change.create(cli, parents: [:root])
  end

  test "conflicting branches expose actual terms and can be resolved by side or data", %{
    tmp_dir: dir
  } do
    repo = F.repo(dir)
    {:ok, base} = Change.create(repo, parents: [:root], edits: [{:put, "p", "base\n"}])

    {:ok, left} =
      Change.create(repo, parents: [{:commit, base.commit_id}], edits: [{:put, "p", "left\n"}])

    {:ok, right} =
      Change.create(repo, parents: [{:commit, base.commit_id}], edits: [{:put, "p", "right\n"}])

    parents = Enum.map([left, right], &{:commit, &1.commit_id})
    assert {:ok, merge} = Change.create(repo, parents: parents, bookmark: "main")
    assert merge.conflicted?
    assert {:ok, entry} = Conflict.sides(repo, @main, "p")
    assert length(entry.adds) == 2 and length(entry.removes) == 1
    assert {:ok, "base\n"} = JJ.File.read(repo, @main, "p", side: {:remove, 0})
    assert {:ok, "left\n"} = JJ.File.read(repo, @main, "p", side: {:add, 0})
    assert {:error, %{category: :conflicted_path}} = JJ.File.read(repo, @main, "p")

    assert {:error, %{category: :invalid_selector}} =
             JJ.File.read(repo, @main, "p", side: {:add, 9})

    assert {:error, %{category: :conflicted_path}} =
             Change.rewrite(repo, @main, edits: [{:delete, "p"}])

    assert {:ok, clean} =
             Conflict.resolve(repo, @main, [{:take, "p", {:add, 0}}],
               expected_operation: merge.after_operation
             )

    refute clean.conflicted?
    assert clean.change_id == merge.change_id
    assert {:ok, "left\n"} = JJ.File.read(repo, @main, "p")
    assert {:error, %{category: :not_conflicted}} = Conflict.sides(repo, @main, "p")
    assert {:error, %{category: :missing_path}} = Conflict.sides(repo, @main, "unknown")

    assert {:error, %{category: :not_conflicted}} =
             Conflict.resolve(repo, @main, [{:delete, "p"}])

    assert {:ok, _} = Change.create(repo, parents: parents, bookmark: "second")

    assert {:ok, %{conflicted?: false}} =
             Conflict.resolve(repo, {:bookmark, "second"}, [{:put, "p", "combined\n"}])

    assert {:ok, "combined\n"} = JJ.File.read(repo, {:bookmark, "second"}, "p")
  end

  test "delete/modify conflicts preserve the absent term and can resolve to a deletion", %{
    tmp_dir: dir
  } do
    r = F.repo(dir)
    {:ok, parent} = Change.create(r, parents: [:root], edits: [{:put, "p", "original"}])
    parents = [{:commit, parent.commit_id}]
    {:ok, deletion} = Change.create(r, parents: parents, edits: [{:delete, "p"}])
    {:ok, edit} = Change.create(r, parents: parents, edits: [{:put, "p", "modified"}])

    {:ok, c} =
      Change.create(r,
        parents: [{:commit, deletion.commit_id}, {:commit, edit.commit_id}],
        bookmark: "main"
      )

    assert {:ok, %{adds: [nil, %{kind: :file}]}} = Conflict.sides(r, @main, "p")

    assert {:error, %{category: :export_incomplete, details: %{reason: :conflicted_ancestry}}} =
             JJ.Git.export_selected(r,
               bookmarks: %{"main" => c.commit_id},
               expected_refs: %{"refs/heads/main" => nil}
             )

    assert {:ok, %{conflicted?: false}} = Conflict.resolve(r, @main, [{:take, "p", {:add, 0}}])
    assert {:error, %{category: :missing_path}} = Tree.entry(r, @main, "p")
  end

  test "a single-file lookup does not depend on the total bytes of filenames", %{tmp_dir: dir} do
    r = F.repo(dir)
    edits = for n <- 1..90, do: {:put, "directory/quite-long-file-#{n}", "body"}
    literal = "literal\\name"
    {:ok, change} = Change.create(r, parents: [:root], edits: [{:put, literal, "x"} | edits])
    limited = %{r | max_output: 1024}
    id = {:commit, change.commit_id}
    assert {:error, %{category: :output_limit}} = Tree.list(limited, id)
    assert {:ok, "x"} = Tree.read_file(limited, id, literal)

    assert {:ok, [%{path: "directory/quite-long-file-40"}]} =
             Tree.list(limited, id, fileset: Fileset.path("directory/quite-long-file-40"))

    assert {:ok, delta} = JJ.Operation.diff(r, change.before_operation, change.after_operation)
    assert delta.changes == %{change.change_id => {nil, [change.commit_id]}}
  end

  test "a mixed transaction returns final commit IDs and follows rewritten ancestors", %{
    tmp_dir: dir
  } do
    f = F.imported(dir)

    steps = [
      {:rewrite, {:commit, f.a1}, description: "revised parent"},
      {:create,
       parents: [{:bookmark, "source"}], edits: [{:put, "new", "extra\n"}], bookmark: "tip"},
      {:bookmark, "parent", {:commit, f.a1}},
      {:create, parents: [{:step, 1}], bookmark: "last"}
    ]

    assert {:ok, start} = Operation.current(f.repo)
    assert {:ok, result} = Transaction.apply(f.repo, steps, expected_operation: start)
    assert [parent, tip, last] = result.changes
    assert result.mapping[f.a1] == [parent.commit_id]
    assert [new_source] = result.mapping[f.b1]
    assert map_size(result.mapping) == 2
    assert tip.parent_ids == [new_source]
    assert last.parent_ids == [tip.commit_id]
    assert {:ok, "extra\n"} = Tree.read_file(f.repo, {:commit, tip.commit_id}, "new")

    for {name, receipt} <- [{"parent", parent}, {"tip", tip}, {"last", last}] do
      assert {:ok, actual} = Revision.resolve(f.repo, {:bookmark, name})
      assert actual.commit_id == receipt.commit_id
      assert actual.parent_ids == receipt.parent_ids
      assert receipt.mapping == %{}
    end
  end

  test "three-way conflicts preserve term order and allow partial resolution", %{tmp_dir: dir} do
    r = F.repo(dir)

    {:ok, base} =
      Change.create(r,
        parents: [:root],
        edits: [{:put, "a", "original\n"}, {:put, "b", "second\n"}]
      )

    parents =
      for label <- ~w(left middle right) do
        edits = [{:put, "a", label <> "\n", label == "left"}, {:put, "b", label}]
        {:ok, change} = Change.create(r, parents: [{:commit, base.commit_id}], edits: edits)
        {:commit, change.commit_id}
      end

    assert {:ok, merge} = JJ.Rewrite.merge(r, parents, bookmark: "main")
    assert merge.conflicted?
    assert {:ok, sides} = Conflict.sides(r, @main, "a")
    assert length(sides.removes) == 2
    assert Enum.map(sides.adds, & &1.executable?) == [true, false, false]

    for {label, index} <- Enum.with_index(~w(left middle right)) do
      assert {:ok, label <> "\n"} == JJ.File.read(r, @main, "a", side: {:add, index})
    end

    assert {:ok, partial} =
             Conflict.resolve(r, @main, [{:take, "a", {:add, 0}}],
               expected_operation: merge.after_operation
             )

    assert partial.conflicted?
    assert {:ok, [%{path: "b"}]} = Conflict.list(r, @main)
    assert {:ok, %{executable?: true}} = Tree.entry(r, @main, "a")
    assert {:ok, "left\n"} = Tree.read_file(r, @main, "a")

    assert {:error, %{category: :stale_operation, outcome: :unchanged}} =
             Conflict.resolve(r, @main, [{:put, "b", "resolved"}],
               expected_operation: merge.after_operation
             )

    assert {:ok, %{conflicted?: false}} =
             Conflict.resolve(r, @main, [{:put, "b", "resolved"}],
               expected_operation: partial.after_operation
             )
  end
end
