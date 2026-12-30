# Security and private reports

Use the package with trusted local repositories and executables.
The adapter constrains the command environment and disables ordinary Git
transports and hooks. Local repository and workspace configuration still
apply. A subprocess may access files available to the calling account.
Run untrusted work in a separately isolated environment.

Treat diagnostics, ref names, revision metadata, patches, operation history
and filesystem paths as private. Keep them out of logs and issue reports
unless you have checked and redacted the contents.

For sensitive issues, use the repository's private vulnerability reporting
option if enabled, or request a private contact from the maintainers without
sharing sensitive details publicly. A dedicated reporting contact and
support policy still need confirmation before the initial release.

Include the package, jj, Git, OS, Elixir and OTP versions, the affected
operation and a minimal reproduction using disposable local data. Preserve
the original evidence for an interrupted mutation before attempting recovery.
