# Benchmarks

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

This page compares Shalom's Rust normalized cache with the normalized cache
of [Ferry](https://github.com/gql-dart/ferry) (`ferry_cache`), the most widely
used Dart GraphQL client. The harness lives in
[`benchmarks/ferry_comparison`](https://github.com/nrbnlulu/shalom/tree/main/benchmarks/ferry_comparison).

!!! note
    Only the cache is compared: network, parsing of HTTP responses and
    codegen-generated models are excluded. Numbers come from one machine and
    one run, so treat them as orders of magnitude, not exact figures.

## Setup

- Both clients get the same schema, query and payload (a list of `Item`s with
  scalars, a string list and a nested `Owner` object).
- Ferry: `ferry_cache` 0.10.1 with `JsonOperationRequest`, i.e. no generated
  models. Shalom: the release native runtime through the Dart bridge.
- Dart AOT build (`dart build cli`), Linux x86_64, Intel Core Ultra 7 255HX.
- Timings are medians in milliseconds. Sizes up to 4000 items use 11 samples
  after 3 warm-ups; 10000 items uses 3 samples after 1 warm-up, because Ferry
  needs tens of seconds per write.
- On the Shalom side one subscription stays open during the write/read
  benchmarks, like a mounted `@Query` widget. The runtime garbage-collects
  data that nothing observes, so a cache with no observer would read back
  `null` after a short while.

## Cache writes and reads

| Scenario | Items | Ferry | Shalom |
| --- | ---: | ---: | ---: |
| Write, empty cache | 1,000 | 131 ms | 48 ms |
| Write, empty cache | 4,000 | 1,060 ms | 235 ms |
| Write, empty cache | 10,000 | 8,606 ms | 699 ms |
| Write, identical data | 1,000 | 266 ms | 25 ms |
| Write, identical data | 4,000 | 2,571 ms | 149 ms |
| Write, identical data | 10,000 | 24,841 ms | 482 ms |
| Read, full cache | 1,000 | 3.6 ms | 12.5 ms |
| Read, full cache | 4,000 | 16.6 ms | 103 ms |
| Read, full cache | 10,000 | 73.8 ms | 430 ms |

- **Writes** are 3x to 50x faster in Shalom, and the gap widens with size:
  Ferry's write time grows faster than linearly in the number of items.
- **Reads** are faster in Ferry (about 5x). Ferry hands back an
  already-built Dart map, while Shalom's read serializes the result across
  the Rust/Dart bridge. The harness measures the raw runtime read, not
  generated models.

## Watchers

N watchers of the same 200-item query. "Changed write" is the time from
writing new data until every watcher has received it.

| Watchers | Metric | Ferry | Shalom |
| ---: | --- | ---: | ---: |
| 10 | Subscribe to full cache | 71 ms | 102 ms |
| 10 | Changed write | 273 ms | 66 ms |
| 10 | Memory growth | 195 MiB | ~0 MiB |
| 50 | Subscribe to full cache | 310 ms | 543 ms |
| 50 | Changed write | 1,516 ms | 250 ms |
| 50 | Memory growth | 845 MiB | 3 MiB |
| 100 | Subscribe to full cache | 517 ms | 1,025 ms |
| 100 | Changed write | 2,836 ms | 423 ms |
| 100 | Memory growth | 1,018 MiB | 7.5 MiB |

- Notifying watchers is 4x to 7x faster in Shalom, and memory is far lower:
  every Ferry watcher keeps its own denormalized copy of the result, while
  Shalom keeps one normalized copy in Rust.
- Subscribing is about 1.5-2x slower in Shalom, since each subscription is a
  round trip over the bridge.
- Memory is process RSS growth, which includes the Rust heap but is noisy at
  small sizes (it can read slightly negative).

## Caveats

- Shalom's reads and subscriptions pay a bridge cost that Ferry, being pure
  Dart, does not. The numbers above show where that matters.
- Ferry write times may be improved by custom `typePolicies` or
  `dataIdFromObject`; defaults were used here.
- Ferry does not emit if a write lands right after a watcher's first event;
  the harness lets watchers settle for 200 ms before timing writes.
- This does not cover network, link chains, or widget rebuild cost.

## Reproducing

```bash
cargo build --release -p shalom_ffi
cd benchmarks/ferry_comparison
dart pub get
dart build cli -t bin/bench.dart -o /tmp/ferry-vs-shalom
/tmp/ferry-vs-shalom/bundle/bin/bench \
    /tmp/ferry-vs-shalom/bundle/lib/libshalom_ffi.so results.json
```

Environment variables: `BENCH_SIZES` (default `1000,4000,10000`),
`BENCH_SUBS` (default `10,50,100`), and `BENCH_SKIP_SIZES=1` to run only the
watcher scenarios. Ferry's memory use grows quickly with watchers, so keep
`BENCH_SUBS` modest.

Shalom's own regression benchmarks run in CI with CodSpeed
(`rust/shalom_runtime/benches`).

## Experimental: direct Dart JSON handles

The [large-response harness](../dart/shalom/benchmark/large_response.dart)
compares the current FRB cache bridge with `--direct`, which uses the
[patched Dart SDK](https://github.com/nrbnlulu/sdk/tree/ffi-json-handles).
Both paths start from a Dart map, write the same data into the normalized
cache, and read it back as a Dart map. One subscriber keeps the cache alive.
The WebSocket handoff is a separate measurement and uses the existing
buffered-response path in both modes.

Headless rlutter on Linux x86-64, Intel Core Ultra 7 255HX, Flutter debug
(Dart JIT) and release Shalom Rust library. Times are milliseconds, medians
across three process runs per mode, each with three warm-ups and five timed
samples.

| Items | FRB write | Direct write | FRB read | Direct read |
| ---: | ---: | ---: | ---: | ---: |
| 1,000 | 29.18 | 34.07 | 21.25 | 15.08 |
| 4,000 | 193.49 | 182.48 | 100.94 | 92.25 |
| 10,000 | 526.21 | 562.70 | 412.45 | 319.70 |

The direct path avoids encoding and decoding the payload through FRB. It
still constructs the destination value tree, copies strings, and uses a Dart
map factory to construct output maps. The direct calls are synchronous on
the calling isolate. At 10,000 items the direct write occupied it for about
563 ms, compared with about 145 ms to wrap and encode the FRB input before
the asynchronous part of that write.

Standalone Dart AOT on the same machine, using the same snapshot and
patched runtime for both modes:

| Items | FRB write | Direct write | FRB read | Direct read |
| ---: | ---: | ---: | ---: | ---: |
| 1,000 | 27.86 | 33.61 | 18.24 | 14.52 |
| 4,000 | 180.80 | 176.80 | 109.18 | 77.20 |
| 10,000 | 516.76 | 553.39 | 373.60 | 272.04 |

The experimental path is exposed by `ShalomRuntimeClient.readJsonOperation`
and `writeJsonOperation` when initialized with an explicit native library
path and a VM exporting the new accessors. Those methods fall back to FRB
on stock Dart and web. The typed and subscription APIs use their existing
bridge.

To reproduce with a standalone patched Dart VM, build `shalom_ffi` in
release mode, compile `benchmark/large_response.dart` to an AOT snapshot from
`dart/shalom` with a `gen_snapshot` matching the patched runtime's build
mode, and run the same snapshot with the same patched
`dartaotruntime` and `libshalom_ffi.so` twice: once with the absolute library
path, and once with the path followed by `--direct`.

### Retained Dart strings (first prototype)

The retained-cache experiment uses the same normalizer and cache reader
with a Dart-backed `JsonInput`, `CacheScalar`, and `JsonOutput`. Rust
looks up selected fields on the original Dart inputs, retains strings with
persistent handles, and builds the output in Dart. The output maps and
lists are new; their retained string values are the original Dart objects.
Rust still creates normalized records and reference keys. Booleans and
numbers are stored by value, and mutable JSON-valued custom scalars are
snapshotted.

The retained cache has its own records and is disposed on the owning
isolate. It does not participate in the runtime's background eviction or
FRB subscription delivery. For the comparison below all three paths ran
without subscribers, with the same payload and release Rust library. Each
number is a median across three runs of five measured samples after three
warm-ups. Times are milliseconds, shown as **read / write**.

| Runtime | Items | FRB | Direct, materializing | Retained strings |
| --- | ---: | ---: | ---: | ---: |
| rlutter debug/JIT | 1,000 | 20.14 / 32.15 | 14.72 / 33.46 | 11.07 / 18.16 |
| rlutter debug/JIT | 4,000 | 97.79 / 186.95 | 82.63 / 171.48 | 56.27 / 91.86 |
| rlutter debug/JIT | 10,000 | 395.27 / 508.47 | 321.52 / 525.24 | 212.30 / 310.48 |
| Standalone Dart AOT | 1,000 | 18.40 / 27.19 | 14.23 / 33.32 | 10.86 / 17.66 |
| Standalone Dart AOT | 4,000 | 97.45 / 161.13 | 75.09 / 165.56 | 55.02 / 86.58 |
| Standalone Dart AOT | 10,000 | 364.91 / 499.63 | 245.20 / 513.85 | 204.53 / 290.92 |

The full retained write blocks the isolate: at 10,000 items on rlutter it
occupied the isolate for 310 ms, versus 139 ms for the Dart-side portion
of the FRB write. These results do not measure memory usage or the cost of
delivering subscriber updates.

Build the experiment from the workspace with
`cargo build --release -p shalom_ffi --features retained-dart-json`. Run
the large-response benchmark on the patched VM with `--isolated`,
`--isolated --direct`, and `--retained` for the three paths. Use
`--verify-retained` to check string identity, container isolation,
variables, and rollback on invalid input.

### Isolate-owned cache with live subscriptions

The opt-in client uses one retained cache for Dart transport responses,
generated operation and fragment reads/writes, optimistic changes, GC and
observers. The Rust runtime still supplies its operation registry. Equivalent
watchers share an immutable projection. Cold reads and changes that invalidate
a projection still require constructing containers. Manual JSON reads return
independently mutable containers. For a stable input prepared ahead of time,
`immutableCacheData` snapshots mutable containers once and reuses previously
prepared subtrees.

The following is a **Linux rlutter profile** run (Dart AOT, release Rust,
Intel Core Ultra 7 255HX, CPUs 0–7, headless NVIDIA RTX 5060 Laptop GPU).
Each update supplies the whole nested payload, changes the title of one entity,
and waits for all ten listeners to receive the new value. The read immediately
after delivery wraps the result as a Dart model; it does not recursively
construct a generated application model. Times below are medians across
three fresh process runs per backend, each with three warm-ups and 20
measured updates. Backend order alternates.

| Items | FRB: last watcher (ms) | Retained: last watcher (ms) | FRB: warm read (ms) | Retained: warm read (ms) |
| ---: | ---: | ---: | ---: | ---: |
| 200 | 34.54 | 3.42 | 2.14 | 0.001 |
| 1,000 | 169.97 | 17.37 | 12.11 | 0.007 |
| 4,000 | 897.40 | 84.98 | 63.46 | 0.015 |
| 10,000 | 3,030.54 | 290.16 | 277.13 | 0.017 |

At 10,000 items, p95 delivery fell from **3,134 ms to 315 ms**. Process RSS
growth was **258 MiB vs 88 MiB**. There were 50,200 live persistent handles,
50,201 at peak. These are not zero-allocation writes: entity IDs and type
names still require native key material. Retained scalar values and scalar
lists do not require re-encoding the response as a Rust JSON tree.

**Responsiveness gate: not met.** At 10,000 items, the median across runs of
the p95 longest timer gap during a write was **144 ms retained vs 126 ms
FRB**, above the proposed 8 ms bound. Sliced writes yield between batches
for eligible root entity lists, but the defensive input snapshot, staging
cache clone, final projection, and delivery still contain synchronous work.
Normalizing a different root shape or interleaving another mutation can also
require synchronous work. The headless shell supplied frame callbacks but
no raster `FrameTiming` reports in this run; callback spacing is not
display-presentation latency. FRB remains the default.

To try it in the patched workspace, build with
`cargo build --release --locked -j 2 -p shalom_ffi --features retained-dart-json`,
then pass `useRetainedCache: true` to `ShalomRuntimeClient.create`.
For native asset hook builds set `hooks.user_defines.shalom.retained_dart_json:
true` in the application's pubspec. `--dart-define=SHALOM_RETAINED_CACHE=true`
sets the client default. `client.usesRetainedCache` reports the backend
actually selected. Stock Dart and web fall back at initialization.
The [benchmark driver and metric definitions](../benchmarks/rlutter_cache/README.md)
include both standalone and Flutter profile workflows.
