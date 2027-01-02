defmodule JJ.ReferenceTest do
  use ExUnit.Case, async: true
  alias JJ.{Bookmark, Git, Operation, Revision, Revset}
  alias JJ.Git.Tag
  alias JJ.Internal.{ExportHead, Result}
  alias JJ.TestFixture, as: F

  @moduletag :tmp_dir

  test "selective exports honor old and new values, keeping other edits private", %{tmp_dir: dir} do
    f = F.imported(dir)
    r = f.repo
    {:ok, before} = Operation.current(r)
    assert {:ok, tag_op} = Tag.set(r, "v1", {:bookmark, "source"}, expected_operation: before)
    assert {:ok, [%Tag{name: "v1", operation: ^tag_op}]} = Tag.list(r)
    assert {:ok, v1} = Revision.resolve(r, {:tag, "v1"})
    assert v1.commit_id == f.b1
    assert {:ok, %{revisions: [^v1]}} = Revset.query(r, {:tag, "v1"})
    assert {:ok, _} = Bookmark.rename(r, "sibling", "review", expected_target: f.s)
    assert {:ok, _} = Bookmark.delete(r, "destination")
    assert {:ok, old} = Git.refs(r)

    opts = [
      bookmarks: %{"review" => f.s, "sibling" => nil},
      tags: %{"v1" => f.b1},
      expected_refs: %{
        "refs/heads/review" => nil,
        "refs/heads/sibling" => f.s,
        "refs/tags/v1" => nil
      }
    ]

    assert {:error, %{category: :stale_operation}} =
             Git.export_selected(r, [expected_operation: before] ++ opts)

    assert {:ok, %{refs_before: ^old} = report} = Git.export_selected(r, opts)

    assert report.changes == %{
             "refs/heads/review" => {nil, f.s},
             "refs/heads/sibling" => {f.s, nil},
             "refs/tags/v1" => {nil, f.b1}
           }

    assert report.refs_after["refs/heads/destination"] == f.a2
    assert F.git(f.git, ["rev-parse", "refs/tags/v1"]) == f.b1.value <> "\n"
    assert {:ok, _} = Tag.delete(r, "v1", expected_target: f.b1)

    assert {:ok, removed} =
             Git.export_selected(r,
               tags: %{"v1" => nil},
               expected_refs: %{"refs/tags/v1" => f.b1}
             )

    assert removed.changes == %{"refs/tags/v1" => {f.b1, nil}}
    assert [] == F.git(f.git, ["tag", "--list"]) |> String.split()
    assert {:ok, view} = Operation.at(r, tag_op)
    assert {:ok, ^v1} = Revision.resolve(view, {:tag, "v1"})
    assert {:error, %{category: :missing_revision}} = Revision.resolve(r, {:tag, "v1"})
  end

  test "guarded tag moves, rename, and local errors", %{tmp_dir: dir} do
    f = F.imported(dir)
    r = f.repo
    {:ok, root} = JJ.CommitId.parse(String.duplicate("0", 40))
    assert {:error, %{details: %{reason: :root_target}}} = Tag.set(r, "v1", {:commit, root})
    assert {:ok, _} = Tag.set(r, "v1", {:commit, f.m})
    assert {:error, %{details: %{reason: :target_exists}}} = Tag.set(r, "v1", {:commit, f.a2})

    assert {:error, %{details: %{reason: :unexpected_target}}} =
             Tag.delete(r, "v1", expected_target: f.s)

    assert {:ok, _} = Tag.set(r, "v1", {:commit, f.a2}, expected_target: f.m)
    assert {:ok, _} = Tag.rename(r, "v1", "v2")
    assert {:ok, [%{name: "v2", targets: [target]}]} = Tag.list(r)
    assert target == f.a2
    assert {:error, %{details: %{reason: :missing_local_ref}}} = Tag.delete(r, "v1")
    assert {:error, %{category: :not_conflicted}} = Tag.resolve(r, "v2", {:commit, f.b1})

    assert {:error, %{details: %{reason: :target_exists}}} =
             Bookmark.rename(r, "sibling", "source")

    assert {:error, %{category: :invalid_selector}} = Tag.rename(r, "v2", "../v3")
    assert {:error, %{details: %{reason: :invalid_remote}}} = Tag.untrack(r, "v2", "git")
    assert {:error, %{details: %{reason: :missing_remote_ref}}} = Tag.track(r, "v2", "origin")
    assert {:error, %{category: :invalid_selector}} = Revision.resolve(r, {:tag, "v2", ""})
    assert {:ok, cli} = JJ.open(r.root, F.options(backend: :cli))
    assert {:ok, [%{name: "v2"}]} = Tag.list(cli)
    assert {:ok, %{commit_id: ^target}} = Revision.resolve(cli, {:tag, "v2"})
    assert {:error, %{category: :unsupported_capability}} = Tag.delete(cli, "v2")
    assert {:error, %{category: :unsupported_capability}} = Git.export_selected(cli, [])
  end

  test "tracking merges divergent names and callers explicitly resolve the local ref", %{
    tmp_dir: dir
  } do
    f = F.graph(dir)
    r = f.repo
    F.git(f.git, ["update-ref", "refs/remotes/origin/source", f.s.value])
    assert {:ok, _} = Git.import_refs(r)
    assert {:ok, remote} = Revision.resolve(r, {:bookmark, "source", "origin"})
    assert remote.commit_id == f.s
    assert {:ok, tracked} = Bookmark.track(r, "source", "origin")
    assert {:ok, refs} = Bookmark.list(r)
    assert Enum.any?(refs, &(&1.name == "source" and &1.remote == "origin" and &1.tracked?))
    assert {:error, %{category: :ambiguous_revision}} = Bookmark.delete(r, "source")

    assert {:ok, _} =
             Bookmark.resolve(r, "source", {:bookmark, "source", "origin"},
               expected_operation: tracked
             )

    assert {:ok, _} = Bookmark.untrack(r, "source", "origin")
    assert {:ok, local} = Revision.resolve(r, {:bookmark, "source"})
    assert local.commit_id == f.s
    assert {:ok, refs} = Bookmark.list(r)
    assert Enum.any?(refs, &(&1.name == "source" and &1.remote == "origin" and not &1.tracked?))
  end

  test "selected export checks pending imports and both manifests before moving any refs", %{
    tmp_dir: dir
  } do
    f = F.imported(dir)
    r = f.repo
    assert {:error, %{details: %{reason: :incomplete_manifest}}} = Git.export_selected(r, [])
    assert {:error, %{category: :invalid_options}} = Git.export_selected(r, bookmarks: ["source"])
    assert {:error, %{category: :invalid_options}} = Git.export_selected(r, tags: %{"?" => nil})

    assert {:error, %{category: :invalid_options}} =
             Git.export_selected(r, bookmarks: %{"HEAD" => f.b1})

    assert {:error, %{details: %{reason: :unexpected_local_target}}} =
             Git.export_selected(r,
               bookmarks: %{"source" => f.s},
               expected_refs: %{"refs/heads/source" => f.b1}
             )

    assert {:error, %{details: %{reason: :unexpected_git_ref}}} =
             Git.export_selected(r,
               bookmarks: %{"source" => f.b1},
               expected_refs: %{"refs/heads/source" => nil}
             )

    F.point(f.git, "source", f.s)

    assert {:error, %{details: %{reason: :import_required}}} =
             Git.export_selected(r,
               bookmarks: %{"source" => f.b1},
               expected_refs: %{"refs/heads/source" => f.s}
             )

    assert {:ok, observed} = Git.refs(r)
    assert observed["refs/heads/source"] == f.s
  end

  test "a partial selective export keeps the exact observed evidence", %{tmp_dir: dir} do
    f = F.imported(dir)
    r = f.repo
    assert {:ok, _} = Bookmark.set(r, "free", {:commit, f.s})
    assert {:ok, _} = Bookmark.set(r, "busy", {:commit, f.b1})
    File.write!(Path.join(f.git, "refs/heads/busy.lock"), "locked")

    assert {:error, %{category: :export_incomplete, outcome: :applied, details: facts}} =
             Git.export_selected(r,
               bookmarks: %{"free" => f.s, "busy" => f.b1},
               expected_refs: %{"refs/heads/free" => nil, "refs/heads/busy" => nil}
             )

    assert facts.changes == %{"refs/heads/free" => {nil, f.s}}
    assert facts.unexpected == %{"refs/heads/busy" => {f.b1, nil}}
  end

  test "a tag changed independently on two operation heads requires an explicit resolution", %{
    tmp_dir: dir
  } do
    f = F.imported(dir)
    r = f.repo
    {:ok, base} = Operation.current(r)

    for target <- ["source", "sibling"] do
      F.jj(r, ["--at-operation=" <> base.value, "tag", "set", "-r", target, "release"])
    end

    assert {:ok, heads} = Operation.heads(r)
    assert {:ok, merged} = Operation.reconcile(r, heads)
    assert {:error, %{category: :ambiguous_revision}} = Revision.resolve(r, {:tag, "release"})
    assert {:error, %{category: :not_conflicted}} = Bookmark.resolve(r, "source", {:commit, f.s})
    assert {:ok, _} = Tag.resolve(r, "release", {:commit, f.s}, expected_operation: merged)
    assert {:ok, resolved} = Revision.resolve(r, {:tag, "release"})
    assert resolved.commit_id == f.s
  end

  test "selected exports preserve the default branch and leave a detached HEAD alone", %{
    tmp_dir: dir
  } do
    r = F.repo(dir)
    git = r.git_dir
    F.git(git, ["symbolic-ref", "HEAD", "refs/heads/ship"])
    {:ok, c} = JJ.Change.create(r, parents: [:root], bookmark: "ship")
    opts = [bookmarks: %{"ship" => c.commit_id}, expected_refs: %{"refs/heads/ship" => nil}]
    assert {:ok, _} = Git.export_selected(r, opts)
    assert F.git(git, ["symbolic-ref", "HEAD"]) == "refs/heads/ship\n"
    assert {:ok, _} = Bookmark.delete(r, "ship")

    assert {:ok, _} =
             Git.export_selected(r,
               bookmarks: %{"ship" => nil},
               expected_refs: %{"refs/heads/ship" => c.commit_id}
             )

    assert F.git(git, ["symbolic-ref", "HEAD"]) == "refs/heads/ship\n"
    F.git(git, ["fsck", "--full"])
    F.git(git, ["update-ref", "--no-deref", "HEAD", c.commit_id.value])
    assert {:ok, _} = Bookmark.set(r, "ship", {:commit, c.commit_id})
    assert {:ok, _} = Git.export_selected(r, opts)
    assert File.read!(Path.join(git, "HEAD")) == c.commit_id.value <> "\n"
  end

  test "a failed HEAD update never clobbers another writer or their lock", %{tmp_dir: dir} do
    r = F.repo(dir)
    {:ok, c} = JJ.Change.create(r, parents: [:root])
    {:ok, view} = Operation.at(r, c.after_operation)
    path = Path.join(r.git_dir, "HEAD")
    original = "ref: refs/heads/ship\n"
    detached = "ref: refs/jj/root\n"
    other = "ref: refs/heads/other\n"
    expected = %{"refs/heads/ship" => c.commit_id}

    run = fn after_write, result ->
      File.write!(path, original)

      ExportHead.run(view, %{}, expected, fn ->
        File.write!(path, after_write)
        result
      end)
    end

    assert {:ok, ^view} = run.(original, {:ok, view})

    assert {:error, %{category: :export_incomplete, details: %{reason: :git_head_changed}}} =
             run.(other, {:ok, view})

    assert File.read!(path) == other
    refute File.exists?(path <> ".lock")
    error = Result.error(:export_refs, :timeout, :execute, outcome: :unknown)
    assert {:error, %{details: %{git_head_changed: true}}} = run.(detached, error)
    assert File.read!(path) == detached
    assert ^error = run.(original, error)

    File.write!(path <> ".lock", "another writer")
    assert {:error, %{category: :export_incomplete}} = run.(detached, {:ok, view})
    assert File.read!(path <> ".lock") == "another writer"
    assert File.read!(path) == detached
    File.rm!(path)

    assert {:error, %{outcome: :unchanged, details: %{reason: :unreadable_git_head}}} =
             ExportHead.run(view, %{}, expected, fn -> flunk("write started") end)
  end
end
