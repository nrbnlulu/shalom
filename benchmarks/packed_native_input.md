# Packed native input on #187

The candidate applies #184's scalar chunking to #187's full-write path. On
native, Dart traverses each payload once to build a structure/metadata wire
tree and chunks of up to 128 opaque scalars. Rust decodes the wire tree once
and reuses it across the existing normalization windows. These windows still
publish atomically. Rust owns the normalized records, reference lists, and
dependency tracking. Equality still uses Dart's scalar comparison, and the
projection builder unwraps slots while building the existing Dart result.

The temporary container handles let Rust retain a selected custom JSON scalar
as a Dart map or list, including its original keys and numeric types. A
regular scalar slot retains only its chunk, never the temporary container
table. No opt-in, patched SDK, timed batching, or alert-delta API is required.
Browser input still uses #187's existing JS/Wasm bridge. Build the matching
native library with the candidate; the private callback ABI has changed.

## Results

Native AOT, full-list writes changing one title, ten watchers. Delivery and
time before the first yield are medians of process medians. Gap is the median
of per-process p95 longest timer gaps.

| Items | Arm | Last watcher (ms) | Before first yield (ms) | Timer gap p95 (ms) | RSS growth (MiB) |
|---:|---|---:|---:|---:|---:|
| 1,000 | #184 `83aa632` | 10.97 | 2.92 | 6.75 | 48.2 |
| 1,000 | #187 `e52eafc` | 11.17 | 0.95 | 6.41 | 43.4 |
| 1,000 | Packed #187 | 10.96 | 2.94 | 6.66 | 46.8 |
| 10,000 | #184 `83aa632` | 172.67 | 50.00 | 98.96 | 170.9 |
| 10,000 | #187 `e52eafc` | 169.90 | 27.51 | 88.73 | 109.5 |
| 10,000 | Packed #187 | 165.36 | 56.53 | 81.80 | 136.1 |

At 10k, packed delivery was 2.7% faster than #187 and 4.2% faster than #184
in the median, with overlapping process-median ranges. Synchronous packing and
decoding increase the first uninterrupted interval compared with #187. The
timer gap includes projection after committing, so it can improve even when
the first interval grows.

In the separate instrumented 10k run, #187 used 460,714 Rust-to-Dart write
callbacks and the candidate used 80,628 (−82.5%). Both used 80,000 Dart equality
calls. Candidate input used 627 indexing calls to retrieve 625 chunks and
two lists, plus one length call. These counts exclude projection and Dart
DL calls. The candidate still performs a full write on every input; these
measurements are separate from #191 and issue #189.

## Reproduce

Use the existing `dart/shalom/benchmark/opaque_batch.dart` fixture from each
revision. `cargo build --locked --release -j2 -p shalom_ffi` builds the native
library. From `dart/shalom`, compile `dart compile aot-snapshot
benchmark/opaque_batch.dart -o <snapshot>`. Run with `BENCH_ITEMS=1000` or
`10000`, `BENCH_WATCHERS=10`, and `BENCH_SAMPLES=9`:

```sh
taskset -c 0-7 dartaotruntime <snapshot> <matching-native-library>
# Append --batch for #184 only.
```

Six fresh processes per arm and size, three warmup writes each, with rotated
and reversed arm order. Linux x86-64, stock Dart 3.15.0-118.1.beta,
Rust 1.99.1. Separate instrumentation counts each registered callback while
processing the fourth warm write across all its windows. RSS is whole-process
growth; timer gaps are an isolate probe, not Flutter frame latency.

[Raw timings and callback counts](packed_native_input.jsonl)
