defmodule JJ.Internal.Native.Nif do
  @moduledoc false

  if Application.compile_env(:jj, :build_native, true) do
    @version Mix.Project.config()[:version]
    @checksum "checksum-#{__MODULE__}.exs"
    @external_resource @checksum
    @external_resource "compatibility.json"
    @native File.read!("compatibility.json") |> JSON.decode!() |> Map.fetch!("native")

    # A source checkout has no release assets yet. A Hex release ships the
    # checksum manifest and can also be rebuilt with Rustler from source.
    use RustlerPrecompiled,
      otp_app: :jj,
      crate: "jj_nif",
      version: @version,
      base_url: "https://github.com/houllette/jj/releases/download/v#{@version}",
      targets: @native["targets"],
      nif_versions: [@native["nif"]],
      force_build:
        not File.exists?(@checksum) or
          Application.compile_env(:rustler_precompiled, [:force_build, :jj], false),
      mode: if(Mix.env() == :prod, do: :release, else: :debug)
  end

  @doc "Starts a monitored job and returns its opaque reply token."
  @spec start(map(), term()) :: {:ok, reference()} | {:error, atom()}
  def start(_options, _request), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Acknowledges one patch chunk or stops the job."
  @spec signal(reference(), boolean()) :: term()
  def signal(_job, _resume), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Removes a queued job only if no worker has claimed it."
  @spec withdraw(reference()) :: boolean()
  def withdraw(_job), do: :erlang.nif_error(:nif_not_loaded)
end
