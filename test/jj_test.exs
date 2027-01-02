defmodule JJTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  setup %{tmp_dir: directory} do
    original_path = System.fetch_env!("PATH")
    on_exit(fn -> System.put_env("PATH", original_path) end)
    System.put_env("PATH", directory)
    :ok
  end

  test "finds jj on PATH", %{tmp_dir: directory} do
    executable = Path.join(directory, "jj")
    File.write!(executable, "#!/bin/sh\n")
    File.chmod!(executable, 0o755)

    assert JJ.executable() == executable
  end

  test "returns nil when jj is unavailable" do
    assert JJ.executable() == nil
  end

  test "disabling the NIF never silently invokes the CLI", %{tmp_dir: directory} do
    original = Application.get_env(:jj, :build_native)

    on_exit(fn ->
      if is_nil(original),
        do: Application.delete_env(:jj, :build_native),
        else: Application.put_env(:jj, :build_native, original)
    end)

    Application.put_env(:jj, :build_native, false)
    assert {:error, %{category: :unsupported_capability, phase: :probe}} = JJ.init(directory)
    assert File.ls!(directory) == []
  end

  test "the default backend requires neither executable", %{tmp_dir: dir} do
    path = Path.join(dir, "repo")
    refute System.find_executable("jj")
    refute System.find_executable("git")
    assert {:ok, repo} = JJ.init(path)
    assert repo.backend == JJ.Internal.Native
    assert is_nil(repo.executable) and is_nil(repo.git_executable) and is_nil(repo.git_version)
    assert {:ok, ^repo} = JJ.open(path)
    assert {:ok, ^repo} = JJ.open(path, backend: :native)
    assert {:ok, %{revisions: [tip]}} = JJ.Revset.query(repo, {:expression, "@"})
    assert tip.author == "JJ"
    assert {:ok, _} = JJ.Bookmark.set(repo, "example", {:commit, tip.commit_id})
    assert {:ok, %{refs_after: %{"refs/heads/example" => id}}} = JJ.Git.export_refs(repo)
    assert id == tip.commit_id
    assert {:ok, _} = JJ.Git.import_refs(repo)
    assert {:error, %{category: :executable_missing}} = JJ.open(path, backend: :cli)
  end
end
