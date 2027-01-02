Code.require_file("../test/support/fixture_helper.exs", __DIR__)

defmodule JJ.HistoryBenchmark do
  @moduledoc false

  alias JJ.{Diff, Git, Operation, Revision, Revset}
  alias JJ.TestFixture, as: F

  def run(backend) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "jj-bench-" <> Base.url_encode64(:crypto.strong_rand_bytes(12))
      )

    File.mkdir!(dir)

    try do
      repo = F.repo(dir, backend: backend)
      git = repo.git_dir

      parent =
        Enum.reduce(1..512, [], fn i, parents ->
          [F.commit(git, "commit #{i}", %{"counter" => "#{i}\n"}, parents)]
        end)

      [base] = parent
      source = F.commit(git, "use", %{"counter" => "512\n", "result" => "new\n"}, [base])
      dest = F.commit(git, "alt", %{"counter" => "512\n", "extra" => "alternate\n"}, [base])
      F.point(git, "source", source)
      F.point(git, "destination", dest)
      {import_us, {:ok, _}} = :timer.tc(fn -> Git.import_refs(repo) end)
      {:ok, op} = Operation.current(repo)
      {:ok, view} = Operation.at(repo, op)
      {:ok, tip} = Revision.resolve(view, {:commit, source})
      {:ok, %{revisions: all, truncated?: false}} = Revset.query(view, :all, limit: 1_000)

      reads = [
        {:open, fn -> JJ.open(repo.root, F.options(backend: backend)) end},
        {:resolve, fn -> Revision.resolve(view, {:change, tip.change_id}) end},
        {:page100, fn -> Revset.query(view, :all, limit: 100) end},
        {:diff, fn -> Diff.between(view, {:commit, base}, {:commit, source}) end}
      ]

      report =
        for {name, action} <- reads, into: %{} do
          times =
            for _ <- 1..20 do
              {us, {:ok, _}} = :timer.tc(action)
              us
            end

          {name, stats(times)}
        end

      times =
        for i <- 1..20 do
          target = if rem(i, 2) == 1, do: dest, else: base

          {us, {:ok, result}} =
            :timer.tc(fn ->
              JJ.rebase(repo, {:exact, [{:change, tip.change_id}]}, onto: {:commit, target})
            end)

          true = result.complete? and not result.conflicted?
          [%{parent_ids: [^target]}] = result.results
          us
        end

      {export_us, {:ok, _}} = :timer.tc(fn -> Git.export_refs(repo) end)

      IO.puts(
        JSON.encode!(
          Map.merge(report, %{
            backend: backend,
            rebase: stats(times),
            import_ms: import_us / 1000,
            export_ms: export_us / 1000,
            visible: length(all)
          })
        )
      )
    after
      File.rm_rf!(dir)
    end
  end

  defp stats(values) do
    sorted = Enum.sort(values)
    %{p50_ms: Enum.at(sorted, 9) / 1_000, p95_ms: Enum.at(sorted, 18) / 1_000}
  end
end

JJ.HistoryBenchmark.run(:native)
JJ.HistoryBenchmark.run(:cli)
