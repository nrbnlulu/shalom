part of 'runtime_test.dart';

// Each request gets an independently driven response stream, so tests can
// distinguish the network origin from observers sharing its cache projection.
class _ControlledLink extends GraphQLLink {
  final calls = <Request>[];
  final streams = <StreamController<GraphQLResponse<GraphQLLinkPayload>>>[];
  @override
  Stream<GraphQLResponse<GraphQLLinkPayload>> request({
    required Request request,
    HeadersType? headers,
  }) {
    calls.add(request);
    final controller = StreamController<GraphQLResponse<GraphQLLinkPayload>>();
    streams.add(controller);
    return controller.stream;
  }

  Future<void> waitForCalls(int count) async {
    final clock = Stopwatch()..start();
    while (calls.length < count) {
      if (clock.elapsed > const Duration(seconds: 3)) {
        fail('Expected $count requests, got ${calls.length}');
      }
      await Future<void>.delayed(Duration.zero);
    }
  }
}

class _StartChat implements MutationInterface {
  @override
  String operation$Name() => 'StartChat';
  @override
  JsonObject toJson() => {
    'startChat': {'id': 'general', 'messages': []},
  };
  @override
  ShalomJsonValue toShalomValue() => shalomJsonValue(toJson());
}

void opaqueObserverCases() {
  ShalomRuntimeClient create(GraphQLLink link, {String schema = _schemaSdl}) {
    final c = ShalomRuntimeClient.create(
      schemaSdl: schema,
      link: link,
      config: runtimeConfig(gcInterval: const Duration(hours: 1)),
    );
    addTearDown(c.dispose);
    return c;
  }

  test(
    'uncached requests deliver data without writing shared entities',
    () async {
      final link = _ControlledLink();
      final client = create(
        link,
        schema: '''
      type Query { item: Item! }
      type Subscription { updates: Item! }
      type Item { id: ID!, title: String! }
      ''',
      );
      client.registerOperation(
        document: 'query ItemQuery { item { id title } }',
      );
      client.registerOperation(
        document: 'subscription Updates { updates { id title } }',
      );
      final current = {
        'item': {'id': '1', 'title': 'Current'},
      };
      await client.writeJsonOperation(name: 'ItemQuery', data: current);

      final responses = StreamIterator(
        client.requestUncached(name: 'Updates', decoder: (data) => data),
      );
      addTearDown(responses.cancel);
      final first = responses.moveNext();
      await link.waitForCalls(1);
      final stale = {
        'updates': {'id': '1', 'title': 'Stale'},
      };
      link.streams.single.add(
        GraphQLData(data: DartGraphQLLinkPayload(data: stale)),
      );
      expect(await first, isTrue);
      expect(
        responses.current,
        isA<GraphQLData<JsonObject>>().having((e) => e.data, 'data', stale),
      );
      expect(await client.readJsonOperation(name: 'ItemQuery'), current);
      expect(await client.readJsonOperation(name: 'Updates'), isNull);
      final next = responses.moveNext();
      await link.streams.single.close();
      expect(await next, isFalse);
    },
  );

  test(
    'rollback restores the journal when a committed delta loses its target',
    () async {
      final client = create(
        _NeverLink(),
        schema: '''
      type Query { chatRoom: ChatRoom }
      type Mutation { startChat: ChatRoom }
      type ChatRoom { id: ID!, messages: [Message!] }
      type Message { id: ID!, text: String! }
    ''',
      );
      client.registerOperation(
        document: r'''
      mutation StartChat { startChat { id messages { id text } } }
    ''',
      );
      client.registerOperation(
        document: r'''
      query Messages { chatRoom { id messages { id text } } }
    ''',
      );
      await client.writeJsonOperation(
        name: 'Messages',
        data: {
          'chatRoom': {'id': 'general', 'messages': null},
        },
      );
      final mutation = _StartChat();
      final id = await client.writeOptimistic(
        name: mutation.operation$Name(),
        data: mutation,
      );
      final events = StreamIterator(
        client.request<_TestData>(
          name: 'Messages',
          executionPolicy: .cacheFirst,
          decoder: _tdJson,
          jsonDecoder: _TestData.new,
        ),
      );
      addTearDown(events.cancel);
      Future<List> nextList() async {
        expect(
          await events.moveNext().timeout(const Duration(seconds: 3)),
          isTrue,
        );
        return (events.current as GraphQLData<_TestData>)
                .data['chatRoom']['messages']
            as List;
      }

      final before = await nextList();
      final item = {'id': '1', 'text': 'Accepted'};
      expect(
        client.upsertJsonListItem(
          name: 'Messages',
          path: ['chatRoom', 'messages'],
          parentId: 'general',
          item: item,
        ),
        isTrue,
      );
      item['text'] = 'Changed by caller';
      expect(await nextList(), [
        {'id': '1', 'text': 'Accepted'},
      ]);
      expect(before, isEmpty);
      expect(() => before.clear(), throwsUnsupportedError);
      // Both attempts must fail: the first must restore the cache *and* retain
      // the journal, including the bridge-owned copy of the accepted payload.
      for (var attempt = 0; attempt < 2; attempt++) {
        await expectLater(client.rollbackOptimistic(id), throwsStateError);
        expect(
          (await client.readJsonOperation(
            name: 'Messages',
          ))!['chatRoom']['messages'],
          [
            {'id': '1', 'text': 'Accepted'},
          ],
        );
      }
    },
  );

  test('watched lists reuse unchanged entities between snapshots', () async {
    final client = create(
      _NeverLink(),
      schema: '''
      type Query { rows: [Row!]! }
      type Row { id: ID!, text: String!, unit: Unit! }
      type Unit { id: ID!, name: String! }
      ''',
    );
    if (!client.usesOpaqueCache) return;
    client.registerOperation(
      document: 'query Rows { rows { id text unit { id name } } }',
    );
    JsonObject row(int id, String text) => {
      'id': '$id',
      'text': text,
      'unit': {'id': '${id % 2}', 'name': 'unit ${id % 2}'},
    };
    await client.writeJsonOperation(
      name: 'Rows',
      data: {
        'rows': [for (var id = 0; id < 6; id++) row(id, 'first')],
      },
    );
    final events = StreamIterator(
      client.request<_TestData>(
        name: 'Rows',
        executionPolicy: .cacheFirst,
        decoder: _tdJson,
        jsonDecoder: _TestData.new,
      ),
    );
    addTearDown(events.cancel);
    Future<List> nextRows() async {
      expect(
        await events.moveNext().timeout(const Duration(seconds: 3)),
        isTrue,
      );
      return (events.current as GraphQLData<_TestData>).data['rows'] as List;
    }

    bool upsert(JsonObject item) =>
        client.upsertJsonListItem(name: 'Rows', path: ['rows'], item: item);

    await nextRows();
    // Items are kept from the second read of a watch onwards.
    expect(upsert(row(0, 'second')), isTrue);
    final second = await nextRows();
    expect(upsert(row(1, 'second')), isTrue);
    final third = await nextRows();
    expect(third[1], row(1, 'second'));
    for (final index in [0, 2, 3, 4, 5]) {
      expect(identical(third[index], second[index]), isTrue);
    }
    expect(() => (third[2] as Map)['text'] = 'x', throwsUnsupportedError);
    expect(() => (third[2]['unit'] as Map).clear(), throwsUnsupportedError);

    // An entity shared by several items rebuilds each of them.
    expect(
      upsert({
        ...row(3, 'first'),
        'unit': {'id': '1', 'name': 'renamed'},
      }),
      isTrue,
    );
    final fourth = await nextRows();
    expect(
      [for (final item in fourth) item['unit']['name']],
      ['unit 0', 'renamed', 'unit 0', 'renamed', 'unit 0', 'renamed'],
    );
    for (final index in [0, 2, 4]) {
      expect(identical(fourth[index], third[index]), isTrue);
    }

    await events.cancel();
  });

  test('large staged writes keep unchanged entities reusable', () async {
    final client = create(
      _NeverLink(),
      schema: '''
      type Query { rows: [Row!]! }
      type Row { id: ID!, text: String! }
      ''',
    );
    if (!client.usesOpaqueCache) return;
    client.registerOperation(document: 'query Rows { rows { id text } }');
    Future<void> write(String first) => client.writeJsonOperation(
      name: 'Rows',
      data: {
        'rows': [
          for (var id = 0; id < 600; id++)
            {'id': '$id', 'text': id == 0 ? first : 'same'},
        ],
      },
    );
    await write('a');
    final events = StreamIterator(
      client.request<_TestData>(
        name: 'Rows',
        executionPolicy: .cacheFirst,
        decoder: _tdJson,
        jsonDecoder: _TestData.new,
      ),
    );
    addTearDown(events.cancel);
    Future<List> nextRows() async {
      expect(
        await events.moveNext().timeout(const Duration(seconds: 3)),
        isTrue,
      );
      return (events.current as GraphQLData<_TestData>).data['rows'] as List;
    }

    await nextRows();
    await write('b');
    final second = await nextRows();
    await write('c');
    final third = await nextRows();
    expect(third[0], {'id': '0', 'text': 'c'});
    for (var index = 1; index < 600; index++) {
      expect(identical(third[index], second[index]), isTrue);
    }

    await events.cancel();
  });

  test('an item too deep to freeze does not fail an incomplete read', () async {
    // Each level is a list and an object, so these nest twice as deep.
    const depth = 70;
    final client = create(
      _NeverLink(),
      schema: '''
      type Query { rows: [Row!]! }
      type Row { id: ID!, node: Node, unit: Unit! }
      type Node { child: [Node!] }
      type Unit { id: ID! }
      ''',
    );
    if (!client.usesOpaqueCache) return;
    client.registerOperation(
      document:
          'query Rows { rows { id unit { id } node ${'{ child ' * depth}'
          '{ __typename }${' }' * depth} } }',
    );
    JsonObject row(String id, Object? node) => {
      'id': id,
      'unit': {'id': 'u$id'},
      'node': node,
    };
    await client.writeJsonOperation(
      name: 'Rows',
      data: {
        'rows': [row('1', null), row('2', null)],
      },
    );
    final errors = <Object>[];
    final events = client
        .request<_TestData>(
          name: 'Rows',
          executionPolicy: .cacheFirst,
          decoder: _tdJson,
          jsonDecoder: _TestData.new,
        )
        .listen((_) {}, onError: errors.add);
    addTearDown(events.cancel);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    // The result is now incomplete, so it is never published.
    await client.delete('u2');
    Object? node = {'__typename': 'Node', 'child': <Object>[]};
    for (var level = 0; level < depth; level++) {
      node = {
        '__typename': 'Node',
        'child': [node],
      };
    }
    expect(
      client.upsertJsonListItem(
        name: 'Rows',
        path: ['rows'],
        item: row('1', node),
      ),
      isTrue,
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(errors, isEmpty);
    await events.cancel();
    // Native writes reject input this deep before anything can be read.
  }, testOn: 'browser');

  test('back-to-back one-shot reads leave event turns for input', () async {
    final client = create(_NeverLink());
    client.registerOperation(document: 'query Q { version }');
    await client.writeJsonOperation(name: 'Q', data: {'version': 'v1'});
    var serviced = false;
    Timer.run(() => serviced = true);
    var reads = 0;
    do {
      final result = await client.readOperation(name: 'Q', decoder: _tdJson);
      expect(result!['version'], 'v1');
      reads++;
    } while (!serviced && reads < 10000);
    expect(
      serviced,
      isTrue,
      reason: 'A chain of completed read Futures must allow event-loop input',
    );
  });

  test('a commit invalidates a one-shot projection even without a watch notification', () async {
    final client = create(_NeverLink());
    client.registerOperation(document: 'query TypeName { __typename }');
    await client.writeJsonOperation(
      name: 'TypeName',
      data: {'__typename': 'Query'},
    );
    final events = StreamIterator(
      client.request<_TestData>(
        name: 'TypeName',
        executionPolicy: .cacheFirst,
        decoder: _tdJson,
      ),
    );
    addTearDown(events.cancel);
    expect(await events.moveNext(), isTrue);
    // __typename alone is not a notification dependency.
    await client.writeJsonOperation(name: 'TypeName', data: {});
    expect(await client.readJsonOperation(name: 'TypeName'), isNull);
  });

  test(
    'one-shot copies of validated projections cannot mutate the shared result',
    () async {
      final client = create(_NeverLink());
      client.registerOperation(document: 'query Q {users {id name}}');
      await client.writeJsonOperation(
        name: 'Q',
        data: {
          'users': [
            {'id': '1', 'name': 'old'},
          ],
        },
      );
      final events = StreamIterator(
        client.request<_TestData>(
          name: 'Q',
          executionPolicy: .cacheFirst,
          decoder: _tdJson,
        ),
      );
      addTearDown(events.cancel);
      expect(await events.moveNext(), isTrue);
      final before = client.readOperation<_TestData>(
        name: 'Q',
        decoder: _tdJson,
        jsonDecoder: _TestData.new,
      );
      await client.writeJsonOperation(
        name: 'Q',
        data: {
          'users': [
            {'id': '1', 'name': 'new'},
          ],
        },
      );
      expect((await before)!['users'][0]['name'], 'old');
      final now = (await client.readJsonOperation(name: 'Q'))!;
      now['users'][0]['name'] = 'changed by caller';
      expect(
        (await client.readJsonOperation(name: 'Q'))!['users'][0]['name'],
        'new',
      );
    },
  );

  test(
    'partial metadata is delivered once, only to the network origin',
    () async {
      final link = _ControlledLink();
      final c = create(link);
      c.registerOperation(document: 'query Q { version }');
      final events = [
        <GraphQLResponse<_TestData>>[],
        <GraphQLResponse<_TestData>>[],
      ];
      for (var i = 0; i < 2; i++) {
        final sub = c
            .request<_TestData>(name: 'Q', decoder: _tdJson)
            .listen(events[i].add);
        addTearDown(sub.cancel);
        await link.waitForCalls(i + 1);
      }
      link.streams[0].add(
        _rawResponse(
          GraphQLData(
            data: {'version': 'v1'},
            errors: [
              {'message': 'partial'},
            ],
            extensions: {'trace': 'A'},
          ),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      final first = events[0].single as GraphQLData<_TestData>;
      expect(first.data['version'], 'v1');
      expect(first.errors!.single['message'], 'partial');
      expect(first.extensions, {'trace': 'A'});
      expect((events[1].single as GraphQLData<_TestData>).errors, isNull);
      link.streams[1].add(
        _rawResponse(
          GraphQLData(data: {'version': 'v1'}, extensions: {'trace': 'B'}),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(events[0], hasLength(1));
      expect(events[1], hasLength(2));
      expect((events[1].last as GraphQLData<_TestData>).extensions, {
        'trace': 'B',
      });
      link.streams[0].add(
        _rawResponse(
          GraphQLData(
            data: {'version': null},
            errors: [
              {'message': 'missing'},
            ],
          ),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(
        (events[0].last as GraphQLData<_TestData>).errors!.single['message'],
        'missing',
      );
      expect(events[1], hasLength(2));
    },
  );
  test(
    'typename-only network success completes without a changed dependency',
    () async {
      final c = create(
        _MockLink([
          GraphQLData(data: {'__typename': 'Query'}),
        ]),
      );
      c.registerOperation(document: 'query TypeName { __typename }');
      final event = await c
          .request<_TestData>(name: 'TypeName', decoder: _tdJson)
          .first
          .timeout(const Duration(seconds: 3));
      expect(_expectData(event)['__typename'], 'Query');
    },
  );
  test('one-shot reads validate completeness with a live observer', () async {
    final c = create(_NeverLink());
    c.registerOperation(document: 'query Q { version }');
    await c.writeJsonOperation(name: 'Q', data: {'version': 'v1'});
    final events = StreamIterator(
      c.request<_TestData>(
        name: 'Q',
        executionPolicy: .cacheFirst,
        decoder: _tdJson,
      ),
    );
    addTearDown(events.cancel);
    expect(await events.moveNext(), isTrue);
    expect(_expectData(events.current)['version'], 'v1');
    expect(await c.readJsonOperation(name: 'Q'), {'version': 'v1'});
    await c.writeJsonOperation(name: 'Q', data: {});
    expect(await c.readJsonOperation(name: 'Q'), isNull);
    expect(
      await c.readOperation<_TestData>(
        name: 'Q',
        decoder: _tdJson,
        jsonDecoder: _TestData.new,
      ),
      isNull,
    );
  });
  test(
    'cache-first replay agrees with a fresh read after an omitted field',
    () async {
      final c = create(_NeverLink());
      c.registerOperation(document: 'query Q { version }');
      await c.writeJsonOperation(name: 'Q', data: {'version': 'v1'});
      Stream<GraphQLResponse<_TestData>> watch() => c.request<_TestData>(
        name: 'Q',
        executionPolicy: .cacheFirst,
        decoder: _tdJson,
      );
      final first = StreamIterator(watch());
      addTearDown(first.cancel);
      expect(await first.moveNext(), isTrue);
      await c.writeJsonOperation(name: 'Q', data: {});
      final lateEvents = <_TestData>[];
      final sub = watch().listen((e) => lateEvents.add(_expectData(e)));
      addTearDown(sub.cancel);
      await Future<void>.delayed(Duration.zero);
      expect(lateEvents, isEmpty);
      await c.writeJsonOperation(name: 'Q', data: {'version': 'v2'});
      await Future<void>.delayed(Duration.zero);
      expect(lateEvents.single['version'], 'v2');
      expect(_expectData(await watch().first)['version'], 'v2');
    },
  );

  for (final failure in ['graphql', 'normalization']) {
    test(
      'unchanged typename recovers after $failure error on explicit refetch',
      () async {
        final link = _ControlledLink();
        final c = create(link);
        c.registerOperation(document: 'query Q { __typename }');
        final updates = StreamIterator(
          c.request<_TestData>(name: 'Q', decoder: _tdJson),
        );
        addTearDown(updates.cancel);
        var pending = updates.moveNext();
        await link.waitForCalls(1);
        final ok = _rawResponse(GraphQLData(data: {'__typename': 'Query'}));
        link.streams.single.add(ok);
        expect(await pending, isTrue);
        link.streams.single.add(
          failure == 'graphql'
              ? const GraphQLError(
                  errors: [
                    {'message': 'failed'},
                  ],
                )
              : GraphQLData(
                  data: DartGraphQLLinkPayload(data: {'__typename': Object()}),
                ),
        );
        expect(await updates.moveNext(), isTrue);
        expect(
          updates.current,
          failure == 'graphql'
              ? isA<GraphQLError>()
              : isA<LinkExceptionResponse>(),
        );
        expect(link.calls, hasLength(1));
        await c.evictOperation(name: 'Q');
        await link.waitForCalls(2);
        link.streams.last.add(ok);
        expect(
          await updates.moveNext().timeout(const Duration(seconds: 3)),
          isTrue,
        );
        expect(_expectData(updates.current)['__typename'], 'Query');
      },
    );
  }

  for (final list in [true, false]) {
    test(
      'path fragment ends on ${list ? 'backing list eviction' : 'nullable anchor replacement'}',
      () async {
        final c = create(
          _NeverLink(),
          schema: 'type Query { nodes: [Node!], node: Node, version: String } interface Node { id: ID! } type User implements Node { id:ID!, name:String! }',
        );
        final key = list ? 'nodes' : 'node';
        final anchor = list ? 'ROOT_QUERY.nodes[0]' : 'ROOT_QUERY.node';
        c.registerFragment(
          document: 'fragment Names on User @observe { id name }',
        );
        c.registerOperation(
          document: 'query Q { $key { __typename id ... on User { name } } }',
        );
        c.registerOperation(document: 'query Version {version}');
        final user = {'__typename': 'User', 'id': '1', 'name': 'Alice'};
        await c.writeJsonOperation(
          name: 'Q',
          data: {
            key: list ? [user] : user,
          },
        );
        final stream = StreamIterator(
          c.subscribeToFragment<_TestData>(
            ref: ObservedRefInput(observableId: 'Names', anchor: anchor),
            decoder: _tdJson,
          ),
        );
        addTearDown(stream.cancel);
        expect(
          await stream.moveNext().timeout(const Duration(seconds: 3)),
          isTrue,
        );
        expect(_expectData(stream.current)['name'], 'Alice');
        await c.writeJsonOperation(name: 'Version', data: {'version': 'x'});
        if (list) {
          await c.evictOperation(name: 'Q');
        } else {
          await c.writeJsonOperation(name: 'Q', data: {key: null});
        }
        expect(
          await stream.moveNext().timeout(const Duration(seconds: 3)),
          isTrue,
        );
        expect(
          (stream.current as GraphQLError).extensions?['code'],
          'ENTITY_DELETED',
        );
        expect(await stream.moveNext(), isFalse);
      },
    );
  }

  test(
    'embedded fragment follows a replacement with unchanged entity fields',
    () async {
      final client = create(
        _NeverLink(),
        schema: '''
        type Query { nodes: [Node!]! }
        interface Node { id: ID! }
        type User implements Node { id: ID!, child: Child! }
        type Child { name: String! }
      ''',
      );
      client.registerFragment(
        document: 'fragment ChildName on Child @observe { name }',
      );
      client.registerOperation(
        document: 'query Nodes { nodes { __typename id ... on User { child { name } } } }',
      );
      JsonObject user(String id) => {
        '__typename': 'User',
        'id': id,
        'child': {'name': id},
      };
      final a = user('A'), b = user('B');
      await client.writeJsonOperation(
        name: 'Nodes',
        data: {
          'nodes': [a, b],
        },
      );
      final events = StreamIterator(
        client.subscribeToFragment<_TestData>(
          ref: ObservedRefInput(
            observableId: 'ChildName',
            anchor: 'ROOT_QUERY.nodes[0].child',
          ),
          decoder: _tdJson,
        ),
      );
      addTearDown(events.cancel);
      expect(
        await events.moveNext().timeout(const Duration(seconds: 3)),
        isTrue,
      );
      expect(_expectData(events.current)['name'], 'A');
      await client.writeJsonOperation(
        name: 'Nodes',
        data: {
          'nodes': [b, a],
        },
      );
      expect(
        await events.moveNext().timeout(const Duration(seconds: 3)),
        isTrue,
      );
      expect(_expectData(events.current)['name'], 'B');
    },
  );

  test('direct optimistic writes can be released without rollback', () async {
    final c = ShalomRuntimeClient.create(
      schemaSdl: 'type Query {person: Person} type Mutation {edit: Person} type Person {id:ID!,name:String!}',
      link: _NeverLink(),
      config: runtimeConfig(gcInterval: const Duration(hours: 1)),
    );
    addTearDown(c.dispose);
    c.registerOperation(document: 'query Q {person {id name}}');
    c.registerOperation(document: 'mutation ChangeName {edit {id name}}');
    await c.writeJsonOperation(
      name: 'Q',
      data: {
        'person': {'id': '1', 'name': 'initial'},
      },
    );
    final id = await c.writeOptimistic(
      name: 'ChangeName',
      data: const _ChangeName('kept'),
    );
    c.releaseOptimistic(id);
    c.releaseOptimistic(id);
    await c.rollbackOptimistic(id);
    expect((await c.readJsonOperation(name: 'Q'))!['person']['name'], 'kept');
    final rollback = await c.writeOptimistic(
      name: 'ChangeName',
      data: const _ChangeName('temporary'),
    );
    await c.rollbackOptimistic(rollback);
    expect((await c.readJsonOperation(name: 'Q'))!['person']['name'], 'kept');
  });
  test('eviction invalidates an observed-ref retry from a superseded fetch', () async {
    final link = _ControlledLink();
    final c = create(link);
    c.registerFragment(document: 'fragment Names on User @observe { id name }');
    c.registerOperation(document: 'query Q { users { id name } }');
    c.registerOperation(document: 'query Seed { user(id:"seed") { id name } }');
    c.registerOperation(document: 'query Version {version}');
    await c.writeJsonOperation(
      name: 'Seed',
      data: {
        'user': {'id': 'seed', 'name': 'seed'},
      },
    );
    final sub = c
        .request<_TestData>(name: 'Q', decoder: _tdJson)
        .listen((_) {});
    addTearDown(sub.cancel);
    await link.waitForCalls(1);
    link.streams.single.add(
      GraphQLData(
        data: DartGraphQLLinkPayload(
          data: {
            'users': [
              for (var i = 0; i < 600; i++) {'id': '$i', 'name': 'old'},
              {
                '__shalom_observed_ref': {
                  'observable_id': 'Names',
                  'anchor': 'User:seed',
                },
              },
            ],
          },
        ),
      ),
    );
    // The first window runs on delivery; later windows are scheduled on timers.
    await Future<void>.microtask(() {});
    // This write drains the stage and encounters the marker. Invalidate the
    // fetch token before its asynchronous error handler can retry the write.
    final drain = c.writeJsonOperation(
      name: 'Version',
      data: {'version': 'tick'},
    );
    final evict = c.evictOperation(name: 'Q');
    await drain;
    await evict;
    await link.waitForCalls(2);
    await Future<void>.delayed(Duration.zero);
    expect(await c.readJsonOperation(name: 'Q'), isNull);
  });
  test('empty eviction refetches all variable sets and typed variables take precedence', () async {
    final link = _ControlledLink();
    final c = create(link);
    c.registerOperation(
      document: r'query Q($id:ID!) { user(id:$id){id name} }',
    );
    for (final id in ['1', '2']) {
      final sub = c
          .request<_TestData>(
            name: 'Q',
            variables: shalomJsonValue({'id': id}),
            jsonVariables: {'id': 'ignored'},
            decoder: _tdJson,
          )
          .listen((_) {});
      addTearDown(sub.cancel);
    }
    await link.waitForCalls(2);
    expect(link.calls.map((r) => r.variables['id']), ['1', '2']);
    await c.evictOperation(name: 'Q', variables: shalomJsonValue({'id': '2'}));
    await link.waitForCalls(3);
    expect(link.calls.last.variables['id'], '2');
    await c.evictOperation(name: 'Q', variables: shalomJsonValue({}));
    await link.waitForCalls(5);
    expect(
      link.calls.skip(3).map((r) => r.variables['id']),
      unorderedEquals(['1', '2']),
    );
  });
  test(
    'malformed mutation response is terminal even with retry enabled',
    () async {
      final link = _ControlledLink();
      final c = create(
        link,
        schema: 'type Query { version:String } type Mutation { edit(id:ID!): String }',
      );
      c.registerOperation(document: r'mutation M($id:ID!) { edit(id:$id) }');
      final pending = c.mutate<_ChangeName>(
        name: 'M',
        variables: shalomJsonValue({'id': '1'}),
        jsonVariables: {'id': '2'},
        decoder: (_) => const _ChangeName('ok'),
        retryDelay: const RetryDelay.after(Duration.zero),
      );
      await link.waitForCalls(1);
      expect(link.calls.single.variables, {'id': '1'});
      link.streams.single.add(
        const GraphQLData(data: RawGraphQLLinkPayload(json: '{broken')),
      );
      final error = await pending.timeout(
        const Duration(seconds: 3),
      ) as LinkExceptionResponse;
      expect(
        (error.errors.single as ShalomTransportException).code,
        'RESPONSE_DECODE_ERROR',
      );
      expect(link.calls, hasLength(1));
    },
  );
  test('fragment deletion is terminal after a previously complete watch becomes incomplete', () async {
    final c = create(_NeverLink());
    c.registerFragment(document: 'fragment Names on User @observe { id name }');
    c.registerOperation(document: 'query Q { users { id name } }');
    await c.writeJsonOperation(
      name: 'Q',
      data: {
        'users': [
          {'id': '1', 'name': 'Alice'},
        ],
      },
    );
    final events = StreamIterator(
      c.subscribeToFragment<_TestData>(
        ref: ObservedRefInput(observableId: 'Names', anchor: 'User:1'),
        decoder: _tdJson,
      ),
    );
    addTearDown(events.cancel);
    expect(await events.moveNext(), isTrue);
    expect(_expectData(events.current)['name'], 'Alice');
    await c.writeJsonOperation(
      name: 'Q',
      data: {
        'users': [
          {'id': '1', 'name': null},
        ],
      },
    );
    expect(await c.delete('1'), isTrue);
    expect(await events.moveNext().timeout(const Duration(seconds: 3)), isTrue);
    expect(
      (events.current as GraphQLError).extensions?['code'],
      'ENTITY_DELETED',
    );
    expect(await events.moveNext(), isFalse);
  });
  test('a second lazy rebind cannot displace the active replacement', () async {
    final c = create(_NeverLink());
    c.registerFragment(document: 'fragment Names on User @observe { id name }');
    c.registerOperation(document: 'query Q { users { id name } }');
    await c.writeJsonOperation(
      name: 'Q',
      data: {
        'users': [
          for (final n in ['1', '2', '3']) {'id': n, 'name': n},
        ],
      },
    );
    ObservedRefInput ref(String id) =>
        ObservedRefInput(observableId: 'Names', anchor: 'User:$id');
    final original = StreamIterator(
      c.subscribeToFragment<_TestData>(ref: ref('1'), decoder: _tdJson),
    );
    addTearDown(original.cancel);
    expect(await original.moveNext(), isTrue);
    final id = (await c.getAllObservers()).single.id;
    Stream<GraphQLResponse<_TestData>> rebind(String key) =>
        c.rebindFragmentSubscription(
          subscriptionId: id,
          newRef: ref(key),
          decoder: _tdJson,
        );
    final first = StreamIterator(rebind('2'));
    final stale = rebind('3');
    addTearDown(first.cancel);
    expect(await first.moveNext(), isTrue);
    expect(_expectData(first.current)['name'], '2');
    await expectLater(stale.first, throwsStateError);
    expect((await c.getAllObservers()).single.anchor, 'User:2');
  });
}
