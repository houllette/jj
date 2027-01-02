defmodule JJ.EvidenceTest do
  use ExUnit.Case, async: true

  alias JJ.{Git, Operation, Revset}
  alias JJ.Internal.{GitRefs, Graph, Operations, Paths, Plan, Rewrite}
  alias JJ.TestFixture, as: F

  @moduletag :tmp_dir
  @moduletag backend: :cli
  setup {JJ.TestFixture, :use_backend}

  test "a failing Git probe blocks a CLI write", %{tmp_dir: dir} do
    broken = F.proxy_git(F.repo(dir), "exit 19")
    assert {:error, %{category: :not_repository, phase: :before}} = JJ.Git.import_refs(broken)
  end

  test "unrecognized stores, missing head metadata, and changed backing identities fail closed",
       %{tmp_dir: dir} do
    repo = F.repo(dir)
    metadata = Path.join(repo.root, ".jj/repo")
    File.rename!(Path.join(metadata, "op_heads/heads"), Path.join(metadata, "saved"))
    assert {:error, %{category: :unsupported_capability}} = Operation.current(repo)
    File.mkdir!(Path.join(metadata, "op_heads/heads"))
    assert {:error, %{category: :decode_failed}} = Operation.current(repo)
    File.write!(Path.join(metadata, "op_heads/type"), "future")
    assert {:error, %{category: :unsupported_capability}} = JJ.open(repo.root, F.options())
    File.write!(Path.join(metadata, "store/type"), "native")
    assert {:error, %{category: :unsupported_capability}} = JJ.open(repo.root, F.options())
    assert {:error, %{category: :not_repository}} = Operation.current(repo)
    other = F.repo(Path.join(dir, "second"))
    File.rename!(other.git_dir, other.git_dir <> ".old")
    F.bare(other.git_dir)
    assert {:error, %{category: :not_repository}} = Operation.current(other)
  end

  test "a wrong workspace and undecodable root cannot be used as a handle", %{tmp_dir: dir} do
    repo = F.repo(dir)

    for {answer, category} <- [
          {"printf '/\\n'", :not_repository},
          {"printf '\\377\\n'", :unsupported_path_encoding}
        ] do
      proxy =
        F.proxy(dir, F.jj_path(), """
        case " $* " in
          *" workspace root "*) #{answer}; exit 0 ;;
        esac
        """)

      assert {:error, %{category: ^category}} = JJ.open(repo.root, F.options(executable: proxy))
    end
  end

  test "post-init failure never hides a newly created store", %{tmp_dir: dir} do
    proxy =
      F.proxy(dir, F.jj_path(), ~S"""
      case " $* " in
        *" workspace root "*) exit 12 ;;
      esac
      """)

    path = Path.join(dir, "created")

    assert {:error, %{operation: :init, phase: :after, outcome: :applied}} =
             JJ.init(path, F.options(executable: proxy))

    assert {:ok, _} = JJ.open(path, F.options())

    wrong =
      F.proxy(dir, F.jj_path(), ~S"""
      case " $* " in
        *" git init "*) for arg in "$@"; do target=$arg; done
                         exec "$real" --no-pager git init --colocate "$target" ;;
      esac
      """)

    assert {:error, %{category: :unsafe_destination, outcome: :applied}} =
             JJ.init(Path.join(dir, "wrong"), F.options(executable: wrong))
  end

  test "unsupported Git formats and Git probe transport errors propagate", %{tmp_dir: dir} do
    backing = Path.join(dir, "foreign")
    F.run!("git", ["init", "--bare", "--object-format=sha256", "-q", backing])
    name = Path.join(dir, "target")

    assert {:error, %{category: :unsupported_capability}} =
             JJ.init(name, F.options(git_repo: backing))

    refute File.exists?(name)

    proxy =
      F.proxy(dir, System.find_executable("git"), ~S"""
      case " $* " in
        *" rev-parse "*) printf '%01024d' 0; exit 0 ;;
      esac
      """)

    assert {:error, %{category: :output_limit}} =
             JJ.init(name, F.options(git_repo: backing, git_executable: proxy, max_output: 512))

    refute File.exists?(name)
  end

  test "Git snapshots preserve annotated tags and symbolic refs, and reject malformed frames", %{
    tmp_dir: dir
  } do
    f = F.imported(dir)
    F.git(f.git, ["tag", "-a", "-m", "test", "tagged", f.b1.value])
    F.git(f.git, ["symbolic-ref", "refs/remotes/local/HEAD", "refs/heads/source"])
    assert {:ok, refs} = GitRefs.snapshot(f.repo)
    assert {:object, "tag", _} = refs["refs/tags/tagged"]
    assert {:symbolic, "refs/heads/source", _} = refs["refs/remotes/local/HEAD"]
    assert {:error, %{category: :output_limit}} = GitRefs.snapshot(%{f.repo | max_records: 1})
    invalid = F.proxy_git(f.repo, ~S"printf 'not a record'; exit 0")
    assert {:error, %{category: :decode_failed}} = GitRefs.snapshot(invalid)
    assert {:error, %{category: :decode_failed}} = Paths.check(invalid, [f.b1])
    raw = F.proxy_git(f.repo, ~S"printf 'refs/heads/\377\000%040d\000commit\000\n' 1; exit 0")
    assert {:error, %{category: :unsupported_path_encoding}} = GitRefs.snapshot(raw)
  end

  test "foreign, duplicate and missing graph evidence cannot establish identity", %{tmp_dir: dir} do
    f = F.imported(dir)
    {:ok, op} = Operation.current(f.repo)

    proxy =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" operation log "*) exec "$real" --no-pager --at-op=@- operation log -G -n 1 -T 'json({"id"=>id,"parents"=>parents.map(|p| p.id()),"user"=>user}) ++ "\n"' ;;
      esac
      """)

    assert {:error, %{category: :stale_operation}} = Operation.at(proxy, op)

    assert {:error, %{category: :stale_operation, before_operation: ^op}} =
             Operation.current(proxy)

    duplicate =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" --revisions=root() "*) "$real" "$@" ;;
      esac
      """)

    assert {:error, %{category: :decode_failed}} = Revset.query(duplicate, :root)

    absent =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" --revisions=all() "*|*" --revisions=ancestors(bookmarks()) "*) exit 0 ;;
      esac
      """)

    {:ok, view} = Operations.pin(absent)
    assert {:error, %{category: :decode_failed}} = Revset.query(view, :all)
    assert {:error, %{category: :decode_failed}} = Plan.graph(view)
    assert {:error, %{details: %{reason: :incomplete_ancestry}}} = Git.export_refs(absent)

    failed =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" --revisions=all() "*) exit 1 ;;
      esac
      """)

    {:ok, failed_view} = Operations.pin(failed)
    assert {:error, %{category: :command_failed}} = Graph.complete(failed_view, :all)

    omitted =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" --revisions=all() "*) "$real" "$@" | grep -v '"summary":"B1"'; exit 0 ;;
      esac
      """)

    assert {:error, %{category: :decode_failed, phase: :before}} =
             JJ.rebase(omitted, {:root, {:commit, f.b1}}, onto: {:commit, f.s})
  end

  test "a missing bookmark or change in the inventory stops ref exchange", %{tmp_dir: dir} do
    f = F.imported(dir)
    {:ok, _} = JJ.Bookmark.set(f.repo, "pending", {:commit, f.s})
    {:ok, op} = Operation.current(f.repo)

    missing =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" bookmark list "*) "$real" "$@" | grep -v '"name":"pending"'; exit 0 ;;
      esac
      """)

    assert {:error, %{details: %{reason: :incomplete_ancestry}}} = Git.export_refs(missing)
    assert {:error, %{category: :decode_failed}} = Git.import_refs(missing)
    assert {:ok, ^op} = Operation.current(f.repo)
    assert F.git(f.git, ["for-each-ref", "refs/heads/pending"]) == ""

    empty =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" --revisions=bookmarks()"*) exit 0 ;;
      esac
      """)

    assert {:error, %{category: :decode_failed, outcome: :unchanged}} = Git.import_refs(empty)
    assert {:ok, ^op} = Operation.current(f.repo)
  end

  test "well-formed rows must match the requested identity and visibility", %{tmp_dir: dir} do
    f = F.imported(dir)

    hidden =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" --revisions="*) "$real" "$@" | sed 's/"hidden":false/"hidden":true/'; exit 0 ;;
      esac
      """)

    assert {:error, %{category: :decode_failed}} = JJ.Conflict.list(hidden, {:commit, f.b1})
    assert {:ok, %{revisions: [%{hidden?: true}]}} = Revset.query(hidden, {:expression, "root()"})

    wrong =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" --revisions="*) "$real" "$@" | sed 's/"id":"[^"]*"/"id":"0000000000000000000000000000000000000001"/'; exit 0 ;;
      esac
      """)

    assert {:error, %{category: :decode_failed}} = JJ.Revision.resolve(wrong, {:commit, f.b1})

    assert {:error, %{category: :decode_failed}} =
             JJ.Revision.resolve(wrong, {:bookmark, "source"})

    empty =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" --revisions="*) exit 0 ;;
      esac
      """)

    assert {:error, %{category: :decode_failed}} =
             JJ.Revision.resolve(empty, {:bookmark, "source"})

    duplicate =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" bookmark list "*) "$real" "$@" ;;
      esac
      """)

    assert {:error, %{category: :decode_failed}} = JJ.Bookmark.list(duplicate)

    divergent =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" --revisions="*) "$real" "$@" | sed 's/"divergent":false/"divergent":true/'; exit 0 ;;
      esac
      """)

    assert {:error, %{category: :ambiguous_revision}} =
             JJ.Revision.resolve(divergent, {:change, f.import.identities[f.b1]})
  end

  test "partial correspondence never chooses among candidates or advertises clean history", %{
    tmp_dir: dir
  } do
    f = F.imported(dir)
    {:ok, view} = Operations.pin(f.repo)
    {:ok, plan} = Plan.prepare(view, {:root, {:commit, f.a1}}, {:commit, f.s})
    [a, b] = plan.selected
    keep = plan.all -- [a, b]
    missing = Rewrite.compare(plan, view, view, keep ++ [b], [])
    assert Enum.map(missing.unresolved, & &1.reason) == [:missing, :unverified_parent]
    assert missing.mapping == %{}
    refute missing.complete?
    assert is_nil(missing.conflicted?)

    wrong = Rewrite.compare(plan, view, view, plan.all, [])
    assert [%{reason: :parent_mismatch}, %{reason: :unverified_parent}] = wrong.unresolved
    duplicate = %{a | commit_id: f.s, divergent?: true}
    mixed = Rewrite.compare(plan, view, view, plan.all ++ [duplicate], [])
    assert [%{reason: :multiple, candidates: [_, _]} | _] = mixed.unresolved
    divergent = Rewrite.compare(plan, view, view, keep ++ [%{a | divergent?: true}], [])
    assert [%{reason: :divergent} | _] = divergent.unresolved

    siblings = Enum.reject(plan.all, &(&1.commit_id == f.s))
    changed = Rewrite.compare(plan, view, view, siblings, [])
    assert Enum.any?(changed.unresolved, &(&1.reason == :missing_sibling))

    sibling = Enum.find(keep, &(&1.commit_id == f.s))
    {:ok, unrelated} = JJ.CommitId.parse(String.duplicate("a", 40))
    added = Rewrite.compare(plan, view, view, plan.all ++ [%{sibling | commit_id: unrelated}], [])
    assert Enum.any?(added.unresolved, &(&1.reason == :unexpected_revision))
  end
end
