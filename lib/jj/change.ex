defmodule JJ.Change do
  @moduledoc """
  Author a change from binary data in a native, isolated store. No checkout
  is required. A new change gets a new logical ID. Rewriting preserves it
  and records predecessors. Inspect `mapping` for affected descendants.

  Edits accept `{:put, path, bytes}`, `{:put, path, bytes, executable?}`,
  `{:chmod, path, executable?}`, `{:symlink, path, target}`,
  `{:submodule, path, commit_id}` and `{:delete, path}`. A plain put keeps
  the executable bit of an existing regular file. Each path can appear once.
  """

  alias JJ.{ChangeId, CommitId, OperationId, Repository, Transaction}
  alias JJ.Internal.Result

  @enforce_keys [
    :before_operation,
    :after_operation,
    :commit_id,
    :change_id,
    :parent_ids,
    :conflicted?,
    :mapping
  ]
  defstruct @enforce_keys

  @type edit ::
          {:put, String.t(), binary()}
          | {:put, String.t(), binary(), boolean()}
          | {:chmod, String.t(), boolean()}
          | {:symlink, String.t(), String.t()}
          | {:submodule, String.t(), CommitId.t()}
          | {:delete, String.t()}
  @type t :: %__MODULE__{
          before_operation: OperationId.t(),
          after_operation: OperationId.t(),
          commit_id: CommitId.t(),
          change_id: ChangeId.t(),
          parent_ids: [CommitId.t()],
          conflicted?: boolean(),
          mapping: %{CommitId.t() => [CommitId.t()]}
        }

  @doc """
  Creates a revision on `:parents` with optional `:description`, `:edits`
  and local `:bookmark`. Use `parents: [:root]` to start an independent
  history. Multiple parents merge their trees. Publication is guarded by
  `:expected_operation` when supplied.
  """
  @spec create(Repository.t(), keyword()) :: JJ.result(t())
  def create(repo, opts), do: single(repo, :create, opts)

  @doc "Applies edits and/or changes the description of a mutable revision."
  @spec rewrite(Repository.t(), JJ.selector(), keyword()) :: JJ.result(t())
  def rewrite(repo, selector, opts), do: single(repo, {:rewrite, selector}, opts)

  @doc "Replaces the full description, preserving the logical change ID."
  @spec describe(Repository.t(), JJ.selector(), String.t(), keyword()) :: JJ.result(t())
  def describe(repo, selector, text, opts \\ []) do
    with :ok <- Result.options(opts, [expected_operation: &is_struct(&1, OperationId)], :describe) do
      rewrite(repo, selector, [description: text] ++ opts)
    end
  end

  @doc false
  @spec single(Repository.t(), term(), keyword()) :: JJ.result(t())
  def single(repo, kind, opts) do
    if Keyword.keyword?(opts) do
      {guard, opts} = Keyword.split(opts, [:expected_operation])

      step =
        case kind do
          :create -> {:create, opts}
          {action, selector} -> {action, selector, opts}
        end

      with {:ok, %{changes: [change]}} <- Transaction.apply(repo, [step], guard),
           do: {:ok, change}
    else
      Result.error(:transaction, :invalid_options)
    end
  end
end
