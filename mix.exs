defmodule ExJujutsu.MixProject do
  use Mix.Project

  def project do
    [
      app: :ex_jujutsu,
      version: "0.1.0",
      elixir: "~> 1.20",
      description: "Elixir abstractions for the Jujutsu version control CLI.",
      source_url: "https://github.com/houllette/ex_jujutsu",
      docs: [groups_for_modules: [API: [ExJujutsu]]],
      deps: [{:plumbline, "~> 0.9.0", only: [:dev, :test], runtime: false}]
    ]
  end
end
