defmodule JJ.Bookmark do
  @moduledoc """
  Local or remote reference at an operation. `remote: nil` denotes a local
  name. Divergent references retain added and removed sides, including
  `nil` for a deletion. The target of a normal reference is `[commit_id]`.
  Both backends support list and fast-forward set. Native lifecycle
  operations return an operation ID and accept `:expected_operation`.
  """

  alias JJ.{CommitId, OperationId, Repository}
  alias JJ.Internal.{GitRefs, Graph, Mutation, Operations, Reference, Result, Selector}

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

  @doc """
  Reads all bookmarks, keeping local names distinct from remote tracking refs.
  Returns an error if the configured record or byte budget is exhausted.
  """
  @spec list(JJ.reader()) :: JJ.result([t()])
  def list(reader) do
    with {:ok, view} <- Operations.pin(reader),
         {:ok, refs} <- view.repository.backend.bookmarks(view),
         :ok <- GitRefs.check(refs, view, :bookmarks) do
      {:ok, refs}
    end
  end

  @doc """
  Creates or fast-forwards a local bookmark and returns the observed value.
  Never forces a backward move or resolves a conflicted bookmark. Use
  `expected_operation: op` to check the starting head before writing.

      JJ.Bookmark.set(repo, name, {:commit, target}, expected_operation: op)
  """
  @spec set(Repository.t(), String.t(), JJ.selector(), keyword()) :: JJ.result(t())
  def set(repo, name, selector, opts \\ []) do
    with :ok <- Selector.validate({:bookmark, name}),
         {:ok, view} <- Mutation.prepare(repo, :bookmark_set, opts),
         {:ok, revision} <- Graph.one(view, selector),
         {:ok, ref} <- local(view, name),
         :ok <- forward(view, ref, revision.commit_id),
         {:ok, final} <- Mutation.execute(view, {:bookmark_set, name, revision.commit_id}) do
      Mutation.inspected(view, final, :bookmark_set, verify(final, name, revision.commit_id))
    end
  end

  defp local(view, name) do
    with {:ok, refs} <- list(view) do
      {:ok, Enum.find(refs, &(&1.remote == nil and &1.name == name))}
    end
  end

  defp forward(_, %{state: :divergent}, _), do: Result.error(:bookmark_set, :ambiguous_revision)

  defp forward(view, %{state: :normal, targets: [old]}, target) do
    with {:ok, page} <- Graph.query(view, {:range, {:commit, old}, {:commit, target}}, limit: 1) do
      if page.revisions == [],
        do:
          Result.error(:bookmark_set, :invalid_selector, :before,
            details: %{reason: :not_fast_forward}
          ),
        else: :ok
    end
  end

  defp forward(_, _, _), do: :ok

  defp verify(view, name, id) do
    with {:ok, ref} <- local(view, name) do
      case ref do
        %{state: :normal, targets: [^id]} -> {:ok, ref}
        _ -> Result.error(:bookmark_set, :incomplete_mapping)
      end
    end
  end

  @doc "Deletes a local bookmark. Accepts `expected_operation` and `expected_target`. Returns the operation ID."
  @spec delete(Repository.t(), String.t(), keyword()) :: JJ.result(OperationId.t())
  def delete(repo, name, opts \\ []), do: Reference.edit(repo, :bookmark, name, :delete, opts)

  @doc "Moves a local bookmark to a free name in one operation. Remote names are unchanged."
  @spec rename(Repository.t(), String.t(), String.t(), keyword()) :: JJ.result(OperationId.t())
  def rename(repo, name, destination, opts \\ []),
    do: Reference.edit(repo, :bookmark, name, {:rename, destination}, opts)

  @doc "Starts tracking an existing remote bookmark, merging its target into the local one. Check list/1 for divergence."
  @spec track(Repository.t(), String.t(), String.t(), keyword()) :: JJ.result(OperationId.t())
  def track(repo, name, remote, opts \\ []),
    do: Reference.edit(repo, :bookmark, name, {:track, remote, true}, opts)

  @doc "Stops tracking a remote bookmark, preserving both targets. The local Git mirror is reserved."
  @spec untrack(Repository.t(), String.t(), String.t(), keyword()) :: JJ.result(OperationId.t())
  def untrack(repo, name, remote, opts \\ []),
    do: Reference.edit(repo, :bookmark, name, {:track, remote, false}, opts)

  @doc "Resolves a divergent local bookmark to the selected revision. Accepts `expected_operation`."
  @spec resolve(Repository.t(), String.t(), JJ.selector(), keyword()) ::
          JJ.result(OperationId.t())
  def resolve(repo, name, selector, opts \\ []),
    do: Reference.edit(repo, :bookmark, name, {:resolve, selector}, opts)
end
