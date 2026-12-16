# Applying a batch of subscription deltas

`ShalomRuntimeClient.upsertJsonQueryList` applies full item payloads to one
registered, variable-scoped query-root list of concrete objects. It normalizes
the supplied items, updates shared entity records, and appends missing
references in input order. Existing references keep their positions. A
malformed item rolls back the entire batch, and each affected observer is
refreshed once after commit. An observed query can still project its full list
for delivery; applying the batch does not read or re-normalize the full query.

Use `subscribeUncached` for a subscription that provides deltas. It delivers
decoded GraphQL responses and their metadata without writing to the cache.
This matters if the subscription and the query select the same entity: a
normal cached subscription could overwrite that entity before the delta's
timestamp or acknowledgment generation is checked.

## T5HOB: `SiteAlertsQuery`

1. Keep the existing `SiteAlertsQuery` observer. Use it as the sole publisher
   of cache-backed alert-list snapshots.
2. Replace the `AlertUpdatesSubObservable(...).observe(client)` data path
   with `client.subscribeUncached(name: 'AlertUpdatesSub', variables: vars)`,
   where `vars` is the same JSON variables map, e.g.
   `SiteAlertsQueryVariables(siteId: siteId).toShalomValue().toJsonValue()
   as shalom.JsonObject`. Queue `response.data['alertUpdates']` from each
   `GraphQLData<shalom.JsonObject>` in arrival order. Both registered
   operations select `AlertFrag`, so pass the raw row; no generated-model
   round trip is needed. Keep handling `GraphQLError` and link errors.
3. When the queue first becomes nonempty, use `Timer.run` to enqueue one
   drain on the existing serialized `cacheWork` chain. This gives already
   ready deltas a chance to join, with no fixed delay. At execution time
   take the ready rows for the captured generation, then call:

   ```dart
   final present = client.upsertJsonQueryList(
     name: 'SiteAlertsQuery',
     field: 'siteAlerts',
     variables: vars,
     items: readyRows,
     timestampField: 'updateTime',
     current: () => !disposed &&
         batchGeneration == generation &&
         hydratedGeneration == batchGeneration,
   );
   ```

   `false` means the generation guard rejected the work or the list is
   missing/null. A successful call can be a no-op if every timestamp was
   stale. For a replay of unique timestamp-advancing inputs, the same
   commit time can be attributed to each input in the drained batch; the
   query still publishes one snapshot. Do not separately read or publish an
   `updatedAlerts` list from the subscription handler.
4. On ACK, increment the generation immediately and discard queued rows
   from the previous generation. Keep the existing serialized eviction and
   query re-observation. Check generation again at drain execution so an
   already-enqueued task cannot affect the new list. Cancel the drain timer
   and discard queued deltas on disposal.

The timestamp comparison is chronological (RFC 3339, including offsets), not
string order. Older or equal timestamps leave the cached entity and membership
unchanged. This remains an upsert/append API: ACK clears the list through the
existing eviction API, not through an upsert. For grouping one site or
generation's events, the caller owns scheduling and the generation guard.

## Synthetic native check

With one watcher on 1,000 seeded rows, ten updates of existing IDs took
**110.1 ms** with ten full read/rewrites, **11.1 ms** with one coalesced full
read/rewrite, and **4.2 ms** with one normalized upsert batch. Timing stops
when the observer receives the final update. These are medians of three
fresh process medians, with three warmups and seven samples per process.
The fixture excludes app code, transport, and queuing time.

From `dart/shalom`, after building the release Rust library at the repo root:

```sh
dart compile aot-snapshot benchmark/query_list_deltas.dart -o "$TMPDIR/query_list_deltas.aot"
for mode in individual rewrite delta; do
  dartaotruntime "$TMPDIR/query_list_deltas.aot" ../../target/release/libshalom_ffi.so "$mode"
done
```
