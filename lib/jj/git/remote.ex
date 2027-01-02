defmodule JJ.Git.Remote do
  @moduledoc """
  An explicit Git endpoint for `JJ.Git.fetch/3`, `JJ.Git.push/3` and
  `JJ.Git.remote_refs/3`. The URL stays in the application. No remote
  configuration is persisted. Use the same name for the same endpoint.

  Transport is optional. It requires the pinned Git executable and the
  process adapter built with a C compiler. Use only trusted endpoints,
  stores and executables. Processes receive a clean, noninteractive
  environment. Never embed credentials in a URL.
  """
  alias JJ.Internal.{Result, Selector}

  @enforce_keys [:name, :location, :git_executable]
  @derive {Inspect, only: [:name]}
  defstruct @enforce_keys

  @type t :: %__MODULE__{name: String.t(), location: String.t(), git_executable: String.t()}

  @doc """
  Describes an absolute local path, HTTPS URL or SSH URL. The reserved
  name `git` belongs to the local mirror. Accepts `git_executable: path`
  (default `"git"`). No process is started until a transport call.

      JJ.Git.Remote.new("origin", "https://example.org/team/project.git")
  """
  @spec new(String.t(), String.t(), keyword()) :: JJ.result(t())
  def new(name, location, opts \\ []) do
    with :ok <- Result.options(opts, [git_executable: &Result.text?/1], :remote_transport),
         remote = %__MODULE__{
           name: name,
           location: location,
           git_executable: Keyword.get(opts, :git_executable, "git")
         },
         {:ok, _} <- protocol(remote) do
      {:ok, remote}
    end
  end

  @doc "Validates the endpoint and returns the only allowed Git protocol."
  @spec protocol(t()) :: JJ.result(String.t())
  def protocol(%__MODULE__{name: name, location: location, git_executable: path}) do
    with true <- Selector.name?(name) and name != "git" and not String.contains?(name, "/"),
         true <- Result.text?(path) and Result.text?(location),
         false <- String.contains?(location, ["\n", "\r"]),
         scheme when scheme in ["file", "https", "ssh"] <- scheme(location) do
      {:ok, scheme}
    else
      _ -> invalid()
    end
  end

  def protocol(_), do: invalid()

  defp scheme("/" <> _), do: "file"

  defp scheme(location) do
    with {:ok,
          %URI{
            host: host,
            scheme: scheme,
            userinfo: user,
            path: "/" <> _,
            query: nil,
            fragment: nil
          }} <-
           URI.new(location),
         true <- scheme in ["https", "ssh"],
         true <- Result.text?(host) and not String.starts_with?(host, "-"),
         true <-
           is_nil(user) or
             (scheme == "ssh" and Regex.match?(~r/\A[a-zA-Z0-9_][a-zA-Z0-9_.-]*\z/, user)) do
      scheme
    else
      _ -> nil
    end
  end

  defp invalid, do: Result.error(:remote_transport, :invalid_options)
end
