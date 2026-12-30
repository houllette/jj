defmodule JJ.Internal.Capabilities do
  @moduledoc false

  alias JJ.Internal.{Result, Runner}
  alias JJ.Repository

  @manifest Path.expand("../../../compatibility.json", __DIR__)
  @external_resource @manifest
  @tools @manifest |> File.read!() |> JSON.decode!()
  @jj @tools["jj"]["version"]
  @git @tools["git"]["version"]
  @tag @tools["jj"]["revision"]

  @doc "Locates both executables, validates options and verifies the exact build tuple."
  @spec probe(atom(), keyword()) :: {:ok, Repository.t()} | {:error, JJ.Error.t()}
  def probe(action, opts) do
    validators = [
      executable: &Result.text?/1,
      git_executable: &Result.text?/1,
      author: &author?/1,
      cancel: &is_reference/1,
      timeout: &(&1 in 1..86_400_000),
      max_output: &(&1 in 1..1_073_741_824),
      max_records: &(&1 in 1..1_000_000),
      max_diagnostics: &(&1 in 1..1_048_576)
    ]

    init = if action == :init, do: [colocate: &is_boolean/1, git_repo: &Result.text?/1], else: []

    with :ok <- Result.options(opts, validators ++ init, action),
         {:ok, jj} <- executable(Keyword.get(opts, :executable, "jj"), action),
         {:ok, git} <- executable(Keyword.get(opts, :git_executable, "git"), action) do
      %Repository{root: "/", backend: JJ.Internal.CLI}
      |> struct!(Keyword.drop(opts, [:colocate, :git_repo]))
      |> Map.merge(%{executable: jj, git_executable: git})
      |> versions(action)
    end
  end

  @doc "Returns the advertised operations for the verified backing mode."
  @spec features(boolean()) :: %{atom() => boolean()}
  def features(writable) do
    %{
      pinned_reads: true,
      diff_stream: true,
      file_conflicts: true,
      detached: @tools["detached"],
      import_refs: writable,
      export_refs: writable,
      bookmark_set: writable,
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

  defp versions(repo, action) do
    with {:ok, jj} <- Runner.run(repo, repo.executable, ["--version"], action),
         {:ok, git} <- Runner.run(repo, repo.git_executable, ["--version"], action) do
      if jj in ["jj #{@jj}\n", "jj #{@jj}-#{@tag}\n"] and git == "git version #{@git}\n" do
        {:ok, %{repo | version: @jj, git_version: @git}}
      else
        Result.error(action, :unsupported_version, :probe, details: %{expected: {@jj, @git}})
      end
    end
  end
end
