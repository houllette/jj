defmodule JJ.Internal.Commands do
  @moduledoc false

  alias JJ.{CommitId, OperationId, Repository, View}
  alias JJ.Internal.{Backend, Runner}

  @operation ~S"""
  json({"id"=>id,"parents"=>parents.map(|p| p.id()),"user"=>user}) ++ "\n"
  """
  @revision ~S"""
  json({
    "id"=>commit_id, "change"=>change_id, "parents"=>parents.map(|p| p.commit_id()),
    "conflict"=>conflict, "paths"=>conflicted_files.map(|f| f.path()),
    "summary"=>description.first_line().substr(0,256), "author"=>author.name(),
    "bookmarks"=>local_bookmarks.map(|b| b.name()), "empty"=>empty, "hidden"=>hidden,
    "divergent"=>divergent, "immutable"=>immutable
  }) ++ "\n"
  """
  @ref_record ~S"""
  json({
    "name"=>name, "remote"=>remote, "present"=>present, "conflict"=>conflict,
    "tracked"=>tracked, "targets"=>added_targets.map(|t| if(t,t.commit_id(),"")),
    "removed"=>removed_targets.map(|t| if(t,t.commit_id(),""))
  }) ++ "\n"
  """

  @doc "Reads one operation at an explicit head or a pinned ID."
  @spec operation(Repository.t(), :current | OperationId.t()) :: Runner.output()
  def operation(repo, at) do
    jj(repo, at, ["operation", "log", "-G", "-n", "1", "-T", @operation], :operation)
  end

  @doc "Requests a bounded, graph-free revision page using the fixed template."
  @spec revisions(View.t(), Backend.query(), pos_integer()) :: Runner.output()
  def revisions(view, request, n) do
    args = [
      "log",
      "-G",
      "-n",
      Integer.to_string(n),
      "-T",
      @revision,
      "--revisions=" <> expression(request)
    ]

    jj(view.repository, view.operation, args, :query)
  end

  defp expression(:all), do: "all()"
  defp expression(:root), do: "root()"
  defp expression(:export_ancestry), do: "ancestors(bookmarks())"

  defp expression(:import_targets) do
    ~S'bookmarks() | remote_bookmarks(remote=glob:"*") | tags() | remote_tags(remote=glob:"*")'
  end

  defp expression({:expression, text}), do: text
  defp expression({:range, start, finish}), do: "#{commit(start)}::#{commit(finish)}"

  defp expression({kind, id}) when kind in [:ancestors, :descendants],
    do: "#{kind}(#{commit(id)})"

  defp expression({:commit, id}), do: visible(commit(id))
  defp expression({:change, id}), do: visible("change_id(#{id.value})")
  defp expression({:bookmark, name}), do: visible("bookmarks(exact:#{JSON.encode!(name)})")

  defp visible(expr), do: "(#{expr}) & ancestors(visible_heads())"
  defp commit(id), do: "commit_id(#{id.value})"

  @doc "Requests a native Git-style patch for two validated object IDs."
  @spec diff(View.t(), CommitId.t(), CommitId.t(), keyword()) :: Runner.output()
  def diff(view, from, to, opts) do
    args = ["diff", "--git", "--from", commit(from), "--to", commit(to)]
    jj(view.repository, view.operation, args, :diff, opts)
  end

  @doc "Encodes a single validated write from an exact parent operation."
  @spec write(View.t(), Backend.write(), String.t()) :: Runner.output()
  def write(view, request, marker) do
    jj(view.repository, view.operation, args(request), Backend.action(request),
      write: true,
      marker: marker
    )
  end

  defp args(:import_refs), do: ["git", "import"]
  defp args(:export_refs), do: ["git", "export"]

  defp args({:bookmark_set, name, id}) do
    ["bookmark", "set", "-r", commit(id), "--", JSON.encode!(name)]
  end

  defp args({:rebase, :root, [root], target}),
    do: ["rebase", "--onto", commit(target), "--source", commit(root)]

  defp args({:rebase, :exact, ids, target}),
    do: ["rebase", "--onto", commit(target), "--revision", Enum.map_join(ids, " | ", &commit/1)]

  @doc "Requests all local and remote targets with explicit conflict sides."
  @spec refs(View.t(), :bookmarks | :tags) :: Runner.output()
  def refs(view, kind) do
    command = if kind == :bookmarks, do: "bookmark", else: "tag"

    jj(
      view.repository,
      view.operation,
      [command, "list", "--all-remotes", "-T", @ref_record],
      kind
    )
  end

  @doc "Runs a version-specific jj argument vector with deterministic formatting."
  @spec jj(
          Repository.t(),
          :init | :root | :current | OperationId.t(),
          [binary()],
          atom(),
          keyword()
        ) ::
          Runner.output()
  def jj(repo, at, args, operation, opts \\ []) do
    flags = [
      "--no-pager",
      "--color=never",
      "--quiet",
      "--config=ui.log-word-wrap=false",
      "--config=signing.behavior=\"drop\"",
      "--config=signing.backend=\"none\"",
      "--config=git.executable-path=" <> JSON.encode!(repo.git_executable)
    ]

    Runner.run(repo, repo.executable, flags ++ pin(at) ++ args, operation, opts)
  end

  @doc "Addresses the backing store explicitly, independent of the workspace checkout."
  @spec git(Repository.t(), [binary()], atom()) :: Runner.output()
  def git(repo, args, operation) do
    Runner.run(
      repo,
      repo.git_executable,
      ["--no-pager", "--git-dir=" <> repo.git_dir | args],
      operation
    )
  end

  defp pin(:init), do: []
  defp pin(:root), do: ["--ignore-working-copy", "--at-operation=" <> String.duplicate("0", 128)]
  defp pin(:current), do: ["--ignore-working-copy", "--at-operation=@"]
  defp pin(%OperationId{value: value}), do: ["--ignore-working-copy", "--at-operation=" <> value]
end
