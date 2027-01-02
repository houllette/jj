# Jujutsu source included with JJ

The files below come from [Jujutsu 0.48.0](https://github.com/jj-vcs/jj/tree/7c41378fabc3603d72c4b77fc3ab77cc0aab1412), copyright The Jujutsu Authors. The [Apache License 2.0](jj-git-backend/LICENSE) applies to this material.

* `jj-git-backend/` contains `Cargo.toml`, `LICENSE` and `src/` from the [0.48.0 crate](https://crates.io/crates/jj-git-backend/0.48.0). The archive SHA-256 is `56a355b5dfbfab78a30796410614ac2abcbfbce9f671c388b57006429fa2adc3`. The only code change is in `gix_open_opts_from_settings` in `src/git_backend.rs`. It uses `gix::open::Options::isolated()` so that opening jj's backing Git repository ignores ambient Git configuration. The upstream API does not expose this setting. Mutating the VM's process environment would also affect unrelated applications.
* `source_symbol.rs` is the production portion of `cli/src/source_symbol.rs`. The upstream CLI uses this scanner to choose the context displayed in Git patch hunk headers. Tests from the CLI crate are omitted.
* `../src/revsets.toml` is the unmodified `cli/src/config/revsets.toml`. It supplies the default revset aliases, including the immutable heads policy.
* `../src/patch.rs` adapts the Git patch rendering rules from `cli/src/diff_util.rs` for the binary streaming interface.

Review this list and the patch against the new upstream sources whenever the locked Jujutsu version changes. Remove the local crate override when jj-lib provides an isolated opening mode.
