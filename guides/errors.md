# Handling failures and uncertain writes

All fallible public calls return `{:ok, value}` or `{:error, %JJ.Error{}}`.
Check the error's `operation`, `phase`, and `outcome` together. Phase is one of
`:validate`, `:probe`, `:before`, `:execute`, `:decode`, or `:after`. A preliminary
read can fail with the name of the read that failed.

| Outcome | Interpretation |
| --- | --- |
| `:unchanged` | This request did not write, or a verified no-op left the observed graph unchanged. A concurrent writer may still exist. |
| `:applied` | The write took effect. Later verification or the command itself reported a problem. |
| `:unknown` | A write could have taken effect. The observed operation cannot be attributed conclusively or Git effects are uncertain. |

Reads use `:unchanged`. For a mutation, preserve the error before inspecting
the workspace. Retain both `before_operation` and `after_operation` when
present. Never infer that Git refs are unchanged from equality of jj operation
IDs. A process interruption can occur between ref updates.

```elixir
case JJ.rebase(repo, selection, onto: target, expected_operation: start) do
  {:ok, %{complete?: true, conflicted?: false} = result} ->
    {:verify_ancestry_and_tree, result}

  {:ok, result} ->
    {:inspect, result.conflicts, result.unresolved}

  {:error, %JJ.Error{outcome: :unchanged} = error} ->
    {:check_inputs, error.category}

  {:error, error} ->
    {:reconcile, error.before_operation, error.after_operation, error.details}
end
```

These return values are application decisions. There is no automatic retry,
rollback, ref repair or operation reconciliation.

## Responding to categories

| Category | Next inspection |
| --- | --- |
| `:executable_missing`, `:unsupported_version`, `:unsupported_capability` | Check the selected binary pair, store layout, topology and capabilities. |
| `:not_repository`, `:unsafe_destination`, `:invalid_options` | Verify the exact primary workspace root, backing directory and options. |
| `:invalid_selector` | Check the typed ID or literal name. A non-fast-forward bookmark move has `details.reason == :not_fast_forward`. |
| `:missing_revision`, `:ambiguous_revision` | Query the pinned view, then select one complete visible commit ID. Check local and remote bookmark targets separately. |
| `:stale_operation`, `:divergent_operations` | Review the expected head, observed IDs, and `details.heads` if present. No merge is performed. |
| `:timeout`, `:cancelled`, `:output_limit`, `:transport_lost` | Discard incomplete output. Inspect the operation and any local Git refs before deciding whether another attempt is appropriate. |
| `:decode_failed`, `:unsupported_path_encoding`, `:incomplete_mapping` | Verify the version and record evidence. A failed inspection gives no assurance of a clean tree. |
| `:export_incomplete` | Inspect the preflight reason or compare `details.refs_before`, `refs_after`, `changes`, and `unexpected` when available. |
| `:command_failed` | Inspect the exit status and bounded stderr. Syntax errors and inaccessible old operations can land here. No error category is guessed from localized prose. |

An export stopped with `details.reason == :pending_tags` would have included
tag changes. Review the tag inventory in `details.tags` and use a store with
only intended bookmark updates. A reason of `:import_required` means observed
Git heads and imported tracking refs differ. Inspect them before importing.
For `:pending_remote_refs`, compare `details.remote_changes` with your intended
tracking refs. A forgotten remote bookmark can otherwise remove a local
Git tracking ref during export.

Ordinary inspection hides diagnostics, details, author configuration,
executables and filesystem locations. Explicit access to these fields can
reveal private paths or content. Avoid logging them. Operation history is
local, can contain command arguments, and may be garbage collected.

## Interpreting a partial rewrite

The mapping only includes verified old and new IDs. An unresolved entry
records its source, candidate IDs and a reason. `:missing`, `:multiple` and
`:divergent` describe ambiguous identity. `:emptied` marks a formerly nonempty
contribution that became empty. `:parent_mismatch` and `:unverified_parent`
prevent a guess about topology. `:missing_sibling` and `:unexpected_revision`
flag differences outside the expected rewrite. Treat every incomplete
correspondence as requiring inspection, even if no conflict was found.
