# Normalized Cache

Shalom's Rust runtime stores GraphQL responses in a normalized cache so the
same entity can be updated across multiple queries, subscriptions, mutations,
and fragments. Instead of embedding nested objects directly, it keys root
operation results (`ROOT_QUERY`, `ROOT_MUTATION`, `ROOT_SUBSCRIPTION`) and
entity records such as `Album:123` by identity, and stores references from
parent objects down to them.

## What this means in practice

- An `Album` fetched by a query and read again by a fragment widget is stored
  once in the cache.
- When any response includes the same entity, the cache entry is updated and
  every active observer of that entity re-emits the latest data.
- Generated `@Query` / `@Subscription` / `@Fragment` widgets register as cache
  observers automatically (marked with the `@observe` directive in generated
  SDL) — you don't call `subscribe`/`observe` yourself in normal usage.
- List membership (adding/removing/reordering items) is not inferred from a
  mutation response alone. If a mutation creates, deletes, or reorders items
  and the response doesn't include the parent list field, update the cached
  query or fragment yourself with `executeWithCacheUpdate` [(see below)](#updating-lists-after-mutations).

## Example flow

1. `AlbumsPage`, a `@Query` widget, fetches `albums { ...AlbumWidget }` and
   normalizes each album into the cache under `Album:<id>`.
2. `AlbumWidget`, a `@Fragment` widget, is mounted for each album via its
   generated ref (`AlbumWidgetRef.fromId(id)`), and observes that same
   `Album:<id>` entity.
3. A mutation that returns fields on that `Album` (for example renaming it)
   updates the shared cache entry, so both `AlbumsPage`'s list item and any
   standalone `AlbumWidgetScope` showing that album re-ruender immediately.

```dart
// Mounting a fragment reactively via its Scope:
AlbumWidgetScope(
  ref: AlbumWidgetRef.fromId(albumId),
  builder: (context, album) => Text(album.name),
)
```

## When to rely on it

Use the normalized cache implicitly by default: mount generated `@Query` /
`@Subscription` widgets for screen-level data, and `@Fragment` widgets/`XScope`
for reactive, entity-scoped UI. Because reads are cache-first by default
(`ExecutionPolicyInput.cacheFirst`), the UI re-renders whenever normalized
data changes, even if that change came from a different operation or a
mutation elsewhere in the app.

## Appending a subscription item to a cached list

If a subscription delivers one message, `upsertJsonListItem` updates its shared
entity record and appends its reference if absent, in a single commit. For a
generated query, mark the operation `@updateable`:

```graphql
query ChatRooms($kind: String!) @updateable {
  chatRooms { id messages(kind: $kind) { id text } }
}
```

```dart
final messages = chatRoom.messages;
if (messages != null) {
  client.upsertJsonListItem(target: messages, item: {'id': 'm1', 'text': 'Hello, world!'});
}
```

A `ShalomListRef<T>` is a read-only list snapshot. Its address includes the
operation variables, field path and, for nested lists, the parent entity ID.
An empty list can receive its first item. The write targets the current cache,
so even an older snapshot can be used without overwriting intervening changes.
`CacheProxy` accepts the same `target` inside mutation update callbacks.
The directive is query-only and is removed from the request sent to the server.
It wraps concrete identified object lists on generated query models, not
scalar lists, polymorphic lists, or fields on independent fragment models.

Without codegen, supply the address explicitly:

```dart
// Registered query: query ChatRooms($kind: String!) {
//   chatRooms { id messages(kind: $kind) { id text } }
// }
final present = client.upsertJsonListItem(
  name: 'ChatRooms',
  path: ['chatRooms', 'messages'],
  parentId: 'general',
  variables: {'kind': 'unread'},
  item: {'id': 'm1', 'text': 'Hello, world!'},
);
```

Use response names (including aliases) in the path. For example, with
`unread: messages(kind: "unread")` and `read: messages(kind: "read")`, use `unread`
or `read` to select the intended list. The parent
ID identifies `ChatRoom:general` directly, regardless of which query populated it. For
a query-root list, use a one-field path and omit `parentId`. Use concrete
object types along the path and supply the full selected item, including `id`.
As with a normal response write, fields outside the selection are preserved.

The first insertion appends at the end. Later writes for the same ID update
the shared record without moving or adding references, including when the list
already contains duplicates. An identical replay produces no notification.
Only the selected argument variant gets the new reference; other lists already
referencing the entity see its updated fields. Watchers receive the committed
snapshot and previously delivered snapshots keep their old values. A missing
parent or absent/null list returns `false` without creating either record.
If rolling back an optimistic write would remove a list needed by an already
accepted delta, rollback throws `StateError` and preserves the cache and journal.

## Updating lists after mutations

When a mutation creates, deletes, adds, or removes items, the mutation response normalizes the target entity automatically, but GraphQL servers typically don't return the entire parent list.

Use `executeWithCacheUpdate` to read the cached query or fragment, modify the list, and write it back:

### 1. Adding an item to a root query list

```dart
await CreateAlbumMutation(client).executeWithCacheUpdate(
  name: name,
  update: (cache, data) async {
    final current = await AlbumsPageData.readFrom(cache);
    if (current == null) return;

    final newRef = AlbumWidgetRef.fromId(data.createAlbum.id);
    await cache.writeOperation(
      data: AlbumsPageData(
        albums: [...current.albums, newRef],
      ),
    );
  },
);
```

### 2. Updating or removing items from a nested entity list

```dart
await RemoveGifFromAlbumMutation(client).executeWithCacheUpdate(
  albumId: albumId,
  gifId: gifId,
  update: (cache, data) async {
    if (data.removeGifFromAlbum != null) return;

    final current = await AlbumWidgetRef.fromId(albumId).readFrom(cache);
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

### 3. Deleting an entity directly

When a backend emits a deletion event (e.g. via GraphQL subscription or Relay global ID), or after a deletion mutation, remove the normalized record directly from the cache using `delete`:

```dart
// Delete by entity ID:
await client.delete(albumId);

// Inside mutation update callbacks via CacheProxy:
await DeleteAlbumMutation(client).executeWithCacheUpdate(
  id: albumId,
  update: (cache, data) async {
    await cache.delete(albumId);
  },
);

// Or via generated fragment shortcuts:
await AlbumWidgetData.deleteFrom(cache, albumId);
// Or on an observed ref:
await albumRef.deleteFrom(cache);
```

Deleting an entity:
- Removes the normalized record from the cache.
- Unlinks references to it across other cached records and lists (automatically removing it from lists and setting single references to `null`).
- Notifies matching observers (such as queries watching affected lists) immediately without refetching from the network.
- Returns `true` if an entity with the given id was present and deleted, or `false` if it was not found in the cache.

!!! note "Permanent deletion & optimistic updates"
    `delete` performs an immediate, permanent deletion across the cache and does not take rollback snapshots. It should be used after a mutation succeeds (e.g. inside `executeWithCacheUpdate`) or in response to real-time events, rather than inside `executeOptimistic`. If an earlier optimistic mutation on the same field subsequently rolls back, the runtime detects missing references and automatically refetches fresh data from the network.

## Paginated lists (Relay connections)

A field is cached under all of its arguments, so `sites(first: 50)` and
`sites(first: 50, after: "x")` are unrelated entries and every page of a list
is its own query. Mark the field `@connection` and Shalom keeps one list for
it instead:

```graphql
query Sites($filter: SiteFilter, $first: Int!, $after: String) {
  sites(filter: $filter, first: $first, after: $after) @connection {
    totalCount
    pageInfo { hasNextPage endCursor }
    edges { cursor node { id name } }
  }
}
```

The list is identified by the field and its arguments other than `first`,
`after`, `last` and `before`. Each filter has its own list, and the page size
is not part of the identity. The directive is removed from the request sent
to the server. Fields without it are cached exactly as before.

One observed query delivers every loaded page and grows as pages load:

```dart
@Query(r'''
($filter: SiteFilter, $first: Int!, $after: String) {
  sites(filter: $filter, first: $first, after: $after) @connection {
    pageInfo { hasNextPage endCursor }
    edges { node { id name } }
  }
}
''')
class SitesList extends $SitesList {
  const SitesList({super.key, required super.variables, super.autoRefetch});

  @override
  Widget buildData(BuildContext context, SitesListData data, ConnectionPaging paging) {
    final edges = data.sites.edges;
    final footer = paging.hasNextPage || paging.nextPageError != null;
    return ListView.builder(
      itemCount: edges.length + (footer ? 1 : 0),
      itemBuilder: (context, index) {
        if (index < edges.length) return Text(edges[index].node.name);
        if (paging.nextPageError != null) {
          return TextButton(onPressed: paging.loadNextPage, child: const Text('Retry'));
        }
        // Built when the end of the list scrolls into view.
        WidgetsBinding.instance.addPostFrameCallback((_) => paging.loadNextPage());
        return const Center(child: CircularProgressIndicator());
      },
    );
  }
  // buildLoading and buildError as for any query widget.
}
```

A `@connection` widget mixes in `ShalomConnectionBuilders<SitesListData>`
where other widgets mix in `ShalomDataBuilders`: the same builders, with the
paging as a further argument of `buildData`, `buildState` and
`buildDefaultState`.

`SitesListVariables` has no `after`: Shalom sets the cursor. `paging` holds
`hasNextPage`, `isLoadingNextPage`, `nextPageError` and `loadNextPage`. A
failed next page sets `nextPageError` and leaves the loaded rows in `data`;
`buildError` is only for the query itself. `loadNextPage` does nothing while a
page is loading or when there is none, so a footer can call it freely.

Without the widget, call
`SitesListObservable(variables: ...).fetchNextPage(client)` or
`client.fetchNextPage(name: ..., jsonVariables: ...)`. The future completes
with `GraphQLData(true)` once the page is merged, `GraphQLData(false)` when
there was nothing to request (the list is not loaded, or has no next page),
and with the `GraphQLError` or `LinkExceptionResponse` otherwise. Concurrent
calls share one request when their variables differ at most in the page size
and in order.

### When a refresh fails

`buildState(context, state, paging)` receives the same `ShalomDataState` as
any [query widget](quickstart.md#keeping-data-when-a-request-fails). Without
an override a failure replaces the rows with `buildError`. `data` holds every
loaded page, so an override can keep them on screen:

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

| State | `data` in `state` | `paging` |
|---|---|---|
| First load | none | no next page |
| Loaded | every loaded page | as the server reported |
| First page or poll failed, with rows | every loaded page | as before the failure; `loadNextPage` still works |
| Failed, no rows | none | no next page |
| Variables changed, loading | rows of the previous variables, inside `ShalomLoadingWithPrevious` | no next page; `loadNextPage` does nothing |
| Next page failed | every loaded page, state unchanged | `nextPageError` set |

A mixin that overrides `buildState` for connection widgets and ordinary ones
declares the paging as optional, which is a valid override of both:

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

A generic mixin `on ShalomDataBuilders<TData>` does not apply to a connection
widget; write it `on ShalomConnectionBuilders<TData>` for those.

With `autoRefetch`, polling goes on after a failed attempt. The next
successful poll requests the first page only and delivers every loaded page
again.

### What a refetch does

A refetch (`autoRefetch` or a retry) requests **the first page only**, however
many pages are loaded. Its response is merged like this:

- If the page ends on a row that is already loaded, and contains every loaded
  row above that one, it replaces those rows and everything below stays. New
  rows appear at the top; the loaded pages survive.
- Otherwise the page becomes the whole list, and later pages have to be
  loaded again. This happens when the page ends on a new row (a full page or
  more of new rows arrived, so there may be a gap below it), when a loaded row
  above its end is missing from it (removed on the server, or moved further
  down), or when it reports `hasNextPage: false`.

The second rule is deliberately conservative. A missing row cannot be told
apart from a moved one, and keeping the rows below a page that does not line
up with them would hide rows the server still lists.

What this leaves stale:

- Rows on later pages are not requested again. A row removed from a later
  page on the server stays in the list, and a changed order among later pages
  is not seen, until the list is reset or the row is removed from the cache.
- Field changes of rows on later pages arrive only through other operations
  that return the same entity, not through the list's own polling.
- `totalCount` and other fields of the connection come from the page merged
  last, first or next (only `startCursor` and `hasPreviousPage` stay from the
  top of the list), so `totalCount` can disagree with the number of rows after
  a removal that the list has not seen.
- A row removed on the server from the first page resets the list to one page
  at the next refetch. Remove it from the cache first (see below) and the
  loaded pages stay.

A next page is appended only if its cursor is still the end of the list; one
that arrives after the list was reset is dropped. A row is never listed twice:
a row of a next page that is already loaded keeps its place and takes the new
fields of its edge.

Invalidating a `@connection` query (`invalidateOperations`, `evictOperation`)
drops the whole list of the matching filter and refetches its first page with
one request, so later pages have to be loaded again. `first` and `after` in the given variables are ignored. Prefer
the edits below when you know what changed.

### Adding and removing rows without a refetch

```dart
// After a create mutation, inside executeWithCacheUpdate:
await SitesListData.insertEdgeInto(
  cache,
  variables: SitesListVariables(first: 50, filter: filter),
  edge: SitesList_sites_edges(
    node: SitesList_sites_edges_node(id: site.id, name: site.name),
  ),
);
// Out of this list only. The entity stays in the cache:
await SitesListData.removeNodeFrom(cache, variables: variables, id: siteId);
// Out of every list, together with the entity:
await cache.delete(siteId);
```

A new edge goes to the start of the list, or to its end with `atEnd: true`.
If the node is already listed, its edge is updated where it is. Both calls
complete with `false`, writing nothing, when the list is not loaded.
`removeNodeFrom` also does so when the node is not listed.

Without generated code, `insertJsonConnectionEdgeAsync` and
`removeConnectionNodeAsync` take JSON, on the client and on `CacheProxy`.
The forms without `Async` return the result directly, and throw on a client
created with `useWorkerIsolate`, like `upsertJsonListItem`. Everything else
on this page works the same with a
[worker isolate](installation.md#worker-isolate).

`delete` removes the row's edge from every `@connection` list. In a paginated
list without the directive it leaves the edge in place with a null `node`. If
`node` is non-null in the schema, that query cannot be read from the cache
until it is refetched.

An inserted edge does not move the cursor that the next page continues from.
The next refetch decides where a row inserted at the start really is: if the
first page has it at the same place the loaded pages stay, and if the server
lists it somewhere else the list restarts from that page. `atEnd` means the end
of what is loaded now: the row stays where it is, and pages loaded later are
appended below it.

### Requirements

`@connection` is accepted on one root field of a query, with forward
pagination. Registration fails with a message otherwise:

- `after` is bound to a nullable operation variable without a default, used
  nowhere else in the operation. `last` and `before` are not supported.
- The field selects `edges { node { ... } }` and
  `pageInfo { hasNextPage endCursor }` directly, without aliases or fragments
  at those levels. Fragments inside `node` are fine.
- `node` is an object type with a non-null `id`. The connection, edge and
  `pageInfo` types have no `id`.
- Not inside fragments, mutations, subscriptions or nested fields.
- No root field is named `insertEdgeInto` or `removeNodeFrom`: the generated
  data class has static methods of those names. Use another alias.

A one-shot `Request...` operation generated from a `.graphql` file keeps its
`after` variable, and its request is sent without the directive. A schema
that declares its own `@connection` directive keeps it: Shalom then sends the
directive as written and does not paginate.

## Invalidating operations

When patching the cache by hand isn't practical (e.g. server-side sorting or
computed fields), invalidate the affected operations instead. For paginated
lists, see [Paginated lists](#paginated-lists-relay-connections).
Invalidation evicts the operation's root cache entry and signals its matching
active subscriptions to refetch fresh data from the network on their existing streams.

### After a mutation

Every generated mutation `execute` (as well as `executeWithCacheUpdate` and
`executeOptimistic`) accepts `invalidateOperations`. They only run once the
mutation succeeds:

```dart
await AddPostMutation(client).execute(
  input: AddPostInput(title: 'Hello'),
  invalidateOperations: [
    // Every active instance of GetPosts, regardless of variables:
    OperationRef(operationName: $GetPostsQuery.operation$Name()),
    // Only the instance matching these variables:
    OperationRef(
      operationName: $GetPostQuery.operation$Name(),
      variables: GetPostQueryVariables(id: '123').toShalomValue(),
    ),
  ],
);
```

## Optimistic updates

Use generated `executeOptimistic` when you want instant UI feedback before the network responds:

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

- Normalizes the predicted payload immediately and notifies any widget or fragment observing that entity record.
- Automatically rolls back if the network call throws or if `rollbackWhen` evaluates to `true`.
- Returns an `OptimisticMutationResponse` with `response` and an async `rollback()` method.

## Garbage collection

The runtime only keeps a root operation field (and entities reachable through
it) alive while some active subscription still references it.

!!! note "One-shot imperative reads"
    A one-shot imperative read (`client.request(...).first`) never registers as an active
    subscriber, so its data becomes eligible for eviction the moment any other
    cache activity triggers GC. For a one-off read that should stay live for as
    long as the UI cares about it, mount the generated `@Query` widget
    conditionally instead of using a one-shot imperative request.

## Debugging the cache

`package:shalom_flutter` includes a `ShalomDebugPanel` widget that renders the
live normalized cache next to your app, useful for verifying that entities
normalize and update the way you expect:

```dart
ShalomDebugPanel(client: ShalomScope.of(context))
```
