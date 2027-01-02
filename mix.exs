defmodule Mix.Tasks.Compile.JjExec do
  @moduledoc false
  use Mix.Task.Compiler

  @impl true
  def run(_) do
    source = "c_src/jj_exec.c"
    target = Path.join(Mix.Project.app_path(), "priv/jj_exec")

    # Precompiled native installations don't need a system compiler.
    compiler = System.find_executable(System.get_env("CC", "cc"))

    if compiler && Mix.Utils.stale?([source, "mix.exs"], [target]) do
      File.mkdir_p!(Path.dirname(target))
      args = ~w(-std=c11 -O2 -Wall -Wextra -Werror) ++ [source, "-o", target]

      case System.cmd(compiler, args, stderr_to_stdout: true) do
        {_, 0} -> {:ok, []}
        {error, _} -> Mix.raise("Could not build the ExCmd adapter: #{error}")
      end
    else
      {:noop, []}
    end
  end
end

defmodule JJ.MixProject do
  use Mix.Project

  def project do
    [
      app: :jj,
      version: "0.2.0",
      elixir: "~> 1.20",
      description:
        "Typed Jujutsu views, local history rewrites and Git ref verification for Elixir.",
      source_url: "https://github.com/houllette/jj",
      # Rustler replaces the :erlang.nif_error stubs at load time. Keep
      # all Elixir adapter and job logic instrumented.
      test_coverage: [ignore_modules: [JJ.Internal.Native.Nif]],
      compilers: Mix.compilers() ++ [:jj_exec],
      package: [
        licenses: ["MIT", "Apache-2.0"],
        links: %{"Source" => "https://github.com/houllette/jj"},
        files:
          ~w(lib c_src/jj_exec.c compatibility.json mix.exs README.md LICENSE CHANGELOG.md CONTRIBUTING.md SECURITY.md guides examples
             native/jj_nif/Cargo.toml native/jj_nif/Cargo.lock native/jj_nif/.cargo/config.toml
             native/jj_nif/src native/jj_nif/vendor) ++
            Path.wildcard("checksum-Elixir.JJ.Internal.Native.Nif.exs")
      ],
      docs: [
        main: "readme",
        extras:
          ["README.md"] ++
            Path.wildcard("guides/*.md") ++ ~w(CONTRIBUTING.md SECURITY.md CHANGELOG.md),
        groups_for_extras: [Guides: ~r/^guides/],
        groups_for_modules: [
          API: [
            JJ,
            JJ.Change,
            JJ.Transaction,
            JJ.Tree,
            JJ.File,
            JJ.Operation,
            JJ.Evolution,
            JJ.Revision,
            JJ.Revset,
            JJ.Fileset,
            JJ.Diff,
            JJ.Rewrite,
            JJ.Workspace,
            JJ.Bookmark,
            JJ.Conflict,
            JJ.Git,
            JJ.Git.Tag,
            JJ.Git.Remote
          ],
          Types: ~r/^JJ\./
        ]
      ],
      deps: [
        {:ex_cmd, "~> 0.18.0"},
        {:rustler, "~> 0.38.0", runtime: false},
        {:rustler_precompiled, "~> 0.10.1", runtime: false},
        {:plumbline, "~> 0.9.0", only: [:dev, :test], runtime: false},
        {:ex_doc, "~> 0.40.4", only: :dev, runtime: false}
      ]
    ]
  end

  def application, do: [extra_applications: [:crypto]]
end
