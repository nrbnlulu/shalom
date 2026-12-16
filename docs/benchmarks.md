# Benchmarks

## Opaque-only callbacks versus #184

[#187](https://github.com/nrbnlulu/shalom/pull/187) removed the FRB codec
cache and uses FFI on native and Dart–JS/Wasm interop in browsers.
The comparison baseline (#184, `83aa632`) uses opaque batches on native
with `--batch` and the old FRB/serde cache on web. No 50 ms batching or
dataloader was enabled on either revision.

| Median write to last of ten watchers | Items | #184 | Opaque-only |
|---|---:|---:|---:|
| Native AOT | 1,000 | 11.15 ms | 11.51 ms |
| Native AOT | 10,000 | 192.47 ms | 173.96 ms |
| Chromium (dart2js + Rust Wasm) | 1,000 | 158.40 ms | 50.00 ms |
| Chromium (dart2js + Rust Wasm) | 10,000 | 2,030.45 ms | 491.55 ms |

Both checkouts built from source with the same stock Dart 3.15.0-118.1.beta,
release Rust, Linux x64 / Core Ultra 7 255HX, CPUs 0–7. Four fresh processes
per arm, alternating order. Each write changes the first title in a full
nested response; every watcher must receive that revision exactly once.
Native: three warm-ups and ten measured updates per size. Chromium 159:
three warm-ups and five measured updates per size, same browser benchmark
source copied into both checkouts. Values are medians of process medians;
compare within a platform, not across the two different compilers/harnesses.
At 10,000 items, native p95 longest timer gap was 107.96 ms on #184 and
94.76 ms on #187 (median of four run-level p95s). No browser timer probe was
included. These are cache-delivery times, not UI frame times or app input latency.
The T5HOB burst replay has not been run on this revision.

From the repository root, build and run the native benchmark:

```bash
cargo build --locked --release -j 2 -p shalom_ffi
lib="$PWD/target/release/libshalom_ffi.so"
cd dart/shalom
dart pub get
dart compile aot-snapshot benchmark/opaque_batch.dart -o /tmp/cache.aot
BENCH_ITEMS=10000 BENCH_WATCHERS=10 BENCH_SAMPLES=10 \
  dartaotruntime /tmp/cache.aot "$lib"  # append --batch on #184 only
```

For the browser benchmark, build the matching Wasm module with
`task build:web OUTPUT=dart/shalom/benchmark/pkg`, then run
`dart test -p chrome benchmark/browser_delivery.dart` from `dart/shalom`.
The [raw samples](https://github.com/nrbnlulu/shalom/blob/main/benchmarks/codspeed/opaque_only_comparison.jsonl)
include backend selection, per-update delivery times and native timer gaps.

## Dart client CI measurements

The **Dart client** CodSpeed job measures elapsed time from a changed write
through delivery to the last of ten watchers, at 1,000 and 10,000 items. It
compiles Shalom and the Dart fixture ahead of time, starts a client per size,
warms it with three writes, then measures ten more. The Python CodSpeed
fixture times a command and acknowledgment over a pipe to the warm Dart
process; each watcher must receive the new revision exactly once. Build time,
client startup, registration, and teardown are excluded.

The Actions step summary also reports the Dart-side median delivery time and
the p95 of the longest gap seen by a 1 ms isolate timer during each write.
These two diagnostics come from Dart itself. They are separate from the
CodSpeed walltime measurement, which includes the pipe round trip. The Rust
CPU simulation job continues to measure normalization and reads in isolation.

## Ferry comparison in Flutter

The [Flutter harness](https://github.com/nrbnlulu/shalom/tree/main/benchmarks/ferry_comparison)
compares Shalom's default native opaque cache after
[#187](https://github.com/nrbnlulu/shalom/pull/187) (`b18aa80`) with
[Ferry](https://github.com/gql-dart/ferry) (`ferry_cache` 0.10.1) using its
default in-memory store and normalization policies. Both run the same query
against the same Dart maps: a list of items with scalars, a string list and a
nested owner. This measures the cache APIs; it excludes network, JSON
parsing, generated models, and widget rebuilds. Compare the results within
this Flutter release run.

### Setup

- Flutter 3.47.9 / Dart 3.13.7 in Linux x64 release mode (AOT), with release
  Rust 1.90.0 on an Intel Core Ultra 7 255HX, pinned to CPUs 0–7.
- Four fresh processes per backend for the read/write suite and for each
  watcher count, alternating backend order. Timings are medians of process
  medians. [Raw samples](https://github.com/nrbnlulu/shalom/blob/main/benchmarks/ferry_comparison/flutter_linux_release.jsonl)
  give timings in microseconds and RSS deltas in bytes.
- For each cache read/write case: 11 measured samples after three warm-ups
  at 1,000 and 4,000 items; three samples after one warm-up at 10,000 items.
  Empty writes use a fresh cache per sample. Identical writes reuse the
  populated cache; reads repeat the same query. Shalom's periodic eviction
  is deferred throughout the benchmark so the read/write cases can run
  without subscribers.

### Cache writes and reads

| Scenario (ms) | Items | Ferry | Shalom |
| --- | ---: | ---: | ---: |
| Write, empty cache | 1,000 | 41.70 | 10.82 |
| Write, empty cache | 4,000 | 553.70 | 33.64 |
| Write, empty cache | 10,000 | 4,533.48 | 91.83 |
| Write, identical data | 1,000 | 83.96 | 9.94 |
| Write, identical data | 4,000 | 1,355.89 | 43.26 |
| Write, identical data | 10,000 | 13,214.14 | 122.64 |
| Read, full cache | 1,000 | 2.03 | 8.04 |
| Read, full cache | 4,000 | 10.94 | 28.66 |
| Read, full cache | 10,000 | 31.77 | 85.97 |

Shalom wrote faster at every size. At 10,000 items, it took about 92 ms to
populate an empty cache versus 4.53 s for Ferry. Ferry read faster at every
size, taking about 32 ms at 10,000 items versus 86 ms for Shalom.

### Watchers

All watchers subscribe to the same already-cached 200-item query. Subscribe
time ends when every watcher has received its initial result. The harness
then waits 200 ms for Ferry's store listeners to attach. Each measured
write supplies the full payload with a new title on the first item; timing
ends when the write has completed and every watcher has received that
title. The changed-write median uses seven samples after three warm-ups.

| Watchers | Metric | Ferry | Shalom |
| ---: | --- | ---: | ---: |
| 10 | Subscribe to full cache (ms) | 31.70 | 2.09 |
| 10 | Changed write to last watcher (ms) | 76.53 | 3.31 |
| 10 | Process RSS growth (MiB) | 462.9 | 7.8 |
| 50 | Subscribe to full cache (ms) | 234.70 | 2.72 |
| 50 | Changed write to last watcher (ms) | 449.49 | 3.33 |
| 50 | Process RSS growth (MiB) | 1,999.0 | 7.8 |
| 100 | Subscribe to full cache (ms) | 477.86 | 3.74 |
| 100 | Changed write to last watcher (ms) | 1,291.49 | 4.39 |
| 100 | Process RSS growth (MiB) | 3,919.8 | 8.0 |

RSS growth is the change in process RSS from before subscribing to after the
measured writes. Both points include the populated cache. This measurement
includes Flutter, the Dart and Rust heaps, and allocator behavior; it does not
isolate retained cache size.

### Reproducing

From `benchmarks/ferry_comparison`, with the Flutter Linux desktop toolchain
and a desktop display session:

```bash
runner=$(mktemp -d)
flutter create --platforms=linux --project-name ferry_comparison --no-pub "$runner"
cp -R "$runner/linux" .
flutter pub get --enforce-lockfile
CARGO_BUILD_JOBS=2 flutter build linux --release --no-pub
bench=build/linux/x64/release/bundle/ferry_comparison

BENCH_BACKEND=ferry BENCH_SUBS='' "$bench"
BENCH_BACKEND=shalom BENCH_SUBS='' "$bench"
BENCH_BACKEND=ferry BENCH_SIZES='' BENCH_SUBS=10 "$bench"
BENCH_BACKEND=shalom BENCH_SIZES='' BENCH_SUBS=10 "$bench"
```

The native asset hook builds and bundles Shalom. Each process prints one
JSON record. `BENCH_SIZES` defaults to `1000,4000,10000` and `BENCH_SUBS` to
`10,50,100`; an empty value skips that suite. To reproduce the aggregation,
repeat each pair four times with alternating backend order, running each
watcher count in its own pair. Use `taskset -c 0-7` before the executable to
match the reported CPU affinity.
