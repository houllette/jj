defmodule JJ.Revset do
  @moduledoc """
  A bounded page of revisions at one operation. Always check `truncated?`
  before treating a page as the complete result.
  """

  alias JJ.Internal.Graph
  alias JJ.{OperationId, Revision}

  @enforce_keys [:operation, :revisions, :truncated?, :order]
  defstruct @enforce_keys

  @type selection ::
          JJ.selector()
          | :all
          | :root
          | {:ancestors, JJ.selector()}
          | {:descendants, JJ.selector()}
          | {:range, JJ.selector(), JJ.selector()}
          | {:expression, String.t()}
  @type order :: :children_first | :parents_first
  @type t :: %__MODULE__{
          operation: OperationId.t(),
          revisions: [Revision.t()],
          truncated?: boolean(),
          order: order()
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
end
