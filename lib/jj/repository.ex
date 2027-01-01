defmodule JJ.Repository do
  @moduledoc """
  Immutable local workspace handle returned by `JJ.open/2` and `JJ.init/2`.

  `id` is an opaque local scope for this workspace and its physical stores.
  A change to a directory identity or the stored generation invalidates the handle.
  Stores without a marker use the resolved workspace root and filesystem
  identities. Do not reuse their handles after deleting the workspace.

  `backing` distinguishes an internal Git store,
  an external Git store, and a colocated checkout. Only bare, isolated stores
  are writable through this adapter. Handles are safe to inspect.
  """

  @derive {Inspect, only: [:version, :git_version, :backing, :capabilities]}
  defstruct [
    :backend,
    :root,
    :id,
    :executable,
    :git_executable,
    :git_dir,
    :version,
    :git_version,
    :backing,
    :capabilities,
    :author,
    :cancel,
    timeout: 15_000,
    max_output: 8_388_608,
    max_diagnostics: 4096,
    max_records: 10_000
  ]

  @type t :: %__MODULE__{
          backend: module(),
          root: Path.t(),
          id: binary(),
          executable: Path.t(),
          git_executable: Path.t(),
          git_dir: Path.t(),
          version: String.t(),
          git_version: String.t(),
          backing: :internal | :external | :colocated,
          capabilities: %{atom() => boolean()},
          author: {String.t(), String.t()} | nil,
          cancel: reference() | nil,
          timeout: pos_integer(),
          max_output: pos_integer(),
          max_diagnostics: pos_integer(),
          max_records: pos_integer()
        }
end
