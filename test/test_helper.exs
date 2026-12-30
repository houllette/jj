Code.require_file("support/fixture_helper.exs", __DIR__)

jj = JJ.TestFixture.jj_path()
git = System.find_executable("git")

unless git && File.regular?(jj) do
  raise "Real jj and Git are required. See the development instructions in README.md."
end

for tool <- [jj, git] do
  IO.write(:stderr, JJ.TestFixture.run!(tool, ["--version"]))
end

ExUnit.start()
