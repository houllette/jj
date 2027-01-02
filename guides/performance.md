# Performance measurements

These local observations use an Apple M2 Pro with macOS 27.2.1, Elixir
1.20.5 and OTP 29.2. The native backend embeds jj-lib 0.48.0. The CLI
backend uses ExCmd 0.18.0, jj 0.48.0 and Git 2.56.1. Runs used small text
files on local disk. Other machines, storage and graphs will give
different results.

## Public API

On 1 January 2027, `bench/history.exs` ran the same workload sequentially
with each backend in a production Mix build. The native library used
Cargo's release profile. Each fixture created 512 sequential Git commits,
two branches off the last commit, an empty working-copy commit and the jj
root, for 516 visible rows.
Each row below summarizes 20 sequential calls, using nearest-rank percentiles.
The revision lookup, query and diff shared a pinned view. Each rebase moved
one tip between two parents. Native used the jj index to inspect the affected
commits and the changes between the two views. The CLI adapter compared
the full visible graphs.

| Operation | Native median (ms) | Native p95 (ms) | CLI median (ms) | CLI p95 (ms) |
| --- | ---: | ---: | ---: | ---: |
| Open and verify a workspace | 2.21 | 2.43 | 108.00 | 110.92 |
| Resolve a complete change ID | 1.34 | 1.65 | 23.72 | 24.44 |
| Query 100 revisions | 4.82 | 6.08 | 29.20 | 30.43 |
| Compare a parent and child | 4.50 | 5.19 | 102.09 | 106.61 |
| Rebase one tip and verify correspondence | 23.08 | 25.24 | 339.86 | 344.34 |

A single initial import took 77.92 ms native and 324.19 ms CLI. A final
export took 39.34 ms native and 240.97 ms CLI. The CLI open checks both
executables. Both adapters validate path encoding before diff and rebase.
These measurements exclude compilation and fixture setup and do not measure
concurrent throughput, native memory use or worst-case latency.

## Independent transformations

The [detached experiment](detached.md) used the CLI only on 30 December
2026. It compared twenty batches for each
width and mode. All 120 batches finished. Each included one recorded conflict.
Any failed validation aborts the run. No observations were dropped.

| Mode | Width | Median (ms) | p95 (ms) | Cleanup median (ms) | CPU (s) | Peak (KiB) | Failures |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Isolated | 2 | 345.69 | 352.53 | 68.87 | 7.81 | 1,620 | 0/20 |
| Detached | 2 | 125.50 | 130.52 | 23.81 | 3.72 | 852 | 0/20 |
| Isolated | 4 | 468.89 | 485.45 | 115.65 | 12.65 | 2,452 | 0/20 |
| Detached | 4 | 162.00 | 167.77 | 26.18 | 4.28 | 916 | 0/20 |
| Isolated | 8 | 740.76 | 770.97 | 206.91 | 23.36 | 4,116 | 0/20 |
| Detached | 8 | 241.77 | 255.66 | 31.95 | 5.17 | 1,044 | 0/20 |

Each batch starts with the same small graph and a new, already opened base
workspace. The isolated mode copies and opens an independent store per
worker inside the timed interval. Detached workers share the base. Both
time local rebases, operation discovery and pinned graph verification.
These measurements use the experimental harness and exclude the public
rebase planner, initial fixture construction, independent transfer and GC.

Cleanup times measure deleting the batch workspaces and base. CPU is the
sum of child user and system CPU for the entire 20-trial invocation including
Mix startup and fixture creation, as reported to Python by the OS.
Peak disk is the maximum observed sum of allocated file blocks in the
temporary directory, including the template. Sampling at roughly 10 ms
intervals can miss brief peaks. Shared filesystem blocks may be counted
more than once. No retention or concurrency guarantee follows from this run.

## Reproduce

From a source checkout with the tested toolchain and Python 3 available,
run these separately on an otherwise quiet machine.

```sh
MIX_ENV=prod mix compile --warnings-as-errors
MIX_ENV=prod mix run --no-compile bench/history.exs
python3 bench/measure.py 20
```
