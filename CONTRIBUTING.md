# Contributing

Use Elixir 1.20.5, OTP 29.2, Hex 2.8.0, Rust 1.101.0 with Cargo, Clippy and
rustfmt, a POSIX C11 compiler, Perl, jj 0.48.0 and Git 2.56.1.
See the [README](README.md) for the current scope and
[backend design](guides/backends.md) for the division of responsibilities.

## Set up the tools

Source checkouts compile the NIF with Rustler. Install the pinned Rust
toolchain before compiling the Mix project. Run Cargo from `native/jj_nif`
so it picks up the platform linker settings. The first build downloads the
locked Rust dependencies. Production Mix builds use the release profile.

Provide jj and Git on `PATH` for the cross-backend tests. On Linux x86-64
or arm64, a checkout includes
an optional script that downloads the pinned release archives, checks their
SHA-256 digests and installs into a fresh private prefix. It requires bash,
curl, tar, xz, make, a C compiler, zlib headers and standard GNU build tools.

```sh
prefix="$(mktemp -d)"
bash ci/install-tools.sh "$prefix"
export PATH="$prefix/bin:$PATH"
jj --version
git --version
```

For macOS, obtain the tagged
[jj release](https://github.com/jj-vcs/jj/releases/tag/v0.48.0) and the exact
Git version. The release archive checksums are in `compatibility.json`.
Use `JJ_EXECUTABLE` only for the fixture runner. Application code can select
absolute executable paths when opening a workspace with `backend: :cli`.

## Run the checks

```sh
mix deps.get --check-locked
(cd native/jj_nif && cargo fmt --check && cargo clippy --locked --all-targets -- -D warnings && cargo test --locked)
mix format --check-formatted
mix format --check-formatted examples/*.exs bench/*.exs
mix compile --warnings-as-errors
mix test --warnings-as-errors
mix plumbline.ci
mix docs --warnings-as-errors
bash ci/consumer.sh
```

Plumbline enforces formatting, clean compilation, strict Credo, the dependency
graph check, Doctor documentation and typespec coverage, Dialyzer, package
rules and 100% Elixir line coverage. Only **JJ.Internal.Native.Nif** is
excluded from Elixir coverage. Its stubs are replaced when Rustler
loads the library. The adapter, job protocol and CLI remain instrumented.
The first Dialyzer run builds the PLT. Compile the project before
Plumbline so its input digest includes the generated files under `priv/`.
Transport tests use disposable local endpoints only.
CI also compares the standard lock to the base revision of a pull request.

The tests require real binaries. They create local Git objects with fixture
identities and fixed dates, use only local filesystem endpoints, and verify exports
in an independent Git clone. The same public workflows run on native and
CLI handles. Native writer tests use Perl to hold jj's advisory lock.
CLI fault tests inject process failures through temporary executable
wrappers. Add observable ExUnit assertions for changes
to selection, state transitions, limits, or error classification. Keep
transport fault tests separate from the backend-independent acceptance tests.

`ci/consumer.sh` runs `mix hex.build`, checks the unpacked files, compiles
a fresh Mix consumer and exercises all three examples and the clean and conflicted
Git workflows. It also tests a cached precompiled NIF in a disposable OTP
release without command-line tools, verifies the exported branch in Git
and checks an explicit CLI-only build.
No publishing credentials are required. The Dockerfile under
`ci/` can build a private Linux test image with `docker build -f ci/Dockerfile ci`.
Use a disposable container with an init process when testing child cleanup.

## Compatibility and release gate

The [jj package](https://hex.pm/packages/jj) is published from
[houllette/jj](https://github.com/houllette/jj). Use the Hex dependency
in the [installation instructions](README.md#installation) for consumers
and a checkout of this repository to develop the adapter.

Before any release, confirm the Hex name, repository and package owners,
security reporting route, MIT and Apache-2.0 attribution, supported matrix and
release authorization with the maintainers. Require a passing native CI run
for each advertised tuple, including the clean consumer. Compare package
contents against the allowlist and exclude built executables, repository
state, test data and credentials. Record migration notes and benchmark
conditions. Tagging and publication are separate, explicitly authorized steps.

### Prepare a release candidate

1. Match the version in `mix.exs` and `native/jj_nif/Cargo.toml`. Update
   the lockfile. Use identical sources on each host in `compatibility.json`.
2. Run `bash ci/build-nif.sh tmp/assets` on each target. Use the pinned
   Bookworm image in `ci/Dockerfile` for Linux. Check the output of
   `readelf --version-info` on the shared library before release. The
   highest required glibc version should be at most 2.34. To cross-build
   the Intel Mac archive on Apple Silicon, install the target with
   `rustup target add x86_64-apple-darwin` and pass
   `x86_64-apple-darwin` as the second argument to `ci/build-nif.sh`.
   Test the resulting library in a matching BEAM runtime. Collect all
   `.so.tar.gz` files in one directory. Use an empty directory per version.
3. Run `bash ci/stage-package.sh tmp/assets`. It checks the target set,
   archive members and CPU types, then writes the SHA-256 manifest and
   the Hex tarball to that directory. It does not edit the checkout.
4. Run `bash ci/consumer.sh tmp/assets` on each target with a copy of the
   complete directory. This checks the extracted library against the archive
   byte for byte and runs the full suite using the precompiled package, then
   tests a separate source build and a deployed OTP release. The no-argument
   check can use a single locally built asset in development.
5. For an authorized release, attach those exact NIF archives to the
   matching `vVERSION` GitHub release. Use the verified checksum manifest
   in the root of the release source tree when building for publication.
   Confirm the Hex contents match the tested candidate. A plain checkout
   without `checksum-Elixir.JJ.Internal.Native.Nif.exs` produces a source-only
   package. See the [RustlerPrecompiled guide](https://hexdocs.pm/rustler_precompiled/precompilation_guide.html).

These scripts never tag, publish or upload files.

Treat any jj-lib, jj or Git version change as a compatibility change. Update the
manifest, pinned downloads, checksums, CI, fixtures, version probes and
release-specific documentation together. Review the upstream code and
local overrides in `native/jj_nif/vendor/README.md` on every jj-lib update.
Keep detached operations disabled until their
[correctness and retention requirements](guides/detached.md) pass.
