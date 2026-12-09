# Plan: normalize Dart values without transferring the payload into Rust types

**Decision:** build one isolate-owned normalized cache per native Shalom client. Let Rust run the selection, normalization and invalidation algorithms, but keep Dart-originated payload values on the Dart heap. Use the existing Rust-owned cache for clients that do not opt in. Do not maintain two writable caches for one client.

The target is **zero payload serialization and no intermediate Rust JSON tree**, not zero allocations. Normalization changes the shape of the data: two occurrences of `User:7` become references to one record. Rust must store those references, and a query may require a result map that never existed in the input. Measure that work separately from copying payloads.

**Implementation status:** the isolate-owned backend is available behind
`useRetainedCache` on a patched VM and feature-enabled native build. It
shares normalized data across transport, generated APIs, observers and
optimistic writes. [Profile measurements](benchmarks.md#isolate-owned-cache-with-live-subscriptions)
passed the throughput gate for equivalent live watchers. The 8 ms isolate
responsiveness gate remains open. Sliced writes currently cover a single
root entity list; staging clones the normalized records, and final result
projection is synchronous. The measurements do not establish mobile-device
frame performance, general recipe batching, or per-allocator heap costs.

## Starting point and success criteria

The [JSON traits](../rust/shalom_runtime/src/json_value.rs), [generic normalizer](../rust/shalom_runtime/src/normalization.rs) and [cache reader](../rust/shalom_runtime/src/read.rs) already let the [retained-cache prototype](../dart/shalom/rust/src/native_json/retained.rs) walk selected Dart fields and return original Dart strings. It is a **private cache**: subscriptions, GC, typed operations and normal network responses still use the worker-owned runtime cache. Variables and mutable custom scalars still materialize as Rust JSON, and a read constructs fresh containers.

In the [10,000-item rlutter benchmark](benchmarks.md#retained-dart-strings), retained reads took 212 ms versus 395 ms for FRB; writes took 310 ms versus 508 ms. But the retained write occupied the Dart isolate for all 310 ms; FRB occupied it for 139 ms before handing off. Those runs had **no subscribers** and measured repeated writes. A production design must beat that prototype on responsiveness, not just throughput.

Call the implementation complete when:

- A network response, manual write or optimistic update is visible to every cache API on the same client. Typed queries, mutations, fragments and subscriptions use that cache through their normal entry points.
- A Dart-originated operation payload can travel from input to normalized cache to result without a recursive `ShalomJsonValue` or `serde_json::Value` conversion. Counters distinguish payload conversions from metadata extraction and explicitly requested materialization.
- Previously delivered results remain valid snapshots. Changes notify the same subscribers as the current runtime; invalid writes expose no partial state.
- Benchmarks demonstrate a latency win **with active subscribers**, bounded memory after eviction/disposal, and acceptable isolate stalls on target devices. Keep the backend opt-in until those gates pass.

## 1. Set the representation and ownership contract

| Value | Cache representation | Read behavior |
| --- | --- | --- |
| Null, bool, int, double | For the strict no-transfer path, retain the Dart value. Keep a distinct missing-field state. Benchmark an inline primitive alternative before choosing a performance default. | Return the Dart value. Compare by the existing cache’s value semantics, not by handle address. Preserve integer precision and explicitly test floating-point edge cases. |
| String and enum | Strong persistent Dart reference. Extract text only when needed as metadata, such as an entity ID or `__typename`. | Return the original string; verify with `identical` on a dynamically constructed value. |
| List of scalar values | Reuse a **proven immutable** scalar list. Otherwise snapshot its slots into a cache-owned immutable Dart list, reusing eligible leaves. Apply the rule recursively to nested lists. | Reuse the snapshot for immutable result APIs. If an existing API promises independently mutable lists, copy its container on that boundary. |
| GraphQL object or list of entities | Rust record, field slots and ordered entity/inline references. Never retain the incoming map as the authoritative entity. | Project the selection from current records. Reuse an immutable previous projection only while its dependencies are unchanged. |
| JSON custom scalar containing maps/lists | Treat as one logical scalar. A cache-owned Dart factory deep-snapshots mutable containers, preserves leaves and rejects cycles. No Rust JSON tree. | Share only the immutable snapshot. Run user-defined scalar conversion at the established Dart API boundary. |

A `const` literal may be immutable, but an arbitrary `List`, `Map`, read-only interface, or unmodifiable **view of mutable backing storage** is insufficient proof. Start with a library-owned immutable representation or a trusted factory; snapshot unknown inputs. Preserve content equality across different allocations so equal writes do not cause notifications. A hash can reject unequal values cheaply but must never establish equality on its own.

Keep schema/selection metadata, record IDs, field keys, list ordering, reverse references and versions in Rust. Compile selection names and intern repeated field/argument keys per schema generation. Variable values can be borrowed; extract only what is needed for stable argument keys. Preserve the existing distinctions between omitted variables, explicit null, defaults, and input object key ordering. Instrument bytes copied for keys rather than counting them as zero.

## 2. Make the isolate the owner, not a worker holding foreign pointers

Move the retained cache behind the native client's cache interface in [the runtime](../rust/shalom_runtime/src/runtime.rs). Separate cache access from network execution: Tokio can own sockets, timers and pending requests; it sends operation IDs, completion events or Rust-owned input to the owner. It must not read, compare, or release Dart handles. Do not make a Dart handle `Send` or `Sync` to satisfy an existing trait bound.

Start with the client isolate to preserve input identity. A dedicated Dart cache isolate is a **separate trade-off**: ordinary mutable Dart graphs cannot be assumed to cross isolates for free. Do not move the stall to a worker and count the inter-isolate transfer as a zero-copy win.

Define an owner-local handle store with explicit release on replacement, eviction, rollback, schema reload and client disposal. Projections and optimistic layers may share leaves; release only after the last owner drops them. Treat Dart finalization as a backstop, not the normal cleanup mechanism. Tag queued work with client/schema generation; closing a client invalidates queued callbacks and drains owned resources before teardown. Never hold a shared runtime lock across a Dart callback: custom getters and scalar adapters may throw or re-enter the client.

**Deliverable:** an opt-in client can register a schema, write, read and dispose one authoritative cache. Two clients and two isolates cannot access each other’s records or handles. Unsupported VM symbols select the old backend once at initialization, never halfway through a transaction.

## 3. Normalize in one pass and publish atomically

1. Compile the operation or fragment into reusable field lookups, argument-key recipes, concrete-type branches and ID extraction rules. Reuse the selection logic for aliases, fragments, unions and interfaces; do not build a parallel GraphQL interpreter for Dart.
2. Walk a scoped `JsonInput` cursor. Read only selected fields plus required metadata. Distinguish missing, explicit null, invalid shape and a throwing getter. Prototype batched lookup of selected fields on a Dart map against the current callback-per-field approach. Do not enumerate and copy an entire map just to access a few keys.
3. Stage touched records, ordered list references, locator changes and scalar ownership in a write transaction. Merge against existing records, including earlier changes to the same entity in the transaction. Preserve current partial-write and observed-fragment-ref semantics. Compare before replacing retained leaves and before allocating persistent handles where possible.
4. Commit records, reverse references, changed-field versions and ownership together. Only then enqueue notifications. On an error, cancellation or schema change, drop staged handles on the owner; do not publish records or events. Build a response only if the caller needs one.

**Responsiveness constraint:** benchmark synchronous writes first, then add a work budget to the asynchronous API. Yield between bounded batches, retaining only owner-safe state across turns, never local FFI handles. Keep the old committed version visible until publish. For mutable or user-defined inputs, yielding permits the caller to mutate the graph: either take an immutable snapshot before yielding or require a trusted immutable input for incremental processing. Report that snapshot cost. Serialize conflicting writes in arrival order or detect a version conflict and retry from a stable input.

## 4. Read directly into Dart and reuse unchanged results

Use `JsonOutput` to construct Dart results directly from normalized fields. Avoid intermediate Rust result maps, alternating key/value staging lists and one Dart callback per output object where a batched builder is cheaper. For generated models, extend the [Dart codegen templates](../rust/shalom_dart_codegen/templates/) to consume the projection directly. Keep each public model’s scalar conversion, nullability, equality and fragment-ref behavior.

Attach dependency versions to immutable projections. Key them by schema generation, operation/fragment, variables and anchor. If `User:7.name` changes, invalidate projections that read it, including containing lists; an unrelated entity update should preserve reusable immutable results. Bound projection retention and account for its handles in eviction. For example, updating `User:7` through a mutation must update the next query result while the list delivered *before* the mutation still reads the old name.

## 5. Integrate every payload path

| Path | Implementation and acceptance check |
| --- | --- |
| Manual operation/fragment reads and writes | Route both JSON and generated model APIs through the selected backend. A write through one API must be readable through the other. Resolve wrapped observed refs, including missing and cyclic anchors. |
| Variables and generated inputs | Replace recursive `toShalomValue` on the native path with a cursor or generated field visitor. Verify equality, `toJson` compatibility and normalized keys for all required/optional/default cases. |
| Queries, subscriptions and fragment observers | The owner updates subscriber dependencies and emits after commit. Preserve initial cache hit/miss, event ordering, cancellation, rebind, refetch and errors. Share immutable projections across equivalent observers; do not silently coalesce events that callers currently receive. |
| Mutations and optimistic writes | Keep rollback records and their leaves alive independently of committed records. Test overlapping writes, out-of-order network completions, rejection, rollback, and a mutation updating an active query. |
| Eviction, delete, GC and schema reload | Workers may schedule work; the owner applies it. Exercise entity unlinking, shifted list indices, retention grace, projection invalidation and final handle release. |
| HTTP, WebSocket, errors and extensions | If data already exists in Dart, normalize from that graph. If the transport provides bytes, parse **once**, on the chosen owner. For an existing Rust-buffered response, compare a Rust cursor that constructs Dart leaves at ingestion with parsing wire bytes directly into Dart. Rust-originated strings cannot be the original Dart objects; measure that boundary separately. Keep the buffered handoff when no Dart inspection is needed. |
| Stock Dart and web | Preserve the existing backend and Flutter integration. Test explicit library loading and normal packaged initialization; the user should not need a benchmark-only library path. |

## 6. Prove correctness, then decide whether to ship

**Parity suite.** Replay identical operations against the current and new backends. Compare data, cache misses, observer events and ordering, normalized field keys, optimistic rollback and eviction. Include aliases, polymorphic lists, nested nulls, shared entities, inline objects, Unicode, custom scalars, thrown/re-entrant getters and failure after partial traversal. Mutate the caller's original containers and previously returned mutable results. Stress disposal, reload and cancellation with work queued. Track live handles by category; after teardown they must return to baseline independent of Dart GC timing.

**Performance suite.** Extend [large_response.dart](../dart/shalom/benchmark/large_response.dart) and [subscribers.dart](../dart/shalom/benchmark/subscribers.dart). Compare FRB, the materializing direct path, retained strings, then each new retention/batching strategy. Use the same binary, payloads, subscription counts and output semantics. Measure empty-cache writes, identical writes, one-field changes, reordered lists, cold/warm reads, and 1/10/100 watchers. Include scalar-heavy, string-heavy and entity-heavy payloads at 1k/4k/10k items. Rotate run order; record cold cost, median and p95 from enough independent samples.

Record end-to-end latency, longest uninterrupted isolate turn, frame misses, time to last subscriber, VM calls, payload/key bytes copied, handle high-water mark, Dart heap, Rust allocations and RSS after repeated write/evict cycles. Run correctness on the patched rlutter engine and standalone VM; make release decisions on Flutter **profile/release on representative target hardware**, not debug/JIT alone.

**Rollout gates (proposed):** require parity and lifecycle tests to pass first. For the 10k reference workload, target at least 20% lower median end-to-end read and write latency versus FRB with active watchers, with no p95 regression in subscriber delivery. On a 60 Hz device, target cache work slices under 8 ms at p95 and report worst-case stalls separately, including any upfront snapshot. Reject strategies that trade latency for unbounded handles or retained heap. Ship behind a per-client flag first; if full graphs miss the frame budget, expose the measured limits and keep FRB as the default. Do not extrapolate private-cache results to subscribed widgets.
