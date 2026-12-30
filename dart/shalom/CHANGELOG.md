## 0.1.14

- Add the client-only `@connection` directive: the pages of a Relay connection are merged into one cached edge list, with `fetchNextPage`, `insertEdgeInto` and `removeNodeFrom`. A refetch of a connection query requests the first page only.
- Add `GraphQLFailure`, a sealed supertype of `GraphQLError` and `LinkExceptionResponse`.
- Keep polling a query observed with `autoRefetch` after a failed request. Before, a GraphQL error, a normalization error or a link error without a retry ended the polling.
- Generated widgets have a `buildState` hook over `ShalomDataState`. Regenerate with the generator at this release; the generated code requires `shalom_flutter` 0.1.1.
- Update the native runtime to `shalom_runtime` 0.1.12 and `shalom_core` 0.1.8. Rebuild and deploy the matching WebAssembly module for web apps.
- Distinguish `ShalomClientDisposedError` from `ShalomWorkerExitedError` for native worker operations, including direct `.first` reads. `dispose(mutationDrainTimeout: ...)` optionally waits for in-flight mutations. Custom overrides of `dispose` must accept the new optional named argument.

## 0.1.13

- Deliver existing-entity updates to compatible watched lists as sparse patches. Regenerate `@updateable` queries to reuse unchanged typed objects within the same isolate.
- Add the opt-in native `useWorkerIsolate` client mode. Use `upsertJsonListItemAsync` and `getOpaqueCacheStats` with the worker. Results crossing isolates do not retain identity across emissions.
- Update the native runtime to `shalom_runtime` 0.1.11 and `shalom_core` 0.1.7. Rebuild and deploy the matching WebAssembly module for web apps.

## 0.1.12

- Use opaque Dart cache values on native and web, removing the Flutter Rust Bridge codec cache and reducing cache-update and observer-delivery overhead.
- Add atomic entity upserts with addressed reference-list updates, including aliased list targets, nested observer dependencies, and optimistic rollback replay.
- Generate addressed list snapshots for `@updateable` queries and fragment helpers for applying entity/list updates without refetching.
- Add streaming of registered operations without cache writes.
- Custom links and transports now exchange Dart response maps rather than encoded bridge response values. Regenerate generated Dart code when upgrading.
- Require Dart 3.13 or newer and update the Rust dependencies to `shalom_runtime` 0.1.10 and `shalom_core` 0.1.6. Rebuild the WebAssembly module for web apps.

## 0.1.11

- Support Dart and Flutter web apps with the Shalom runtime compiled to WebAssembly. See the [web setup guide](https://nrbnlulu.github.io/shalom/installation/#web-setup) for building and hosting the browser module.
- Regenerate the Dart and Rust bindings with Flutter Rust Bridge `2.14.0-beta.2`.
- Update the Rust dependencies to `shalom_runtime` 0.1.9 and `shalom_core` 0.1.5.

## 0.1.10

- Fix generated `@unwrap` operations going stale after cache updates by preserving internal spread directives when registering operations, while keeping transport documents network-safe.
- Fix subscriptions continuing to show a transport error after reconnecting with unchanged data; an unchanged successful response is now re-emitted to observers whose latest result is an error.
- Fix canceled runtime observers leaving their Dart transport stream alive until client disposal. Cancellation is now forwarded to Dart in order with request dispatch.
- Update the native runtime to `shalom_runtime` 0.1.8 and `shalom_core` 0.1.4.

## 0.1.9

- Add GraphQL multipart file uploads through `HttpLink` and `ShalomMultipartHttpTransport`, with nested inputs, lists, and deduplicated references to the same upload source.
- Add `ShalomUpload.stream` for lazy file streaming. Only opaque upload IDs cross the Rust boundary; file contents remain in Dart. Dispose uploads after requests complete to release their registered sources.
- Add `CacheProxy.delete` to delete normalized entities and unlink their references from the cache.
- Update native dependencies to `shalom_runtime` 0.1.7 and `shalom_core` 0.1.3.

## 0.1.8

- Keep active query subscriptions alive even when no polling interval is configured, allowing them to await refetch signals instead of exiting after the initial network response.
- Cache eviction (via `evictOperation` and mutation widget `invalidateOperations`) now automatically refetches fresh data from the network over existing subscription streams instead of terminating them. Both declarative Flutter widgets and imperative observables (`observe()`) receive the latest data seamlessly without needing manual resubscription.
- Remove redundant direct `ShalomRuntimeClient.invalidateOperation` API in favor of `evictOperation`.
- Update the native runtime to `shalom_runtime` 0.1.6.

## 0.1.7

- Add `ShalomRuntimeClient.invalidateOperation` to evict an operation's cached root data and close its active subscriptions, so observers resubscribe and refetch from the network. Mutation widgets accept an `invalidateOperations` parameter to trigger this after a mutation.
- Drop responses that arrive for a subscription after it was cancelled instead of normalizing stale data into the cache, and keep cancellation signals that fire before the task is waiting on them.
- Update the native runtime to `shalom_runtime` 0.1.5.

## 0.1.6

- Parse GraphQL responses without cloning their fields, and hand WebSocket payloads to the runtime as a buffered response that is only materialized into Dart objects when a link inspects it. Reduces per-message overhead on large responses.
- Fix `@observe` ref tracking so a parent scope keeps re-registering a shared dependency that a nested observed fragment already claimed. The parent now still invalidates when that shared field changes.
- Update the native runtime to `shalom_runtime` 0.1.4.

## 0.1.5

- Persist `__typename` on every normalized entity that has an id, even when the selection that wrote it didn't request `__typename` (e.g. a plain object field). Fixes "union selection missing `__typename`" normalization errors when the same entity is later read through a union/interface selection elsewhere in the app.

## 0.1.4

- Register operations and fragments with their `__typename`/`id`-injected document instead of the raw widget SDL, so union/interface selections no longer fail normalization with a "missing `__typename`" error at runtime.

## 0.1.3

- Add `WebSocketLink.maxOperationsPerSocket` to cap how many concurrent subscriptions share a single WebSocket connection, opening additional connections as needed (defaults to unlimited, preserving prior behavior).

## 0.1.2

- Prevent the internal `@unwrap` directive from being sent to GraphQL servers when it is used inside a nested fragment.

## 0.1.1

- Fix `shalom_core`/`shalom_runtime` native dependencies pointing outside the published package; they are now resolved from crates.io.

## 0.1.0

- Initial version.
