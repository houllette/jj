defmodule JJ do
  @moduledoc """
  Typed Jujutsu operations on Git-backed repositories.

  `open/2` and `init/2` use the embedded Rustler backend by default.
  Pass `backend: :cli` to run jj and Git as external commands instead.
  The choice stays with the repository and all views opened from it.

  A live read pins the current operation first. For related queries, capture
  a view explicitly with `JJ.Operation.current/1` and `JJ.Operation.at/2`.
  Ordinary history reads exclude unrecorded working files. Use
  `JJ.Workspace.status/1` to inspect the checkout. Mutations require
  exclusive caller ownership. See `JJ.Change`, `JJ.Transaction` and
  `JJ.Tree` for application-owned content and `JJ.Git` for ref exchange.
  """

  alias JJ.{ChangeId, CommitId, Error, Repository, View}
  alias JJ.Internal.{CLI, Native, Result}

  @type reader :: Repository.t() | View.t()
  @type selector ::
          {:commit, CommitId.t()}
          | {:change, ChangeId.t()}
          | {:bookmark | :tag, String.t()}
          | {:bookmark | :tag, String.t(), String.t()}
  @type result(t) :: {:ok, t} | {:error, Error.t()}

  @doc """
  Returns the path to the `jj` executable on `PATH`, or `nil` when it is unavailable.
  """
  @spec executable() :: Path.t() | nil
  def executable do
    System.find_executable("jj")
  end

  @doc """
  Opens an existing primary or named workspace at its root. The path is never initialized.

  The default `backend: :native` uses jj-lib without external commands.
  Only `backend: :cli` accepts `:executable` and `:git_executable`. These
  default to `jj` and `git` on `PATH`. There is no automatic fallback.

  Both accept `author: {name, email}`, `:timeout` (15,000 ms per backend
  request), `:max_output` (8 MiB per request), `:max_records`
  (10,000), `:max_diagnostics` (4096 bytes), and `:cancel` (a reference).
  Send `{:jj_cancel, ref}` to the caller to request cancellation.
  The native backend checks deadlines and cancellation between library
  calls. A blocking operation may outlive the timeout.
  The default local author is `JJ <jj@localhost>`. User configuration is isolated.

  Use `immutable_heads: expression` to extend the built-in protections on
  each handle. Existing jj repository or workspace configuration makes
  isolation ambiguous and returns `:unsupported_capability`. The default
  rejects divergent heads. Use `on_divergence: :inspect` to examine
  `JJ.Operation.heads/1` without reconciling.

  Unsupported binaries and incompatible store layouts fail during opening.
  """
  @spec open(Path.t(), keyword()) :: result(Repository.t())
  def open(path, opts \\ []) do
    with {:ok, backend, options} <- backend(opts, :open), do: backend.open(path, options)
  end

  @doc """
  Creates a Git-backed workspace. By default the path must be empty or absent
  and the Git store is private to jj. `git_repo: path` selects an existing
  backing repository. `colocate: true` explicitly allows creating or adopting
  a Git checkout. Adoption snapshots eligible files, imports refs and can
  change the index. Use an isolated bare backing store for subsequent writes.

  On success the adapter records a random local generation in
  `.jj/repo/jj-elixir-id`. Preserve that file with the workspace. It never
  writes to this file during `open/2`, a read or a history rewrite.

  Accepts the options of `open/2`. A failed initialization may leave files.
  There is no automatic cleanup or retry. Colocated and non-bare stores are
  read-only after initialization.
  """
  @spec init(Path.t(), keyword()) :: result(Repository.t())
  def init(path, opts \\ []) do
    with {:ok, backend, options} <- backend(opts, :init), do: backend.init(path, options)
  end

  defp backend(opts, action) do
    case Keyword.keyword?(opts) && Keyword.pop_first(opts, :backend, :native) do
      {:native, rest} -> {:ok, Native, rest}
      {:cli, rest} -> {:ok, CLI, rest}
      _ -> Result.error(action, :invalid_options)
    end
  end

  @doc "Returns the handle's probed capabilities without running a command."
  @spec capabilities(Repository.t()) :: %{atom() => boolean()}
  def capabilities(%Repository{capabilities: capabilities}), do: capabilities

  @doc """
  Replays a nonempty contiguous `{:exact, selectors}` (up to 256) or a
  `{:root, selector}` and its descendants. `:onto` must be a typed destination.
  Merge descendants, immutable sources and cycles are rejected before writing.
  Exact selections can also rewrite descendants to fill the resulting hole,
  even when the selected commit already has the requested parent.

  `expected_operation: op` is an optimistic precondition. Own the workspace
  exclusively. A recorded conflict is a successful result. Check
  `rewrite.complete?` and `rewrite.conflicted?` before acting on it.

      JJ.rebase(repo, {:exact, [{:commit, source}]},
        onto: {:commit, destination}, expected_operation: op)
  """
  @spec rebase(Repository.t(), JJ.Rewrite.selection(), keyword()) :: result(JJ.Rewrite.t())
  defdelegate rebase(repo, selection, opts), to: JJ.Internal.Rewrite
end
