defmodule JJ.Internal.Transport do
  @moduledoc false

  alias JJ.{CommitId, Repository}
  alias JJ.Git.{Export, Import, Remote}

  alias JJ.Internal.{
    Capabilities,
    ExportRefs,
    Extension,
    ImportRefs,
    Mutation,
    Native,
    Result,
    Runner,
    SelectedRefs,
    Selector,
    Workspace
  }

  @doc "Reads exact names from an explicit endpoint, omitting absent targets."
  @spec refs(Repository.t(), Remote.t(), keyword()) :: JJ.result(Export.refs())
  def refs(repo, remote, opts) do
    with {:ok, _} <- Mutation.prepare(repo, :remote_transport, opts, names()),
         {:ok, {branches, tags}} <- selection(opts),
         {:ok, endpoint} <- prepare(repo, remote) do
      observe(endpoint, full_names(branches, tags))
    end
  end

  @doc "Transfers only named remote refs and publishes the corresponding jj view."
  @spec fetch(Repository.t(), Remote.t(), keyword()) :: JJ.result(Import.t())
  def fetch(repo, remote, opts) do
    fetch_selected(repo, opts, fn -> prepare(repo, remote) end)
  end

  defp fetch_selected(repo, opts, connect) do
    validators = [track: &is_boolean/1] ++ names()

    with {:ok, view} <- Mutation.prepare(repo, :remote_transport, opts, validators),
         {:ok, {branches, tags}} <- selection(opts),
         {:ok, endpoint} <- connect.() do
      transfer(view, endpoint, branches, tags, Keyword.get(opts, :track, false))
    end
  end

  defp transfer(view, endpoint, branches, tags, track) do
    with {:ok, before} <- ImportRefs.inventory(view),
         :ok <- current(view),
         {:ok, _} <- download(endpoint, branches, tags) do
      command = {:fetched, endpoint.name, branches, tags, track}

      case Extension.write(view, :remote_transport, command) do
        {:ok, op} ->
          final = %{view | operation: op}

          Mutation.inspected(
            view,
            final,
            :remote_transport,
            ImportRefs.report(view, before, final)
          )

        {:error, error} ->
          {:error,
           %{error | outcome: :unknown, details: Map.put(error.details, :downloaded, true)}}
      end
    end
  end

  @doc "Initializes a private store and tracks the requested remote refs."
  @spec clone(Remote.t(), Path.t(), keyword()) :: JJ.result(Repository.t())
  def clone(remote, path, opts) do
    with :ok <- Result.options(opts, [init: &Keyword.keyword?/1] ++ names(), :remote_transport),
         {:ok, _} <- selection(opts),
         init = Keyword.get(opts, :init, []),
         :ok <- private_options(init),
         {:ok, config} <- Capabilities.probe(Native, :init, init),
         {:ok, endpoint} <- prepare(config, remote),
         {:ok, repo} <- JJ.init(path, init) do
      # Reuse the Git probe we completed before creating any files.
      connect = fn -> {:ok, %{endpoint | repo: repo}} end
      transfer_opts = [track: true] ++ Keyword.delete(opts, :init)

      case fetch_selected(repo, transfer_opts, connect) do
        {:ok, _} ->
          {:ok, repo}

        {:error, error} ->
          {:error,
           %{error | outcome: :applied, details: Map.put(error.details, :initialized, true)}}
      end
    end
  end

  defp private_options(opts) do
    if Keyword.take(opts, [:git_repo, :colocate, :backend]) == [],
      do: :ok,
      else: Result.error(:remote_transport, :invalid_options)
  end

  @doc "Checks old and new targets and requests one atomic remote push with exact leases."
  @spec push(Repository.t(), Remote.t(), keyword()) :: JJ.result(Export.t())
  def push(repo, remote, opts) do
    with {:ok, view} <- Mutation.prepare(repo, :remote_transport, opts, SelectedRefs.validators()),
         {:ok, desired} <- SelectedRefs.plan(view, opts),
         {:ok, endpoint} <- prepare(repo, remote),
         {:ok, before} <- observe(endpoint, Map.keys(desired)),
         :ok <- verify_lease(opts[:expected_refs], before),
         :ok <- current(view) do
      result = upload(endpoint, view, desired, opts[:expected_refs])

      observed =
        case result do
          {:error, %{category: reason}} when reason in [:cancelled, :timeout] -> {:error, reason}
          _ -> observe(endpoint, Map.keys(desired))
        end

      ExportRefs.verify(view, result, before, present(desired), observed)
      |> attribute_push(view)
    end
  end

  defp attribute_push({:ok, _} = result, _), do: result

  defp attribute_push({:error, error}, view) do
    {:error, %{error | operation: :remote_transport, before_operation: view.operation}}
  end

  defp present(values), do: Map.reject(values, fn {_, id} -> is_nil(id) end)

  defp verify_lease(expected, actual) do
    if present(expected) == actual,
      do: :ok,
      else:
        Result.error(:remote_transport, :export_incomplete, :before,
          details: %{reason: :unexpected_remote_refs, actual: actual, expected: expected}
        )
  end

  defp names, do: [bookmarks: &names?/1, tags: &names?/1]

  defp names?(names) do
    is_list(names) and length(names) <= 256 and Enum.uniq(names) == names and
      Enum.all?(names, &(Selector.name?(&1) and &1 != "HEAD"))
  end

  defp selection(opts) do
    branches = Keyword.get(opts, :bookmarks, [])
    tags = Keyword.get(opts, :tags, [])

    if (length(branches) + length(tags)) in 1..256,
      do: {:ok, {branches, tags}},
      else: Result.error(:remote_transport, :invalid_options)
  end

  defp full_names(branches, tags) do
    Enum.map(branches, &("refs/heads/" <> &1)) ++ Enum.map(tags, &("refs/tags/" <> &1))
  end

  defp current(view) do
    with {:ok, _} <-
           Mutation.prepare(view.repository, :remote_transport,
             expected_operation: view.operation
           ) do
      Workspace.writable(view.repository, :remote_transport)
    end
  end

  defp prepare(repo, remote) do
    with {:ok, protocol} <- Remote.protocol(remote),
         {:ok, path} <- Capabilities.transport(repo, remote.git_executable) do
      {:ok,
       %{repo: repo, name: remote.name, url: remote.location, protocol: protocol, path: path}}
    end
  end

  defp git(endpoint, args, write?) do
    repo = endpoint.repo

    config = [
      "--git-dir=" <> repo.git_dir,
      "-c",
      "http.followRedirects=false",
      "-c",
      "credential.helper=",
      "-c",
      "push.followTags=false"
    ]

    Runner.run(repo, endpoint.path, config ++ args, :remote_transport,
      protocol: endpoint.protocol,
      write: write?
    )
  end

  defp download(endpoint, branches, tags) do
    heads = for name <- branches, do: "+refs/heads/#{name}:refs/remotes/#{endpoint.name}/#{name}"

    tagged =
      for name <- tags, do: "+refs/tags/#{name}:refs/jj/remote-tags/#{endpoint.name}/#{name}"

    flags =
      ~w(fetch --quiet --atomic --no-tags --no-recurse-submodules --no-write-fetch-head --no-auto-maintenance --refmap= --)

    git(endpoint, flags ++ [endpoint.url] ++ heads ++ tagged, true)
  end

  defp upload(endpoint, view, desired, expected) do
    leases = for {name, id} <- expected, do: "--force-with-lease=#{name}:#{value(id)}"
    specs = for {name, id} <- desired, do: "#{value(id)}:#{name}"
    flags = ~w(push --porcelain --atomic --no-follow-tags --no-recurse-submodules --no-verify)

    with {:ok, _} <- git(endpoint, flags ++ leases ++ ["--", endpoint.url] ++ specs, true),
         do: {:ok, view}
  end

  defp value(nil), do: ""
  defp value(id), do: id.value

  defp observe(endpoint, keys) do
    patterns = keys ++ for("refs/tags/" <> _ = tag <- keys, do: tag <> "^{}")
    args = ["ls-remote", "--", endpoint.url | patterns]

    with {:ok, output} <- git(endpoint, args, false) do
      decode(output, keys, endpoint.repo.max_records)
    end
  end

  defp decode(output, keys, max) do
    lines = String.split(output, "\n", trim: true)
    allowed = MapSet.new(keys)

    rows =
      Map.new(lines, fn row ->
        [raw, key] = String.split(row, "\t", parts: 2)
        {:ok, id} = CommitId.parse(raw)
        {key, id}
      end)

    result =
      for {key, id} <- rows, MapSet.member?(allowed, key), into: %{} do
        {key, if(Map.has_key?(rows, key <> "^{}"), do: {:object, "tag", id.value}, else: id)}
      end

    if map_size(result) <= max,
      do: {:ok, result},
      else: Result.error(:remote_transport, :output_limit, :decode)
  rescue
    MatchError -> Result.error(:remote_transport, :decode_failed, :decode)
  end
end
