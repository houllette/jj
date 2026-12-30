# Decision on detached operations

**Decision on 30 December 2026** — Keep `JJ.capabilities(repo).detached`
false on jj 0.48.0. Use a separate disposable workspace and independent bare
Git store per transformation. Copying a workspace that points to an external
store can leave both copies attached to the same store. Verify the backing
paths and retain the intended clean Git refs independently.

## What the experiment did

The [jj command reference](https://docs.jj-vcs.dev/v0.48.0/cli-reference/)
describes `--at-operation` and `--no-integrate-operation`. The private
experiment allows only a local, exact rebase with those flags. It does
not integrate, restore, push or export any detached operation. The benchmark
and its disposable Git fixture are excluded from the package.

1. Save the baseline operation, all head files, the full visible graph,
   worktree bytes and a native snapshot of all Git refs. Include an
   untracked binary file.
2. From that same baseline run batches of 2, 4 and 8 concurrent rebases.
   Each batch includes one incompatible destination. Identify candidate
   operation files in the local operation store. Read each full ID back
   through jj and verify its parent and per-request writer marker.
3. Read each graph independently. Check the exact new parent, original
   logical identity, local bookmark, conflict flag, conflict paths and
   unchanged commit IDs outside the selection. Recheck the active view.
4. Interrupt a separate write with a 1 ms process limit. Reopen the consumer
   and revalidate the earlier results. The interruption has unknown outcome.
5. For two clean results, copy objects into separate bare Git stores without
   hardlinks, create the intended ref in each copy and clone with ordinary
   Git using `--no-local`. Compare parent, tree and bytes and run `git fsck`.
6. In a disposable copy only, run jj garbage collection with immediate
   expiration, pinned to the active head and ignoring working files.
   Count remaining detached operation files and check each distinct result
   commit through Git. Recheck the baseline and independent clones.

## Observed on macOS arm64

| Check | Result |
| --- | --- |
| Individually addressable detached operations | 14 of 14 |
| Recorded conflicts | 3, all on the expected path |
| Active heads, visible baseline graph, working files and ordinary Git refs | Unchanged |
| Side effects in the source Git store | 8 private retention refs added, none removed |
| Previously observed views after the interrupt and reopen | All 14 readable |
| Independent clean clones | 2 verified |
| Surviving detached views after immediate collection in a copy | 0 of 14 |
| Surviving distinct result commits in the collected copy | 0 of 8 |
| Baseline operation after collection | Preserved |

Repeated requests can create identical commit objects, so the number of
distinct commits and private refs varies by run. The result is specific to
this local layout, expiration policy and fixture. It implies no general
retention period.

The measured [latency and disk savings](performance.md) are useful, but
the CLI exposed an abbreviated ID in human diagnostics. Discovering the
full IDs required private operation-store filenames and exclusive control
of the experiment. The new private Git refs and collection behavior also
preclude a promise that the source is unchanged or that an operation ID
retains a result. Revisit detached support when an adapter can reliably
return the transaction's full ID, account for external side effects and
provide a tested retention strategy.

## Reproduce

Run these commands from the source checkout. Both use disposable data.

```sh
mix test test/detached_test.exs
mix run bench/detached.exs safety
```
