defmodule JJ.Git.Tag do
  @moduledoc """
  A local or remote tag observed during ref import. Targets are peeled
  commit IDs. An annotated Git tag's own object ID remains distinct in
  the native ref snapshots on `JJ.Git.Export`. Absent or divergent targets
  can include a deleted side represented by `nil`.

  Native edits return the resulting operation ID. They update jj alone.
  Use `JJ.Git.export_selected/2` to export a lightweight tag to Git.
  Pending tag changes prevent the all-bookmark export.
  """
  alias JJ.{CommitId, OperationId, Repository}
  alias JJ.Internal.{GitRefs, Operations, Reference}

  @enforce_keys [:operation, :name, :remote, :state, :targets, :removed_targets, :tracked?]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          operation: OperationId.t(),
          name: String.t(),
          remote: String.t() | nil,
          state: :absent | :normal | :divergent,
          targets: [CommitId.t() | nil],
          removed_targets: [CommitId.t() | nil],
          tracked?: boolean()
        }
  @doc "Reads local and remote tags at one operation on either backend."
  @spec list(JJ.reader()) :: JJ.result([t()])
  def list(reader) do
    with {:ok, view} <- Operations.pin(reader), do: GitRefs.tags(view)
  end

  @doc "Creates a local tag. Moving an existing tag requires its peeled `expected_target` commit ID."
  @spec set(Repository.t(), String.t(), JJ.selector(), keyword()) :: JJ.result(OperationId.t())
  def set(repo, name, selector, opts \\ []),
    do: Reference.edit(repo, :tag, name, {:set, selector}, opts)

  @doc "Deletes a local tag. Accepts `expected_operation` and `expected_target`. Returns the operation ID."
  @spec delete(Repository.t(), String.t(), keyword()) :: JJ.result(OperationId.t())
  def delete(repo, name, opts \\ []), do: Reference.edit(repo, :tag, name, :delete, opts)

  @doc "Moves a local tag to a free name in one operation. Remote names are unchanged."
  @spec rename(Repository.t(), String.t(), String.t(), keyword()) :: JJ.result(OperationId.t())
  def rename(repo, name, destination, opts \\ []),
    do: Reference.edit(repo, :tag, name, {:rename, destination}, opts)

  @doc "Starts tracking an existing remote tag, merging its target into the local one. Check list/1 for divergence."
  @spec track(Repository.t(), String.t(), String.t(), keyword()) :: JJ.result(OperationId.t())
  def track(repo, name, remote, opts \\ []),
    do: Reference.edit(repo, :tag, name, {:track, remote, true}, opts)

  @doc "Stops tracking a remote tag, preserving both targets. The local Git mirror is reserved."
  @spec untrack(Repository.t(), String.t(), String.t(), keyword()) :: JJ.result(OperationId.t())
  def untrack(repo, name, remote, opts \\ []),
    do: Reference.edit(repo, :tag, name, {:track, remote, false}, opts)

  @doc "Resolves a divergent local tag to the selected revision. Accepts `expected_operation`."
  @spec resolve(Repository.t(), String.t(), JJ.selector(), keyword()) ::
          JJ.result(OperationId.t())
  def resolve(repo, name, selector, opts \\ []),
    do: Reference.edit(repo, :tag, name, {:resolve, selector}, opts)
end
