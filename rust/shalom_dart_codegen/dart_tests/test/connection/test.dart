import 'dart:async';

import 'package:shalom/shalom.dart';
import 'package:shalom/testing.dart';
import 'package:test/test.dart';

import '__graphql__/Archived.shalom.dart';
import '__graphql__/Sites.shalom.dart';
import '__graphql__/SitesOnce.shalom.dart';

/// Serves pages of the ids 1..[total], two per page.
class _PagedLink extends GraphQLLink {
  static const total = 5;
  final String field;
  final requests = <Request>[];
  bool fail = false;

  _PagedLink({this.field = 'sites'});

  @override
  Stream<GraphQLResponse<GraphQLLinkPayload>> request({
    required Request request,
    HeadersType? headers,
  }) {
    requests.add(request);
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
    final start = after == null ? 1 : int.parse(after.substring(1)) + 1;
    final ids = [for (var id = start; id < start + 2 && id <= total; id++) id];
    return Stream.value(
      GraphQLData(
        data: DartGraphQLLinkPayload(
          data: {
            field: {
              'totalCount': total,
              'pageInfo': {
                'hasNextPage': ids.isNotEmpty && ids.last < total,
                'endCursor': ids.isEmpty ? null : 'c${ids.last}',
              },
              'edges': [
                for (final id in ids)
                  {
                    'cursor': 'c$id',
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

const _schema = '''
type Query {
  sites(filter: String, first: Int!, after: String): SiteConnection!
  archived(first: Int, after: String): SiteConnection
}
type SiteConnection { totalCount: Int!, pageInfo: PageInfo!, edges: [SiteEdge!]! }
type SiteEdge { cursor: String!, node: Site! }
type PageInfo { hasNextPage: Boolean!, endCursor: String }
type Site { id: ID!, name: String! }
''';

void main() {
  setUpAll(
    () => ShalomRuntimeClient.initFlutterRustBridge(
      nativeLibPath: resolveNativeLibPath(),
    ),
  );

  ShalomRuntimeClient create(GraphQLLink link) {
    final client = ShalomRuntimeClient.create(
      schemaSdl: _schema,
      link: link,
      config: runtimeConfig(gcInterval: const Duration(hours: 1)),
    );
    addTearDown(client.dispose);
    client.registerOperation(
      document: r'''
      query Sites($filter: String, $first: Int!, $after: String) @observe {
        sites(filter: $filter, first: $first, after: $after) @connection {
          totalCount pageInfo { hasNextPage endCursor } edges { cursor node { id name } }
        }
      }''',
    );
    client.registerOperation(
      document: r'''
      query Archived($after: String) @observe {
        archived(first: 2, after: $after) @connection {
          totalCount pageInfo { hasNextPage endCursor } edges { cursor node { id name } }
        }
      }''',
    );
    return client;
  }

  test('the cursor is not a variable of an observed connection', () {
    // `after` is set by the runtime, so the generated variables omit it.
    const vars = SitesVariables(first: 2, filter: Some('a'));
    expect(vars.toJson(), {'filter': 'a', 'first': 2});
    expect(vars, const SitesVariables(first: 2, filter: Some('a')));
    // A query with no other variable needs none at all.
    expect(const ArchivedObservable().operation$Name(), 'Archived');
  });

  test('a one-shot request keeps its cursor and strips the directive', () {
    final meta = RequestSitesOnce(
      variables: SitesOnceVariables(first: 2, after: Some('c2')),
    ).getRequestMeta();
    expect(meta.request.query, isNot(contains('@connection')));
    expect(meta.request.variables, {'first': 2, 'after': 'c2'});
  });

  test('the observed list grows and takes edits without a request', () async {
    final link = _PagedLink();
    final client = create(link);
    const observable = SitesObservable(
      variables: SitesVariables(first: 2, filter: Some('a')),
    );
    final lists = <List<String>>[];
    final sub = observable.observe(client).listen((response) {
      final data = (response as GraphQLData<SitesData>).data;
      lists.add([for (final edge in data.sites.edges) edge.node.id]);
    });
    addTearDown(sub.cancel);
    await pumpEventQueue();
    expect(lists.last, ['1', '2']);

    Future<bool> next() async =>
        (await observable.fetchNextPage(client) as GraphQLData<bool>).data;
    expect(await next(), isTrue);
    expect(link.requests.last.variables, {
      'filter': 'a',
      'first': 2,
      'after': 'c2',
    });
    expect(await next(), isTrue);
    await pumpEventQueue();
    expect(lists.last, ['1', '2', '3', '4', '5']);
    // The last page reported the end of the list.
    expect(await next(), isFalse);
    expect(link.requests, hasLength(3));

    final cache = CacheProxy(client);
    expect(
      await SitesData.insertEdgeInto(
        cache,
        variables: observable.variables,
        edge: Sites_sites_edges(
          cursor: 'c0',
          node: Sites_sites_edges_node(id: '0', name: 'new'),
        ),
      ),
      isTrue,
    );
    expect(
      await SitesData.removeNodeFrom(
        cache,
        variables: observable.variables,
        id: '3',
      ),
      isTrue,
    );
    await pumpEventQueue();
    expect(lists.last, ['0', '1', '2', '4', '5']);
    expect(link.requests, hasLength(3));

    final read = await SitesData.readFrom(
      cache,
      variables: observable.variables,
    );
    expect(read!.sites.edges.first.node.name, 'new');
    // Another filter is another list.
    expect(
      await SitesData.removeNodeFrom(
        cache,
        variables: const SitesVariables(first: 2, filter: Some('b')),
        id: '1',
      ),
      isFalse,
    );
  });

  test('a failed next page is returned to the caller', () async {
    final link = _PagedLink(field: 'archived');
    final client = create(link);
    const observable = ArchivedObservable();
    final responses = <GraphQLResponse<ArchivedData>>[];
    final sub = observable.observe(client).listen(responses.add);
    addTearDown(sub.cancel);
    await pumpEventQueue();
    link.fail = true;
    expect(await observable.fetchNextPage(client), isA<GraphQLError<bool>>());
    await pumpEventQueue();
    final data = (responses.single as GraphQLData<ArchivedData>).data;
    expect(data.archived!.edges, hasLength(2));
    link.fail = false;
    expect(await observable.fetchNextPage(client), isA<GraphQLData<bool>>());
    await pumpEventQueue();
    expect(
      (responses.last as GraphQLData<ArchivedData>).data.archived!.edges,
      hasLength(4),
    );
  });
}
