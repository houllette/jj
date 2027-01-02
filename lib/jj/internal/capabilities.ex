defmodule JJ.Internal.Capabilities do
  @moduledoc false

  alias JJ.Internal.{CLI, Native, Result, Runner}
  alias JJ.Repository

  @manifest Path.expand("../../../compatibility.json", __DIR__)
  @external_resource @manifest
  @tools @manifest |> File.read!() |> JSON.decode!()
  @jj @tools["jj"]["version"]
  @git @tools["git"]["version"]
  @tag @tools["jj"]["revision"]

  @doc "Validates common options and probes executables only for CLI handles."
  @spec probe(module(), atom(), keyword()) :: JJ.result(Repository.t())
  def probe(backend, action, opts) do
    validators = [
      author: &author?/1,
      immutable_heads: &Result.text?/1,
      cancel: &is_reference/1,
      timeout: &(&1 in 1..86_400_000),
      max_output: &(&1 in 1..1_073_741_824),
      max_records: &(&1 in 1..1_000_000),
      max_diagnostics: &(&1 in 1..1_048_576)
    ]

    init =
      if action == :init,
        do: [colocate: &is_boolean/1, git_repo: &Result.text?/1],
        else: [on_divergence: &(&1 == :inspect)]

    cli =
      if backend == CLI,
        do: [executable: &Result.text?/1, git_executable: &Result.text?/1],
        else: []

    with :ok <- Result.options(opts, validators ++ init ++ cli, action) do
      %Repository{root: "/", backend: backend, version: @jj}
      |> struct!(Keyword.drop(opts, [:colocate, :git_repo]))
      |> versions(action)
    end
  end

  @doc "Returns the advertised operations for the verified backing mode."
  @spec features(boolean(), module()) :: %{atom() => boolean()}
  def features(writable, backend) do
    native = backend == Native
    write_native = native and writable

    %{
      pinned_reads: true,
      tree: native,
      workspaces: native,
      workspace_status: native,
      workspace_write: write_native,
      rewrite: write_native,
      revset_pages: true,
      interdiff: native,
      structured_diff: native,
      filesets: native,
      query_validation: native,
      tag_list: true,
      operation_log: native,
      operation_diff: true,
      restore: write_native,
      reconcile: write_native,
      evolution: native,
      transaction: write_native,
      change_create: write_native,
      change_rewrite: write_native,
      conflict_sides: native,
      conflict_resolve: write_native,
      file_stream: native,
      revision_details: native,
      diff_stream: true,
      file_conflicts: true,
      detached: @tools["detached"],
      import_refs: writable,
      export_refs: writable,
      bookmark_set: writable,
      bookmark_edit: write_native,
      tag_edit: write_native,
      export_selected: write_native,
      remote_transport: write_native and File.regular?(Application.app_dir(:jj, "priv/jj_exec")),
      rebase: writable
    }
  end

  defp author?({name, email}) do
    Enum.all?([name, email], fn field ->
      Result.text?(field) and String.trim(field) != "" and
        not String.contains?(field, ["\n", "\r", "<", ">"])
    end)
  end

  defp author?(_), do: false

  defp executable(name, action) do
    candidate = if String.contains?(name, "/"), do: Path.expand(name), else: name

    case System.find_executable(candidate) do
      nil -> Result.error(action, :executable_missing, :probe)
      path -> {:ok, Path.expand(path)}
    end
  end

  @doc "Checks the external Git dependency only for explicit transport calls."
  @spec transport(Repository.t(), String.t()) :: JJ.result(Path.t())
  def transport(repo, path) do
    with {:ok, _} <- executable(Application.app_dir(:jj, "priv/jj_exec"), :remote_transport),
         {:ok, git} <- executable(path, :remote_transport),
         {:ok, version} <- Runner.run(repo, git, ["--version"], :remote_transport) do
      if version == "git version #{@git}\n",
        do: {:ok, git},
        else:
          Result.error(:remote_transport, :unsupported_version, :probe,
            details: %{expected: @git}
          )
    end
  end

  defp versions(%{backend: Native} = repo, action) do
    if Application.get_env(:jj, :build_native, true) and Code.ensure_loaded?(Native.Nif) do
      {:ok, repo}
    else
      Result.error(action, :unsupported_capability, :probe)
    end
  end

  defp versions(repo, action) do
    with {:ok, jj_path} <- executable(repo.executable || "jj", action),
         {:ok, git_path} <- executable(repo.git_executable || "git", action),
         {:ok, _} <- executable(Application.app_dir(:jj, "priv/jj_exec"), action),
         {:ok, jj} <- Runner.run(repo, jj_path, ["--version"], action),
         {:ok, git} <- Runner.run(repo, git_path, ["--version"], action) do
      if jj in ["jj #{@jj}\n", "jj #{@jj}-#{@tag}\n"] and git == "git version #{@git}\n" do
        {:ok, %{repo | executable: jj_path, git_executable: git_path, git_version: @git}}
      else
        Result.error(action, :unsupported_version, :probe, details: %{expected: {@jj, @git}})
      end
    end
  end
end
