part of 'runtime_test.dart';

const _connectionSchema = '''
type Query {
  sites(filter: String, first: Int!, after: String): SiteConnection!
  version: String
}
type SiteConnection { totalCount: Int!, pageInfo: PageInfo!, edges: [SiteEdge!]! }
type SiteEdge { cursor: String!, node: Site! }
type PageInfo { hasNextPage: Boolean!, endCursor: String }
type Site { id: ID!, name: String! }
''';

const _sitesQuery = r'''
query Sites($filter: String, $first: Int!, $after: String) {
  sites(filter: $filter, first: $first, after: $after) @connection {
    totalCount
    pageInfo { hasNextPage endCursor }
    edges { cursor node { id name } }
  }
}
''';

JsonObject _siteEdge(String id, [String? name]) => {
  'cursor': 'c$id',
  'node': {'id': id, 'name': name ?? 'site $id'},
};

GraphQLResponse<GraphQLLinkPayload> _sitesPage(
  List<String> ids, {
  required bool hasNext,
}) => _rawResponse(
  GraphQLData(
    data: {
      'sites': {
        'totalCount': 6,
        'pageInfo': {
          'hasNextPage': hasNext,
          'endCursor': ids.isEmpty ? null : 'c${ids.last}',
        },
        'edges': [for (final id in ids) _siteEdge(id)],
      },
    },
  ),
);

/// One observed `Sites` list driven through a [_ControlledLink].
class _Sites {
  final link = _ControlledLink();
  late final ShalomRuntimeClient client;
  final lists = <List<String>>[];
  final responses = <GraphQLResponse<_TestData>>[];
  static const vars = <String, dynamic>{'filter': 'a', 'first': 2};

  _Sites() {
    client = ShalomRuntimeClient.create(
      schemaSdl: _connectionSchema,
      link: link,
      config: runtimeConfig(gcInterval: const Duration(hours: 1)),
    );
    addTearDown(client.dispose);
    client.registerOperation(document: _sitesQuery);
  }

  void observe({Duration? autoRefetch}) {
    final sub = client
        .request<_TestData>(
          name: 'Sites',
          jsonVariables: vars,
          decoder: _tdJson,
          jsonDecoder: _TestData.new,
          autoRefetch: autoRefetch,
        )
        .listen((response) {
          responses.add(response);
          if (response case GraphQLData(:final data)) {
            lists.add([
              for (final edge in data['sites']['edges'] as List)
                edge['node']['id'] as String,
            ]);
          }
        });
    addTearDown(sub.cancel);
  }

  final _answered = <int>{};

  /// Answer request [call] and close it, as an HTTP link does.
  Future<void> respond(
    int call,
    GraphQLResponse<GraphQLLinkPayload> response,
  ) async {
    await link.waitForCalls(call + 1);
    _answered.add(call);
    link.streams[call].add(response);
    await link.streams[call].close();
    await pumpEventQueue();
  }

  /// Answer the oldest open request for the first page ([page] false) or
  /// for a next page. A polling timer makes their order arbitrary.
  Future<Request> respondTo({
    required bool page,
    required GraphQLResponse<GraphQLLinkPayload> response,
  }) async {
    final clock = Stopwatch()..start();
    while (true) {
      for (var call = 0; call < link.calls.length; call++) {
        if (!_answered.contains(call) &&
            link.calls[call].variables.containsKey('after') == page) {
          await respond(call, response);
          return link.calls[call];
        }
      }
      if (clock.elapsed > const Duration(seconds: 3)) {
        fail('No open ${page ? 'next' : 'first'} page request');
      }
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  Future<GraphQLResponse<bool>> nextPage() =>
      client.fetchNextPage(name: 'Sites', jsonVariables: vars);

  /// Observe and load 1 2 | 3 4, with more on the server.
  Future<void> twoPages() async {
    observe();
    await respond(0, _sitesPage(['1', '2'], hasNext: true));
    final loaded = nextPage();
    await respond(1, _sitesPage(['3', '4'], hasNext: true));
    expect(_loaded(await loaded), isTrue);
    expect(lists.last, ['1', '2', '3', '4']);
  }
}

bool _loaded(GraphQLResponse<bool> response) =>
    (response as GraphQLData<bool>).data;

void connectionCases() {
  test('one observed query grows as next pages are fetched', () async {
    final sites = _Sites();
    // Nothing is loaded yet, so there is no cursor to continue from.
    expect(_loaded(await sites.nextPage()), isFalse);
    expect(sites.link.calls, isEmpty);

    sites.observe();
    await sites.respond(0, _sitesPage(['1', '2'], hasNext: true));
    expect(sites.lists, [
      ['1', '2'],
    ]);
    expect(sites.link.calls[0].query, isNot(contains('@connection')));
    expect(sites.link.calls[0].variables, {'filter': 'a', 'first': 2});

    // Concurrent calls for the same list share one request.
    final first = sites.nextPage();
    final second = sites.nextPage();
    await sites.respond(1, _sitesPage(['3', '4'], hasNext: false));
    expect(_loaded(await first), isTrue);
    expect(_loaded(await second), isTrue);
    expect(sites.link.calls, hasLength(2));
    expect(sites.link.calls[1].variables, {
      'filter': 'a',
      'first': 2,
      'after': 'c2',
    });
    expect(sites.lists.last, ['1', '2', '3', '4']);
    expect(sites.lists, hasLength(2));

    // The server reported the end of the list.
    expect(_loaded(await sites.nextPage()), isFalse);
    expect(sites.link.calls, hasLength(2));
    final cached = await sites.client.readJsonOperation(
      name: 'Sites',
      variables: {'filter': 'a', 'first': 50},
    );
    expect(cached!['sites']['edges'], hasLength(4));
    expect(cached['sites']['pageInfo'], {
      'hasNextPage': false,
      'endCursor': 'c4',
    });
  });

  test('a failed next page keeps the loaded list and can be retried', () async {
    final sites = _Sites();
    sites.observe();
    await sites.respond(0, _sitesPage(['1', '2'], hasNext: true));

    final failed = sites.nextPage();
    await sites.respond(
      1,
      const GraphQLError(
        errors: [
          {'message': 'boom'},
        ],
      ),
    );
    expect(await failed, isA<GraphQLError<bool>>());
    final offline = sites.nextPage();
    await sites.respond(
      2,
      const LinkExceptionResponse([
        ShalomTransportException(message: 'offline', code: 'NETWORK'),
      ]),
    );
    expect(await offline, isA<LinkExceptionResponse<bool>>());
    // The observer saw neither failure and still has its list.
    expect(sites.responses, hasLength(1));
    expect(sites.lists.last, ['1', '2']);

    final retried = sites.nextPage();
    await sites.respond(3, _sitesPage(['3', '4'], hasNext: true));
    expect(_loaded(await retried), isTrue);
    expect(sites.link.calls[3].variables['after'], 'c2');
    expect(sites.lists.last, ['1', '2', '3', '4']);
  });

  test(
    'a refetch requests only the first page and keeps the loaded ones',
    () async {
      final sites = _Sites();
      sites.observe(autoRefetch: const Duration(milliseconds: 5));
      await sites.respondTo(
        page: false,
        response: _sitesPage(['1', '2'], hasNext: true),
      );
      final loaded = sites.nextPage();
      await sites.respondTo(
        page: true,
        response: _sitesPage(['3', '4'], hasNext: true),
      );
      expect(_loaded(await loaded), isTrue);
      expect(sites.lists.last, ['1', '2', '3', '4']);

      // An unchanged first page delivers nothing.
      await sites.respondTo(
        page: false,
        response: _sitesPage(['1', '2'], hasNext: true),
      );
      expect(sites.lists, hasLength(2));

      // A new row at the top arrives with the next poll.
      await sites.respondTo(
        page: false,
        response: _sitesPage(['0', '1'], hasNext: true),
      );
      expect(sites.lists.last, ['0', '1', '2', '3', '4']);
      // Three polls and one page: no loaded page was requested again.
      expect(
        sites.link.calls.where((call) => call.variables.containsKey('after')),
        hasLength(1),
      );

      // The end of the list is still the end of the second page.
      final more = sites.nextPage();
      final request = await sites.respondTo(
        page: true,
        response: _sitesPage(['5', '6'], hasNext: false),
      );
      expect(request.variables['after'], 'c4');
      expect(_loaded(await more), isTrue);
      expect(sites.lists.last, ['0', '1', '2', '3', '4', '5', '6']);
    },
  );

  test('invalidating refetches one request for every loaded page', () async {
    final sites = _Sites();
    await sites.twoPages();
    expect(
      await sites.client.evictOperation(
        name: 'Sites',
        // Neither the page size nor a cursor selects the list.
        variables: shalomJsonValue({'filter': 'a', 'first': 50, 'after': 'c2'}),
      ),
      isTrue,
    );
    await sites.respond(2, _sitesPage(['9', '1'], hasNext: true));
    expect(sites.link.calls, hasLength(3));
    expect(sites.link.calls[2].variables, {'filter': 'a', 'first': 2});
    // The evicted list starts again from its first page.
    expect(sites.lists.last, ['9', '1']);
  });

  test('a page for a replaced list is dropped', () async {
    final sites = _Sites();
    await sites.twoPages();
    final late = sites.nextPage();
    await sites.link.waitForCalls(3);
    await sites.client.writeJsonOperation(
      name: 'Sites',
      variables: {'filter': 'a', 'first': 2},
      data: {
        'sites': {
          'totalCount': 2,
          'pageInfo': {'hasNextPage': true, 'endCursor': 'c8'},
          'edges': [_siteEdge('7'), _siteEdge('8')],
        },
      },
    );
    await sites.respond(2, _sitesPage(['5', '6'], hasNext: false));
    await late;
    expect(sites.lists.last, ['7', '8']);
  });

  test('rows are inserted and removed without a request', () async {
    final sites = _Sites();
    final cache = CacheProxy(sites.client);
    expect(
      cache.insertJsonConnectionEdge(
        name: 'Sites',
        variables: _Sites.vars,
        edge: _siteEdge('7'),
      ),
      isFalse,
      reason: 'the list is not loaded',
    );
    await sites.twoPages();

    expect(
      cache.insertJsonConnectionEdge(
        name: 'Sites',
        variables: _Sites.vars,
        edge: _siteEdge('7'),
      ),
      isTrue,
    );
    await pumpEventQueue();
    expect(sites.lists.last, ['7', '1', '2', '3', '4']);
    sites.client.insertJsonConnectionEdge(
      name: 'Sites',
      variables: _Sites.vars,
      edge: _siteEdge('8'),
      atEnd: true,
    );
    // A listed node is updated where it is.
    sites.client.insertJsonConnectionEdge(
      name: 'Sites',
      variables: _Sites.vars,
      edge: _siteEdge('2', 'renamed'),
    );
    await pumpEventQueue();
    expect(sites.lists.last, ['7', '1', '2', '3', '4', '8']);
    final data = (sites.responses.last as GraphQLData<_TestData>).data;
    expect(data['sites']['edges'][2]['node']['name'], 'renamed');
    expect(
      () => sites.client.insertJsonConnectionEdge(
        name: 'Sites',
        variables: _Sites.vars,
        edge: {
          'cursor': 'c9',
          'node': {'id': '9'},
        },
      ),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          'edge.node.name is required',
        ),
      ),
    );

    // Out of this list only: the entity stays.
    expect(
      cache.removeConnectionNode(
        name: 'Sites',
        variables: _Sites.vars,
        id: '7',
      ),
      isTrue,
    );
    expect(
      cache.removeConnectionNode(
        name: 'Sites',
        variables: _Sites.vars,
        id: '7',
      ),
      isFalse,
    );
    expect(await sites.client.getCacheEntry('Site:7'), isNotNull);
    // Deleting the entity removes its edge instead of leaving a null node.
    expect(await sites.client.delete('3'), isTrue);
    await pumpEventQueue();
    expect(sites.lists.last, ['1', '2', '4', '8']);
    expect(sites.link.calls, hasLength(2));

    // The inserted tail did not move the cursor of the next page.
    final more = sites.nextPage();
    await sites.respond(2, _sitesPage(['8', '5'], hasNext: false));
    expect(_loaded(await more), isTrue);
    expect(sites.link.calls[2].variables['after'], 'c4');
    expect(sites.lists.last, ['1', '2', '4', '8', '5']);
  });

  test('the cursor of an observed connection belongs to Shalom', () async {
    final sites = _Sites();
    await expectLater(
      sites.client.request<_TestData>(
        name: 'Sites',
        jsonVariables: {'filter': 'a', 'first': 2, 'after': 'c2'},
        decoder: _tdJson,
      ),
      emitsError(isArgumentError),
    );
    // A null cursor is the first page.
    final first = sites.client
        .request<_TestData>(
          name: 'Sites',
          jsonVariables: {'filter': 'a', 'first': 2, 'after': null},
          decoder: _tdJson,
        )
        .first;
    await sites.respond(0, _sitesPage(['1'], hasNext: false));
    expect(sites.link.calls.single.variables, {'filter': 'a', 'first': 2});
    expect(_expectData(await first)['sites']['edges'], hasLength(1));

    sites.client.registerOperation(document: 'query Version { version }');
    await expectLater(
      sites.client.fetchNextPage(name: 'Version'),
      throwsArgumentError,
    );
  });
}
