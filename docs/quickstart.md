# Quickstart

This walkthrough is a hands-on tutorial for the GIF search Flutter example in
<a href="https://github.com/nrbnlulu/shalom/tree/main/examples/flutter/gif_search" target="_blank" rel="noopener noreferrer"><code>examples/flutter/gif_search</code></a>. The same approach works for any Flutter app
using Shalom's declarative annotation API.

## 1. Add your schema

Shalom still needs a GraphQL schema for validation and type generation. The
example keeps it at `examples/flutter/gif_search/lib/graphql/schema.graphql`:

```graphql
type Album {
  id: ID!
  name: String!
  tag: String!
  gifs: [Gif!]!
}

type Gif {
  id: ID!
  title: String!
  url: String!
}
```

## 2. Annotate widgets, fragments, and mutations

There are no separate `.graphql` operation files. You annotate the
Dart/Flutter classes that need data directly, and the codegen generates a
`$ClassName` base class alongside them:

```dart
import 'package:flutter/material.dart';
import 'package:shalom_annotations/shalom_annotations.dart';
import 'package:gif_search/__graphql__/AlbumsPage.widget.shalom.dart';
import 'package:gif_search/__graphql__/AlbumWidget.shalom.dart';

@Query(r"""
  {
    albums {
      ...AlbumWidget
    }
  }
""")
class AlbumsPage extends $AlbumsPage {
  const AlbumsPage({super.key});

  @override
  Widget buildData(BuildContext context, AlbumsPageData data) {
    return ListView.builder(
      itemCount: data.albums.length,
      itemBuilder: (context, i) => AlbumWidget(ref: data.albums[i]),
    );
  }
}

@Fragment(r"""
  on Album {
    id
    name
    tag
    gifs { id title url }
  }
""")
class AlbumWidget extends $AlbumWidget {
  const AlbumWidget({super.key, required super.ref});

  @override
  Widget buildData(BuildContext context, AlbumWidgetData album) =>
      ListTile(title: Text(album.name));
}
```

You can also annotate mutation classes to generate type-safe mutation executors:

```dart
import 'package:gif_search/__graphql__/CreateAlbumMutation.mutation.shalom.dart';

@Mutation(r"""
  ($name: String!) {
    createAlbum(name: $name) {
      id
      name
      tag
    }
  }
""")
class CreateAlbumMutation extends $CreateAlbumMutation {
  const CreateAlbumMutation(super.client);
}
```

Mutations are executed imperatively with generated executor classes:

```dart
final client = ShalomScope.of(context);
final response = await CreateAlbumMutation(client).execute(name: 'Favorites');
```

## 3. Run codegen

```bash
shalom generate --path examples/flutter/gif_search
```

Shalom emits Dart files under a `__graphql__` directory next to each
annotated file (for example `lib/__graphql__/AlbumsPage.widget.shalom.dart`
and `lib/__graphql__/AlbumWidget.shalom.dart`). It also emits a single
registration file next to your schema under `lib/graphql/__graphql__/shalom_init.shalom.dart`,
exporting `kSchemaSdl`, `registerShalomDefinitions(client)`, and the app-scoped `ShalomProvider`.

## 4. Create the client and register definitions

```dart
import 'package:flutter/material.dart';
import 'package:shalom/shalom.dart';
import 'package:gif_search/graphql/__graphql__/shalom_init.shalom.dart'
    show kSchemaSdl, registerShalomDefinitions, ShalomProvider;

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

`ShalomProvider` puts the client above your widget tree so generated
query/subscription/fragment widgets and `ShalomScope.of(context)` can find it.

## 5. Mount the generated widget

There is no manual `request`/`subscribe` call for reads. Just place the
annotated widget in the tree:

```dart
home: const AlbumsPage(),
```

`AlbumsPage` fetches on mount, normalizes the response into the cache, and
rebuilds whenever a watched cache entry changes — including changes written
by other operations or mutations.

## 6. Handle loading, error, and data states

For `@Query` and `@Subscription` widgets, `buildLoading`, `buildError`, and `buildData` are all abstract methods that must be implemented:

- **`buildLoading(BuildContext context)`**: Displayed while the query or subscription is in flight and no cached data is available.
- **`buildError(BuildContext context, Object error)`**: Displayed when a request fails. It replaces `buildData`, also when data was already shown. To keep the data on screen, see [Keeping data when a request fails](#keeping-data-when-a-request-fails).
- **`buildData(BuildContext context, T data)`**: Called whenever data is ready or updated from the normalized cache.

For `@Fragment` widgets, `buildLoading` (defaults to `SizedBox.shrink()`) and `buildError` (defaults to `ErrorWidget`) have default implementations, while `buildData` is required. You can override them as needed:

```dart
@override
Widget buildLoading(BuildContext context) =>
    const Center(child: CircularProgressIndicator());

@override
Widget buildError(BuildContext context, Object error) =>
    Center(child: Text('Error: $error'));
```
!!! note "Reusing loading and error states"
    In real applications, you can define a mixin (like `QueryWidgetMixin`) to avoid repeating `buildLoading` and `buildError` implementations across your screens:

    ```dart
    mixin QueryWidgetMixin {
      Widget buildLoading(BuildContext context) =>
          const Center(child: CircularProgressIndicator());

      Widget buildError(BuildContext context, Object error) =>
          Center(child: Text('Error: $error'));
    }

    class MyQueryScreen extends $MyQueryScreen with QueryWidgetMixin {
      @override
      Widget buildData(BuildContext context, MyQueryData data) => ...;
    }
    ```

### Keeping data when a request fails

Generated `@Query`, `@Subscription` and `@Fragment` widgets also have `buildState`, which decides which of the three builders runs. It has a default, so a widget that does not override it behaves as described above. Override it to keep the last data on screen when a refetch fails:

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

`buildState` receives one `ShalomDataState<Data>` from `package:shalom_flutter`. It is a sealed class: a `switch` over it without a `_` case is checked for missing cases, and `data` is non-nullable wherever a case has it.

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

`failure` is a `GraphQLFailure`, which is either a `GraphQLError` or a `LinkExceptionResponse`:

```dart
String message(GraphQLFailure failure) => switch (failure) {
  GraphQLError(:final errors) => '${errors.first['message']}',
  LinkExceptionResponse() => 'Could not reach the server',
};
```

Three rules follow from the table:

- `ShalomLoaded`, `ShalomFailed` and `ShalomFailedWithData` are passed only for the variables the widget observes now.
- Data of old variables is never combined with a failure of the new ones. When the new variables fail, the old data is dropped.
- An override that does not name `ShalomLoadingWithPrevious` and ends in `_ => super.buildState(context, state)`, like the one above, is called again with `previous`. It then builds old-variables rows the way it builds current ones. To show that new rows are loading, add a case:

```dart
ShalomLoadingWithPrevious(:final previous) => Column(
  children: [
    const LinearProgressIndicator(),
    Expanded(child: buildState(context, previous)),
  ],
),
```

Changing `executionPolicy`, `retryDelay` or `autoRefetch` restarts the request but keeps the variables, so nothing is wrapped in `ShalomLoadingWithPrevious`. A widget without variables never gets that case. For a `@Fragment` widget the ref plays the role of the variables, and the failure it can hold is the deletion of its entity.

An error that is not a response, such as data that cannot be decoded, is reported as a stream error. It never becomes a state, and the widget keeps what it showed.

!!! note "Overriding it once for many widgets"
    A generic mixin with an `on` clause can call `super`. Its type argument is inferred where it is applied:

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

    class AlbumsPage extends $AlbumsPage with QueryWidgetMixin, KeepsRows { ... }
    ```

    A mixin without a type parameter, like `QueryWidgetMixin` above, can override it too. It reaches the widget through `ShalomDataBuilders<Object?>` and calls `buildDefaultState` for the cases it does not handle:

    ```dart
    mixin QueryWidgetMixin {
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
    ```

    Use one of the two forms per widget. A widget that mixes in an untyped `buildState` and a typed one does not compile, because the typed one is not a valid override of the untyped one.

A `@connection` query widget passes its paging to `buildData` and `buildState` as a third argument. See [Paginated lists](normalized-cache.md#paginated-lists-relay-connections) for its `buildState` and for a mixin that covers both kinds of widget.

A fragment scope has the same state through a second constructor, `AlbumWidgetScope.state(ref: ..., builder: (context, state) => ...)`.

## 7. (Optional) Configure `shalom.yml`

A `shalom.yml` configuration file in your project root is optional, but lets you configure custom scalar mappings or override output directories:

```yml
custom_scalars: {}
```

See the [Custom Scalars](custom-scalars.md) guide for details on mapping custom GraphQL types to Dart classes.

## 8. Run the example app

The example app includes a local mock GraphQL server in `examples/flutter/gif_search/server`.

Start the mock server (in one terminal):

```bash
cd examples/flutter/gif_search/server
uv run python main.py
```

The server runs on `http://127.0.0.1:7000/graphql` and includes a GraphiQL playground.

Then, start the Flutter app (in another terminal):

```bash
cd examples/flutter/gif_search
flutter run
```

## 9. Next: Normalized Cache

Shalom normalizes response data into typed entity records (e.g. `Album:<id>`), so a change from one operation (a mutation, another query, or a subscription) immediately updates every widget that reads the same entity — with zero prop drilling or manual refetching.

Head over to the [Normalized Cache](normalized-cache.md) guide!
