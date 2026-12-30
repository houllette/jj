defmodule ExJujutsu do
  @moduledoc """
  Elixir interface to Jujutsu's `jj` command-line client.
  """

  @doc """
  Returns the path to the `jj` executable on `PATH`, or `nil` when it is unavailable.
  """
  @spec executable() :: Path.t() | nil
  def executable do
    System.find_executable("jj")
  end
end
