defmodule JJ.RewriteTest do
  use ExUnit.Case, async: true, parameterize: [%{backend: :native}, %{backend: :cli}]

  setup {JJ.TestFixture, :use_backend}

  alias JJ.{Bookmark, Git, Operation, Revision}
  alias JJ.TestFixture, as: F

  @moduletag :tmp_dir

  test "a grandchild follows the verified replacement of its unselected parent", %{tmp_dir: dir} do
    f = F.graph(dir)
    child = F.commit(f.git, "C1", Map.put(f.expected, "extra", "C1\n"), [f.b1])
    F.point(f.git, "tip", child)
    assert {:ok, _} = Git.import_refs(f.repo)
    assert {:ok, result} = JJ.rebase(f.repo, {:exact, [{:commit, f.a1}]}, onto: {:commit, f.s})
    assert result.complete?
    assert [parent, tip] = result.affected_descendants
    assert result.mapping[f.b1] == parent.commit_id
    assert result.mapping[child] == tip.commit_id
    assert tip.parent_ids == [parent.commit_id]
    assert parent.parent_ids == [f.m]
  end

  test "a root selection replays both branches of a fork without touching its sibling", %{
    tmp_dir: dir
  } do
    f = F.graph(dir)

    other =
      F.commit(
        f.git,
        "other",
        %{
          "library.txt" => "module\nf() = 1\n",
          "caller.txt" => "entry\n",
          "other.txt" => "independent\n"
        },
        [f.a1]
      )

    F.point(f.git, "other", other)
    assert {:ok, imported} = Git.import_refs(f.repo)

    assert {:ok, rewrite} =
             JJ.rebase(f.repo, {:root, {:commit, f.a1}},
               onto: {:commit, f.s},
               expected_operation: imported.after_operation
             )

    assert rewrite.complete? and not rewrite.conflicted?
    assert MapSet.new(Map.keys(rewrite.mapping)) == MapSet.new([f.a1, f.b1, other])
    assert [parent, _, _] = rewrite.results
    assert parent.parent_ids == [f.s]
    assert rewrite.mapping[f.a1] == parent.commit_id

    for child <- [f.b1, other] do
      id = Map.fetch!(rewrite.mapping, child)
      assert F.git(f.git, ["rev-parse", id.value <> "^"]) == parent.commit_id.value <> "\n"
    end

    assert {:ok, sibling} = Revision.resolve(f.repo, {:bookmark, "destination"})
    assert sibling.commit_id == f.a2
    assert rewrite.affected_descendants == []
  end

  test "unselected descendants are inspected when moving an interior revision", %{tmp_dir: dir} do
    f = F.imported(dir)
    assert {:ok, report} = JJ.rebase(f.repo, {:exact, [{:commit, f.a1}]}, onto: {:commit, f.s})
    assert report.complete?
    assert [moved] = report.results
    assert moved.parent_ids == [f.s]
    assert [filled] = report.affected_descendants
    assert filled.parent_ids == [f.m]
    assert report.mapping == %{f.a1 => moved.commit_id, f.b1 => filled.commit_id}
    assert F.git(f.git, ["rev-parse", "refs/heads/source"]) == f.b1.value <> "\n"
  end

  for mode <- [:exact, :root] do
    test "#{mode} replays a linear range in parent order", %{tmp_dir: dir} do
      f = F.imported(dir)

      selection =
        case unquote(mode) do
          :exact -> {:exact, [{:commit, f.b1}, {:commit, f.a1}]}
          :root -> {:root, {:commit, f.a1}}
        end

      assert {:ok, result} = JJ.rebase(f.repo, selection, onto: {:commit, f.s})
      assert result.complete?
      refute result.conflicted?
      assert [first, last] = result.results
      assert first.parent_ids == [f.s]
      assert last.parent_ids == [first.commit_id]
      assert result.mapping == %{f.a1 => first.commit_id, f.b1 => last.commit_id}
      assert result.affected_descendants == []

      assert F.git(f.git, ["rev-list", "-1", "--parents", last.commit_id.value]) ==
               "#{last.commit_id.value} #{first.commit_id.value}\n"
    end
  end

  test "a no-op keeps the operation and maps the source to itself", %{tmp_dir: dir} do
    f = F.imported(dir)
    assert {:ok, result} = JJ.rebase(f.repo, {:exact, [{:commit, f.b1}]}, onto: {:commit, f.a1})
    assert result.before_operation == result.after_operation
    assert result.complete?
    assert result.mapping == %{f.b1 => f.b1}
    assert {:ok, subtree} = JJ.rebase(f.repo, {:root, {:commit, f.a1}}, onto: {:commit, f.m})
    assert subtree.after_operation == result.before_operation
    assert subtree.complete?
    assert subtree.mapping == %{f.a1 => f.a1, f.b1 => f.b1}
  end

  test "exact selection can detach a child even when the selected commit stays in place", %{
    tmp_dir: dir
  } do
    f = F.imported(dir)
    assert {:ok, interior} = JJ.rebase(f.repo, {:exact, [{:commit, f.a1}]}, onto: {:commit, f.m})
    refute interior.before_operation == interior.after_operation
    assert interior.complete?
    assert [child] = interior.affected_descendants
    assert child.parent_ids == [f.m]
    refute child.commit_id == f.b1
    assert interior.mapping == %{f.a1 => f.a1, f.b1 => child.commit_id}
    assert F.git(f.git, ["rev-parse", child.commit_id.value <> "^"]) == f.m.value <> "\n"
  end

  test "invalid topologies and stale views leave the head unchanged", %{tmp_dir: dir} do
    f = F.imported(dir)
    dest = {:commit, f.s}
    source = {:commit, f.b1}
    first = {:commit, f.a1}
    {:ok, op} = Operation.current(f.repo)
    assert {:error, %{category: :invalid_options}} = JJ.rebase(f.repo, {:root, source}, [])
    assert {:error, %{category: :invalid_selector}} = JJ.rebase(f.repo, {:exact, []}, onto: dest)

    assert {:error, %{category: :invalid_selector}} =
             JJ.rebase(f.repo, {:exact, [source, source]}, onto: dest)

    assert {:error, %{category: :invalid_selector}} =
             JJ.rebase(f.repo, {:exact, ["@"]}, onto: dest)

    assert {:error, %{category: :unsupported_capability, details: %{reason: :cycle}}} =
             JJ.rebase(f.repo, {:root, first}, onto: source)

    assert {:error, %{details: %{reason: :non_linear}}} =
             JJ.rebase(f.repo, {:exact, [source, {:commit, f.a2}]}, onto: dest)

    assert {:error, %{category: :output_limit}} =
             JJ.rebase(%{f.repo | max_records: 1}, {:root, source}, onto: dest)

    assert {:ok, ^op} = Operation.current(f.repo)
    {:ok, bookmark} = Bookmark.set(f.repo, "advance", first)

    assert {:error, %{category: :stale_operation, outcome: :unchanged}} =
             JJ.rebase(f.repo, {:root, source}, onto: dest, expected_operation: op)

    assert {:ok, current} = Operation.current(f.repo)
    assert current == bookmark.operation
  end

  test "a merge preserves Git parent order and is rejected before mutation", %{tmp_dir: dir} do
    f = F.graph(dir)
    merge = F.commit(f.git, "merge", f.expected, [f.a2, f.b1])
    F.point(f.git, "merge", merge)
    {:ok, before} = Git.import_refs(f.repo)
    {:ok, revision} = Revision.resolve(f.repo, {:commit, merge})
    assert revision.parent_ids == [f.a2, f.b1]

    for id <- [merge, f.a1] do
      assert {:error, %{details: %{reason: :merge_or_immutable}, outcome: :unchanged}} =
               JJ.rebase(f.repo, {:root, {:commit, id}}, onto: {:commit, f.s})
    end

    assert {:ok, current} = Operation.current(f.repo)
    assert current == before.after_operation
  end

  test "pre-existing empty revisions are retained, newly empty contributions are flagged", %{
    tmp_dir: dir
  } do
    f = F.graph(dir)
    empty = F.commit(f.git, "empty", f.expected, [])
    same = F.commit(f.git, "also empty", f.expected, [empty])
    existing = F.commit(f.git, "empty change", f.expected, [same])
    F.point(f.git, "blank", existing)
    {:ok, _} = Git.import_refs(f.repo)

    assert {:ok, %{complete?: true, results: [%{empty?: true}]}} =
             JJ.rebase(f.repo, {:root, {:commit, existing}}, onto: {:commit, f.s})

    assert {:ok, result} = JJ.rebase(f.repo, {:root, {:commit, f.b1}}, onto: {:commit, empty})
    refute result.complete?
    assert is_nil(result.conflicted?)
    assert [%{reason: :emptied}] = result.unresolved
    assert result.mapping == %{}
  end
end
