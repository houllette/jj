"""Measure child CPU and sample allocated blocks around the Elixir fixture."""
import json
import math
import os
from pathlib import Path
import resource
import subprocess
import sys
import tempfile
import time


def allocated(directory):
    total = 0
    try:
        with os.scandir(directory) as entries:
            for entry in entries:
                try:
                    total += entry.stat(follow_symlinks=False).st_blocks * 512
                    if entry.is_dir(follow_symlinks=False):
                        total += allocated(entry.path)
                except FileNotFoundError:
                    pass  # The Elixir process can remove a sample at any time.
    except FileNotFoundError:
        pass
    return total


def cpu():
    r = resource.getrusage(resource.RUSAGE_CHILDREN)
    return r.ru_utime + r.ru_stime


def percentile(values, percent):
    return round(sorted(values)[math.ceil(percent * len(values) / 100) - 1] / 1000, 2)


def sample(mode, width, repeats):
    args = ["mix", "run", "--no-compile", "bench/detached.exs", mode, str(width), str(repeats)]
    with tempfile.TemporaryDirectory() as tmp:
        peak = 0
        start = cpu()
        with subprocess.Popen(args, env=dict(os.environ, TMPDIR=tmp), stdout=subprocess.PIPE) as proc:
            while proc.poll() is None:
                peak = max(peak, allocated(tmp))
                time.sleep(0.01)
            if proc.returncode:
                raise SystemExit(f"Failed batch in {mode} at width {width}")
            report = json.loads(proc.stdout.read().splitlines()[-1])
        elapsed = cpu() - start
    batches = report["batches"]
    assert len(batches) == repeats
    latency = [row["latency_us"] for row in batches]
    cleanup = [row["cleanup_us"] for row in batches]
    return dict(mode=mode, width=width, trials=repeats,
                p50_ms=percentile(latency, 50), p95_ms=percentile(latency, 95),
                cleanup_p50_ms=percentile(cleanup, 50), cpu_s=round(elapsed, 2),
                peak_kib=math.ceil(peak / 1024), failed=report["failed"])


if __name__ == "__main__":
    os.chdir(Path(__file__).resolve().parents[1])
    repetitions = int(sys.argv[1]) if len(sys.argv) > 1 else 20
    if not 1 <= repetitions <= 100:
        raise SystemExit("Choose 1 to 100 repetitions")
    for n in (2, 4, 8):
        for kind in ("isolated", "detached"):
            print(json.dumps(sample(kind, n, repetitions)), flush=True)
