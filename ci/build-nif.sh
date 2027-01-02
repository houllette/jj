#!/usr/bin/env bash
# Build one local RustlerPrecompiled release asset. No uploads or tagging.
set -euo pipefail
out="${1:?directory for the NIF archive}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

host=$(rustc -vV | sed -n 's/^host: //p')
target=${2:-$host}
if [[ "$target" != "$host" && "$host:$target" != *-apple-darwin:*-apple-darwin ]]; then
  echo "Cross-building only supported between macOS targets" >&2
  exit 2
fi
case "$target" in
  aarch64-apple-darwin|x86_64-apple-darwin) ext=dylib ;;
  aarch64-unknown-linux-gnu|x86_64-unknown-linux-gnu) ext=so ;;
  *) echo "Unsupported release target $target" >&2; exit 2 ;;
esac
nif=$(elixir -e 'IO.write(JSON.decode!(File.read!("compatibility.json"))["native"]["nif"])')
version=$(sed -n 's/^version = "\(.*\)"$/\1/p' native/jj_nif/Cargo.toml)
grep -q "version: \"$version\"," mix.exs
lib="libjj_nif-v$version-nif-$nif-$target.so"
(
  cd native/jj_nif
  # Keep checkout and registry paths out of published binaries.
  flags=("--remap-path-prefix=$PWD=/jj_nif" "--remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=/cargo")
  args=()
  release=${CARGO_TARGET_DIR:-target}/release
  if [[ "$host" != "$target" ]]; then
    args+=(--target "$target")
    release=${CARGO_TARGET_DIR:-target}/$target/release
  fi
  if [[ "$ext" = dylib ]]; then
    # CARGO_ENCODED_RUSTFLAGS overrides the local macOS linker settings.
    flags+=(-C link-arg=-undefined -C link-arg=dynamic_lookup)
    args+=(-- -C 'link-arg=-Wl,-install_name,@rpath/libjj_nif.dylib')
  fi
  export CARGO_ENCODED_RUSTFLAGS
  CARGO_ENCODED_RUSTFLAGS=$(IFS=$'\x1f'; echo "${flags[*]}")
  cargo rustc --release --locked --lib "${args[@]}"
  cp "$release/libjj_nif.$ext" "$tmp/$lib"
  if [[ "$ext" = dylib ]]; then
    otool -D "$tmp/$lib" | grep -Fxq '@rpath/libjj_nif.dylib'
    # Intel linkers may emit an unsigned binary. Ad hoc sign that copy.
    if ! codesign -d "$tmp/$lib" >/dev/null 2>&1; then codesign -s - "$tmp/$lib"; fi
    codesign --verify "$tmp/$lib"
  fi
)
# Keep ownership and timestamps from the build host out of release checksums.
elixir -e '
  [source, name, destination] = System.argv()
  entry = {String.to_charlist(name), String.to_charlist(source)}
  options = [:compressed, uid: 0, gid: 0, mtime: 0, atime: 0, ctime: 0, mode: 0o755]
  :ok = :erl_tar.create(String.to_charlist(destination), [entry], options)
' "$tmp/$lib" "$lib" "$out/$lib.tar.gz"
echo "$out/$lib.tar.gz"
