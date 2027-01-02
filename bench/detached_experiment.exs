defmodule JJ.DetachedExperiment do
  @moduledoc false

  alias JJ.{Git, Operation, OperationId, Revision}
  alias JJ.Internal.{Commands, Graph, Operations}
  alias JJ.TestFixture, as: F

  def run(args) do
    dir =
      Path.join(System.tmp_dir!(), "jj-exp-" <> Base.url_encode64(:crypto.strong_rand_bytes(12)))

    File.mkdir!(dir)

    try do
      fixture = fixture(dir)

      case args do
        ["safety"] ->
          safety(fixture)

        [mode, width, repeats] when mode in ["detached", "isolated"] ->
          measure(fixture, mode, String.to_integer(width), String.to_integer(repeats))
      end
    after
      File.rm_rf!(dir)
    end
  end

  defp fixture(dir) do
    repo = F.repo(dir, backend: :cli)
    git = repo.git_dir
    base = %{"lib" => "module\n", "call" => "entry\n"}
    original = %{base | "lib" => "module\nf() = 1\n"}
    m = F.commit(git, "M", base)
    a = F.commit(git, "A1", original, [m])
    b = F.commit(git, "B1", %{original | "call" => "entry\nprint(f())\n"}, [a])
    F.point(git, "source", b)

    destinations =
      for i <- 1..8 do
        target = %{base | "lib" => "module\nf() = #{i + 1}\n"}
        target = if i == 1, do: %{target | "call" => "entry\nprint(other())\n"}, else: target
        id = F.commit(git, "D#{i}", target, [m])
        F.point(git, "d#{i}", id)
        {i, id}
      end

    {:ok, _} = Git.import_refs(repo)
    File.write!(Path.join(repo.root, "untracked"), <<0, 1, 255>>)
    {:ok, view} = Operations.pin(repo)
    {:ok, rows} = Graph.complete(view, :all)
    {:ok, tip} = Revision.resolve(view, {:commit, b})
    %{dir: dir, repo: repo, start: view.operation, rows: rows, tip: tip, targets: destinations}
  end

  defp safety(f) do
    baseline = snapshot(f)
    previous = operations(f.repo)

    results =
      for width <- [2, 4, 8], reduce: [] do
        prior ->
          batch = transform(f, "detached", width, "run#{width}")
          validate_baseline(f, baseline)
          batch ++ prior
      end

    # A deadline may interrupt the process before or after its operation was
    # persisted. The token alone never proves completion.
    interrupted =
      write(%{f | repo: %{f.repo | timeout: 1}}, "detached", List.last(f.targets), "interrupted")

    {:error, %{category: :timeout, outcome: :unknown}} = interrupted
    {:ok, reopened} = JJ.open(f.repo.root, F.options(backend: :cli))
    true = reopened.id == f.repo.id

    for {op, {i, target}, _} <- results do
      verify(%{f | repo: reopened}, op, {i, target})
    end

    # The first clean pair are independent local Git stores, each with a
    # second fresh nonlocal clone that cannot read the source object store.
    clean = results |> Enum.reject(fn {_, {i, _}, _} -> i == 1 end)
    retained = for {_, {i, target}, id} <- Enum.take(clean, 2), do: retain(f, i, target, id)
    validate_baseline(f, baseline)
    after_refs = refs(f.repo)
    added = MapSet.difference(after_refs, baseline.refs)
    removed = MapSet.difference(baseline.refs, after_refs)
    observed = operations(f.repo) -- previous
    cleanup = collect_copy(f, results)

    for {clone, id} <- retained do
      true = F.run!("git", ["rev-parse", "HEAD"], cd: clone) == id.value <> "\n"
      F.run!("git", ["fsck", "--no-dangling"], cd: clone)
    end

    %{
      transforms: length(results),
      conflicted: length(results) - length(clean),
      retained: length(retained),
      new_operation_files: length(observed),
      private_refs_added: MapSet.size(added),
      refs_removed: MapSet.size(removed),
      active_unchanged: true,
      interrupted: "unknown",
      collection: cleanup
    }
  end

  defp snapshot(f) do
    files =
      for name <- File.ls!(f.repo.root),
          name != ".jj",
          into: %{},
          do: {name, File.read!(Path.join(f.repo.root, name))}

    %{
      heads: File.ls!(Path.join(f.repo.root, ".jj/repo/op_heads/heads")),
      refs: refs(f.repo),
      files: files
    }
  end

  defp refs(repo) do
    repo.git_dir
    |> F.git(["for-each-ref", "--format=%(refname) %(objectname)"])
    |> String.split("\n", trim: true)
    |> MapSet.new()
  end

  defp public_refs(refs), do: MapSet.reject(refs, &String.starts_with?(&1, "refs/jj/"))

  defp validate_baseline(f, baseline) do
    now = snapshot(f)
    true = now.files == baseline.files and now.heads == baseline.heads
    true = public_refs(now.refs) == public_refs(baseline.refs)
    {:ok, active} = Operations.pin(f.repo)
    true = active.operation == f.start
    {:ok, rows} = Graph.complete(active, :all)
    true = rows == f.rows
  end

  defp operations(repo) do
    repo.root
    |> Path.join(".jj/repo/op_store/operations")
    |> File.ls!()
    |> Enum.filter(&Regex.match?(~r/\A[0-9a-f]{128}\z/, &1))
  end

  # Only this explicit graph operation is permitted on a detached view.
  defp write(f, mode, {_, target}, marker) do
    args = [
      "rebase",
      "--revision",
      "commit_id(#{f.tip.commit_id.value})",
      "--onto",
      "commit_id(#{target.value})"
    ]

    args = if mode == "detached", do: ["--no-integrate-operation" | args], else: args
    Commands.jj(f.repo, f.start, args, :rebase, write: true, marker: marker)
  end

  defp transform(f, mode, width, label) when width in [2, 4, 8] do
    requests = Enum.take(f.targets, width)
    jobs = if mode == "isolated", do: requests, else: [hd(requests)]

    copies =
      parallel(jobs, fn {i, _} ->
        work = if mode == "isolated", do: copy(f, "#{label}-#{i}"), else: f
        {work, operations(work.repo)}
      end)

    writes = if mode == "isolated", do: copies, else: List.duplicate(hd(copies), width)

    parallel(Enum.zip(writes, requests), fn {{work, _}, {i, _} = target} ->
      {:ok, _} = write(work, mode, target, "#{label}-#{i}")
    end)

    # Never use the short, human-formatted token from stderr. This discovery
    # relies on an internal store layout, a reason to keep it experimental.
    candidates =
      for {work, before} <- copies, file <- operations(work.repo) -- before, do: {work, file}

    true = length(candidates) == width

    results =
      parallel(candidates, fn {work, file} ->
        {:ok, id} = OperationId.parse(work.repo, file)
        {:ok, record} = Operations.read(work.repo, id)
        true = record.parents == [work.start]

        {_, _} =
          target = Enum.find(requests, fn {i, _} -> record.user == "#{label}-#{i}@local" end)

        commit = verify(work, id, target)
        {id, target, commit}
      end)

    true = Enum.sort(Enum.map(results, &elem(&1, 1))) == requests
    results
  end

  defp parallel(items, fun) do
    items
    |> Task.async_stream(fun, max_concurrency: 8, timeout: 60_000)
    |> Enum.map(fn {:ok, result} -> result end)
  end

  defp verify(f, op, {i, target}) do
    {:ok, view} = Operation.at(f.repo, op)
    {:ok, rows} = Graph.complete(view, :all)
    [tip] = Enum.filter(rows, &(&1.change_id == f.tip.change_id))
    true = tip.parent_ids == [target] and tip.bookmarks == ["source"]
    true = tip.conflicted? == (i == 1)
    true = tip.conflict_paths == if(i == 1, do: ["call"], else: [])

    true =
      MapSet.new(rows -- [tip], & &1.commit_id) == MapSet.new(f.rows -- [f.tip], & &1.commit_id)

    tip.commit_id
  end

  defp retain(f, i, target, id) do
    git = Path.join(f.dir, "retained#{i}")
    checkout = Path.join(f.dir, "clone#{i}")
    F.run!("git", ["clone", "--bare", "--no-hardlinks", "-q", f.repo.git_dir, git])
    F.git(git, ["update-ref", "refs/heads/verified", id.value])
    F.run!("git", ["clone", "--no-local", "-q", "-b", "verified", git, checkout])

    true =
      F.run!("git", ["rev-list", "-1", "--parents", "HEAD"], cd: checkout) ==
        "#{id.value} #{target.value}\n"

    true =
      F.run!("git", ["rev-parse", "HEAD^{tree}"], cd: checkout) ==
        F.git(f.repo.git_dir, ["rev-parse", id.value <> "^{tree}"])

    true = File.read!(Path.join(checkout, "lib")) == "module\nf() = #{i + 1}\n"
    true = File.read!(Path.join(checkout, "call")) == "entry\nprint(f())\n"
    {checkout, id}
  end

  defp copy(f, name) do
    dest = Path.join(f.dir, name)
    File.cp_r!(f.repo.root, dest)
    {:ok, repo} = JJ.open(dest, F.options(backend: :cli))
    true = repo.backing == :internal and repo.git_dir != f.repo.git_dir
    {:ok, start} = Operation.current(repo)
    true = start.value == f.start.value
    %{f | repo: repo, start: start}
  end

  defp collect_copy(f, results) do
    disposable = copy(f, "collect")
    repo = disposable.repo

    F.run!(
      F.jj_path(),
      ["--no-pager", "--ignore-working-copy", "--at-op=@", "util", "gc", "--expire", "now"],
      cd: repo.root
    )

    {:ok, current} = Operation.current(repo)
    true = current == disposable.start
    surviving = operations(repo)
    commits = Enum.map(results, fn {_, _, id} -> id.value end) |> Enum.uniq()

    objects =
      Enum.count(commits, fn id ->
        {_, code} =
          System.cmd("git", ["--git-dir=" <> repo.git_dir, "cat-file", "-e", id],
            stderr_to_stdout: true
          )

        code == 0
      end)

    %{
      surviving_views: Enum.count(results, fn {op, _, _} -> op.value in surviving end),
      distinct_commits: length(commits),
      surviving_commits: objects,
      baseline_preserved: true
    }
  end

  defp measure(f, mode, width, repeats) do
    trials =
      for i <- 1..repeats do
        template = copy(f, "sample-#{i}")
        batch = %{template | dir: Path.join(f.dir, "batch-#{i}")}
        File.mkdir!(batch.dir)
        {latency, results} = :timer.tc(fn -> transform(batch, mode, width, "test#{i}") end)
        true = length(results) == width

        size =
          [template.repo.root, batch.dir]
          |> Enum.map(fn path ->
            F.run!("du", ["-sk", path]) |> Integer.parse() |> elem(0)
          end)
          |> Enum.sum()

        {cleanup, _} =
          :timer.tc(fn ->
            File.rm_rf!(template.repo.root)
            File.rm_rf!(batch.dir)
          end)

        %{latency_us: latency, cleanup_us: cleanup, retained_kib: size}
      end

    %{mode: mode, width: width, batches: trials, failed: 0}
  end
end
