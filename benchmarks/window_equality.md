# One Dart equality batch per normalization window

The native bridge supplies a fresh Dart comparison list for each write
command. During the existing scalar freeze callback, Dart appends the cached
value and the new snapshot as a pair. Rust remembers the corresponding
invalidation path. Before completing the command, Dart compares all pairs in
one synchronous callback and returns a byte per pair. Empty batches do not
cross the bridge. Bits for scalar list items invalidate the whole list field.

On a staged write, each existing window has its own comparison list; only the
last window publishes the write and affected watcher IDs. A failed command
does not publish comparison results. Unsliced writes use one batch for the
whole write. The browser bridge uses its existing individual comparisons.

## Result

Median native write-to-last-of-ten-watchers latency and callback counts:

| Items | Arm | Equality callbacks | All write callbacks | Delivery (ms) | Timer gap p95 (ms) | RSS growth (MiB) |
|---:|---|---:|---:|---:|---:|---:|
| 1,000 | #187 (`e52eafc`) | 8,000 | 46,102 | 11.57 | 6.83 | 43.3 |
| 1,000 | Window batch | 6 | 38,108 | 11.53 | 7.48 | 43.2 |
| 10,000 | #187 (`e52eafc`) | 80,000 | 460,714 | 176.07 | 89.58 | 108.8 |
| 10,000 | Window batch | 43 | 380,774 | 175.51 | 92.93 | 124.1 |

At 10k, process median delivery ranges overlapped: 174.65–178.21 ms for
#187 and 173.55–176.76 ms for the window batch. The batch removes nearly all
equality crossings and about 17% of all write callbacks, without a clear
latency improvement on this fixture. Dart still compares every pair and
Rust still reads, normalizes, and projects the full list. RSS is process
growth, including transient allocations; it does not measure retained cache
size.

## Method

Linux x86-64, stock Dart AOT, release Rust library. Use
`dart/shalom/benchmark/opaque_batch.dart` in each arm. The fixture submits the
full list and changes one title each round. It checks full projection
equality, old snapshots, duplicate delivery, and that an identical write
does not notify watchers.

Build each arm with `cargo build --locked --release -j2 -p shalom_ffi`
and compile its harness with `dart compile aot-snapshot
benchmark/opaque_batch.dart -o <snapshot>` from `dart/shalom`. Run
`BENCH_ITEMS=<size> BENCH_WATCHERS=10 BENCH_SAMPLES=9 taskset -c 0-7
dartaotruntime <snapshot> <library>` for six fresh processes per arm and
size, alternating arm order. Each process throws away three warmup writes.
Delivery is the median of process medians, timer gap the median of process
p95s.

Callback counts are from separate instrumented AOT processes. Count at entry
to each registered callback and sum across the fourth full write's staged
commands only. Counts exclude projection callbacks and calls to Dart DL
exports. Adaptive window sizes can vary across runs.

[Raw timings and per-callback counts](window_equality.jsonl)
