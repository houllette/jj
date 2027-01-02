defmodule JJ.TransportTest do
  use ExUnit.Case, async: true
  alias JJ.{Bookmark, Change, Git, Operation, Revision, Tree}
  alias JJ.Git.{Remote, Tag}
  alias JJ.TestFixture, as: F

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    origin = F.graph(dir)
    {:ok, remote} = Remote.new("origin", origin.git)
    %{origin: origin, remote: remote, repo: F.repo(Path.join(dir, "client"))}
  end

  test "an endpoint is explicit and validated again before dispatch", %{remote: remote, repo: r} do
    assert JJ.capabilities(r).remote_transport
    refute inspect(remote) =~ remote.location
    assert {:ok, %Remote{}} = Remote.new("a", "https://example.org/repo.git")
    assert {:ok, %Remote{}} = Remote.new("b", "ssh://git@example.org:2222/project")

    for {name, url} <- [
          {"git", remote.location},
          {"a/b", remote.location},
          {"origin", "https://name:secret@example.org/repo"},
          {"origin", "relative"},
          {"origin", "http://example.org/repo"},
          {"origin", "--upload-pack=foo"},
          {"origin", "ssh://-oProxyCommand=bad/foo"},
          {"origin", "git@host:path"}
        ] do
      assert {:error, %{category: :invalid_options}} = Remote.new(name, url)
    end

    for req <- [[], [tags: ["a", "a"]], [bookmarks: ["*"]], [bookmarks: ["HEAD"]]] do
      assert {:error, %{category: :invalid_options}} = Git.remote_refs(r, remote, req)
    end

    assert {:error, %{category: :invalid_options}} = Git.fetch(r, :bad, bookmarks: ["a"])

    assert {:error, %{category: :invalid_options}} =
             Git.fetch(r, %{remote | location: "invalid"}, tags: ["v1"])

    assert {:error, %{category: :executable_missing}} =
             Git.fetch(r, %{remote | git_executable: "/missing/git"}, bookmarks: ["a"])

    assert {:ok, cli} = JJ.open(r.root, F.options(backend: :cli))
    assert {:error, %{category: :unsupported_capability}} = Git.fetch(cli, remote, tags: ["v1"])
  end

  test "selective fetch imports only requested names and supports annotated remote tags",
       %{origin: f, remote: remote, repo: r} do
    F.git(f.git, ["tag", "-a", "-m", "annotation", "release", f.s.value])

    assert {:ok, refs} =
             Git.remote_refs(r, remote, bookmarks: ["source", "absent"], tags: ["release"])

    assert map_size(refs) == 2
    assert refs["refs/heads/source"] == f.b1
    assert {:object, "tag", _} = refs["refs/tags/release"]
    assert {:ok, start} = Operation.current(r)
    assert {:ok, report} = Git.fetch(r, remote, bookmarks: ["source"], tags: ["release"])
    assert report.before_operation == start
    assert [%Bookmark{name: "source", remote: "origin", tracked?: false}] = report.bookmarks
    assert [%Tag{name: "release", remote: "origin", tracked?: false}] = report.tags
    assert {:ok, revision} = Revision.resolve(r, {:tag, "release", "origin"})
    assert revision.commit_id == f.s
    assert {:ok, "independent\n"} = Tree.read_file(r, {:tag, "release", "origin"}, "sibling")
    assert {:ok, _} = Tag.track(r, "release", "origin")
    assert {:ok, _} = Tag.untrack(r, "release", "origin")
    assert {:ok, local} = Revision.resolve(r, {:tag, "release"})
    assert local.commit_id == f.s
    assert {:ok, git_refs} = Git.refs(r)
    assert git_refs == %{"refs/remotes/origin/source" => f.b1}

    assert {:error, %{category: :stale_operation}} =
             Git.fetch(r, remote, bookmarks: ["source"], expected_operation: start)

    assert {:ok, again} =
             Git.fetch(r, remote, bookmarks: ["source"], tags: ["release"], track: true)

    assert Enum.any?(again.bookmarks, &(&1.name == "source" and &1.remote == nil))
    assert Enum.any?(again.tags, &(&1.remote == "origin" and &1.tracked?))
    assert {:ok, _} = Git.import_refs(r)
    assert {:ok, _} = Revision.resolve(r, {:tag, "release", "origin"})
  end

  test "a fresh clone can push a new commit, create and delete a lightweight tag and refuse stale leases",
       %{origin: f, remote: remote, tmp_dir: dir} do
    dest = Path.join(dir, "cloned")

    assert {:ok, r} =
             Git.clone(remote, dest,
               bookmarks: ["source"],
               init: [author: {"Dev", "dev@example.invalid"}]
             )

    assert {:ok, _} = Revision.resolve(r, {:bookmark, "source"})
    refute File.exists?(Path.join(dest, "caller.txt"))

    assert {:ok, c} =
             Change.create(r,
               parents: [{:bookmark, "source"}],
               edits: [{:put, "output", "ok"}],
               bookmark: "source"
             )

    assert {:ok, pin} = Tag.set(r, "version", {:bookmark, "source"})

    desired = [
      bookmarks: %{"source" => c.commit_id},
      tags: %{"version" => c.commit_id},
      expected_refs: %{"refs/heads/source" => f.b1, "refs/tags/version" => nil},
      expected_operation: pin
    ]

    assert {:ok, %{before_operation: ^pin, after_operation: ^pin} = report} =
             Git.push(r, remote, desired)

    assert map_size(report.changes) == 2
    assert F.git(f.git, ["show", "refs/tags/version:output"]) == "ok"

    assert {:error, %{outcome: :unchanged, details: %{reason: :unexpected_remote_refs}}} =
             Git.push(r, remote, desired)

    assert {:ok, _} = Tag.delete(r, "version")

    assert {:ok, removed} =
             Git.push(r, remote,
               tags: %{"version" => nil},
               expected_refs: %{"refs/tags/version" => c.commit_id}
             )

    assert removed.refs_after == %{}
    assert {:ok, _} = Git.fetch(r, remote, bookmarks: ["source"])
    assert {:ok, new} = Revision.resolve(r, {:bookmark, "source", "origin"})
    assert new.commit_id == c.commit_id
  end

  test "clone rejects unsafe options and records initialization when a download fails", %{
    tmp_dir: dir,
    remote: remote
  } do
    path = Path.join(dir, "new")

    assert {:error, %{category: :invalid_options}} =
             Git.clone(remote, path, tags: ["x"], init: [colocate: true])

    assert {:error, %{category: :invalid_options}} = Git.clone(remote, path, bookmarks: [])

    assert {:error, %{category: :invalid_options}} =
             Git.clone(remote, path, tags: ["x"], init: [author: "bad"])

    assert {:error, %{category: :executable_missing, outcome: :unchanged}} =
             Git.clone(%{remote | git_executable: "/missing/git"}, path, bookmarks: ["source"])

    refute File.exists?(path)

    assert {:error, %{outcome: :applied, details: %{initialized: true}}} =
             Git.clone(remote, path, bookmarks: ["missing"])

    assert {:ok, _} = JJ.open(path)
  end

  test "transport failures carry evidence of the last completed step", %{
    tmp_dir: dir,
    remote: remote,
    repo: r
  } do
    git = System.find_executable("git")
    fake = fn body -> %{remote | git_executable: F.proxy(dir, git, body)} end
    old = fake.("if [ \"$1\" = --version ]; then echo 'git version 1'; exit 0; fi")

    assert {:error, %{category: :unsupported_version}} =
             Git.remote_refs(r, old, bookmarks: ["source"])

    bad = fake.("case \"$*\" in *ls-remote*) echo malformed; exit 0;; esac")
    assert {:error, %{category: :decode_failed}} = Git.remote_refs(r, bad, bookmarks: ["source"])

    assert {:error, %{category: :output_limit}} =
             Git.remote_refs(%{r | max_records: 1}, remote, bookmarks: ["sibling", "source"])

    {:ok, _} = Git.fetch(r, remote, bookmarks: ["source"], track: true)
    assert {:ok, rev} = Revision.resolve(r, {:bookmark, "source"})
    assert {:ok, _} = Bookmark.set(r, "new", {:commit, rev.commit_id})
    refusing = fake.("case \"$*\" in *' push '*) exit 8;; esac")

    assert {:error, %{operation: :remote_transport, outcome: :unknown, exit_status: 8}} =
             Git.push(r, refusing,
               bookmarks: %{"new" => rev.commit_id},
               expected_refs: %{"refs/heads/new" => nil}
             )

    timed =
      fake.(~S"""
      case "$*" in
        *' ls-remote '*) echo checked >> observed ;;
        *' push '*) sleep 10 ;;
      esac
      """)

    assert {:error, %{category: :timeout, details: %{inspection: :timeout, refs_before: refs}}} =
             Git.push(%{r | timeout: 1500}, timed,
               bookmarks: %{"new" => rev.commit_id},
               expected_refs: %{"refs/heads/new" => nil}
             )

    assert refs == %{}
    assert File.read!(Path.join(r.root, "observed")) == "checked\n"

    race =
      fake.(
        ~S[case "$*" in *' fetch '*) "$real" "$@" || exit 9; touch .jj/repo/config-id; exit 0;; esac]
      )

    assert {:error, %{outcome: :unknown, details: %{downloaded: true}}} =
             Git.fetch(r, race, bookmarks: ["sibling"])
  end
end
