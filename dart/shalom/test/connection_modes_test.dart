@TestOn('vm')
library;

import 'dart:async';

import 'package:shalom/shalom.dart';
import 'package:shalom/testing.dart';
import 'package:test/test.dart';

const _schema = '''
type Query { sites(filter: String, first: Int!, after: String): SiteConnection! }
type SiteConnection { pageInfo: PageInfo!, edges: [SiteEdge!]! }
type SiteEdge { node: Site! }
type PageInfo { hasNextPage: Boolean!, endCursor: String }
type Site { id: ID!, name: String! }
''';

const _query = r'''
query Sites($filter: String, $first: Int!, $after: String) {
  sites(filter: $filter, first: $first, after: $after) @connection {
    pageInfo { hasNextPage endCursor }
    edges { node { id name } }
  }
}
''';

/// Sent to the worker isolate, so the decoder is static and the data plain.
class _Sites implements StreamCompat {
  _Sites(this.ids);
  final List<String> ids;

  static _Sites decode(ShalomJsonValue value) =>
      fromJson(value.toJsonValue() as JsonObject);

  static _Sites fromJson(JsonObject data) => _Sites([
    for (final edge in (data['sites'] as Map)['edges'] as List)
      ((edge as Map)['node'] as Map)['id'] as String,
  ]);
}

/// Serves the ids 1..5, two per page. Stays on the calling isolate.
class _Link extends GraphQLLink {
  final requests = <JsonObject>[];
  bool fail = false;

  @override
  Stream<GraphQLResponse<GraphQLLinkPayload>> request({
    required Request request,
    HeadersType? headers,
  }) {
    requests.add(request.variables);
    if (fail) {
      return Stream.value(
        const GraphQLError(
          errors: [
            {'message': 'boom'},
          ],
        ),
      );
    }
    final after = request.variables['after'] as String?;
    final start = after == null ? 1 : int.parse(after) + 1;
    final ids = [for (var id = start; id < start + 2 && id <= 5; id++) id];
    return Stream.value(
      GraphQLData(
        data: DartGraphQLLinkPayload(
          data: {
            'sites': {
              'pageInfo': {
                'hasNextPage': ids.last < 5,
                'endCursor': '${ids.last}',
              },
              'edges': [
                for (final id in ids)
                  {
                    'node': {'id': '$id', 'name': 'site $id'},
                  },
              ],
            },
          },
        ),
      ),
    );
  }
}

Future<void> _until(bool Function() done) async {
  final deadline = Stopwatch()..start();
  while (!done()) {
    if (deadline.elapsed > const Duration(seconds: 10)) fail('Timed out');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  setUpAll(
    () => ShalomRuntimeClient.initFlutterRustBridge(
      nativeLibPath: resolveNativeLibPath(),
    ),
  );

  for (final worker in [false, true]) {
    group(worker ? 'worker isolate client' : 'default client', () {
      late ShalomRuntimeClient client;
      late _Link link;
      const vars = <String, dynamic>{'filter': 'a', 'first': 2};

      setUp(() {
        link = _Link();
        client = ShalomRuntimeClient.create(
          schemaSdl: _schema,
          link: link,
          useWorkerIsolate: worker,
        );
        addTearDown(client.dispose);
        client.registerOperation(document: _query);
      });

      test(
        'a connection grows, takes edits and reports a failed page',
        () async {
          final lists = <List<String>>[];
          final sub = client
              .request<_Sites>(
                name: 'Sites',
                jsonVariables: vars,
                decoder: _Sites.decode,
                jsonDecoder: _Sites.fromJson,
              )
              .listen((response) {
                if (response case GraphQLData(:final data)) lists.add(data.ids);
              });
          addTearDown(sub.cancel);
          await _until(() => lists.isNotEmpty);
          expect(lists.last, ['1', '2']);

          final loaded = await client.fetchNextPage(
            name: 'Sites',
            jsonVariables: vars,
          );
          expect((loaded as GraphQLData<bool>).data, isTrue);
          await _until(() => lists.last.length == 4);
          expect(lists.last, ['1', '2', '3', '4']);
          expect(link.requests.last, {'filter': 'a', 'first': 2, 'after': '2'});

          link.fail = true;
          expect(
            await client.fetchNextPage(name: 'Sites', jsonVariables: vars),
            isA<GraphQLError<bool>>(),
          );
          link.fail = false;

          final cache = CacheProxy(client);
          expect(
            await cache.insertJsonConnectionEdgeAsync(
              name: 'Sites',
              variables: vars,
              edge: {
                'node': {'id': '0', 'name': 'new'},
              },
            ),
            isTrue,
          );
          expect(
            await cache.removeConnectionNodeAsync(
              name: 'Sites',
              variables: vars,
              id: '3',
            ),
            isTrue,
          );
          expect(
            await client.removeConnectionNodeAsync(
              name: 'Sites',
              variables: vars,
              id: '3',
            ),
            isFalse,
          );
          await _until(() => lists.last.length == 4 && lists.last.first == '0');
          expect(lists.last, ['0', '1', '2', '4']);
          expect(link.requests, hasLength(3));

          await expectLater(
            client.fetchNextPage(name: 'Missing'),
            throwsA(anything),
          );
        },
      );

      test('connection calls fail after dispose like other calls', () async {
        await client.dispose();
        final disposed = throwsA(isA<ShalomClientDisposedError>());
        await expectLater(
          client.fetchNextPage(name: 'Sites', jsonVariables: vars),
          disposed,
        );
        await expectLater(
          client.insertJsonConnectionEdgeAsync(
            name: 'Sites',
            variables: vars,
            edge: {
              'node': {'id': '0', 'name': 'new'},
            },
          ),
          disposed,
        );
        await expectLater(
          client.removeConnectionNodeAsync(
            name: 'Sites',
            variables: vars,
            id: '1',
          ),
          disposed,
        );
      });

      if (worker) {
        test('synchronous edits say what to use', () {
          expect(
            () => client.insertJsonConnectionEdge(
              name: 'Sites',
              variables: vars,
              edge: {
                'node': {'id': '0', 'name': 'new'},
              },
            ),
            throwsUnsupportedError,
          );
          expect(
            () => client.removeConnectionNode(
              name: 'Sites',
              variables: vars,
              id: '1',
            ),
            throwsUnsupportedError,
          );
        });
      }
    });
  }
}
