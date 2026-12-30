# Experimental CLI qualification only. This file is outside the Hex package.
Code.require_file("../test/support/fixture_helper.exs", __DIR__)

Code.require_file("detached_experiment.exs", __DIR__)

System.argv() |> JJ.DetachedExperiment.run() |> JSON.encode!() |> IO.puts()
