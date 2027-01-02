# Security and private reports

Use trusted local repositories, configuration, objects and revset expressions.
The default Rustler NIF runs inside the BEAM VM with the application's
permissions. A fatal native fault can terminate the VM. The native adapter
isolates user configuration and loads repository data directly. Treat
release assets and native dependencies as part of your application.

The optional CLI backend requires trusted executables. It constrains the
command environment and disables ordinary Git transports and hooks. Both
adapters reject implicit jj repository and workspace settings. Treat
backing Git configuration as trusted. Subprocesses can access files
available to the calling account. Run untrusted work in a separately
isolated environment.

Remote calls explicitly enable one Git protocol for the selected endpoint.
Trust the URL, Git executable, authentication wrapper and local configuration.
Keep credentials out of URLs and diagnostics. A push lease can authorize
a non-fast-forward update or deletion. Review both old and new targets.
Checkout and snapshot operations can read or materialize files and symlinks.
Use a dedicated application-owned directory.

Treat diagnostics, ref names, revision metadata, patches, operation history
and filesystem paths as private. Keep them out of logs and issue reports
unless you have checked and redacted the contents.

For sensitive issues, use the repository's private vulnerability reporting
option if enabled, or request a private contact from the maintainers without
sharing sensitive details publicly. A dedicated reporting contact and
support policy have yet to be confirmed.

Include the package version, backend, jj and Git versions when applicable,
OS, CPU architecture, Elixir and OTP versions, the affected
operation and a minimal reproduction using disposable local data. Preserve
the original evidence for an interrupted mutation before attempting recovery.
