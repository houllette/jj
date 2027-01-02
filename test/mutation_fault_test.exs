defmodule JJ.MutationFaultTest do
  use ExUnit.Case, async: true

  alias JJ.{Bookmark, Git, Operation, Revision}
  alias JJ.TestFixture, as: F

  @moduletag :tmp_dir
  @moduletag backend: :cli
  setup {JJ.TestFixture, :use_backend}

  test "an interrupted write with no attributable operation is unknown and never retried", %{
    tmp_dir: dir
  } do
    f = F.imported(dir)

    repo =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" rebase "*) echo attempt >> attempts; exec /bin/sleep 30 ;;
      esac
      """)

    assert {:error, error} =
             JJ.rebase(%{repo | timeout: 1_000}, {:root, {:commit, f.b1}}, onto: {:commit, f.a2})

    assert error.category == :timeout
    assert error.outcome == :unknown
    assert error.phase == :execute
    assert error.before_operation == f.import.after_operation
    assert error.after_operation == error.before_operation
    assert File.read!(Path.join(repo.root, "attempts")) == "attempt\n"
  end

  test "failure after jj writes retains the authoritative operation", %{tmp_dir: dir} do
    f = F.imported(dir)

    repo =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" rebase "*) "$real" "$@" || exit 1; exit 31 ;;
      esac
      """)

    assert {:error, error} = JJ.rebase(repo, {:root, {:commit, f.b1}}, onto: {:commit, f.a2})
    assert error.category == :command_failed
    assert error.exit_status == 31
    assert error.outcome == :applied
    assert error.before_operation == f.import.after_operation
    assert {:ok, current} = Operation.current(f.repo)
    assert error.after_operation == current
    refute current == error.before_operation
    assert {:ok, moved} = Revision.resolve(f.repo, {:bookmark, "source"})
    assert moved.parent_ids == [f.a2]
  end

  test "successful write with corrupt graph inspection is never a clean rewrite", %{tmp_dir: dir} do
    f = F.imported(dir)

    repo =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" rebase "*) "$real" "$@" || exit 1; touch done; exit 0 ;;
        *" --revisions=all() "*) if [ -f done ]; then printf '{}\n'; exit 0; fi ;;
      esac
      """)

    assert {:error, error} = JJ.rebase(repo, {:root, {:commit, f.b1}}, onto: {:commit, f.a2})
    assert error.category == :decode_failed
    assert error.outcome == :applied
    assert error.phase == :after
    assert error.before_operation == f.import.after_operation
    assert {:ok, current} = Operation.current(f.repo)
    assert error.after_operation == current
  end

  test "unowned operation, missing evidence and failed observation have distinct phases", %{
    tmp_dir: dir
  } do
    f = F.imported(dir)

    repo =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" bookmark set "*) export JJ_OP_USERNAME=other ;;
      esac
      """)

    assert {:error, %{category: :divergent_operations, outcome: :unknown, phase: :after}} =
             Bookmark.set(repo, "external", {:commit, f.a1})

    silent =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" bookmark set "*) exit 0 ;;
      esac
      """)

    assert {:error, %{category: :incomplete_mapping, phase: :after, outcome: :unchanged}} =
             Bookmark.set(silent, "ignored", {:commit, f.b1})

    broken =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" bookmark set "*) "$real" "$@" || exit 1; touch broken; exit 0 ;;
        *" operation log "*) if [ -f broken ]; then exit 8; fi ;;
      esac
      """)

    assert {:error,
            %{category: :command_failed, phase: :after, outcome: :unknown, after_operation: nil}} =
             Bookmark.set(broken, "moved", {:commit, f.b1})

    both =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" bookmark set "*) touch lost; exit 5 ;;
        *" operation log "*) if [ -f lost ]; then exit 6; fi ;;
      esac
      """)

    assert {:error,
            %{exit_status: 5, outcome: :unknown, details: %{observation: %{exit_status: 6}}}} =
             Bookmark.set(both, "lost", {:commit, f.a1})
  end

  test "failed export inspection retains available refs and operation IDs", %{tmp_dir: dir} do
    f = F.imported(dir)
    {:ok, ref} = Bookmark.set(f.repo, "result", {:commit, f.b1})
    repo = fail_next_snapshot(f.repo)

    assert {:error, error} = Git.export_refs(repo)
    assert error.category == :command_failed
    assert error.phase == :after
    assert error.operation == :export_refs
    assert error.outcome == :applied
    assert error.before_operation == ref.operation
    assert error.after_operation != nil
    assert error.details.expected["refs/heads/result"] == f.b1
    refute Map.has_key?(error.details.refs_before, "refs/heads/result")
    assert F.git(f.git, ["rev-parse", "result"]) == f.b1.value <> "\n"
  end

  test "failed export attempts still measure residual effects when possible", %{tmp_dir: dir} do
    f = F.imported(dir)

    repo =
      F.proxy_jj(f.repo, ~S"""
      case " $* " in
        *" git export "*) exit 17 ;;
      esac
      """)

    assert {:error, error} = Git.export_refs(repo)
    assert error.exit_status == 17
    assert error.outcome == :unknown
    assert error.details.changes == %{}
    assert error.details.refs_before == error.details.refs_after
    assert {:error, lost} = Git.export_refs(fail_next_snapshot(repo))
    assert lost.exit_status == 17
    assert lost.details.inspection.exit_status == 9
  end

  defp fail_next_snapshot(repo) do
    F.proxy_git(repo, ~S"""
    case " $* " in
      *" for-each-ref "*)
        if [ -f snapshot ]; then exit 9; fi
        touch snapshot ;;
    esac
    """)
  end
end
