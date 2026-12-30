@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:shalom/shalom.dart';
import 'package:shalom/src/rust/api/runtime.dart' show GraphQlResponseInput;
import 'package:shalom/testing.dart';
import 'package:test/test.dart';

const _schema = '''
scalar Upload
type Query { user: User! item(id: ID!): User! users: [User!]! }
type Mutation { rename(name: String!): User! attach(file: Upload!): User! }
type User { id: ID!, name: String! }
''';

/// Sent to the worker isolate, so decoders are static and the data is plain.
class _Data
    implements
        StreamCompat,
        OperationInterface,
        MutationInterface,
        FragmentInterface {
  _Data(this.data, {this.operation = 'GetUser'});
  final JsonObject data;
  final String operation;

  static _Data decode(ShalomJsonValue value) =>
      _Data(value.toJsonValue() as JsonObject);

  static _Data failToDecode(JsonObject data) =>
      throw const FormatException('cannot decode');

  String get name =>
      ((data['user'] ?? data['item'] ?? data['rename'] ?? data) as Map)['name']!
          as String;

  List<String> get names => [
    for (final user in data['users'] as List) (user as Map)['name'] as String,
  ];

  @override
  String operation$Name() => operation;
  @override
  String fragment$Name() => 'UserFields';
  @override
  String entity$Type() => 'User';
  @override
  String entity$Id() => data['id'] as String;
  @override
  JsonObject toJson() => data;
  @override
  ShalomJsonValue toShalomValue() => shalomJsonValue(data);
}

class _Link extends GraphQLLink {
  final requests = <String>[];
  String name = 'Ada';
  Object? failure;
  GraphQLResponse<GraphQLLinkPayload>? response;
  bool silent = false;
  final pending = <StreamController<GraphQLResponse<GraphQLLinkPayload>>>[];
  Future<void> Function()? cleanup;
  int cancelled = 0;

  @override
  Stream<GraphQLResponse<GraphQLLinkPayload>> request({
    required Request request,
    HeadersType? headers,
  }) {
    requests.add(request.opName);
    if (silent) {
      final controller = StreamController<GraphQLResponse<GraphQLLinkPayload>>(
        onCancel: () {
          cancelled++;
          return cleanup?.call();
        },
      );
      pending.add(controller);
      return controller.stream;
    }
    if (failure case final failure?) return Stream.error(failure);
    if (response case final response?) return Stream.value(response);
    final data = switch (request.opName) {
      // Resolving the upload only works where it was registered.
      'Attach' => {
        'rename': {
          'id': '1',
          'name': ShalomMultipartRequest.fromRequest(request)
              .files
              .values
              .single
              .filename,
        },
      },
      'GetUsers' => {
        'users': [
          {'id': '1', 'name': name},
        ],
      },
      'GetUser' => {
        'user': {'id': '1', 'name': name},
      },
      'GetItem' => {
        'item': {'id': request.variables['id'], 'name': name},
      },
      _ => {
        'rename': {'id': '1', 'name': request.variables['name']},
      },
    };
    return Stream.value(
      GraphQLData(
        data: RawGraphQLLinkPayload(json: jsonEncode({'data': data})),
      ),
    );
  }
}

class _PortError implements Exception {
  _PortError(this.port);
  final ReceivePort port;
  @override
  String toString() => 'socket closed';
}

class _Watcher {
  _Watcher(Stream<GraphQLResponse<_Data>> stream) {
    subscription = stream.listen(
      events.add,
      onError: events.add,
      onDone: () => done = true,
    );
  }
  final events = <Object>[];
  bool done = false;
  late final StreamSubscription<Object> subscription;

  GraphQLData<_Data>? get last =>
      events.whereType<GraphQLData<_Data>>().lastOrNull;

  Future<void> named(String name) => _until(() => last?.data.name == name);
}

Future<void> _until(bool Function() done) async {
  final deadline = Stopwatch()..start();
  while (!done()) {
    if (deadline.elapsed > const Duration(seconds: 10)) fail('Timed out');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

_Data _user(String name) => _Data({
  'user': {'id': '1', 'name': name},
});

void main() => defineClientModeTests(resolveNativeLibPath());

void defineClientModeTests(String? libraryPath) {
  setUpAll(() async {
    await ShalomRuntimeClient.initFlutterRustBridge(nativeLibPath: libraryPath);
  });
  group('default client', () => _clientTests(worker: false));
  group('worker isolate client', () {
    _clientTests(worker: true);
    _workerTests();
  });
}

(ShalomRuntimeClient, _Link) _create({required bool worker}) {
  final link = _Link();
  final client = ShalomRuntimeClient.create(
    schemaSdl: _schema,
    link: link,
    useWorkerIsolate: worker,
  );
  addTearDown(client.dispose);
  client.registerFragment(
    document: 'fragment UserFields on User @observe { id name }',
  );
  for (final document in [
    'query GetUser { user { id name } }',
    'query GetUsers { users { id name } }',
    r'query GetItem($id: ID!) { item(id: $id) { id name } }',
    r'mutation Rename($name: String!) { rename(name: $name) { id name } }',
  ]) {
    client.registerOperation(document: document);
  }
  return (client, link);
}

Stream<GraphQLResponse<_Data>> _watchUser(ShalomRuntimeClient client) =>
    client.request<_Data>(
      name: 'GetUser',
      decoder: _Data.decode,
      jsonDecoder: _Data.new,
    );

void _clientTests({required bool worker}) {
  late ShalomRuntimeClient client;
  late _Link link;

  setUp(() => (client, link) = _create(worker: worker));

  test('delivers network data and later writes to every watcher', () async {
    final watchers = [
      _Watcher(_watchUser(client)),
      _Watcher(_watchUser(client)),
    ];
    for (final watcher in watchers) {
      await watcher.named('Ada');
    }
    await client.writeOperation(data: _user('Grace'));
    for (final watcher in watchers) {
      await watcher.named('Grace');
    }
    expect(
      (await client.readOperation(
        name: 'GetUser',
        decoder: _Data.decode,
      ))!.name,
      'Grace',
    );
  });

  test('keeps operations with different variables apart', () async {
    Stream<GraphQLResponse<_Data>> item(String id) => client.request<_Data>(
      name: 'GetItem',
      variables: shalomJsonValue({'id': id}),
      decoder: _Data.decode,
      jsonDecoder: _Data.new,
    );
    final first = _Watcher(item('a'));
    await first.named('Ada');
    link.name = 'Grace';
    final second = _Watcher(item('b'));
    await second.named('Grace');
    expect(first.last!.data.name, 'Ada');
    expect((second.last!.data.data['item'] as Map)['id'], 'b');
  });

  test(
    'a fragment uses the variables of the operation that spreads it',
    () async {
      final client = ShalomRuntimeClient.create(
        schemaSdl:
            'type Query { users: [User!]! } '
            'type User { id: ID!, label(lang: String): String }',
        link: _Link(),
        useWorkerIsolate: worker,
      );
      addTearDown(client.dispose);
      client.registerOperation(
        document:
            r'query Labels($lang: String = "en") { users { id ...Label } } '
            r'fragment Label on User { label(lang: $lang) }',
      );
      JsonObject users(String label) => {
        'users': [
          {'id': '1', 'label': label},
        ],
      };
      Future<JsonObject?> read([JsonObject? variables]) =>
          client.readJsonOperation(name: 'Labels', variables: variables);

      await client.writeJsonOperation(
        name: 'Labels',
        variables: {'lang': 'fr'},
        data: users('Bonjour'),
      );
      // Without the variable the declared default selects the entry.
      await client.writeJsonOperation(name: 'Labels', data: users('Hello'));

      expect(await read({'lang': 'fr'}), users('Bonjour'));
      expect(await read({'lang': 'en'}), users('Hello'));
      expect(await read(), users('Hello'));
      expect(await read({'lang': 'de'}), isNull);
    },
  );

  test(
    'a fragment variable the operation does not declare is rejected',
    () {
      expect(
        () => client.registerOperation(
          document:
              r'query Undeclared { users { id ...Named } } '
              r'fragment Named on User { name(lang: $lang) }',
        ),
        throwsA(
          predicate(
            (error) =>
                '$error'.contains('operation `Undeclared`') &&
                '$error'.contains('fragment `Named`') &&
                '$error'.contains(r'`$lang`'),
          ),
        ),
      );
    },
    skip: worker ? 'a worker reports registration errors asynchronously' : null,
  );

  test('cancelled watchers stop receiving', () async {
    final kept = _Watcher(_watchUser(client));
    final cancelled = _Watcher(_watchUser(client));
    await kept.named('Ada');
    await cancelled.named('Ada');
    await cancelled.subscription.cancel();
    final count = cancelled.events.length;
    await client.writeOperation(data: _user('Grace'));
    await kept.named('Grace');
    expect(cancelled.events, hasLength(count));
    expect(await client.getAllObservers(), hasLength(1));
  });

  test('mutations and optimistic writes update watchers', () async {
    final watcher = _Watcher(_watchUser(client));
    await watcher.named('Ada');
    final write = await client.writeOptimistic(
      name: 'Rename',
      data: _Data({
        'rename': {'id': '1', 'name': 'Maybe'},
      }, operation: 'Rename'),
    );
    await watcher.named('Maybe');
    await client.rollbackOptimistic(write);
    await watcher.named('Ada');
    final response = await client.mutate<_Data>(
      name: 'Rename',
      variables: shalomJsonValue({'name': 'Lin'}),
      decoder: _Data.decode,
      jsonDecoder: _Data.new,
    );
    expect((response as GraphQLData<_Data>).data.name, 'Lin');
    await watcher.named('Lin');
  });

  test('delivers a transport exception with its type and code', () async {
    link.failure = const ShalomTransportException(
      message: 'offline',
      code: 'OFFLINE',
    );
    final watcher = _Watcher(_watchUser(client));
    await _until(() => watcher.events.isNotEmpty);
    final response = watcher.events.single as LinkExceptionResponse<_Data>;
    final error = response.errors.single as ShalomTransportException;
    expect(error.code, 'OFFLINE');
  });

  test('autoRefetch keeps polling after a failed request', () async {
    final watcher = _Watcher(
      client.request<_Data>(
        name: 'GetUser',
        decoder: _Data.decode,
        jsonDecoder: _Data.new,
        retryDelay: const RetryDelay.disabled(),
        autoRefetch: const Duration(milliseconds: 20),
      ),
    );
    await watcher.named('Ada');
    link.response = const GraphQLError(
      errors: [
        {'message': 'denied'},
      ],
    );
    await _until(() => watcher.events.last is GraphQLError<_Data>);
    link.response = const LinkExceptionResponse([
      ShalomTransportException(message: 'offline', code: 'OFFLINE'),
    ]);
    await _until(() => watcher.events.last is LinkExceptionResponse<_Data>);
    // The server answers again with the data it sent before the failures.
    link.response = null;
    await _until(() => watcher.events.last is GraphQLData<_Data>);
    expect(watcher.last!.data.name, 'Ada');

    link.response = const GraphQLError(
      errors: [
        {'message': 'denied'},
      ],
    );
    await _until(() => watcher.events.last is GraphQLError<_Data>);
    await watcher.subscription.cancel();
    // Answered after the cancellation was handled, also by the worker.
    expect(await client.getAllObservers(), isEmpty);
    final sent = link.requests.length;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(link.requests, hasLength(sent));
  });

  test('keeps the message of an error that cannot cross isolates', () async {
    final port = ReceivePort();
    addTearDown(port.close);
    link.response = LinkExceptionResponse([_PortError(port)]);
    final watcher = _Watcher(_watchUser(client));
    await _until(() => watcher.events.isNotEmpty);
    final response = watcher.events.single as LinkExceptionResponse<_Data>;
    expect('${response.errors.single}', contains('socket closed'));
  });

  test('sends a file upload from the calling isolate', () async {
    client.registerOperation(
      document: r'mutation Attach($file: Upload!) { rename: attach(file: $file) { id name } }',
    );
    final upload = ShalomUpload(filename: 'a.txt', bytes: [1, 2, 3]);
    addTearDown(upload.dispose);
    final response = await client.mutate<_Data>(
      name: 'Attach',
      jsonVariables: {'file': upload.toJson()},
      decoder: _Data.decode,
      jsonDecoder: _Data.new,
    );
    expect((response as GraphQLData<_Data>).data.name, 'a.txt');
  });

  test('accepts a parsed payload from a custom link', () async {
    link.response = GraphQLData(
      data: ParsedGraphQLLinkPayload(
        response: GraphQlResponseInput.data(
          data: shalomJsonValue({
            'user': {'id': '1', 'name': 'Parsed'},
          }),
        ),
      ),
    );
    await _Watcher(_watchUser(client)).named('Parsed');
  });

  test('delivers a decoder failure as the same type of error', () async {
    final watcher = _Watcher(
      client.request<_Data>(
        name: 'GetUser',
        decoder: _Data.decode,
        jsonDecoder: _Data.failToDecode,
      ),
    );
    await _until(() => watcher.events.isNotEmpty);
    expect(watcher.events.single, isA<FormatException>());
  });

  test('upserts a list item', () async {
    final watcher = _Watcher(
      client.request<_Data>(
        name: 'GetUsers',
        decoder: _Data.decode,
        jsonDecoder: _Data.new,
      ),
    );
    await _until(() => watcher.last?.data.names.length == 1);
    expect(
      await client.upsertJsonListItemAsync(
        name: 'GetUsers',
        path: ['users'],
        item: {'id': '2', 'name': 'Lin'},
      ),
      isTrue,
    );
    await _until(() => watcher.last!.data.names.length == 2);
    expect(watcher.last!.data.names, ['Ada', 'Lin']);
  });

  test('delivers fragment updates, also after a rebind', () async {
    final watcher = _Watcher(_watchUser(client));
    await watcher.named('Ada');
    await client.writeFragment(data: _Data({'id': '2', 'name': 'Bo'}));
    ObservedRefInput ref(String id) =>
        ObservedRefInput(observableId: 'UserFields', anchor: 'User:$id');
    final first = _Watcher(
      client.subscribeToFragment<_Data>(
        ref: ref('1'),
        decoder: _Data.decode,
        jsonDecoder: _Data.new,
      ),
    );
    await first.named('Ada');
    await client.writeFragment(data: _Data({'id': '1', 'name': 'Grace'}));
    await first.named('Grace');
    final observer = (await client.getAllObservers()).singleWhere(
      (info) => info.anchor == 'User:1',
    );
    final second = _Watcher(
      client.rebindFragmentSubscription<_Data>(
        subscriptionId: observer.id,
        newRef: ref('2'),
        decoder: _Data.decode,
      ),
    );
    await second.named('Bo');
    await _until(() => first.done);
  });

  test('reports cache handle counts', () async {
    await _Watcher(_watchUser(client)).named('Ada');
    expect((await client.getOpaqueCacheStats())['liveHandles'], greaterThan(0));
  });

  // In worker mode these calls are made while the worker is still starting.
  test('reads typed writes when the call is made', () async {
    final data = {
      'user': {'id': '1', 'name': 'Sent'},
    };
    final written = client.writeOperation(data: _Data(data));
    data['user']!['name'] = 'Changed by caller';
    await written;
    expect(
      (await client.readOperation(
        name: 'GetUser',
        decoder: _Data.decode,
      ))!.name,
      'Sent',
    );
  });

  test('reads a write too deep to freeze when the call is made', () async {
    Object? deep = 'leaf';
    for (var level = 0; level < 140; level++) {
      deep = [deep];
    }
    final user = <String, dynamic>{'id': '1', 'name': 'Sent'};
    final written = client.writeJsonOperation(
      name: 'GetUser',
      data: {'user': user, 'unselected': deep},
    );
    user['name'] = 'Changed by caller';
    await written;
    expect(
      (await client.readOperation(
        name: 'GetUser',
        decoder: _Data.decode,
      ))!.name,
      'Sent',
    );
  });

  test('dispose during a large write fails it', () async {
    await client.getCacheKeys();
    final failure = expectLater(
      client.writeJsonOperation(
        name: 'GetUsers',
        data: {
          'users': [
            for (var id = 0; id < 20000; id++) {'id': '$id', 'name': 'n'},
          ],
        },
      ),
      throwsStateError,
    );
    await client.dispose();
    await failure;
  });

  test('reads typed variables when the call is made', () async {
    final id = <String, ShalomJsonValue>{'id': shalomJsonValue('a')};
    final watcher = _Watcher(
      client.request<_Data>(
        name: 'GetItem',
        variables: shalomJsonObject(id),
        decoder: _Data.decode,
        jsonDecoder: _Data.new,
      ),
    );
    id['id'] = shalomJsonValue('b');
    await watcher.named('Ada');
    expect((watcher.last!.data.data['item'] as Map)['id'], 'a');
  });

  test('a second lazy rebind cannot displace the active replacement', () async {
    for (final id in ['1', '2', '3']) {
      await client.writeFragment(data: _Data({'id': id, 'name': 'user $id'}));
    }
    ObservedRefInput ref(String id) =>
        ObservedRefInput(observableId: 'UserFields', anchor: 'User:$id');
    final original = _Watcher(
      client.subscribeToFragment<_Data>(
        ref: ref('1'),
        decoder: _Data.decode,
        jsonDecoder: _Data.new,
      ),
    );
    await original.named('user 1');
    final observer = (await client.getAllObservers()).single.id;
    Stream<GraphQLResponse<_Data>> rebind(String id) =>
        client.rebindFragmentSubscription<_Data>(
          subscriptionId: observer,
          newRef: ref(id),
          decoder: _Data.decode,
        );
    final first = rebind('2');
    final stale = rebind('3');
    await _Watcher(first).named('user 2');
    await expectLater(stale.first, throwsStateError);
    expect((await client.getAllObservers()).single.anchor, 'User:2');
  });

  test('calls made before dispose still complete', () async {
    final keys = client.getCacheKeys();
    await client.dispose();
    await expectLater(keys, completes);
  });

  test('dispose fails a mutation that is waiting for the link', () async {
    link.silent = true;
    final failure = expectLater(
      client.mutate<_Data>(
        name: 'Rename',
        variables: shalomJsonValue({'name': 'Lin'}),
        decoder: _Data.decode,
        jsonDecoder: _Data.new,
      ),
      throwsStateError,
    );
    await _until(() => link.requests.isNotEmpty);
    await client.dispose();
    await failure;
  });

  test('dispose closes watchers and later calls fail', () async {
    final watcher = _Watcher(_watchUser(client));
    await watcher.named('Ada');
    await client.dispose();
    await _until(() => watcher.done);
    await expectLater(client.getCacheKeys(), throwsStateError);
    expect(
      () => client.registerOperation(document: 'query Q { users { id } }'),
      throwsStateError,
    );
    await client.dispose();
  });
}

void _workerTests() {
  Future<GraphQLResponse<_Data>> rename(
    ShalomRuntimeClient client, {
    _Data Function(JsonObject) decode = _Data.new,
  }) => client.mutate<_Data>(
    name: 'Rename',
    variables: shalomJsonValue({'name': 'Lin'}),
    decoder: _Data.decode,
    jsonDecoder: decode,
  );

  final reply = GraphQLData(
    data: RawGraphQLLinkPayload(
      json: '{"data":{"rename":{"id":"1","name":"Lin"}}}',
    ),
  );
  final disposed = throwsA(isA<ShalomClientDisposedError>());
  final exited = throwsA(isA<ShalomWorkerExitedError>());

  test(
    'dispose interrupts first but ends ordinary listeners quietly',
    () async {
      final (client, link) = _create(worker: true);
      link.silent = true;
      final first = expectLater(_watchUser(client).first, disposed);
      final uncached = expectLater(
        client
            .requestUncached<_Data>(name: 'GetUser', decoder: _Data.new)
            .first,
        disposed,
      );
      final done = Completer<void>();
      _watchUser(client)
          .listen((_) => fail('unexpected value'), onDone: done.complete);
      await _until(() => link.requests.length >= 2);
      await client.dispose();
      await Future.wait([first, uncached, done.future]);
      await expectLater(_watchUser(client).first, disposed);
      await expectLater(client.getCacheKeys(), disposed);
      expect(link.cancelled, link.requests.length);
    },
  );

  test('immediate disposal interrupts a pending mutation', () async {
    final (client, link) = _create(worker: true);
    link.silent = true;
    final result = expectLater(rename(client), disposed);
    await _until(() => link.pending.isNotEmpty);
    await client.dispose();
    await result;
    expect(link.cancelled, 1);
  });

  test(
    'drain accepts queued mutations once and preserves decoder errors',
    () async {
      final (client, link) = _create(worker: true);
      link.silent = true;
      final result = rename(client);
      final failed = expectLater(
        rename(client, decode: _Data.failToDecode),
        throwsFormatException,
      );
      final closing = client.dispose(
        mutationDrainTimeout: const Duration(seconds: 5),
      );
      expect(client.dispose(), same(closing));
      await expectLater(rename(client), disposed);
      await _until(() => link.pending.length == 2);
      link.pending.last.add(reply);
      await failed;
      link.pending.first.add(reply);
      expect(((await result) as GraphQLData<_Data>).data.name, 'Lin');
      await closing;
      expect(link.requests, ['Rename', 'Rename']);
      expect(link.cancelled, 2);
    },
  );

  test(
    'drain timeout settles writes even with stuck transport cleanup',
    () async {
      final (client, link) = _create(worker: true);
      link.silent = true;
      link.cleanup = () => Completer<void>().future;
      final result = expectLater(
        rename(client),
        throwsA(
          isA<ShalomClientDisposedError>().having(
            (e) => e.drainTimedOut,
            'drainTimedOut',
            true,
          ),
        ),
      );
      await _until(() => link.pending.isNotEmpty);
      await client
          .dispose(mutationDrainTimeout: const Duration(milliseconds: 30))
          .timeout(const Duration(seconds: 3));
      await result;
      link.pending.single.add(reply);
      expect(link.requests, ['Rename']);
      expect(link.cancelled, 1);
    },
  );

  test(
    'unexpected exit during drain fails calls and watches distinctly',
    () async {
      final (client, link) = _create(worker: true);
      link.silent = true;
      final first = expectLater(_watchUser(client).first, exited);
      await _until(() => link.pending.isNotEmpty);
      final result = expectLater(rename(client, decode: _exitWorker), exited);
      await _until(() => link.pending.length == 2);
      final closing = client.dispose(
        mutationDrainTimeout: const Duration(minutes: 1),
      );
      link.pending.last.add(reply);
      await Future.wait([first, result, closing])
          .timeout(const Duration(seconds: 5));
      await expectLater(client.getCacheKeys(), exited);
      expect(link.cancelled, 2);
    },
  );

  test('synchronous calls that cannot be answered say what to use', () {
    final (client, _) = _create(worker: true);
    expect(
      () => client.upsertJsonListItem(
        name: 'GetUsers',
        path: ['users'],
        item: {'id': '2', 'name': 'Lin'},
      ),
      throwsUnsupportedError,
    );
    expect(() => client.opaqueCacheStats, throwsUnsupportedError);
  });

  test('a decoder that cannot be sent fails only its own call', () async {
    final (client, _) = _create(worker: true);
    final port = ReceivePort();
    addTearDown(port.close);
    _Data decode(JsonObject data) {
      port.sendPort;
      return _Data(data);
    }

    final watcher = _Watcher(
      client.request<_Data>(
        name: 'GetUser',
        decoder: _Data.decode,
        jsonDecoder: decode,
      ),
    );
    await _until(() => watcher.events.isNotEmpty);
    expect('${watcher.events.first}', contains('unsendable'));
    await expectLater(
      client.mutate<_Data>(
        name: 'Rename',
        variables: shalomJsonValue({'name': 'Lin'}),
        decoder: _Data.decode,
        jsonDecoder: decode,
      ),
      throwsArgumentError,
    );
    await _Watcher(_watchUser(client)).named('Ada');
  });

  test('variables are read when the call is made', () async {
    final (client, _) = _create(worker: true);
    final variables = <String, dynamic>{'id': 'a'};
    final watcher = _Watcher(
      client.request<_Data>(
        name: 'GetItem',
        jsonVariables: variables,
        decoder: _Data.decode,
        jsonDecoder: _Data.new,
      ),
    );
    variables['id'] = 'b';
    await watcher.named('Ada');
    expect((watcher.last!.data.data['item'] as Map)['id'], 'a');
  });

  test('copies a written item before the caller can change it', () async {
    final (client, _) = _create(worker: true);
    final watcher = _Watcher(
      client.request<_Data>(
        name: 'GetUsers',
        decoder: _Data.decode,
        jsonDecoder: _Data.new,
      ),
    );
    // Once before the worker is running and once after.
    for (final id in ['2', '3']) {
      final item = {'id': id, 'name': 'Sent $id'};
      final written = client.upsertJsonListItemAsync(
        name: 'GetUsers',
        path: ['users'],
        item: item,
      );
      item['name'] = 'Changed by caller';
      await written;
      await _until(() => watcher.last != null);
    }
    await _until(() => watcher.last!.data.names.contains('Sent 3'));
    expect(watcher.last!.data.names, isNot(contains('Changed by caller')));
  });

  test('cancels the link request when the watcher cancels', () async {
    final (client, link) = _create(worker: true);
    link.silent = true;
    final watcher = _Watcher(_watchUser(client));
    await _until(() => link.requests.isNotEmpty);
    await watcher.subscription.cancel();
    await _until(() => link.cancelled == 1);
  });

  test(
    'a registration error is uncaught and leaves the client usable',
    () async {
      final errors = <Object>[];
      final done = Completer<void>();
      runZonedGuarded(() {
        final (client, _) = _create(worker: true);
        client.registerOperation(document: 'query Broken {');
        client
            .getCacheKeys()
            .then((_) => _Watcher(_watchUser(client)).named('Ada'))
            .then((_) => done.complete(), onError: done.completeError);
      }, (error, _) => errors.add(error));
      await done.future;
      expect(errors, hasLength(1));
    },
  );

  test('a schema error fails calls and watchers', () async {
    final client = ShalomRuntimeClient.create(
      schemaSdl: 'type {',
      link: _Link(),
      useWorkerIsolate: true,
    );
    addTearDown(client.dispose);
    await expectLater(
      client.getCacheKeys(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('schema'),
        ),
      ),
    );
    final watcher = _Watcher(_watchUser(client));
    await _until(() => watcher.done);
    expect(watcher.events.single, isA<ShalomWorkerExitedError>());
  });
}

_Data _exitWorker(JsonObject _) => Isolate.exit();
