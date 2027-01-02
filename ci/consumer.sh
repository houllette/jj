#!/usr/bin/env bash
# Build and inspect a local Hex package. Never publish or upload artifacts.
set -euo pipefail
root="$PWD"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export JJ_EXECUTABLE="${JJ_EXECUTABLE:-$(command -v jj || printf '%s/tmp/tools/jj' "$PWD")}"
manifest=checksum-Elixir.JJ.Internal.Native.Nif.exs
if [[ $# -eq 0 ]]; then
  mix hex.build --output "$work/jj.tar"
else
  # Check a complete staged release with its actual checksums.
  export RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH="$work/cache"
  mkdir "$work/cache"
  cp "$1"/*.so.tar.gz "$work/cache/"
  cp "$1"/jj-*.tar "$work/jj.tar"
fi
mkdir -p "$work/jj" "$work/consumer/test"
tar -xOf "$work/jj.tar" contents.tar.gz | tar -xzf - -C "$work/jj"
(
  cd "$work/jj"
  while IFS= read -r member; do
    case "$member" in
      ./lib/*.ex|./c_src/jj_exec.c|./compatibility.json|./examples/*.exs|./examples/README.md|./guides/*.md|./mix.exs|./LICENSE|./README.md|./CHANGELOG.md|./CONTRIBUTING.md|./SECURITY.md|./"$manifest") ;;
      ./native/jj_nif/Cargo.toml|./native/jj_nif/Cargo.lock|./native/jj_nif/.cargo/config.toml|./native/jj_nif/src/*.rs|./native/jj_nif/src/revsets.toml) ;;
      ./native/jj_nif/vendor/README.md|./native/jj_nif/vendor/source_symbol.rs|./native/jj_nif/vendor/jj-git-backend/Cargo.toml|./native/jj_nif/vendor/jj-git-backend/LICENSE|./native/jj_nif/vendor/jj-git-backend/src/*.rs|./native/jj_nif/vendor/jj-git-backend/src/protos/git_store.proto) ;;
      *) printf 'Unexpected package member %s\n' "$member" >&2; exit 1 ;;
    esac
  done < <(find . -type f)
  test -z "$(find . -type l -print)"
  test -f native/jj_nif/.cargo/config.toml
  test -f native/jj_nif/Cargo.lock
  test -f native/jj_nif/vendor/jj-git-backend/LICENSE
  if [[ $# -gt 0 ]]; then test -f "$manifest"; fi
  if test -f "$root/$manifest"; then cmp "$root/$manifest" "$manifest"; fi
)
# Verify the complete suite against the actual precompiled archive. Keep
# this separate from both the source build and the clean deployment below.
if [[ $# -gt 0 ]]; then
  cp -R "$work/jj" "$work/packaged"
  cp -R test bench mix.lock "$work/packaged/"
  (
    cd "$work/packaged"
    unset RUSTLER_PRECOMPILED_FORCE_BUILD_ALL
    export MIX_ENV=test
    mix deps.get --check-locked
    mix compile --warnings-as-errors
    nif=$(find _build/test/lib/jj/priv/native -type f -name 'libjj_nif-*.so')
    test -n "$nif"
    tar -xzOf "$work/cache/$(basename "$nif").tar.gz" | cmp - "$nif"
    printf 'Verified exact library %s\n' "$nif"
    mix test --no-compile --warnings-as-errors
  )
fi
cp -R test/support "$work/consumer/test/"
cp test/test_helper.exs test/conformance_test.exs test/examples_test.exs \
  test/content_test.exs test/parity_test.exs "$work/consumer/test/"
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
# Exercise both adapters from the sources actually included by Hex.
export MIX_ENV=test
export RUSTLER_PRECOMPILED_FORCE_BUILD_ALL=1
mix deps.get
mix compile --warnings-as-errors
mix test --warnings-as-errors
export JJ_FIXTURE="$work/fixture"
mix run -r test/support/fixture_helper.exs -e 'JJ.TestFixture.graph(System.fetch_env!("JJ_FIXTURE"))'
git clone --no-local --bare -q "$JJ_FIXTURE/backing.git" "$work/fixture.git"

# Before a release exists, stage a single local asset in an isolated cache.
# A real release must use its own checksum file, never a computed replacement.
unset RUSTLER_PRECOMPILED_FORCE_BUILD_ALL
if [[ ! -f "../jj/$manifest" ]]; then
  export RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH="$work/cache"
  (cd ../jj && bash "$root/ci/build-nif.sh" "$work/cache")
  elixir -e '
    [asset] = Path.wildcard(Path.join(System.fetch_env!("RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH"), "*.so.tar.gz"))
    checksum = :crypto.hash(:sha256, File.read!(asset)) |> Base.encode16(case: :lower)
    IO.puts(inspect(%{Path.basename(asset) => "sha256:" <> checksum}))
  ' > "../jj/$manifest"
fi
rm -rf "$work/jj/priv"
mkdir "$work/no-rust"
for tool in cargo rustc; do
  printf '#!/bin/sh\nexit 99\n' > "$work/no-rust/$tool"
  chmod +x "$work/no-rust/$tool"
done
export PATH="$work/no-rust:$PATH"
mkdir -p lib
cp examples/embedded.exs lib/embedded.ex
export MIX_ENV=prod
CC="$work/no-cc" mix compile --warnings-as-errors
CC="$work/no-cc" mix release --quiet
release="$PWD/_build/prod/rel/clean_consumer"
test -z "$(find "$release/lib" -name jj_exec -print)"

# Check the production deployment with neither compiler nor executable
# and with malformed ambient configuration which must never be loaded.
mkdir "$work/bin" "$work/home"
for util in basename readlink dirname cut sed cat grep; do
  ln -s "$(command -v "$util")" "$work/bin/$util"
done
printf '[invalid\n' > "$work/home/.gitconfig"
printf '[invalid\n' > "$work/home/.jjconfig.toml"
(
  cd "$work"
  /usr/bin/env -i PATH="$work/bin" HOME="$work/home" LANG=C.UTF-8 ERL_FLAGS="${ERL_FLAGS:-}" \
    JJ_RELEASE_ROOT="$work" "$release/bin/clean_consumer" eval '
  {:ok, _} = Application.ensure_all_started(:jj)
  for tool <- ~w(jj git cargo rustc cc mix), do: nil = System.find_executable(tool)
  dir = System.fetch_env!("JJ_RELEASE_ROOT")
  bytes = "defmodule Example, do: nil\n"
  {:ok, submitted} = JJ.Examples.Embedded.submit(Path.join(dir, "empty"), bytes)
  ^bytes = submitted.bytes
  [%{kind: :added, hunks: [_]}] = submitted.entries
  store = submitted.view.repository
  false = JJ.capabilities(store).remote_transport
  false = File.exists?(Path.join(store.root, "src/main.ex"))
  {:ok, revised} = JJ.Change.rewrite(store, {:bookmark, "review"},
    edits: [{:put, "src/main.ex", <<0, 255>>}], expected_operation: submitted.view.operation)
  {:ok, ^bytes} = JJ.Tree.read_file(submitted.view, {:bookmark, "review"}, "src/main.ex")
  {:ok, <<0, 255>>} = JJ.File.read(store, {:commit, revised.commit_id}, "src/main.ex")
  {:ok, %{versions: [_, _]}} = JJ.Evolution.log(store, {:bookmark, "review"})
  {:ok, %{changes: [parent, child]}} = JJ.Transaction.apply(store, [
    {:rewrite, {:bookmark, "review"}, description: "Revised submission"},
    {:create, parents: [{:bookmark, "review"}], bookmark: "followup"}
  ], expected_operation: revised.after_operation)
  true = child.parent_ids == [parent.commit_id]
  {:ok, tip} = JJ.Revision.resolve(store, {:bookmark, "followup"})
  true = tip.commit_id == child.commit_id
  {:ok, main} = JJ.Bookmark.set(store, "main", {:commit, parent.commit_id},
    expected_operation: parent.after_operation)
  {:ok, _} = JJ.Git.export_selected(store,
    bookmarks: %{"review" => parent.commit_id, "main" => parent.commit_id},
    expected_refs: %{"refs/heads/review" => nil, "refs/heads/main" => nil},
    expected_operation: main.operation)
  IO.puts("Empty-store authoring, rewriting, review and selective export verified.")
  {:ok, repo} = JJ.init(Path.join(dir, "release-workspace"), git_repo: Path.join(dir, "fixture.git"))
  {:ok, ^repo} = JJ.open(repo.root)
  {:ok, op} = JJ.Operation.current(repo)
  {:ok, view} = JJ.Operation.at(repo, op)
  {:ok, old} = JJ.Revision.resolve(view, {:bookmark, "source"})
  {:ok, base} = JJ.Revision.resolve(view, {:bookmark, "destination"})
  {:ok, %{complete?: true, conflicted?: false, results: [new]}} =
    JJ.rebase(repo, {:exact, [{:commit, old.commit_id}]}, onto: {:commit, base.commit_id}, expected_operation: op)
  {:ok, ^old} = JJ.Revision.resolve(view, {:bookmark, "source"})
  {:ok, diff} = JJ.Diff.between(repo, {:commit, base.commit_id}, {:commit, new.commit_id})
  true = diff.patch =~ "+print(f())"
  {:ok, _} = JJ.Bookmark.set(repo, "reviewed", {:commit, new.commit_id})
  {:ok, exported} = JJ.Git.export_refs(repo)
  true = exported.refs_after["refs/heads/reviewed"] == new.commit_id
  {:ok, %{unmatched: []}} = JJ.Git.import_refs(repo)
  IO.puts("Native OTP release verified without jj, Git, Rust, cc or Mix on PATH.")
  '
  git --git-dir="$work/empty/.jj/repo/store/git" fsck --full
  test "$(git --git-dir="$work/empty/.jj/repo/store/git" symbolic-ref HEAD)" = refs/heads/main
  git --git-dir="$work/fixture.git" fsck --full
  git clone --no-local --quiet --branch reviewed "$work/fixture.git" "$work/verified"
  grep -q 'print(f())' "$work/verified/caller.txt"
  grep -q 'f() = 2' "$work/verified/library.txt"
)

# A CLI-only build can be selected on unsupported NIF targets. It must
# still require backend: :cli explicitly.
export MIX_ENV=cli
mkdir config
printf 'import Config\nconfig :jj, :build_native, false\n' > config/config.exs
mix compile --warnings-as-errors
export JJ_RELEASE_REPO="$work/release-workspace"
mix run -e '
path = System.fetch_env!("JJ_RELEASE_REPO")
{:error, %{category: :unsupported_capability}} = JJ.open(path)
{:ok, cli} = JJ.open(path, backend: :cli, executable: System.fetch_env!("JJ_EXECUTABLE"))
{:ok, _} = JJ.Revision.resolve(cli, {:bookmark, "reviewed"})
IO.puts("Explicit CLI opt-in verified on a CLI-only build.")
'
