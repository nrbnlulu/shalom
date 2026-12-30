# Benchmarks

## Opaque-only callbacks versus #184

[#187](https://github.com/nrbnlulu/shalom/pull/187) removed the FRB codec
cache and uses FFI on native and Dart–JS/Wasm interop in browsers.
The comparison baseline (#184, `83aa632`) uses opaque batches on native
with `--batch` and the old FRB/serde cache on web. No 50 ms batching or
dataloader was enabled on either revision.

Median time from a changed write to the last of ten watchers. Each chart
starts at zero and uses its own linear scale. Percentages show the change
from #184 to #187, calculated before rounding the displayed times.

<div class="benchmark-key">
  <span class="benchmark-current">#187 · Opaque-only</span>
  <span class="benchmark-baseline">#184 · Baseline</span>
</div>
<div class="benchmark-charts">
  <figure class="benchmark-chart" style="--benchmark-max: 200">
    <figcaption><strong>Native AOT</strong><small>0–200 ms</small></figcaption>
    <dl>
      <div>
        <dt>1,000 items <span class="benchmark-change benchmark-change--higher">+3.2%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 11.51"><span class="benchmark-label">#187: </span>11.51</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 11.15"><span class="benchmark-label">#184: </span>11.15</dd>
      </div>
      <div>
        <dt>10,000 items <span class="benchmark-change">−9.6%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 173.96"><span class="benchmark-label">#187: </span>173.96</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 192.47"><span class="benchmark-label">#184: </span>192.47</dd>
      </div>
    </dl>
  </figure>
  <figure class="benchmark-chart" style="--benchmark-max: 2500">
    <figcaption><strong>Chromium</strong><small>dart2js + Rust Wasm · 0–2,500 ms</small></figcaption>
    <dl>
      <div>
        <dt>1,000 items <span class="benchmark-change">−68.4%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 50.00"><span class="benchmark-label">#187: </span>50.00</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 158.40"><span class="benchmark-label">#184: </span>158.40</dd>
      </div>
      <div>
        <dt>10,000 items <span class="benchmark-change">−75.8%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 491.55"><span class="benchmark-label">#187: </span>491.55</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 2030.45"><span class="benchmark-label">#184: </span>2,030.45</dd>
      </div>
    </dl>
  </figure>
</div>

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

## Single-item delta versus read/merge/write

Using the native AOT fixture above, append `rewrite` or `delta` to the
`dartaotruntime` command. Both update the first item's title and wait for the
last of ten watchers. `rewrite` reads the cached list, finds the ID, and
writes the full response; `delta` passes just the changed item. Both paths
projected the full watched list in the original measurement.

On one Linux x64 run with 10,000 items and ten measured updates after three
warm-ups, median delivery was **214 ms** for read/merge/write and **81 ms**
for the delta. These timings include observer delivery and exclude transport.

## Generated list observers (#196)

Linux x64, i7-12700KF, Dart 3.13.2 native AOT, release Rust. One process
per revision, four warm-ups and 40 measured updates per configuration.
The generated `Alerts` query selects an ID, text, a `Point` custom scalar
and a nested union. Each upsert changes text on one of five distributed
IDs. Identical replays between samples must stay silent. All observers
share a projection and have independent generated decoders.

**Write only**, no watches, p50/p95 microseconds:

| Rows | #193 (`89c64f5`) | #197 (`8969d8d`) | Sparse delivery |
|---:|---:|---:|---:|
| 100 | 12/18 | 25/28 | 26/30 |
| 3,000 | 12/14 | 12/16 | 13/17 |
| 10,000 | 25/43 | 26/50 | 22/39 |

**Upsert through last listener**, p50/p95 microseconds. The final two
columns split the new path at the synchronous return from upsert. The
synchronous portion includes projection and bridge work. Percentiles are
computed separately and need not add up.

| Rows | Watches | #193 | #197 | Sparse delivery | Sync | After return |
|---:|---:|---:|---:|---:|---:|---:|
| 100 | 1 | 600/937 | 332/541 | 34/70 | 30/58 | 6/15 |
| 100 | 10 | 917/1084 | 655/748 | 48/57 | 21/27 | 27/31 |
| 3,000 | 1 | 16938/17957 | 8135/8932 | 70/85 | 57/72 | 14/17 |
| 3,000 | 10 | 28644/31448 | 19866/23400 | 78/113 | 25/32 | 53/81 |
| 10,000 | 1 | 77263/88785 | 42351/46418 | 46/76 | 36/62 | 12/13 |
| 10,000 | 10 | 111226/123846 | 87250/101274 | 146/175 | 39/66 | 108/124 |

At 10,000 rows and ten listeners, a separate instrumented run counted
the following for the first measured update (index zero). Byte counts
sum command, packed input, control reply, key and literal buffers. The
bridge passes Dart handles, so bytes alone miss most of the work. Slot
writes count `_set` callbacks. Container allocations count `_list` and
`_object` callbacks only; generated row counts use one scalar decode per
row. These are partial allocation counts, excluding VM and Rust internals.

| Revision | Rows projected | Buffer bytes | Slot writes | Bridge lists + maps | Generated rows |
|---|---:|---:|---:|---:|---:|
| #193 | 10,000 | 287 | 150,002 | 40,003 | 100,000 |
| #197 | 1 | 281 | 10,016 | 7 | 100,000 |
| Sparse delivery | 1 | 300 | 20 | 10 | 10 |

The reverse dependency index costs memory and setup time. Structural
changes rebuild it: the single 10,000-row append control took 70.6 ms
with one listener versus 45.0 ms on #197, and 71.0 ms with ten versus
87.1 ms. Only the appended row decoded per listener. The sparse path
requires a complete single root list of concrete identified objects and
stable dependencies. Other shapes use full reads. The ID lookup still
scans the list; Dart copies the directory of 64-row pages and touched
pages. These measurements exclude network, rendering and Android input.

Regenerate the query before compiling the benchmark, from the repo root:

```bash
cargo build --release -j2 -p shalom_ffi
lib="$PWD/target/release/libshalom_ffi.so"
CARGO_BUILD_JOBS=2 cargo test -j2 -p shalom_dart_codegen --test usecases_test test_updateable_dart -- --test-threads=2
cd rust/shalom_dart_codegen/dart_tests
bench_parent=${TMPDIR:-${XDG_CACHE_HOME:-$HOME/.cache}}
mkdir -p "$bench_parent"
bench_dir=$(mktemp -d "$bench_parent/shalom-bench.XXXXXX")
dart compile exe test/updateable/benchmark.dart -o "$bench_dir/alerts-bench"
"$bench_dir/alerts-bench" "$lib" 40
```

## Connection pagination versus one query per page

Before `@connection`, a paginated Relay connection had to be shown with one
registered query per loaded page, each with its own observer and its own
`after` variable, and the app joined the page lists. This compares that with a
single [`@connection`](normalized-cache.md#paginated-lists-relay-connections)
query at 1, 5, 10 and 20 loaded pages of 50 rows. Both arms use the same
selection (seven fields and a nested owner per row), the same client, and the
same in-memory server with keyset cursors. Both arms were built from one
revision that includes #197, #198 and #199, without a worker isolate.

### Requests

Counted at the link.

| Loaded pages | | 1 | 5 | 10 | 20 |
|---|---|---:|---:|---:|---:|
| Requests in 24 polling intervals | per page | 23–24 | 112–117 | 225–231 | 461–463 |
| | `@connection` | 23 | 22–23 | 22 | 22–23 |
| Further requests after a poll finds one new row | per page | 0 | 4 | 9 | 19 |
| | `@connection` | 0 | 0 | 0 | 0 |
| Requests to show a created row | per page | 1 | 9 | 19 | 39 |
| | `@connection` | 0 | 0 | 0 | 0 |
| Requests to drop a deleted row | per page | 1 | 9 | 19 | 39 |
| | `@connection` | 0 | 0 | 0 | 0 |

The polling row is measured with real timers and nothing changing, as the
range over the four processes. Each page of the per-page arm has its own
timer, so it sends one request per loaded page in every interval: 20 times as
many at 20 pages. The other three rows were identical in every process.

The further requests are the cursor cascade. One new row moves the end cursor
of every page, so each following page becomes a different query and is fetched
again, one after another. A created or deleted row costs the per-page arm an
invalidation of every page plus that cascade, because edges have no `id` to
edit them by. The `@connection` arm inserts or removes the edge in the cache.

### Delivery time

Median milliseconds until the list watcher holds the expected list. The server
answers from memory, so network time is excluded: on a real connection every
request in the table above adds a round trip.

| Loaded pages | | 1 | 5 | 10 | 20 |
|---|---|---:|---:|---:|---:|
| Next page response to grown list | per page | 1.14 | 1.17 | 1.23 | 1.32 |
| | `@connection` | 1.12 | **1.85** | **2.83** | **4.80** |
| One field of one row changes | per page | 0.51 | 0.51 | 0.54 | 0.57 |
| | `@connection` | 0.22 | **0.92** | **1.80** | **3.69** |
| Polling cycle, nothing new | per page | 0.72 | 3.46 | 7.10 | 14.38 |
| | `@connection` | 0.73 | 0.81 | 0.94 | 1.15 |
| Polling cycle, one new row on top | per page | 1.23 | 9.67 | 20.55 | 42.92 |
| | `@connection` | 0.93 | 1.68 | 2.68 | 4.63 |
| Created row shown | per page | 1.34 | 11.77 | 25.73 | 55.45 |
| | `@connection` | 0.23 | 0.93 | 1.83 | 3.67 |
| Deleted row dropped | per page | 1.32 | 13.89 | 30.49 | 66.13 |
| | `@connection` | 0.19 | 0.89 | 1.82 | 3.67 |

**Where `@connection` is slower** (bold): loading a page, and changing one
row, from five pages up. At 20 pages they take 4.8 ms and 3.7 ms, against
1.3 ms and 0.6 ms for the per-page arm (3.6 and 6.5 times as long). Both still
grow with the number of loaded rows. A watched read reuses every node whose
records did not change, but the connection, its 1,000 edge objects and the
frozen snapshot of the list are built again for each delivery, while the
per-page arm only handles the 50-row page that changed. The sparse delivery
of #199 does not apply: it covers a root field that is a list of identified
objects, and a connection's list holds edges inside an object. The per-page
arm here joins its pages by concatenating them and nothing more.

Everything that involves a refetch is faster with `@connection` from five
pages up, by 77–94%, before counting the avoided round trips. At one page
loading and polling take the same time in both arms. `@connection` is ahead
on created and deleted rows, which it writes to the cache instead of
refetching, and on a one-row change, where it reuses the other 49 nodes.

### Retained cache

| Loaded pages | | 1 | 5 | 10 | 20 |
|---|---|---:|---:|---:|---:|
| Observers | per page | 1 | 5 | 10 | 20 |
| | `@connection` | 1 | 1 | 1 | 1 |
| Watched cache keys | per page | 708 | 3,540 | 7,080 | 14,160 |
| | `@connection` | 708 | 3,058 | 5,808 | 11,308 |
| Cache records | both | 101 | 351 | 601 | 1,101 |
| `ROOT_QUERY` as JSON (bytes) | per page | 5,265 | 26,724 | 53,674 | 107,596 |
| | `@connection` | 5,245 | 25,747 | 51,497 | 103,000 |
| Retained Dart handles | per page | 4 | 20 | 40 | 80 |
| | `@connection` | 54 | 270 | 540 | 1,080 |

The cache itself is about the same size: the rows are the same entities either
way, and the one merged list is 4% smaller as JSON than the 20 page objects.
One observer watches 20% fewer keys than 20 observers do. The `@connection`
arm retains one more Dart handle per loaded row: the built node that the
watch keeps for reuse. Process RSS was not measured.

### Method

Linux x64, Intel Core i7-12700KF pinned to CPUs 0–7, release Rust 1.97.0,
Dart 3.15.0-118.1.beta AOT. Four fresh processes per arm, alternating arm
order. In each process and at each depth: two warm-ups, then nine measured
samples, each on a new client. Times are medians of the four process medians;
the widest spread between process medians was 8.1%. Other work was running on
the machine. A second full run gave medians within 7% of these and the same
counts. The
[raw samples](https://github.com/nrbnlulu/shalom/blob/main/benchmarks/connection_pagination.jsonl)
hold every sample in microseconds and the counts of each process.

Each sample loads its pages through the link, then measures in this order:
the last page (the clock starts when its response is handed to the client),
an unchanged poll, a one-field change written by another operation, a poll
after the server gained a row, a created row, and a deleted row. A poll is
written to the cache directly, one response per query that a timer would
refetch, so that its time does not depend on how the timers line up; the
requests that real timers send are counted separately. After each step the
harness checks that the delivered list equals the server's rows in order.
The per-page arm publishes a list only when every requested page has data,
which is what an app has to do to avoid showing a partial list. The browser
and the worker isolate were not measured.

```bash
cargo build --locked --release -j 2 -p shalom_ffi
lib="$PWD/target/release/libshalom_ffi.so"
cd dart/shalom
dart pub get
out=<directory outside the repository>
dart compile aot-snapshot benchmark/connection_per_page.dart -o "$out/per_page.aot"
dart compile aot-snapshot benchmark/connection_merged.dart -o "$out/merged.aot"
taskset -c 0-7 dartaotruntime "$out/per_page.aot" "$lib"
taskset -c 0-7 dartaotruntime "$out/merged.aot" "$lib"
```

`BENCH_DEPTHS` (default `1,5,10,20`), `BENCH_SAMPLES` (9) and `BENCH_WARMUPS`
(2) change the workload. Each process prints one JSON record.

## Dart client CI measurements

The **Dart client** CodSpeed job separately measures full writes and single-item
upserts through delivery to the last of ten watchers at 1,000 and 10,000 items.
Both use a JSON wrapper; the generated decoder benchmark above measures typed
object reuse. The CI job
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

Shorter bars mean less time. Each chart has its own scale. Percentages show
how much lower (−) or higher (+) Shalom's result was relative to Ferry,
calculated before rounding the displayed values.

<div class="benchmark-key">
  <span class="benchmark-current">Shalom</span>
  <span class="benchmark-baseline">Ferry</span>
</div>
<div class="benchmark-charts">
  <figure class="benchmark-chart" style="--benchmark-max: 5000">
    <figcaption><strong>Empty-cache write</strong><small>0–5,000 ms</small></figcaption>
    <dl>
      <div>
        <dt>1,000 items <span class="benchmark-change">−74.1%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 10.82"><span class="benchmark-label">Shalom: </span>10.82</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 41.70"><span class="benchmark-label">Ferry: </span>41.70</dd>
      </div>
      <div>
        <dt>4,000 items <span class="benchmark-change">−93.9%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 33.64"><span class="benchmark-label">Shalom: </span>33.64</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 553.70"><span class="benchmark-label">Ferry: </span>553.70</dd>
      </div>
      <div>
        <dt>10,000 items <span class="benchmark-change">−98.0%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 91.83"><span class="benchmark-label">Shalom: </span>91.83</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 4533.48"><span class="benchmark-label">Ferry: </span>4,533.48</dd>
      </div>
    </dl>
  </figure>
  <figure class="benchmark-chart" style="--benchmark-max: 15000">
    <figcaption><strong>Identical-data write</strong><small>0–15,000 ms</small></figcaption>
    <dl>
      <div>
        <dt>1,000 items <span class="benchmark-change">−88.2%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 9.94"><span class="benchmark-label">Shalom: </span>9.94</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 83.96"><span class="benchmark-label">Ferry: </span>83.96</dd>
      </div>
      <div>
        <dt>4,000 items <span class="benchmark-change">−96.8%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 43.26"><span class="benchmark-label">Shalom: </span>43.26</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 1355.89"><span class="benchmark-label">Ferry: </span>1,355.89</dd>
      </div>
      <div>
        <dt>10,000 items <span class="benchmark-change">−99.1%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 122.64"><span class="benchmark-label">Shalom: </span>122.64</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 13214.14"><span class="benchmark-label">Ferry: </span>13,214.14</dd>
      </div>
    </dl>
  </figure>
  <figure class="benchmark-chart" style="--benchmark-max: 100">
    <figcaption><strong>Populated-cache read</strong><small>0–100 ms</small></figcaption>
    <dl>
      <div>
        <dt>1,000 items <span class="benchmark-change benchmark-change--higher">+296.8%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 8.04"><span class="benchmark-label">Shalom: </span>8.04</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 2.03"><span class="benchmark-label">Ferry: </span>2.03</dd>
      </div>
      <div>
        <dt>4,000 items <span class="benchmark-change benchmark-change--higher">+161.9%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 28.66"><span class="benchmark-label">Shalom: </span>28.66</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 10.94"><span class="benchmark-label">Ferry: </span>10.94</dd>
      </div>
      <div>
        <dt>10,000 items <span class="benchmark-change benchmark-change--higher">+170.6%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 85.97"><span class="benchmark-label">Shalom: </span>85.97</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 31.77"><span class="benchmark-label">Ferry: </span>31.77</dd>
      </div>
    </dl>
  </figure>
</div>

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

<div class="benchmark-key">
  <span class="benchmark-current">Shalom</span>
  <span class="benchmark-baseline">Ferry</span>
</div>
<div class="benchmark-charts">
  <figure class="benchmark-chart" style="--benchmark-max: 500">
    <figcaption><strong>Initial subscription</strong><small>0–500 ms</small></figcaption>
    <dl>
      <div>
        <dt>10 watchers <span class="benchmark-change">−93.4%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 2.09"><span class="benchmark-label">Shalom: </span>2.09</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 31.70"><span class="benchmark-label">Ferry: </span>31.70</dd>
      </div>
      <div>
        <dt>50 watchers <span class="benchmark-change">−98.8%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 2.72"><span class="benchmark-label">Shalom: </span>2.72</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 234.70"><span class="benchmark-label">Ferry: </span>234.70</dd>
      </div>
      <div>
        <dt>100 watchers <span class="benchmark-change">−99.2%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 3.74"><span class="benchmark-label">Shalom: </span>3.74</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 477.86"><span class="benchmark-label">Ferry: </span>477.86</dd>
      </div>
    </dl>
  </figure>
  <figure class="benchmark-chart" style="--benchmark-max: 1500">
    <figcaption><strong>Write to last watcher</strong><small>0–1,500 ms</small></figcaption>
    <dl>
      <div>
        <dt>10 watchers <span class="benchmark-change">−95.7%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 3.31"><span class="benchmark-label">Shalom: </span>3.31</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 76.53"><span class="benchmark-label">Ferry: </span>76.53</dd>
      </div>
      <div>
        <dt>50 watchers <span class="benchmark-change">−99.3%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 3.33"><span class="benchmark-label">Shalom: </span>3.33</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 449.49"><span class="benchmark-label">Ferry: </span>449.49</dd>
      </div>
      <div>
        <dt>100 watchers <span class="benchmark-change">−99.7%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 4.39"><span class="benchmark-label">Shalom: </span>4.39</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 1291.49"><span class="benchmark-label">Ferry: </span>1,291.49</dd>
      </div>
    </dl>
  </figure>
  <figure class="benchmark-chart" style="--benchmark-max: 4000">
    <figcaption><strong>Process RSS growth</strong><small>0–4,000 MiB</small></figcaption>
    <dl>
      <div>
        <dt>10 watchers <span class="benchmark-change">−98.3%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 7.8"><span class="benchmark-label">Shalom: </span>7.8</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 462.9"><span class="benchmark-label">Ferry: </span>462.9</dd>
      </div>
      <div>
        <dt>50 watchers <span class="benchmark-change">−99.6%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 7.8"><span class="benchmark-label">Shalom: </span>7.8</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 1999.0"><span class="benchmark-label">Ferry: </span>1,999.0</dd>
      </div>
      <div>
        <dt>100 watchers <span class="benchmark-change">−99.8%</span></dt>
        <dd class="benchmark-current" style="--benchmark-value: 8.0"><span class="benchmark-label">Shalom: </span>8.0</dd>
        <dd class="benchmark-baseline" style="--benchmark-value: 3919.8"><span class="benchmark-label">Ferry: </span>3,919.8</dd>
      </div>
    </dl>
  </figure>
</div>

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
