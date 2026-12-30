defmodule JJ do
  @moduledoc """
  Typed local Jujutsu operations on Git-backed repositories.

  A live read pins the current operation first. For related queries, capture
  a view explicitly with `JJ.Operation.current/1` and `JJ.Operation.at/2`.
  No read includes unrecorded working files. Mutations require exclusive
  caller ownership. See the README for a complete example and safety limits.
  """

  alias JJ.{ChangeId, CommitId, Error, Repository, View}
  alias JJ.Internal.CLI, as: DefaultBackend

  @type reader :: Repository.t() | View.t()
  @type selector :: {:commit, CommitId.t()} | {:change, ChangeId.t()} | {:bookmark, String.t()}
  @type result(t) :: {:ok, t} | {:error, Error.t()}

  @doc """
  Returns the path to the `jj` executable on `PATH`, or `nil` when it is unavailable.
  """
  @spec executable() :: Path.t() | nil
  def executable do
    System.find_executable("jj")
  end

  @doc """
  Opens an existing primary workspace at its root. The path is never initialized.

  Accepts `:executable`, `:git_executable`, `author: {name, email}`, `:timeout`
  (15,000 ms per process), `:max_output` (8 MiB per command), `:max_records`
  (10,000), `:max_diagnostics` (4096 bytes), and `:cancel` (a reference).
  Send `{:jj_cancel, ref}` to the caller to interrupt a running command.
  The default local author is `JJ <jj@localhost>`. User configuration is isolated.

  Unsupported binaries, incompatible store layouts and ambiguous operation
  heads fail before the handle can be used.
  """
  @spec open(Path.t(), keyword()) :: result(Repository.t())
  defdelegate open(path, opts \\ []), to: DefaultBackend

  @doc """
  Creates a Git-backed workspace. By default the path must be empty or absent
  and the Git store is private to jj. `git_repo: path` selects an existing
  backing repository. `colocate: true` explicitly allows creating or adopting
  a Git checkout, which may import files and refs during initialization.

  On success the adapter records a random local generation in
  `.jj/repo/jj-elixir-id`. Preserve that file with the workspace. It never
  writes to this file during `open/2`, a read or a history rewrite.

  Accepts the options of `open/2`. A failed initialization may leave files.
  There is no automatic cleanup or retry. Colocated and non-bare stores are
  read-only after initialization.
  """
  @spec init(Path.t(), keyword()) :: result(Repository.t())
  defdelegate init(path, opts \\ []), to: DefaultBackend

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
