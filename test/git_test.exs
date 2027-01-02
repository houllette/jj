defmodule JJ.GitTest do
  use ExUnit.Case, async: true, parameterize: [%{backend: :native}, %{backend: :cli}]

  setup {JJ.TestFixture, :use_backend}

  alias JJ.{Bookmark, Conflict, Git, Operation, Revision, Revset}
  alias JJ.TestFixture, as: F

  @moduletag :tmp_dir

  test "native Git amend and rebase expose the actual surviving change headers", %{tmp_dir: dir} do
    f = F.imported(dir)

    {:ok, %{results: [moved]}} =
      JJ.rebase(f.repo, {:exact, [{:commit, f.b1}]}, onto: {:commit, f.a2})

    {:ok, _} = Git.export_refs(f.repo)

    assert F.git(f.git, ["cat-file", "-p", moved.commit_id.value]) =~
             "\nchange-id #{moved.change_id.value}\n"

    checkout = Path.join(dir, "ordinary worktree")
    F.git(f.git, ["worktree", "add", "--detach", "-q", checkout, moved.commit_id.value])
    assert {:ok, reopened} = JJ.open(f.repo.root, F.options())
    refute JJ.capabilities(reopened).rebase

    assert {:error, %{outcome: :unchanged, category: :unsupported_capability}} =
             Git.export_refs(f.repo)

    F.run!("git", ["commit", "-q", "--amend", "-m", "native amendment"], cd: checkout)
    amended = head_id(checkout)
    F.git(f.git, ["worktree", "remove", checkout])
    F.point(f.git, "source", amended)
    assert {:ok, observed} = Git.import_refs(f.repo)
    assert observed.identities[moved.commit_id] == moved.change_id
    assert observed.identities[amended] == moved.change_id
    assert {:ok, %{commit_id: ^amended}} = Revision.resolve(f.repo, {:bookmark, "source"})

    F.git(f.git, ["worktree", "add", "--detach", "-q", checkout, amended.value])
    F.run!("git", ["rebase", "-q", "--onto", f.s.value, f.a2.value], cd: checkout)
    replayed = head_id(checkout)
    F.git(f.git, ["worktree", "remove", checkout])
    refute F.git(f.git, ["cat-file", "-p", replayed.value]) =~ "\nchange-id "
    F.point(f.git, "source", replayed)
    assert {:ok, imported} = Git.import_refs(f.repo)
    assert imported.identities[amended] == moved.change_id
    refute imported.identities[replayed] == moved.change_id
    assert {:ok, current} = Revision.resolve(f.repo, {:bookmark, "source"})
    assert current.commit_id == replayed
    assert current.parent_ids == [f.s]
    assert current.change_id == imported.identities[replayed]
  end

  defp head_id(checkout) do
    raw = F.run!("git", ["rev-parse", "HEAD"], cd: checkout)
    {:ok, id} = JJ.CommitId.parse(String.trim(raw))
    id
  end

  test "unchanged annotated tags retain their Git object and peeled target", %{tmp_dir: dir} do
    f = F.imported(dir)
    F.git(f.git, ["tag", "-a", "-m", "note", "annotated", f.a1.value])
    F.git(f.git, ["tag", "light", f.b1.value])
    assert {:ok, imported} = Git.import_refs(f.repo)
    assert {nil, %Git.Tag{targets: [id]}} = imported.tag_changes[{"annotated", nil}]
    assert id == f.a1
    assert %JJ.ChangeId{} = imported.identities[id]
    assert {:ok, %{tag_changes: changes}} = Git.import_refs(f.repo)
    assert changes == %{}
    assert {:ok, exported} = Git.export_refs(f.repo)
    assert {:object, "tag", _} = exported.refs_after["refs/tags/annotated"]
    assert exported.changes == %{}
  end

  for {edit, args} <- [
        create: ["tag", "set", "-r", "source", "pending"],
        move: ["tag", "set", "--allow-move", "-r", "sibling", "light"],
        delete: ["tag", "delete", "light"]
      ] do
    test "bookmark export cannot #{edit} a tag", %{tmp_dir: dir} do
      f = F.graph(dir)
      F.git(f.git, ["tag", "light", f.a2.value])
      {:ok, _} = Git.import_refs(f.repo)
      {:ok, _} = Bookmark.set(f.repo, "eligible", {:commit, f.b1})
      before = F.git(f.git, ["for-each-ref"])
      F.jj(f.repo, ["--at-op=@" | unquote(args)])
      {:ok, op} = Operation.current(f.repo)

      assert {:error, %{details: %{reason: :pending_tags}, outcome: :unchanged}} =
               Git.export_refs(f.repo)

      assert {:ok, ^op} = Operation.current(f.repo)
      assert F.git(f.git, ["for-each-ref"]) == before
    end
  end

  test "a forgotten remote bookmark cannot implicitly delete a native tracking ref", %{
    tmp_dir: dir
  } do
    f = F.graph(dir)
    ref = "refs/remotes/archive/remote-only"
    F.git(f.git, ["update-ref", ref, f.a1.value])
    F.git(f.git, ["symbolic-ref", "refs/remotes/archive/HEAD", ref])
    assert {:ok, _} = Git.import_refs(f.repo)
    assert {:ok, %{changes: changes}} = Git.export_refs(f.repo)
    assert changes == %{}
    F.jj(f.repo, ["--at-op=@", "bookmark", "forget", "--include-remotes", "remote-only"])
    assert {:ok, op} = Operation.current(f.repo)

    assert {:error, %{details: details, outcome: :unchanged, phase: :before}} =
             Git.export_refs(f.repo)

    assert details.reason == :pending_remote_refs
    assert details.remote_changes == %{ref => {f.a1, nil}}
    assert {:ok, ^op} = Operation.current(f.repo)
    assert F.git(f.git, ["rev-parse", ref]) == f.a1.value <> "\n"
  end

  test "a remote tracking name stays separate from a same-named local target", %{tmp_dir: dir} do
    f = F.graph(dir)
    remote_id = F.commit(f.git, "remote only", %{"extra" => "remote"}, [f.m])
    F.git(f.git, ["update-ref", "refs/remotes/archive/source", remote_id.value])
    assert {:ok, report} = Git.import_refs(f.repo)
    assert {nil, %{targets: [^remote_id]}} = report.changes[{"source", "archive"}]
    assert %JJ.ChangeId{} = report.identities[remote_id]
    assert {:ok, revision} = Revision.resolve(f.repo, {:bookmark, "source"})
    assert revision.commit_id == f.b1
    assert {:ok, exported} = Git.export_refs(f.repo)
    assert exported.refs_after["refs/remotes/archive/source"] == remote_id
    assert exported.changes == %{}
  end

  test "re-import observes actual amended and externally replayed Git IDs", %{tmp_dir: dir} do
    f = F.imported(dir)
    assert {:ok, noop} = Git.import_refs(f.repo)
    assert noop.before_operation == noop.after_operation
    assert noop.changes == %{}
    amended = F.commit(f.git, "B1", %{"extra" => "amended"}, [f.a1])
    F.point(f.git, "source", amended)
    assert {:ok, amendment} = Git.import_refs(f.repo, expected_operation: noop.after_operation)
    {old, new} = amendment.changes[{"source", nil}]
    assert old.targets == [f.b1]
    assert new.targets == [amended]
    assert amendment.identities[f.b1] == f.import.identities[f.b1]
    refute amendment.identities[amended] == amendment.identities[f.b1]
    replayed = F.commit(f.git, "B1", %{"extra" => "amended"}, [f.a2])
    F.point(f.git, "source", replayed)
    assert {:ok, second} = Git.import_refs(f.repo)
    assert second.unmatched == []
    refute second.identities[replayed] == second.identities[amended]
    assert {:ok, %{commit_id: ^replayed}} = Revision.resolve(f.repo, {:bookmark, "source"})
    assert {:error, %{category: :missing_revision}} = Revision.resolve(f.repo, {:commit, amended})
  end

  test "unresolved bookmarks are distinct from file conflicts and divergent changes never pick a side",
       %{tmp_dir: dir} do
    f = F.imported(dir)
    {:ok, baseline} = Operation.current(f.repo)

    for target <- [f.s, f.a2] do
      F.jj(f.repo, [
        "--at-op=" <> baseline.value,
        "rebase",
        "-r",
        "source",
        "-o",
        "commit_id(#{target.value})"
      ])
    end

    # Only the fixture explicitly requests jj's default operation reconciliation.
    F.jj(f.repo, ["log", "-G", "-r", "none()"])
    selector = {:change, f.import.identities[f.b1]}
    assert {:ok, %{revisions: [first, second]}} = Revset.query(f.repo, selector)
    refute first.commit_id == second.commit_id
    assert first.divergent? and second.divergent?
    assert {:error, %{category: :ambiguous_revision}} = Revision.resolve(f.repo, selector)

    assert {:error, %{category: :ambiguous_revision}} =
             Conflict.list(f.repo, {:bookmark, "source"})

    assert {:ok, bookmarks} = Bookmark.list(f.repo)

    assert [%Conflict{kind: :bookmark, bookmark: ref, sides: sides}] =
             Conflict.bookmarks(bookmarks)

    assert ref.name == "source"
    assert ref.removed_targets == [f.b1]
    assert MapSet.new(sides) == MapSet.new([first.commit_id, second.commit_id])

    assert {:error, %{category: :ambiguous_revision}} =
             Bookmark.set(f.repo, "source", {:commit, f.s})

    assert {:error, %{category: :ambiguous_revision}} =
             JJ.rebase(f.repo, {:root, {:commit, first.commit_id}}, onto: {:commit, f.m})

    assert {:error, %{details: %{reason: :unresolved_bookmarks}}} = Git.export_refs(f.repo)
    assert {:ok, %{conflicts: [%Conflict{kind: :bookmark}]}} = Git.import_refs(f.repo)
  end

  test "a ref lock leaves a verified residual effect without rollback", %{tmp_dir: dir} do
    f = F.imported(dir)

    for name <- ["eligible", "locked"] do
      assert {:ok, _} = Bookmark.set(f.repo, name, {:commit, f.b1})
    end

    File.write!(Path.join(f.git, "refs/heads/locked.lock"), "")
    assert {:error, failure} = Git.export_refs(f.repo)
    assert failure.category == :export_incomplete
    assert failure.phase == :after
    assert failure.outcome == :applied
    assert failure.details.changes == %{"refs/heads/eligible" => {nil, f.b1}}
    assert failure.details.unexpected == %{"refs/heads/locked" => {f.b1, nil}}
    assert F.git(f.git, ["rev-parse", "refs/heads/eligible"]) == f.b1.value <> "\n"
    assert {:ok, observed} = Operation.current(f.repo)
    assert failure.after_operation == observed
  end

  test "no narrow export, no stale Git overwrite, and no implicit deletion", %{tmp_dir: dir} do
    f = F.imported(dir)

    assert {:error, %{category: :invalid_options}} =
             Git.export_refs(f.repo, expected_refs: ["source"])

    assert {:error, %{category: :invalid_options}} =
             Git.export_refs(f.repo, expected_refs: %{"x" => "abc"})

    assert {:error, %{details: %{reason: :unexpected_bookmarks}}} =
             Git.export_refs(f.repo, expected_refs: %{"source" => f.b1})

    F.point(f.git, "unseen", f.b1)

    assert {:error, %{details: %{reason: :import_required, unmatched: ["unseen"]}}} =
             Git.export_refs(f.repo)

    assert {:ok, _} = Git.import_refs(f.repo)
    F.jj(f.repo, ["--at-op=@", "bookmark", "delete", "unseen"])
    assert {:ok, refs} = Bookmark.list(f.repo)
    assert Enum.any?(refs, &(&1.name == "unseen" and &1.state == :absent and &1.remote == nil))
    assert {:error, %{details: %{reason: :unresolved_bookmarks}}} = Git.export_refs(f.repo)
    assert F.git(f.git, ["rev-parse", "refs/heads/unseen"]) == f.b1.value <> "\n"
  end

  test "an apparently clean tip cannot export a conflicted ancestor", %{tmp_dir: dir} do
    f = F.imported(dir, :conflict)

    assert {:ok, %{conflicted?: true}} =
             JJ.rebase(f.repo, {:root, {:commit, f.b1}}, onto: {:commit, f.a2})

    F.jj(f.repo, ["--at-op=@", "new", "--no-edit", "source", "-m", "resolved"])

    F.jj(f.repo, [
      "--at-op=@",
      "restore",
      "--from",
      "destination",
      "--to",
      "children(source)",
      "--",
      "caller.txt"
    ])

    assert {:ok, %{revisions: [child]}} = Revset.query(f.repo, {:expression, "children(source)"})
    refute child.conflicted?
    assert {:ok, _} = Bookmark.set(f.repo, "source", {:commit, child.commit_id})
    assert {:ok, []} = Conflict.list(f.repo, {:bookmark, "source"})
    assert {:error, %{details: %{reason: :conflicted_ancestry}}} = Git.export_refs(f.repo)
  end

  test "local bookmarks can move forward only and leave tracking targets untouched", %{
    tmp_dir: dir
  } do
    f = F.imported(dir)
    assert {:ok, old} = Bookmark.set(f.repo, "advance", {:commit, f.a1})

    assert {:ok, moved} =
             Bookmark.set(f.repo, "advance", {:commit, f.b1}, expected_operation: old.operation)

    assert moved.targets == [f.b1]

    assert {:error, %{category: :invalid_selector, details: %{reason: :not_fast_forward}}} =
             Bookmark.set(f.repo, "advance", {:commit, f.a1})

    assert {:error, %{category: :stale_operation}} =
             Bookmark.set(f.repo, "advance", {:commit, f.b1}, expected_operation: old.operation)

    assert {:ok, now} = Operation.current(f.repo)
    assert now == moved.operation
    assert F.git(f.git, ["for-each-ref", "--format=%(refname)", "refs/heads/advance"]) == ""
  end
end
