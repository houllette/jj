defmodule JJ.Revset do
  @moduledoc """
  A bounded page of revisions at one operation. Always check `truncated?`
  before treating a page as the complete result.
  """

  alias JJ.Internal.Graph
  alias JJ.{OperationId, Revision}

  @enforce_keys [:operation, :revisions, :truncated?, :order]
  @derive {Inspect, except: [:cursor]}
  defstruct @enforce_keys ++ [cursor: nil]

  @type selection ::
          JJ.selector()
          | :all
          | :root
          | :none
          | :working_copy
          | :bookmarks
          | :tags
          | :conflicts
          | :mutable
          | :immutable
          | {:union | :intersection | :difference, selection(), selection()}
          | {:heads | :roots | :parents | :children, selection()}
          | {:files, JJ.Fileset.t()}
          | {:ancestors, JJ.selector()}
          | {:descendants, JJ.selector()}
          | {:range, JJ.selector(), JJ.selector()}
          | {:expression, String.t()}
  @type order :: :children_first | :parents_first
  @type t :: %__MODULE__{
          operation: OperationId.t(),
          revisions: [Revision.t()],
          truncated?: boolean(),
          order: order(),
          cursor: nil | {OperationId.t(), order(), selection(), pos_integer(), pos_integer()}
        }

  @doc """
  Queries visible history using a typed selector, `:all`, `:root`, ancestors,
  descendants, or an inclusive DAG range between two exact endpoints.
  Direct change and bookmark queries can return multiple revisions.
  A missing singleton or endpoint is an error.

  `{:expression, source}` accepts trusted jj revset syntax, including explicit
  hidden revisions. A valid empty expression result is distinct from a
  rejected expression, which returns `:command_failed`.

  `limit` defaults to the smaller of 100 and the repository record limit.
  `order: :children_first` uses jj's deterministic topological order.
  `:parents_first` reverses that same limited page.

      JJ.Revset.query(view, {:ancestors, {:bookmark, name}}, limit: 20)
  """
  @spec query(JJ.reader(), selection(), keyword()) :: JJ.result(t())
  defdelegate query(reader, selection, opts \\ []), to: Graph

  @doc """
  Continues a truncated page at its original operation. The cursor is local
  to the repository. The CLI must refetch preceding rows within its request
  budgets. Check `truncated?` before continuing. Treat pages as trusted terms.
  """
  @spec next(JJ.Repository.t(), t()) :: JJ.result(t())
  defdelegate next(repo, page), to: Graph

  @doc "Matches either selection."
  @spec union(selection(), selection()) :: selection()
  def union(a, b), do: {:union, a, b}

  @doc "Matches both selections."
  @spec intersection(selection(), selection()) :: selection()
  def intersection(a, b), do: {:intersection, a, b}

  @doc "Subtracts the second selection from the first."
  @spec difference(selection(), selection()) :: selection()
  def difference(a, b), do: {:difference, a, b}

  @doc "Matches revisions which changed at least one selected file."
  @spec files(JJ.Fileset.t()) :: selection()
  def files(spec), do: {:files, spec}

  @doc """
  Parses a selection and resolves symbols at the pinned operation on native
  stores. Returns parser warnings on success. An invalid raw expression
  returns `:invalid_revset` with bounded `error.diagnostics`. Validation
  does not enumerate results or require a nonempty set.
  """
  @spec validate(JJ.reader(), selection()) :: JJ.result([String.t()])
  defdelegate validate(reader, selection), to: Graph
end
