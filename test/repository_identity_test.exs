defmodule JJ.RepositoryIdentityTest do
  use ExUnit.Case, async: true, parameterize: [%{backend: :native}, %{backend: :cli}]

  setup {JJ.TestFixture, :use_backend}

  alias JJ.Internal.Identity
  alias JJ.Operation
  alias JJ.TestFixture, as: F

  @moduletag :tmp_dir

  test "initialization rejects a workspace replaced during discovery", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "workspace")
    F.run!(F.jj_path(), ["git", "init", "--no-colocate", Path.join(dir, "replacement")])

    # Let discovery inspect the original workspace, then replace it before
    # the adapter receives the successful operation record.
    proxy =
      F.proxy(dir, F.jj_path(), ~S"""
      case " $* " in
        *" operation log "*)
          "$real" "$@" || exit 1
          cd .. && mv workspace retired && mv replacement workspace
          exit $? ;;
      esac
      """)

    assert {:error,
            %{operation: :init, category: :unsafe_destination, phase: :after, outcome: :applied}} =
             JJ.init(path, F.options(backend: :cli, executable: proxy))

    refute File.exists?(Path.join(path, ".jj/repo/jj-elixir-id"))
    assert {:ok, _} = JJ.open(path, F.options())
  end

  test "a retired handle cannot read the next workspace at the same location", %{tmp_dir: dir} do
    path = Path.join(dir, "disposable")
    assert {:ok, old} = JJ.init(path, F.options())
    assert {:ok, operation} = Operation.current(old)
    assert {:ok, view} = Operation.at(old, operation)
    File.rm_rf!(path)
    assert {:ok, fresh} = JJ.init(path, F.options())
    refute old.id == fresh.id
    assert {:error, %{category: :not_repository}} = Operation.current(old)
    assert {:error, %{category: :not_repository}} = JJ.Revset.query(view, :root)
    assert {:error, %{category: :stale_operation}} = Operation.at(fresh, operation)
    assert {:ok, ^fresh} = JJ.open(path, F.options())
  end

  test "changing only the generation invalidates handles independently of inode reuse", %{
    tmp_dir: dir
  } do
    repo = F.repo(dir)
    marker = Path.join(repo.root, ".jj/repo/jj-elixir-id")
    generation = File.read!(marker)
    assert byte_size(generation) == 32
    assert {:ok, op} = Operation.current(repo)

    File.write!(marker, :crypto.exor(generation, :binary.copy(<<1>>, 32)))
    assert {:ok, next} = JJ.open(repo.root, F.options())
    refute repo.id == next.id
    assert {:error, %{category: :not_repository}} = Operation.current(repo)
    assert {:error, %{category: :stale_operation}} = Operation.at(next, op)

    assert {:error, %{category: :not_repository, phase: :before, outcome: :unchanged}} =
             JJ.Git.import_refs(repo)

    assert {:error, %{category: :stale_operation, phase: :before, outcome: :unchanged}} =
             JJ.Git.import_refs(next, expected_operation: op)

    assert {:ok, current} = Operation.current(next)
    assert op.value == current.value
  end

  test "an existing marker is never overwritten and malformed metadata fails closed", %{
    tmp_dir: dir
  } do
    repo = F.repo(dir)
    marker = Path.join(repo.root, ".jj/repo/jj-elixir-id")
    previous = File.read!(marker)

    assert {:error, %{category: :unsafe_destination, phase: :after, outcome: :applied}} =
             Identity.initialize(repo)

    assert File.read!(marker) == previous

    for bytes <- ["truncated", previous <> <<0>>] do
      File.write!(marker, bytes)
      assert {:error, %{category: :not_repository}} = JJ.open(repo.root, F.options())
      assert {:error, %{category: :not_repository}} = Operation.current(repo)
    end

    File.rm!(marker)
    copy = Path.join(dir, "copy")
    File.write!(copy, previous)
    File.ln_s!(copy, marker)
    assert {:error, %{category: :not_repository}} = JJ.open(repo.root, F.options())
    assert {:error, %{category: :not_repository}} = Operation.current(repo)
  end

  test "opening a workspace created outside the adapter never adds metadata", %{tmp_dir: dir} do
    path = Path.join(dir, "external")
    F.run!(F.jj_path(), ["git", "init", "--no-colocate", path])
    marker = Path.join(path, ".jj/repo/jj-elixir-id")
    assert {:ok, repo} = JJ.open(path, F.options())
    assert {:ok, ^repo} = JJ.open(path, F.options())
    assert {:ok, _} = Operation.current(repo)
    refute File.exists?(marker)
  end

  test "a marker created after discovery survives an attempted initialization", %{tmp_dir: dir} do
    path = Path.join(dir, "external")
    F.run!(F.jj_path(), ["git", "init", "--no-colocate", path])
    assert {:ok, unmarked} = JJ.open(path, F.options())
    marker = Path.join(path, ".jj/repo/jj-elixir-id")
    previous = :crypto.strong_rand_bytes(32)
    File.write!(marker, previous)

    assert {:error, %{category: :unsafe_destination, phase: :after, outcome: :applied}} =
             Identity.initialize(unmarked)

    assert File.read!(marker) == previous
    assert {:error, %{category: :not_repository}} = Operation.current(unmarked)
  end
end
