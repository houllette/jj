Code.require_file("../bench/detached_experiment.exs", __DIR__)

defmodule JJ.DetachedTest do
  use ExUnit.Case, async: false

  @tag timeout: 180_000
  test "detached rewrites leave private side effects and cannot be relied upon for retention" do
    report = JJ.DetachedExperiment.run(["safety"])
    assert report.transforms == 14
    assert report.conflicted == 3
    assert report.active_unchanged
    assert report.private_refs_added > 0
    assert report.refs_removed == 0
    assert report.new_operation_files >= report.transforms
    assert report.interrupted == "unknown"
    assert report.retained == 2
    assert report.collection.baseline_preserved
    assert report.collection.surviving_views == 0
  end
end
