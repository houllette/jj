defmodule JJ.Internal.Backend do
  @moduledoc false

  # Only typed objects cross this boundary. An implementation owns its
  # workspace representation, transport, framing, and write attribution.
  # Public code owns selection, topology, correspondence and export policy.
  alias JJ.{Bookmark, CommitId, Error, OperationId, Repository, Revision, View}

  @type operation :: %{id: OperationId.t(), parents: [OperationId.t()], user: String.t()}
  @type inventory ::
          :all
          | :import_targets
          | :export_ancestry
          | {:rebase_scope, [String.t()], String.t()}
          | {:rebase_delta, String.t(), [String.t()]}
  @type query ::
          JJ.selector()
          | inventory()
          | :root
          | {:ancestors | :descendants, CommitId.t()}
          | {:range, CommitId.t(), CommitId.t()}
          | {:expression, String.t()}
  @type write ::
          :import_refs
          | :export_refs
          | {:bookmark_set, String.t(), CommitId.t()}
          | {:rebase, :exact | :root, nonempty_list(CommitId.t()), CommitId.t()}
  @type sink :: (binary() -> :cont | :halt)

  @doc "Opens a workspace without creating it. The returned handle identifies its backend."
  @callback open(Path.t(), keyword()) :: JJ.result(Repository.t())

  @doc "Initializes only the requested backing mode, then verifies the new handle."
  @callback init(Path.t(), keyword()) :: JJ.result(Repository.t())

  @doc "Checks whether the same physical stores are still attached."
  @callback check_identity(Repository.t()) :: :ok | {:error, Error.t()}

  @doc "Resolves an exact operation or one unique head, without snapshotting or reconciling."
  @callback operation(Repository.t(), :current | OperationId.t()) :: JJ.result(operation())

  @doc "Returns at most the requested number of children-first rows at the supplied operation."
  @callback revisions(View.t(), query(), pos_integer() | {pos_integer(), pos_integer()}) ::
              JJ.result([Revision.t()])

  @doc "Lists every local and remote target at the pinned operation, including deleted sides."
  @callback bookmarks(View.t()) :: JJ.result([Bookmark.t()])

  @doc "Lists tag sides so an all-ref export cannot silently include pending tag edits."
  @callback tags(View.t()) :: JJ.result([JJ.Git.Tag.t()])

  @doc "Rejects paths that cannot be represented faithfully by the backend."
  @callback check_paths(Repository.t(), [CommitId.t()]) :: :ok | {:error, Error.t()}

  @doc "Collects a patch or synchronously streams bounded chunks and confirms a terminal byte count."
  @callback diff(View.t(), CommitId.t(), CommitId.t(), sink: sink(), limit: pos_integer()) ::
              JJ.result(binary() | non_neg_integer())

  @doc "Independently reads the current ordinary Git refs and their object types."
  @callback git_refs(Repository.t()) :: JJ.result(JJ.Git.Export.refs())

  @doc "Writes once from the supplied head. Returns its exact result or a classified outcome."
  @callback mutate(View.t(), write()) :: JJ.result(OperationId.t())

  @doc "Identifies the operation for capability checks and diagnostics."
  @spec action(write()) :: :import_refs | :export_refs | :bookmark_set | :rebase
  def action({:rebase, _, _, _}), do: :rebase
  def action({:bookmark_set, _, _}), do: :bookmark_set
  def action(action), do: action
end
