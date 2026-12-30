# Performance measurements

These are local observations from 30 December 2026 on an Apple M2 Pro with
macOS 27.2.1, Elixir 1.20.5, OTP 29.2, ExCmd 0.18.0, jj 0.48.0 and Git 2.56.1.
The runs used small text files on local disk and an already compiled Mix
project. They give a starting point for evaluating future adapters. They do
not establish throughput or latency guarantees.

## Public API

The fixture created 512 sequential Git commits, two branches off the last
commit, an empty working-copy commit and the jj root, for 516 visible rows.
Each row below summarizes 20 sequential calls, using nearest-rank percentiles.
The revision lookup, query and diff shared a pinned view. Each rebase moved
one tip between two parents and checked the entire visible graph.

| Operation | Median (ms) | p95 (ms) |
| --- | ---: | ---: |
| Open and probe both executables | 110.45 | 113.83 |
| Resolve a complete change ID | 23.79 | 24.96 |
| Query a page of 100 revisions | 29.23 | 30.74 |
| Compare a parent and child | 103.34 | 105.44 |
| Rebase one tip and verify correspondence | 342.14 | 350.38 |

A single initial import took 317.23 ms. A final export took 245.02 ms.
Query costs include template evaluation. Diff and rebase check native path
encoding. Large trees, many descendants, large patches, long histories and
different storage can change these costs substantially.

## Independent transformations

The [detached experiment](detached.md) compared twenty batches for each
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
mix compile --warnings-as-errors
mix run --no-compile bench/history.exs
python3 bench/measure.py 20
```
