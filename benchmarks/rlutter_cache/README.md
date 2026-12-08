# Observed cache benchmark

This benchmark uses the public `ShalomRuntimeClient` operation and subscription
APIs. A watcher checks the changed value; an older retained result must stay
unchanged. The driver also fails on a wrong backend, an incomplete result,
out-of-order delivery, spurious notifications from an identical write, or a
missing callback. A cache hit on the retained path can reuse the immutable
projection of an active watcher. The benchmark decoder wraps that map; it does
not measure building a full tree of application-specific model instances.

## Run

Build the native library from the workspace:

```sh
cargo build --locked --release -j 2 -p shalom_ffi --features retained-dart-json
```

Use the [patched SDK](https://github.com/nrbnlulu/sdk/tree/ffi-json-handles)
for the runtime. In a Linux rlutter checkout, `bin/main.dart` is the Flutter
entry point. Supply `SHALOM_LIB` (absolute shared library path),
`SHALOM_BENCH_MODE` (`frb` or `retained`), `BENCH_ITEMS`, `BENCH_WATCHERS`
and `BENCH_SAMPLES` to the process. The Flutter harness continuously schedules
frames while it measures. The standalone Dart entry point is
[`observed_cache.dart`](../../dart/shalom/benchmark/observed_cache.dart);
its arguments are the absolute library path and optionally `--retained`.

For repeated runs with the GN-built profile runner, compile `bin/main.dart`
using the matching Flutter platform kernel and `gen_snapshot`. For standalone
Dart, compile the standalone entry point with a `gen_snapshot` matching the
patched `dartaotruntime`. Then, from this directory:

```sh
python3 run_matrix.py --engine "$ENGINE_SRC/out/host_profile" \
  --assets "$FLUTTER_ASSETS" --snapshot "$APP_SO" --library "$SHALOM_LIB" \
  --watchers 10 --cpu 0-7 --output profile.json

python3 run_matrix.py --vm "$PATCHED_DARTAOTRUNTIME" \
  --snapshot "$DART_AOT_SNAPSHOT" --library "$SHALOM_LIB" \
  --watchers 10 --cpu 0-7 --output aot.json
```

The driver alternates backend order over three fresh process pairs. Each
process records three warm-up iterations, then 20 samples by default. Change
`--sizes`, `--watchers`, `--samples`, or `--repeats` for other workloads.

## Interpret the metrics

- **`last_watcher`**: wall time from writing the payload to all listeners
  receiving the expected revision. Every iteration changes one field of a
  full nested input, rather than passing a one-field patch.
- **`read`**: complete cache read immediately after delivery. This is a warm
  projection hit for the retained backend, not the cost of a cold projection.
- **`isolate_before_yield`**: time before the write returns its `Future`.
  **`longest_timer_delay`** samples the longest gap seen by a 1 ms timer
  during each write-to-delivery interval, including snapshotting and final
  publication. Measuring only the first number would hide stalls.
- **`cold_first_delivery_ms`** and **`identical_write_ms`**: one additional
  measurement each per process, not 20-sample percentiles.
- **`handles`**: live, high-water and cumulative persistent handles, plus
  UTF-8 bytes extracted for entity metadata. These are native-cache counters,
  not counts of all VM allocations.
- **`rss_growth_bytes`**: whole-process resident-memory change, including Dart,
  Rust and allocator effects. It is not retained-heap size.
- **`frame_interval_p95_ms`**: p95 interval between Flutter frame callbacks.
  **`estimated_missed_60hz_vsyncs`** derives from their spacing. Because the
  experiment runs headless, this is not a measurement of physical display
  presentation. Absolute counts should be interpreted with the elapsed run
  time and frame count.
