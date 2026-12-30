defmodule Mix.Tasks.Compile.JjExec do
  @moduledoc false
  use Mix.Task.Compiler

  @impl true
  def run(_) do
    source = "c_src/jj_exec.c"
    target = Path.join(Mix.Project.app_path(), "priv/jj_exec")

    if Mix.Utils.stale?([source, "mix.exs"], [target]) do
      File.mkdir_p!(Path.dirname(target))
      args = ~w(-std=c11 -O2 -Wall -Wextra -Werror) ++ [source, "-o", target]

      case System.cmd(System.get_env("CC", "cc"), args, stderr_to_stdout: true) do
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
      version: "0.1.0",
      elixir: "~> 1.20",
      description:
        "Typed Jujutsu views, local history rewrites and Git ref verification for Elixir.",
      source_url: "https://github.com/houllette/jj",
      compilers: Mix.compilers() ++ [:jj_exec],
      package: [
        licenses: ["MIT"],
        links: %{"Source" => "https://github.com/houllette/jj"},
        files:
          ~w(lib c_src/jj_exec.c compatibility.json mix.exs README.md LICENSE CHANGELOG.md CONTRIBUTING.md SECURITY.md guides examples)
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
            JJ.Operation,
            JJ.Revision,
            JJ.Revset,
            JJ.Diff,
            JJ.Bookmark,
            JJ.Conflict,
            JJ.Git
          ],
          Types: ~r/^JJ\./
        ]
      ],
      deps: [
        {:ex_cmd, "~> 0.18.0"},
        {:plumbline, "~> 0.9.0", only: [:dev, :test], runtime: false},
        {:ex_doc, "~> 0.40.4", only: :dev, runtime: false}
      ]
    ]
  end

  def application, do: [extra_applications: [:crypto]]
end
