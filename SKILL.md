---
name: shalom
description: "Use when building or modifying Dart/Flutter apps that use the Shalom GraphQL client: annotated @Query/@Mutation/@Subscription/@Fragment classes, ShalomRuntimeClient setup, network links, normalized cache reads/writes, optimistic mutation updates, and mutation-driven list updates without refetching."
---

# Shalom

Use this skill when acting as an app developer consuming Shalom. Prefer Shalom's generated Dart/Flutter APIs over hand-written GraphQL plumbing. Do not edit generated `__graphql__` files directly; change annotations/schema/config and regenerate.
## Paradigm
shalom contains a "smart" runtime that automagically updates widgets if you use it correctly
shalom is declarative meaning that as a rule of thumb we don't need services nor state management solutions for graphql stuff.
in shalom every widget should request only what it needs.
in shalom we do less on the ui and more on the server. so if so far you have done sorting on the ui, you should (mostly) now delegate that to the server because usually list nodes would use fragments which are not readable (declaratively) by the list view builder.
if you still need to do sorting on the ui, make sure your lists are not huge an you'd prob better off without @Fragment widgets.


## Mental Model

Shalom has four user-facing layers:

- A Rust runtime under the Dart API that parses registered GraphQL documents, executes requests through your Dart link, normalizes responses, tracks cache observers, and rolls back optimistic writes.
- `package:shalom`, which exposes `ShalomRuntimeClient`, response types, `GraphQLLink`, HTTP/WebSocket links, `CacheProxy`, `Maybe`, `Some`, and `None`.
- `package:shalom_flutter`, which exposes `ShalomProvider`/`ShalomScope`, generated widget integration, observable scopes, and the debug panel.
- `package:shalom_annotations`, which marks user classes with `@Query`, `@Mutation`, `@Subscription`, and `@Fragment` for code generation.

Normal app flow:

1. Initialize the Flutter Rust bridge before creating the client.
2. Create a `GraphQLLink` (`HttpLink`, `WebSocketLink`, or a custom link).
3. Create `ShalomRuntimeClient` with the generated schema SDL.
4. Call generated `registerShalomDefinitions(client)`.
5. Put the client above your widgets with the generated `ShalomProvider` or `ShalomInheritedWidget`.
6. Use generated query/subscription/fragment widgets for reactive UI.
7. Use generated mutation classes for imperative writes.

Example client setup:

```dart
void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await ShalomRuntimeClient.initFlutterRustBridge();

  final client = ShalomRuntimeClient.create(
    schemaSdl: kSchemaSdl,
    link: HttpLink(transportLayer: transport, url: graphqlUrl),
  );
  registerShalomDefinitions(client);

  runApp(ShalomProvider(client: client, child: const MyApp()));
}
```

Runtime cache APIs are async because they cross the Flutter/Rust bridge. In generated mutation update callbacks, mark the callback `async` and `await` generated `readFrom`, `cache.readOperation`, `cache.writeOperation`, `cache.evictOperation`, `cache.delete`, `ref.readFrom`, `ref.deleteFrom`, `cache.readFragment`, and `cache.writeFragment` calls.

## Normalized Cache

Shalom normalizes GraphQL responses into root records (`ROOT_QUERY`, `ROOT_MUTATION`, `ROOT_SUBSCRIPTION`) and entity records such as `Album:123`. Queries, subscriptions, and fragments generated from annotations are registered with `@observe`, so the runtime knows which cache refs they watch.

Cache writes notify active observers:

- Query/subscription widgets re-emit when any watched cache key changes.
- Fragment widgets/scopes re-emit when their target entity or nested watched refs change.
- Mutation responses are normalized automatically and update shared entities.
- List membership is not inferred unless the mutation response includes the parent/list field. For create/delete/add/remove list changes, update the relevant cached query or fragment yourself.

For an insert-or-update, add `@updateable` to the **query operation** and regenerate.
For example, `query ChatRooms($kind: String!) @updateable { chatRooms { id messages(kind: $kind) { id text } } }`
exposes `chatRoom.messages` as a read-only `ShalomListRef` when `ChatRoom` has an `id`
and `Message` is an identified concrete type. In a mutation update callback:

```dart
final messages = chatRoom.messages;
if (messages != null) {
  cache.upsertJsonListItem(target: messages, item: {'id': messageId, 'text': text});
}
```

Pass the full selected item. The ref already carries the query variables, field path
(including aliases), and parent ID. An empty list is a valid target; a stale ref
writes to the current cache and returns `false` if the list disappeared. Existing
IDs keep their positions. The original snapshot stays unchanged. `@updateable`
is client-only and independent of `@observe` and `@unwrap`.

### Paginated Lists

For a Relay connection, mark the root query field `@connection`. Shalom then
keeps one merged list per filter (the arguments other than `first`/`after`),
and one observed query grows as pages load:

```dart
@Query(r'''
($filter: String, $first: Int!, $after: String) {
  sites(filter: $filter, first: $first, after: $after) @connection {
    pageInfo { hasNextPage endCursor }
    edges { node { id name } }
  }
}
''')
class SitesList extends $SitesList {
  const SitesList({super.key, required super.variables});

  @override
  Widget buildData(BuildContext context, SitesListData data, ConnectionPaging paging) { ... }
}
```

- Do not pass `after`: the generated variables omit it. Load more with
  `paging.loadNextPage()` in the widget, or
  `SitesListObservable(variables: ...).fetchNextPage(client)`.
- `paging.hasNextPage`, `paging.isLoadingNextPage` and `paging.nextPageError`
  drive the list footer. A failed next page keeps the loaded rows.
- A `@connection` widget mixes in `ShalomConnectionBuilders<Data>` instead of
  `ShalomDataBuilders<Data>`: `buildData(context, data, paging)` and
  `buildState(context, state, paging)`. `state` is the same
  `ShalomDataState<Data>` as on any widget, see
  [Keeping Data When A Request Fails](#keeping-data-when-a-request-fails).
- Do not mount one query widget per page for a `@connection` query.
- A refetch (`autoRefetch`, a retry) requests the first page only. New
  rows appear on top and the loaded pages stay. If the page cannot be placed
  on the loaded list (a full page of new rows, or a loaded first-page row is
  gone) the list restarts from that page. Polling does not refresh rows on
  later pages. Polling goes on after a failed attempt, and the next
  successful one delivers every loaded page again.
- Invalidating (`invalidateOperations`, `evictOperation`) is different: it
  drops the whole list of that filter and requests its first page. Later
  pages have to be loaded again.
- After a create or delete mutation prefer
  `await SitesListData.insertEdgeInto(cache, variables: ..., edge: ...)`,
  `await SitesListData.removeNodeFrom(cache, variables: ..., id: ...)` or
  `await cache.delete(id)` over invalidating: they need no request and keep
  the loaded pages. The first two complete with `false` if the list is not
  loaded.
- Requirements: one `@connection` per query, on a root field; `after` bound to
  a nullable variable; `edges { node { id ... } }` and
  `pageInfo { hasNextPage endCursor }` selected directly; `node` a concrete
  object type with a non-null `id`. Forward pagination only. No root field
  named `insertEdgeInto` or `removeNodeFrom`.

For network errors and GraphQL errors, handle all response variants:

```dart
switch (response) {
  case GraphQLData(data: final data):
    // use data
  case GraphQLError():
    // GraphQL-level errors
  case LinkExceptionResponse():
    // transport/network errors
}
```

## Queries And Subscriptions

Annotate a widget class with partial SDL. The generated operation is named after the Dart class.

```dart
@Query(r"""
  ($query: String!, $offset: Int!, $limit: Int!) {
    searchGifs(query: $query, offset: $offset, limit: $limit) {
      items {
        title
        url
        previewUrl
      }
      hasNextPage
    }
  }
""")
class AlbumGifSearch extends $AlbumGifSearch {
  const AlbumGifSearch({super.key, required super.variables});

  @override
  Widget buildLoading(BuildContext context) => const CircularProgressIndicator();

  @override
  Widget buildError(BuildContext context, Object error) => Text('$error');

  @override
  Widget buildData(BuildContext context, AlbumGifSearchData data) => ...;
}
```

Generated query/subscription APIs usually include:

- `$ClassName`, a widget base with `buildLoading`, `buildError`, and `buildData`, plus an optional `buildState(context, ShalomDataState<ClassNameData> state)` override — see [Keeping Data When A Request Fails](#keeping-data-when-a-request-fails).
- `ClassNameData`, nested result classes, and `ClassNameVariables` when variables exist.
- `ClassNameObservable.observe(client)` for lower-level observation.
- `ClassNameData.readFrom(cache)` and `ClassNameData.evictFrom(cache, {variables})` for mutation update callbacks.
- `executionPolicy`, defaulting to `ExecutionPolicyInput.cacheFirst`.
- `retryDelay` and `autoRefetch` for resilience — see [Retry And Auto-Refetch](#retry-and-auto-refetch).

## Keeping Data When A Request Fails

By default a failed request replaces the data: the widget builds `buildError`, also when it was showing data. After `variables` change it keeps building what it built before until the new variables answer.

Override `buildState` to decide yourself. Every generated `@Query`, `@Subscription` and `@Fragment` widget has it. It receives one `ShalomDataState<Data>` (from `package:shalom_flutter`), a sealed class, so a `switch` over it is checked for missing cases. Keep the rows and show a refresh-failed notice:

```dart
@override
Widget buildState(BuildContext context, ShalomDataState<AlbumsPageData> state) =>
    switch (state) {
      ShalomFailedWithData(:final data) => Column(
        children: [
          const Text('Refresh failed'),
          Expanded(child: buildData(context, data)),
        ],
      ),
      _ => super.buildState(context, state),
    };
```

What `buildState` receives:

| State | `buildState` receives | Without an override it builds |
|---|---|---|
| First load | `ShalomLoading()` | `buildLoading` |
| Data received | `ShalomLoaded(data)` | `buildData` |
| Request failed, no data yet | `ShalomFailed(failure)` | `buildError` |
| Request failed after data, same variables | `ShalomFailedWithData(data, failure)` | `buildError` |
| Data received after a failure | `ShalomLoaded(data)` | `buildData` |
| Variables changed, new ones loading | `ShalomLoadingWithPrevious(previous)`, where `previous` is one of the three cases above, as held for the old variables | what it built for the old variables |
| Variables changed, nothing held yet | `ShalomLoading()` | `buildLoading` |
| Variables changed and the new ones failed | `ShalomFailed(failure)` | `buildError` |

- `data` is non-nullable in `ShalomLoaded` and `ShalomFailedWithData`. `failure` is a `GraphQLFailure`: a `GraphQLError` or a `LinkExceptionResponse`, and a `switch` over those two is exhaustive:

```dart
String message(GraphQLFailure failure) => switch (failure) {
  GraphQLError(:final errors) => '${errors.first['message']}',
  LinkExceptionResponse() => 'Could not reach the server',
};
```

- `ShalomLoaded`, `ShalomFailed` and `ShalomFailedWithData` are passed only for the variables the widget observes now. What was received for other variables arrives inside `ShalomLoadingWithPrevious`. Old-variables data is never combined with a failure of the new variables; it is dropped when they fail.
- An override that does not name `ShalomLoadingWithPrevious` and ends in `_ => super.buildState(context, state)` is called again with `previous`, so it builds old-variables rows the way it builds current ones. Add a `ShalomLoadingWithPrevious(:final previous)` case to show that new rows are loading.
- Not overriding `buildState` keeps the default behaviour. `buildDefaultState(context, state)` is that behaviour and cannot be overridden.
- `buildState` only chooses what to build. Whether a failed request is sent again is decided by `retryDelay` and `autoRefetch` — see [Retry And Auto-Refetch](#retry-and-auto-refetch).
- Changing `executionPolicy`, `retryDelay` or `autoRefetch` restarts the request with the same variables, so nothing is wrapped in `ShalomLoadingWithPrevious`. A widget without variables never gets that case. For a `@Fragment` widget the ref plays the role of the variables, and a failure is the deletion of its entity.
- An error that is not a response, such as data that cannot be decoded, is a stream error. It never becomes a state: the widget keeps what it showed.

On a `@connection` widget `buildState` has a third argument, the paging. Keep
the pages on screen when a refresh fails:

```dart
@override
Widget buildState(
  BuildContext context,
  ShalomDataState<SitesListData> state,
  ConnectionPaging paging,
) => switch (state) {
  ShalomFailedWithData(:final data) => Column(
    children: [
      const Text('Refresh failed'),
      Expanded(child: buildData(context, data, paging)),
    ],
  ),
  _ => super.buildState(context, state, paging),
};
```

While new variables load, the rows are those of the previous ones:
`paging.hasNextPage` is false and `paging.loadNextPage()` does nothing. The two
and three argument forms of `buildState` are not interchangeable. A mixin that
overrides it for both kinds of widget declares the paging as optional:

```dart
mixin class AppWidgetMixin {
  Widget buildState(
    BuildContext context,
    ShalomDataState<Object?> state, [
    ConnectionPaging? paging,
  ]) {
    final Object widget = this;
    if (widget is ShalomConnectionBuilders<Object?>) {
      return widget.buildDefaultState(context, state, paging!);
    }
    widget as ShalomDataBuilders<Object?>;
    return widget.buildDefaultState(context, state);
  }
}
```

In a mixin shared by many widgets, override it once. A generic mixin with an `on` clause can call `super`, and its type argument is inferred where it is applied:

```dart
mixin KeepsRows<TData> on ShalomDataBuilders<TData> {
  @override
  Widget buildState(BuildContext context, ShalomDataState<TData> state) =>
      switch (state) {
        ShalomFailedWithData(:final data) => Column(
          children: [
            const Text('Refresh failed'),
            Expanded(child: buildData(context, data)),
          ],
        ),
        _ => super.buildState(context, state),
      };
}

class AlbumsPage extends $AlbumsPage with KeepsRows { ... }
```

A mixin without a type parameter reaches the widget through `ShalomDataBuilders<Object?>`. Use one of the two forms per widget: mixing an untyped `buildState` with a typed one does not compile.

```dart
mixin class AppWidgetMixin {
  Widget buildLoading(BuildContext context) => const CircularProgressIndicator();
  Widget buildError(BuildContext context, Object error) => Text('$error');

  Widget buildState(BuildContext context, ShalomDataState<Object?> state) {
    final widget = this as ShalomDataBuilders<Object?>;
    return switch (state) {
      ShalomFailedWithData(:final data) => Column(
        children: [
          const Text('Refresh failed'),
          Expanded(child: widget.buildData(context, data)),
        ],
      ),
      _ => widget.buildDefaultState(context, state),
    };
  }
}

class AlbumsPage extends $AlbumsPage with AppWidgetMixin { ... }
```

`XScope.state(ref:, builder:)` gives the same state to a fragment scope's builder; the default `XScope(...)` constructor with `builder`, `loadingBuilder` and `errorBuilder` is unchanged.

## Execution Policy

Generated query and subscription widgets accept `executionPolicy`.
Default to `ExecutionPolicyInput.cacheFirst`: it emits complete cached data
immediately when available, then stays subscribed to later cache/network updates.
Use `ExecutionPolicyInput.networkFirst` only when the UI must wait for a fresh
server result, such as explicit refresh flows or server-authorized screens.

```dart
AlbumsPage(
  executionPolicy: .networkFirst,
)
```

If `cacheFirst` cannot satisfy all selected refs/fields, it waits for the
network result. Changing `executionPolicy` resubscribes the widget.

Avoid `ShalomScope.of(context).request(...).first` for reads you want to keep in cache, including one-off operations like submit-to-search. The runtime's GC only keeps a root operation field (and entities only reachable through it) alive while some active subscription still references it; a one-shot `request(...)` never registers as an active subscriber, so the written data becomes eligible for eviction the moment any other cache activity triggers garbage collection. For a one-off read whose result should stay live for as long as the UI cares about it, mount the generated `@Query` widget conditionally instead:

```dart
if (query.isNotEmpty)
  AlbumGifSearch(
    variables: AlbumGifSearchVariables(query: query, offset: 0, limit: 20),
  ),
```

The widget keeps an active observer for as long as it's in the tree, so GC won't evict its data, and it naturally unmounts (and becomes eligible for collection) when the search ends.

`@Subscription` uses the same widget shape as `@Query`; the link must support streaming operation results.

## Retry And Auto-Refetch

Generated query/subscription widgets (and `ShalomRuntimeClient.request`) accept two knobs for resilience:

- `retryDelay` (a `RetryDelay`) — if the link reports a transport error (e.g. a dropped connection), the error is always emitted on the stream immediately, and if `retryDelay` resolves to a delay, the whole operation is re-issued after it. Defaults to `RetryDelay.inherit()`, which uses the runtime's global default (`runtimeConfig(defaultRetryDelay: ...)`); `RetryDelay.disabled()` turns it off for one call; `RetryDelay.after(duration)` overrides the delay per call. A GraphQL-level error or a response that cannot be normalized is never retried — only transport errors are. `ShalomRuntimeClient.mutate` defaults to `RetryDelay.disabled()` since blindly re-sending a mutation after a network blip can duplicate a side effect; opt in explicitly if the mutation is known to be idempotent.
- `autoRefetch` (a `Duration?`) — re-issues a query on a plain timer as long as it's still observed: each time a request finishes, the next one is sent after the interval. That includes a request that failed. A GraphQL error, a transport error or a response that cannot be normalized is emitted once, and the query is requested again after the interval, so a poll that fails does not end the polling. Only meaningful for queries (subscriptions stay open on their own; polling a mutation on a timer doesn't make sense). `null` (the default) means no polling.

The two combine as follows for a query that sets both: after a transport error the next request is sent after `retryDelay` instead of the `autoRefetch` interval (one request, not two); after a GraphQL error or a normalization failure, which `retryDelay` does not cover, it is sent after the `autoRefetch` interval. Without `autoRefetch`, a failed request is only sent again by `retryDelay` (transport errors) or by evicting the operation.

The first data after a failed request is always delivered, also when it equals the data received before the failure, so a widget showing the error returns to `buildData`. While polls keep succeeding, a result equal to the previous one is not delivered again.

```dart
AlbumsPage(
  retryDelay: RetryDelay.after(const Duration(seconds: 2)),
  autoRefetch: const Duration(seconds: 30),
)
```

Both stop as soon as the widget/stream is disposed/cancelled — cancellation is checked before each retry/refetch fires, so there's no risk of a stray request landing after the caller stopped listening.

## Naming Rules

Shalom requires every generated GraphQL definition name to be globally unique across the app.
This includes: - `@Query` / `@Mutation` / `@Subscription` / `@Fragment` class names.
Do not reuse the same Dart class name for another Shalom operation or fragment, even if the GraphQL selection is different or lives in another file. Generated operation, fragment, data, variables, ref, and scope APIs are derived from these names, so duplicate names cause generation/runtime registration conflicts. Prefer explicit feature-prefixed names when needed.

## Imperative APIs In Flutter
Imperative API's for reads are generally discouraged in Flutter, as they can lead to inconsistent state.


Default to declarative generated widgets/scopes for reads:

- Use `@Query` / `@Subscription` widgets for screen-level data.
- Use `XScope` such as `AlbumWidgetScope` when the screen already has an entity id/ref and needs reactive fragment data.
- Keep local UI-only state, such as text input, selected tabs, filtering, and local search result lists, in normal Flutter state.

Use imperative Shalom APIs for event-driven work:

- Mutations triggered by button taps, form submits, swipe actions, etc.
- Optimistic updates, via generated `executeOptimistic`.
- Mutations that must add/remove/reorder cached list items, via `executeWithCacheUpdate`.
- UI side effects after an operation, such as `Navigator.pop`, snack bars, loading flags, and error messages.

The common Flutter shape is: declarative scope around the reactive entity, imperative handlers inside the state object.

```dart
class _AlbumDetailPageState extends State<_AlbumDetailPage> {
  Future<void> _addGif(SearchGif gif) async {
    final client = ShalomScope.of(context);
    final response = await AddGifToAlbumMutation(client).executeWithCacheUpdate(
      albumId: widget.albumId,
      title: gif.title,
      url: gif.url,
      previewUrl: gif.previewUrl != null ? Some(gif.previewUrl) : const None(),
      update: (cache, data) async {
        final current = await AlbumWidgetRef.fromId(widget.albumId).readFrom(cache);
        if (current == null) return;

        await cache.writeFragment(
          data: AlbumWidgetData(
            id: current.id,
            name: current.name,
            tag: current.tag,
            gifs: [
              ...current.gifs,
              AlbumWidget_gifs(
                id: data.addGifToAlbum.id,
                title: data.addGifToAlbum.title,
                url: data.addGifToAlbum.url,
              ),
            ],
          ),
        );
      },
    );

    if (response is! GraphQLData && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Failed to add GIF')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlbumWidgetScope(
      ref: AlbumWidgetRef.fromId(widget.albumId),
      loadingBuilder: (_) => const CircularProgressIndicator(),
      errorBuilder: (context, error) => Text('$error'),
      builder: (context, album) {
        final filtered = _filteredLocal(album);
        return ListView(
          children: [
            for (final gif in filtered)
              ListTile(
                title: Text(gif.title),
                trailing: IconButton(
                  icon: const Icon(Icons.add),
                  onPressed: () => _addGif(gif),
                ),
              ),
          ],
        );
      },
    );
  }
}
```

Avoid starting imperative `client.request(...)` calls directly inside `build`. Trigger them from handlers, lifecycle methods with cancellation, or generated widgets/scopes. Reserve imperative `client.request(...).first` for reads whose result you don't need GC to retain (for example, a throwaway check before a mutation); if the result should stay observable in the cache, mount the generated `@Query` widget instead, since an unsubscribed one-shot read is eligible for eviction as soon as GC next runs. For long-lived manual subscriptions, keep and cancel the `StreamSubscription`.

## Mutations

`@Mutation` classes are imperative. They extend a generated base that takes a `ShalomRuntimeClient`.

```dart
@Mutation(r"""
  ($name: String!) {
    createAlbum(name: $name) {
      id
      name
      tag
      gifs { ...AlbumGif }
    }
  }
""")
class CreateAlbumMutation extends $CreateAlbumMutation {
  const CreateAlbumMutation(super.client);
}
```

Generated mutation APIs include:

- `execute(...)`: run the mutation and normalize the response.
- `executeWithCacheUpdate(..., update: (CacheProxy cache, Data data) async { ... })`: run the mutation, then await `update` only for successful `GraphQLData`.
- `executeOptimistic(optimisticFactory, rollbackWhen: ..., ...)`: write a predicted mutation payload before the network response, then return an `OptimisticMutationResponse`.

Mutation selection rules:

- Include `id` on object results that should merge with normalized entities.
- Include every field needed by active fragments/widgets that will read the returned entity.
- Use fragment spreads in mutation SDL when you want generated mutation result classes to implement the same fragment interface as the UI.
- Remember that normalizing a mutation response updates matching entity records but does not automatically add/remove refs from parent lists.

## File Uploads

Map the schema's input-only `Upload` scalar in `shalom.yml`:

```yaml
custom_scalars:
  Upload:
    graphql_name: Upload
    output_type:
      import_path: package:shalom/shalom.dart
      symbol_name: ShalomUpload
    impl_symbol:
      import_path: package:shalom/shalom.dart
      symbol_name: shalomUploadScalar
```

Pass `ShalomUpload` to the generated mutation argument. For large native files,
use `File` from `dart:io` with a lazy stream factory:

```dart
final file = File(path);
final upload = ShalomUpload.stream(
  filename: 'photo.png',
  length: await file.length(),
  openRead: () => file.openRead(),
  contentType: 'image/png',
);
try {
  await UploadImageMutation(client).execute(file: upload);
} finally {
  upload.dispose();
}
```

`UploadImageMutation` represents the app's generated mutation. For bytes already
in memory, `ShalomUpload(filename: 'photo.png', bytes: imageBytes)` is available.
Use a platform-appropriate stream factory on web; keep `dart:io` out of shared
web code. Each factory call must return a fresh stream yielding exactly `length`
bytes so retries and concurrent requests can read independently.

Only an opaque ID crosses the Rust JSON boundary. Contents, paths and stream
factories remain in the originating Dart isolate. Reusing the same upload
object in nested inputs or lists shares a multipart part; distinct upload
objects stay distinct without hashing their contents. IDs are not persistable
or transferable to another isolate. Keep the source available until every
request using it completes, then dispose it in `finally` on success or failure.
Disposal invalidates the ID and releases the registry's source reference; it
cannot close streams already opened by a transport. Do not dispose a shared
source while another request or retry still needs it.

The HTTP adapter must implement `ShalomMultipartHttpTransport`. Its
`requestMultipart` method sends JSON-encoded `data.operations`, then
JSON-encoded `data.fileMap` as the `map` field, then binary parts from
`data.files`. With `package:http`, construct each part as
`http.MultipartFile(key, upload.openRead(), upload.length, filename: upload.filename,
contentType: MediaType.parse(upload.contentType))`; do not collect the stream
or use `MultipartFile.fromBytes` for a large file. The adapter owns the boundary;
`HttpLink` removes supplied Content-Type headers, preserves other headers, and
uses POST for uploads. Unsupported transports and unknown/disposed IDs return
`LinkExceptionResponse`. Strawberry servers enable uploads with
`multipart_uploads_enabled=True` and return file metadata or URLs rather than
`Upload` output values.

## Fragments

Use `@Fragment` for reusable UI over one normalized entity, especially child widgets that should update independently from parent queries.

```dart
@Fragment(r"""
  on Album {
    id
    name
    tag
    gifs { ...AlbumGif }
  }
""")
class AlbumWidget extends $AlbumWidget {
  const AlbumWidget({super.key, required super.ref});

  @override
  Widget buildData(BuildContext context, AlbumWidgetData album) => ...;
}
```

Generated fragment APIs include:

- `FragmentNameRef.fromId(id)` and `FragmentNameRef.fromEntityKey(key)`.
- `ref.readFrom(cache)` and `ref.observe(client)`.
- `FragmentNameData implements FragmentInterface`.
- `FragmentNameData.entityKey(id)`.
- `$FragmentName` widget and `FragmentNameScope`, both with the optional state form described in [Keeping Data When A Request Fails](#keeping-data-when-a-request-fails).

Parent operations should spread fragments and pass refs:

```dart
@Query(r"""
  {
    albums {
      ...AlbumWidget
    }
  }
""")
class AlbumsPage extends $AlbumsPage {
  @override
  Widget buildData(BuildContext context, AlbumsPageData data) {
    return ListView.builder(
      itemCount: data.albums.length,
      itemBuilder: (context, i) => AlbumWidget(ref: data.albums[i]),
    );
  }
}
```

When a page already has an id, build the ref directly:

```dart
AlbumWidgetScope(
  ref: AlbumWidgetRef.fromId(albumId),
  builder: (context, album) => ...,
)
```

### Fragment Scope Shortcuts

Every generated fragment has two useful shortcuts:

- `XRef`: a typed cache pointer for the fragment, for example `AlbumWidgetRef.fromId(albumId)`.
- `XScope`: a lightweight builder widget for observing that ref without creating a separate `X extends $X` widget.

Use `XScope` when a screen already has the entity id/ref and just needs reactive fragment data:

```dart
AlbumWidgetScope(
  ref: AlbumWidgetRef.fromId(widget.albumId),
  loadingBuilder: (_) => const CircularProgressIndicator(),
  errorBuilder: (context, error) => Text('$error'),
  builder: (context, album) {
    return Text(album.name);
  },
)
```

Use the ref shortcuts inside cache update callbacks:

```dart
final ref = AlbumWidgetRef.fromId(albumId);
final current = await ref.readFrom(cache);
if (current == null) return;

await cache.writeFragment(
  data: AlbumWidgetData(
    id: current.id,
    name: current.name,
    tag: current.tag,
    gifs: current.gifs,
  ),
);
```

`ref.readFrom(cache)` is shorthand for `cache.readFragment(...)` with the generated fragment name, entity key, and decoder. `ref.observe(client)` is shorthand for `client.subscribeToFragment(...)` with the generated decoder.

Fragment guidelines:

- Include `id` for entity fragments you will manually address in cache updates.
- Pass refs to child fragment widgets instead of passing full data when the child should stay reactive.
- Fragment spreads are flattened into generated selections. If a fragment spreads another fragment, the generated concrete class implements the spread fragment interface.
- Nested object selections inside fragments are generated in the fragment file.
- Union/interface selections become sealed classes resolved by `__typename`.

## Optimistic Updates

Use generated `executeOptimistic` when the optimistic state can be represented as the mutation response shape.

```dart
final result = await RenameAlbumMutation(client).executeOptimistic(
  (vars) => RenameAlbumMutationData(
    renameAlbum: RenameAlbumMutation_renameAlbum(
      id: vars.id,
      name: vars.name,
    ),
  ),
  id: albumId,
  name: nextName,
  rollbackWhen: (data) => data.renameAlbum == null,
);
```

What it does:

- Writes `optimisticFactory(vars).toJson()` through `client.writeOptimistic`.
- Normalizes the predicted payload and notifies observers immediately.
- Runs the real mutation.
- Calls `rollbackWhen` only for successful `GraphQLData`.
- Returns `OptimisticMutationResponse` with `response`, `wasRolledBack`, and idempotent `rollback()`.

Important details:

- The optimistic payload must exactly match the mutation response shape.
- Include ids and any fields watched by active fragments/widgets.
- `GraphQLError` and `LinkExceptionResponse` are response values, not thrown exceptions. Call `await result.rollback()` yourself when those should undo the optimistic write.
- Thrown exceptions during the mutation path are rolled back by the generated helper.
- `executeOptimistic` does not run an `executeWithCacheUpdate` list callback. For optimistic list membership, prefer a mutation response that includes the parent/list field, or implement a manual rollback path for the extra list write.
- `OptimisticMutationResponse.rollback()` is async; await it when manually rolling back `GraphQLError` or `LinkExceptionResponse` results.

## Invalidating Operations After Mutations

When a mutation does not modify the normalized cache directly or when you want observing widgets to refetch from the network instead of manually updating the cache, pass `invalidateOperations` to `execute`:

```dart
final response = await AddPostMutation(client).execute(
  input: input,
  invalidateOperations: [
    // Invalidate all subscriptions of an operation:
    OperationRef(
      operationName: $GetPostsQuery.operation$Name(),
    ),
    // Or fine-grained invalidation matching specific parameters:
    OperationRef(
      operationName: $GetPostQuery.operation$Name(),
      variables: GetPostQueryVariables(id: postId).toShalomValue(),
    ),
  ],
);
```

- Each entry in `invalidateOperations` is an `OperationRef` matched against active operation subscriptions in `shalom_runtime`.
- Matching subscriptions stay open and automatically refetch fresh data from the network, delivering the new response down the existing stream to both Flutter widgets and imperative observables.
- When `variables` is provided, only subscriptions with matching variables are invalidated, and only the corresponding cache root fields are evicted. When omitted or `null`, all active subscriptions of that operation name are invalidated.

## Updating Lists After Mutations

Use `executeWithCacheUpdate` when a mutation creates, deletes, adds, removes, or reorders items and the server response does not refetch the parent list. The mutation response is normalized before the callback runs.

Root query list add:

```dart
await CreateAlbumMutation(client).executeWithCacheUpdate(
  name: name,
  update: (cache, data) async {
    final current = await AlbumsPageData.readFrom(cache);
    if (current == null) return;

    await cache.writeOperation(
      data: AlbumsPageData(
        albums: [
          ...current.albums,
          AlbumWidgetRef.fromId(data.createAlbum.id),
        ],
      ),
    );
  },
);
```

Entity child list add:

```dart
await AddGifToAlbumMutation(client).executeWithCacheUpdate(
  albumId: albumId,
  title: gif.title,
  url: gif.url,
  previewUrl: gif.previewUrl != null ? Some(gif.previewUrl) : const None(),
  update: (cache, data) async {
    final current = await AlbumWidgetRef.fromId(albumId).readFrom(cache);
    if (current == null) return;
    if (current.gifs.any((g) => g.url == data.addGifToAlbum.url)) return;

    await cache.writeFragment(
      data: AlbumWidgetData(
        id: current.id,
        name: current.name,
        tag: current.tag,
        gifs: [
          ...current.gifs,
          AlbumWidget_gifs(
            id: data.addGifToAlbum.id,
            title: data.addGifToAlbum.title,
            url: data.addGifToAlbum.url,
          ),
        ],
      ),
    );
  },
);
```

Entity child list remove:

```dart
await RemoveGifFromAlbumMutation(client).executeWithCacheUpdate(
  albumId: albumId,
  gifId: gifId,
  update: (cache, data) async {
    if (data.removeGifFromAlbum != null) return;

    final current = await cache.readFragment<AlbumWidgetData>(
      fragmentName: 'AlbumWidget',
      entityKey: AlbumWidgetData.entityKey(albumId),
      decoder: AlbumWidgetData.fromCache,
    );
    if (current == null) return;

    await cache.writeFragment(
      data: AlbumWidgetData(
        id: current.id,
        name: current.name,
        tag: current.tag,
        gifs: current.gifs.where((g) => g.id != gifId).toList(),
      ),
    );
  },
);
```

List update rules:

- Use `cache.writeOperation` for root operation data.
- Use `cache.writeFragment` for one normalized entity's fragment data.
- Preserve all required fields from the existing cached value when constructing replacement data.
- `readFrom`, `readOperation`, and `readFragment` can return `null` when data is absent or incomplete.
- Guard duplicate inserts with stable ids or unique fields.
- Only write generated refs such as `AlbumWidgetRef.fromId(id)` after the mutation response includes enough fields to satisfy that fragment.
- For queries with variables, pass the same variables to `readOperation`/`writeOperation`/`evictOperation`; argument values are part of the normalized field key.
- Use `cache.evictOperation(name: ..., variables: ...)` (or the generated `ClassNameData.evictFrom(cache, variables: ...)` shortcut) to drop a cached operation's root entry entirely instead of overwriting it — for example when a mutation invalidates a query rather than producing data to merge. It only unlinks the operation's root field(s); referenced entities are reclaimed by the next GC sweep if nothing else keeps them reachable, and it's a no-op (`false`) when nothing matched.
- Use `cache.delete(id)` (or the generated `FragmentNameRef.deleteFrom(cache)` / `FragmentNameData.deleteFrom(cache, id)` shortcut) to remove a normalized record directly by its entity id (e.g. `albumId` or Relay global ID). This deletes the entity record, unlinks references to it across other cached records and lists (removing it from lists and setting single references to `null`), and notifies all matching observers immediately without needing manual list rewrites or operation refetches.
