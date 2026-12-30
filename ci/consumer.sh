#!/usr/bin/env bash
# Run from the project root. Build only, never publish.
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export JJ_EXECUTABLE="${JJ_EXECUTABLE:-$(command -v jj || printf '%s/tmp/tools/jj' "$PWD")}"
mix hex.build --output "$work/jj.tar"
mkdir -p "$work/jj" "$work/consumer/test"
tar -xOf "$work/jj.tar" contents.tar.gz | tar -xzf - -C "$work/jj"
(
  cd "$work/jj"
  while IFS= read -r member; do
    case "$member" in
      ./lib/*.ex|./c_src/jj_exec.c|./compatibility.json|./examples/*.exs|./examples/README.md|./guides/*.md|./mix.exs|./LICENSE|./README.md|./CHANGELOG.md|./CONTRIBUTING.md|./SECURITY.md) ;;
      *) printf 'Unexpected package member %s\n' "$member" >&2; exit 1 ;;
    esac
  done < <(find . -type f)
  test -z "$(find . -type l -print)"
)
cp -R test/support "$work/consumer/test/"
cp test/test_helper.exs test/conformance_test.exs test/examples_test.exs "$work/consumer/test/"
cd "$work/consumer"
cp -R ../jj/examples .
cat >mix.exs <<'EOF'
defmodule CleanConsumer.MixProject do
  use Mix.Project

  def project do
    [
      app: :clean_consumer,
      version: "0.1.0",
      deps: [{:jj, path: "../jj"}]
    ]
  end
end
EOF
export MIX_ENV=test
mix deps.get
mix compile --warnings-as-errors
mix test --warnings-as-errors

# Check the deployed application outside the consumer's source directory.
# An executable available only in a dependency checkout would fail here.
export MIX_ENV=prod
mix compile --warnings-as-errors
mix release --quiet
release="$PWD/_build/prod/rel/clean_consumer"
export JJ_CONSUMER_ROOT="$work/release-workspace"
cd "$work"
"$release/bin/clean_consumer" eval '
{:ok, _} = Application.ensure_all_started(:jj)
{:ok, repo} = JJ.init(System.fetch_env!("JJ_CONSUMER_ROOT"),
  executable: System.fetch_env!("JJ_EXECUTABLE"))
{:ok, operation} = JJ.Operation.current(repo)
{:ok, view} = JJ.Operation.at(repo, operation)
{:ok, %{revisions: [%JJ.Revision{parent_ids: []}]}} = JJ.Revset.query(view, :root)
{:ok, %{changes: changes}} = JJ.Git.export_refs(repo, expected_refs: %{})
true = changes == %{}
IO.puts("Production release verified a pinned read and an empty export.")
'
