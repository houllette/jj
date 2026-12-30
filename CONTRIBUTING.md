# Contributing

Use Elixir 1.20.5, OTP 29.2, a POSIX C11 compiler, jj 0.48.0 and Git 2.56.1.
Use Hex 2.8.0 to reproduce CI package metadata.
See the [README](README.md) for the current scope and
[backend design](guides/backends.md) for the division of responsibilities.

## Set up the tools

Provide jj and Git on `PATH`. On Linux x86-64 or arm64, a checkout includes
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

For macOS arm64, obtain the tagged
[jj release](https://github.com/jj-vcs/jj/releases/tag/v0.48.0) and the exact
Git version. The release archive checksums are in `compatibility.json`.
Use `JJ_EXECUTABLE` only for the fixture runner. Application code can select
absolute paths explicitly when opening a workspace.

## Run the checks

```sh
mix deps.get --check-locked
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
rules and 100% Elixir line coverage. The first Dialyzer run builds the PLT.
CI also compares the standard lock to the base revision of a pull request.

The tests require real binaries. They create local Git objects with fixture
identities and fixed dates, never fetch from a remote, and verify exports
in an independent Git clone. Fault tests inject process failures through
temporary executable wrappers. Add observable ExUnit assertions for changes
to selection, state transitions, limits, or error classification. Keep
transport fault tests separate from the backend-independent acceptance tests.

`ci/consumer.sh` runs `mix hex.build`, checks the unpacked files, compiles
a fresh Mix consumer and exercises both examples and the clean and conflicted
Git workflows. It also builds a disposable production OTP release and verifies
a pinned read and an empty export from outside the consumer source tree.
No publishing credentials are required. The Dockerfile under
`ci/` can build a private Linux test image with `docker build -f ci/Dockerfile ci`.
Use a disposable container with an init process when testing child cleanup.

## Compatibility and release gate

The [jj package](https://hex.pm/packages/jj) is published from
[houllette/jj](https://github.com/houllette/jj). Use the Hex dependency
in the [installation instructions](README.md#installation) for consumers
and a checkout of this repository to develop the adapter.

Before any release, confirm the Hex name, repository and package owners,
security reporting route, MIT attribution, exact supported matrix and
release authorization with the maintainers. Require a passing native CI run
for each advertised tuple, including the clean consumer. Compare package
contents against the allowlist and exclude built executables, repository
state, test data and credentials. Record migration notes and benchmark
conditions. Tagging and publication are separate, explicitly authorized steps.

Treat any jj or Git version change as a compatibility change. Update the
manifest, pinned downloads, checksums, CI, fixtures, version probes and
release-specific documentation together. Qualify the next jj version after
the first release candidate. Keep detached operations disabled until their
[correctness and retention requirements](guides/detached.md) pass.
