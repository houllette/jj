defmodule JJ.TestFixture do
  @moduledoc false

  alias JJ.CommitId

  @environment [
    {"GIT_CONFIG_NOSYSTEM", "1"},
    {"GIT_CONFIG_GLOBAL", "/dev/null"},
    {"GIT_TERMINAL_PROMPT", "0"},
    {"GIT_EDITOR", "/usr/bin/false"},
    {"GIT_SEQUENCE_EDITOR", "/usr/bin/false"},
    {"GIT_ALLOW_PROTOCOL", "file"},
    {"GIT_AUTHOR_NAME", "Fixture"},
    {"GIT_AUTHOR_EMAIL", "fixture@example.invalid"},
    {"GIT_COMMITTER_NAME", "Fixture"},
    {"GIT_COMMITTER_EMAIL", "fixture@example.invalid"},
    {"GIT_AUTHOR_DATE", "2001-02-03T04:05:06+0000"},
    {"GIT_COMMITTER_DATE", "2001-02-03T04:05:06+0000"},
    {"GIT_DIR", nil},
    {"GIT_COMMON_DIR", nil},
    {"GIT_WORK_TREE", nil},
    {"GIT_DEFAULT_HASH", "sha1"},
    {"GIT_OBJECT_DIRECTORY", nil},
    {"GIT_ALTERNATE_OBJECT_DIRECTORIES", nil},
    {"GIT_TEMPLATE_DIR", nil},
    {"GIT_NAMESPACE", nil},
    {"GIT_CONFIG_PARAMETERS", nil},
    {"GIT_INDEX_FILE", nil},
    {"GIT_CONFIG_COUNT", "1"},
    {"GIT_CONFIG_KEY_0", "core.hooksPath"},
    {"GIT_CONFIG_VALUE_0", "/dev/null"},
    {"JJ_CONFIG", "/dev/null"},
    {"JJ_USER", "Fixture"},
    {"JJ_EMAIL", "fixture@example.invalid"},
    {"JJ_EDITOR", "/usr/bin/false"},
    {"PAGER", "cat"},
    {"LC_ALL", "C"}
  ]

  def jj_path do
    System.get_env("JJ_EXECUTABLE") || System.find_executable("jj") || Path.expand("tmp/tools/jj")
  end

  # Backend choice is local to the ExUnit test process. Real CLI commands
  # still supply independent Git and jj observations for both parameter sets.
  def use_backend(%{backend: backend}) do
    Process.put(__MODULE__, backend)
    :ok
  end

  def options(extra \\ []) do
    backend = Keyword.get(extra, :backend, Process.get(__MODULE__, :native))
    options = [author: {"Fixture", "fixture@example.invalid"}]

    options =
      if backend == :cli, do: [backend: :cli, executable: jj_path()] ++ options, else: options

    Keyword.merge(options, extra)
  end

  # Only test doubles use shell scripts. Real arguments are always forwarded
  # as individual strings, including the literal revset/template arguments.
  def proxy(dir, executable, body) do
    id = Integer.to_string(System.unique_integer([:positive]))
    script = Path.join(dir, "proxy-" <> id)
    File.ln_s!(executable, script <> ".real")
    File.write!(script, "#!/bin/sh\nreal=\"$0.real\"\n" <> body <> "\nexec \"$real\" \"$@\"\n")
    File.chmod!(script, 0o755)
    script
  end

  def proxy_jj(repo, body) do
    %{repo | executable: proxy(Path.dirname(repo.root), repo.executable, body)}
  end

  def proxy_git(repo, body) do
    %{repo | git_executable: proxy(Path.dirname(repo.root), repo.git_executable, body)}
  end

  def run!(cmd, args, opts \\ []) do
    case System.cmd(cmd, args, [env: @environment, stderr_to_stdout: true] ++ opts) do
      {bytes, 0} -> bytes
      {error, code} -> raise "fixture command failed (#{code}): #{error}"
    end
  end

  def jj(repo, args) do
    run!(jj_path(), ["--no-pager", "--color=never", "--quiet", "--ignore-working-copy" | args],
      cd: repo.root
    )
  end

  def git(dir, args), do: run!("git", ["--git-dir=" <> dir | args])

  def bare(dir) do
    run!("git", ["init", "--bare", "--initial-branch=fixture", "-q", dir])
    dir
  end

  def repo(dir, extra \\ []) do
    File.mkdir_p!(dir)
    {:ok, repo} = JJ.init(Path.join(dir, "workspace"), options(extra))
    repo
  end

  # Git plumbing allows deterministic commits, including byte names that the
  # host filesystem cannot materialize. All fixture trees are one level deep.
  def commit(dir, summary, files, parents \\ []) do
    entries =
      for {name, bytes} <- Enum.sort(files) do
        {mode, bytes} = if is_tuple(bytes), do: bytes, else: {"100644", bytes}
        blob = object(dir, "blob", bytes)
        [mode, " ", name, 0, Base.decode16!(blob, case: :lower)]
      end

    tree = object(dir, "tree", IO.iodata_to_binary(entries))
    args = Enum.flat_map(parents, fn parent -> ["-p", parent.value] end)
    hex = git(dir, ["commit-tree", tree, "-m", summary | args]) |> String.trim()
    {:ok, id} = CommitId.parse(hex)
    id
  end

  defp object(dir, kind, bytes) do
    path = Path.join(dir, "fixture-input")
    File.write!(path, bytes)
    git(dir, ["hash-object", "-w", "-t", kind, path]) |> String.trim()
  after
    File.rm(Path.join(dir, "fixture-input"))
  end

  def point(dir, name, id), do: git(dir, ["update-ref", "refs/heads/" <> name, id.value])

  def graph(dir, mode \\ :clean) do
    repo = repo(dir, git_repo: bare(Path.join(dir, "backing.git")))
    git = repo.git_dir
    base = %{"library.txt" => "module\n", "caller.txt" => "entry\n"}
    first = %{base | "library.txt" => "module\nf() = 1\n"}
    second = %{base | "library.txt" => "module\nf() = 2\n"}
    used = %{first | "caller.txt" => "entry\nprint(f())\n"}

    alt =
      if mode == :conflict,
        do: %{second | "caller.txt" => "entry\nprint(other())\n"},
        else: second

    m = commit(git, "M", base)
    a1 = commit(git, "A1", first, [m])
    b1 = commit(git, "B1", used, [a1])
    a2 = commit(git, "A2", alt, [m])
    sibling = commit(git, "S", Map.put(base, "sibling", "independent\n"), [m])
    point(git, "source", b1)
    point(git, "destination", a2)
    point(git, "sibling", sibling)

    %{
      repo: repo,
      git: git,
      m: m,
      a1: a1,
      b1: b1,
      a2: a2,
      s: sibling,
      expected: %{second | "caller.txt" => used["caller.txt"]}
    }
  end

  def imported(dir, mode \\ :clean) do
    data = graph(dir, mode)
    {:ok, report} = JJ.Git.import_refs(data.repo)
    Map.put(data, :import, report)
  end
end
