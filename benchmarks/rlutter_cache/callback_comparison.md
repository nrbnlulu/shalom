# Stock FFI callbacks versus JSON DL exports

In the retained-cache prototype (`d76d8c5`), substitute synchronous Dart FFI
callbacks for all 20 proposed JSON DL slots. Existing persistent handle and
error APIs remain stock. The binding is benchmark-only: each process has one
isolate, selects its backend before initialization, and exits after one case.
The full normalizer already uses a Dart field-lookup callback on **both** arms;
this is not 20 independently timed operations. String-to-UTF8 callbacks reuse
an isolate-local scratch buffer; Rust copies its contents before the next call.

Linux x64, Intel Core Ultra 7 255HX, CPUs 0–7, release Rust. Matched arms use
one Dart AOT snapshot, native library, and rlutter standalone runtime built
from SDK `9335082c656` with upstream callback optimization `3afdc5f001f`
backported. The portability arm uses the unmodified distributed Dart
3.15.0-118.1.beta SDK and verifies the JSON exports are absent. It has a
different VM build mode and predates the optimization; compare the first two
arms to isolate the access mechanism. This test does not measure binary size.

Each full write changes one item's title in a nested query with shared owners,
Unicode strings and tags. Ten equivalent watchers must each see the correct
revision once. The harness verifies immutable previous results, the full final
projection and no emission on an unchanged write. Six fresh processes per
arm/size, rotated and reversed order, three warm-ups and 20 measured writes.
Table values are medians of within-process medians (raw microseconds).

| Items | DL exports (ms) | Callbacks, matched VM (ms) | Callbacks, stock VM (ms) |
|---:|---:|---:|---:|
| 200 | 1.458 | 1.461 | 1.564 |
| 1,000 | 8.578 | 8.085 | 8.682 |
| 10,000 | 128.733 | 123.408 | 128.824 |

At 10,000 items the p95 longest isolate timer gaps were 71.0, 71.5 and
75.4 ms respectively. The matched process medians ranged from 126.2–137.0 ms
(DL) and 121.4–134.4 ms (callbacks). Each arm passed all 26 forced-retained
runtime integration tests. These numbers support parity, not a general claim
that callbacks are faster for every operation.

`compare_callbacks.py --help` describes the driver. Compile the same
`dart/shalom/benchmark/observed_cache.dart` entry point to AOT for each runtime
and build `shalom_ffi --release --features retained-dart-json`.
`callback_access_results.jsonl` has all 54 primary runs.

A separate three-process-per-arm rerun also included the general stock opaque
batch backend at `99f25f1` (its `benchmark/opaque_batch.dart --batch`). At
10,000 items on the optimized VM: callbacks 122.4 ms, DL 126.1 ms, general
batches 195.3 ms. This compares whole implementations, including different
projection/normalization work and one-shot reads outside the delivery timer;
it does not isolate boundary cost. See `general_callback_batch_results.jsonl`.

A separate fixed-query control based on `0852af2` uses identical Rust indices,
opaque row layout, Dart projection, and broadcast in all arms. At 10,000
items, Rust reading keys with DL took 7.98 ms, reading keys with callbacks
9.50 ms, and Dart packing length-prefixed UTF-8 keys into a native buffer
13.90 ms. At 1,000: 0.577, 0.680, and 0.572 ms. This control only handles
complete replacements of the Items selection, not the general cache API.
