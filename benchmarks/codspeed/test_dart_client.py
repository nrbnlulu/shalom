"""Use CodSpeed's walltime fixture to drive an already-running Dart AOT client."""

import math
import os
import select
import statistics
import subprocess
from pathlib import Path

import pytest


def reply(process):
    if not select.select([process.stdout], [], [], 180)[0]:
        raise TimeoutError("Dart benchmark did not acknowledge the command")
    line = process.stdout.readline()
    if not line:
        raise RuntimeError(f"Dart benchmark exited (status {process.poll()})")
    return line.strip()


@pytest.mark.parametrize("items", [1_000, 10_000], ids=["1k-10-watchers", "10k-10-watchers"])
def test_changed_write_to_last_watcher(benchmark, items):
    measure_delivery(benchmark, items, "write")


@pytest.mark.parametrize("items", [1_000, 10_000], ids=["1k-10-watchers", "10k-10-watchers"])
def test_upsert_to_last_watcher(benchmark, items):
    measure_delivery(benchmark, items, "upsert")


def measure_delivery(benchmark, items, command):
    process = subprocess.Popen(
        ["target/codspeed-dart-client", "target/release/libshalom_ffi.so", str(items)],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
    )
    samples = []

    def update():
        process.stdin.write(f"{command}\n")
        process.stdin.flush()
        revision, elapsed_us, gap_us = map(int, reply(process).split())
        assert revision == len(samples) + 1 and 0 < gap_us <= elapsed_us
        samples.append((elapsed_us, gap_us))

    try:
        assert reply(process) == "ready"
        # Exclude first population and initial cache/allocator warm-up.
        for _ in range(3):
            update()
        benchmark.pedantic(update, iterations=1, rounds=10)
        process.stdin.close()
        assert process.wait(timeout=30) == 0
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()
        process.stdin.close()
        process.stdout.close()

    # pytest-codspeed may call update once more to obtain a return value.
    measured = samples[3:13]
    elapsed = statistics.median(x for x, _ in measured) / 1_000
    gaps = sorted(y for _, y in measured)
    p95_gap = gaps[math.ceil(0.95 * len(gaps)) - 1] / 1_000
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with Path(summary).open("a") as out:
            out.write(f"- {command}, {items:,} items, 10 watchers: Dart median delivery **{elapsed:.3f} ms**, "
                      f"p95 longest isolate timer gap **{p95_gap:.3f} ms** ({len(gaps)} updates).\n")
