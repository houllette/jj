#!/usr/bin/env bash
# Build the conformance tools in a private prefix. Never called by Mix.
set -euo pipefail
prefix="${1:?supply an absolute installation directory}"
[[ $prefix == /* && ! -e $prefix/bin/jj && ! -e $prefix/bin/git ]] || {
  echo "Choose a fresh absolute prefix." >&2
  exit 2
}
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$prefix/bin"
cd "$scratch"

case "$(uname -m)" in
  aarch64) arch=aarch64; jj_hash=70e76772b37f5ef6bab8f896958b9bff9c9ace880b7219f7ca22a31887603dd9 ;;
  x86_64) arch=x86_64; jj_hash=8b9f6a597d9c06a6e12cc4462438ce0b19c8bf493344423f8d66a099601ffd2e ;;
  *) echo "Unsupported Linux architecture" >&2; exit 2 ;;
esac
[[ $(uname -s) == Linux ]]
curl -fsSL --retry 3 -o jj.tar.gz \
  "https://github.com/jj-vcs/jj/releases/download/v0.48.0/jj-v0.48.0-$arch-unknown-linux-musl.tar.gz"
printf '%s  jj.tar.gz\n' "$jj_hash" | sha256sum --check
tar -xzf jj.tar.gz ./jj
install -m 755 jj "$prefix/bin/jj"

curl -fsSL --retry 3 -o git.tar.xz https://www.kernel.org/pub/software/scm/git/git-2.56.1.tar.xz
printf '%s  git.tar.xz\n' f0b0bf89264b9bd2e1c640363e7529643989da76281600473c50745cd34a607f | sha256sum --check
tar -xf git.tar.xz
make -s -j4 -C git-2.56.1 prefix="$prefix" NO_RUST=1 NO_GETTEXT=1 NO_TCLTK=1 \
  NO_CURL=1 NO_EXPAT=1 NO_PERL=1 NO_PYTHON=1 NO_OPENSSL=1 install
"$prefix/bin/jj" --version
"$prefix/bin/git" --version
