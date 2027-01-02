defmodule JJ.Rewrite do
  @moduledoc """
  Evidence from one rebase. `selected` holds original revisions in
  parents-first order. `results` holds confirmed replacements in that order.
  `mapping` includes verified descendants moved to fill a hole.
  `affected_descendants` holds their new revisions.

  A no-op has equal operation IDs and identity mappings. When `complete?`
  is false, inspect `unresolved`. `conflicted?` is true for observed conflicts,
  false only for a complete clean correspondence, and nil when uncertain.
  Export checks ancestry separately.
  """

  alias JJ.{CommitId, Conflict, OperationId, Revision}

  @enforce_keys [
    :before_operation,
    :after_operation,
    :mode,
    :destination,
    :selected,
    :results,
    :mapping,
    :affected_descendants,
    :unresolved,
    :complete?,
    :conflicted?,
    :conflicts
  ]
  defstruct @enforce_keys

  @type selection :: {:exact, [JJ.selector()]} | {:root, JJ.selector()}
  @type reason ::
          :missing
          | :divergent
          | :multiple
          | :emptied
          | :parent_mismatch
          | :unverified_parent
          | :missing_sibling
          | :unexpected_revision
  @type issue :: %{old: CommitId.t() | nil, reason: reason(), candidates: [CommitId.t()]}
  @type t :: %__MODULE__{
          before_operation: OperationId.t(),
          after_operation: OperationId.t(),
          mode: :root | :exact,
          destination: CommitId.t(),
          selected: [Revision.t()],
          results: [Revision.t()],
          mapping: %{CommitId.t() => CommitId.t()},
          affected_descendants: [Revision.t()],
          unresolved: [issue()],
          complete?: boolean(),
          conflicted?: boolean() | nil,
          conflicts: [Conflict.t()]
        }
  alias JJ.Internal.Result
  alias JJ.Internal.Transform
  alias JJ.{Repository, Transaction}

  @doc """
  Duplicates one non-root revision as a new logical change on the same
  parents or the supplied `:onto` selector. Accepts `:description`.
  """
  @spec duplicate(Repository.t(), JJ.selector(), keyword()) :: JJ.result(Transaction.t())
  def duplicate(repo, source, opts \\ []), do: Transform.run(repo, :duplicate, source, opts)

  @doc """
  Splits off a nonempty proper subset of the change by `:fileset`.
  The first part receives a fresh identity. The second retains the source
  change ID, tree and bookmarks. Both appear in the receipt in parent order.
  Pass `:first_description` and `:second_description` to describe the parts.
  """
  @spec split(Repository.t(), JJ.selector(), keyword()) :: JJ.result(Transaction.t())
  def split(repo, source, opts \\ []), do: Transform.run(repo, :split, source, opts)

  @doc """
  Squashes a revision into its sole parent or a selected mutable ancestor
  (`:into`). By default, joins the two descriptions. Pass `:description` to override.
  """
  @spec squash(Repository.t(), JJ.selector(), keyword()) :: JJ.result(Transaction.t())
  def squash(repo, source, opts \\ []), do: Transform.run(repo, :squash, source, opts)

  @doc "Abandons one change and rebases descendants onto its parents."
  @spec abandon(Repository.t(), JJ.selector(), keyword()) :: JJ.result(Transaction.t())
  def abandon(repo, source, opts \\ []), do: Transform.run(repo, :abandon, source, opts)

  @doc """
  Absorbs unambiguous hunks into mutable ancestors using jj's line history.
  Accepts a `:fileset` and an optional `:into` list of ancestor selectors.
  Inspect `skipped` for unsupported file types and `mapping` for recorded rewrites.
  Ambiguous edits may remain in the source revision.
  """
  @spec absorb(Repository.t(), JJ.selector(), keyword()) :: JJ.result(Transaction.t())
  def absorb(repo, source, opts \\ []), do: Transform.run(repo, :absorb, source, opts)

  @doc "Creates a merge change with two or more distinct parents. Conflicts are recorded."
  @spec merge(Repository.t(), [JJ.selector()], keyword()) :: JJ.result(JJ.Change.t())
  def merge(repo, parents, opts \\ []) do
    if is_list(parents) and length(parents) >= 2 and Keyword.keyword?(opts),
      do: JJ.Change.create(repo, [parents: parents] ++ opts),
      else: Result.error(:merge, :invalid_options)
  end
end
