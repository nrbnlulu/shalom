import 'dart:convert';
import 'dart:io';

import 'package:shalom/shalom.dart';
import 'package:shalom/src/native_json.dart';
import 'package:shalom/src/rust/api/runtime.dart' as runtime;
import 'package:shalom/src/rust/api/ws.dart' as ws;

// Run against a release native library, preferably as a compiled Dart executable.
// Pass the absolute library path as the first argument. With --direct, use
// the patched VM's handle API, or --retained to keep Dart strings in a private
// cache. Use --isolated on the other modes for a like-for-like comparison
// without subscriber notification.
Future<void> main(List<String> args) async {
  final path = args.first;
  final direct = args.contains('--direct');
  final verifyRetained = args.contains('--verify-retained');
  final retain = verifyRetained || args.contains('--retained');
  final isolated = retain || args.contains('--isolated');
  await ShalomRuntimeClient.initFlutterRustBridge(nativeLibPath: path);
  final native = direct || retain ? NativeJsonCache.tryOpen(path) : null;
  if ((direct || retain) && native == null) {
    throw StateError('The running Dart VM lacks the native JSON handle API');
  }
  if (verifyRetained) {
    _verifyRetainedCache(native!);
    RustLib.dispose();
    exit(0);
  }
  for (final count in [1000, 4000, 10000]) {
    final handle = runtime.initRuntime(
      config: isolated
          ? runtimeConfig(gcInterval: const Duration(hours: 1))
          : null,
      schemaSdl: '''
        type Query { items: [Item!]! }
        type Item {
          id: ID!, title: String!, description: String!, status: String!,
          timestamp: String!, tags: [String!]!, owner: Owner!,
          priority: Int!, score: Float!, active: Boolean!, note: String
        }
        type Owner { id: ID!, name: String! }
      ''',
    );
    runtime.registerOperation(
      handle: handle,
      document: '''
        query Items {
          items {
            id title description status timestamp tags owner { id name }
            priority score active note
          }
        }
      ''',
    );
    final retained = retain ? native!.openRetained(handle) : null;
    final requests = isolated
        ? null
        : runtime.listenRequests(handle: handle).listen((_) {});
    final subscriptionId = isolated
        ? null
        : await runtime.request(
            handle: handle,
            name: 'Items',
            executionPolicy: runtime.ExecutionPolicyInput.cacheFirst,
            retryDelay: const runtime.RetryDelayInput.disabled(),
          );
    final subscription = subscriptionId == null
        ? null
        : runtime
              .listenSubscription(
                handle: handle,
                subscriptionId: subscriptionId,
              )
              .listen((_) {});
    final json = <String, dynamic>{
      'items': List.generate(
        count,
        (i) => {
          'id': '$i',
          'title': 'Item $i – שלום',
          'description':
              'An incident with enough text to exercise string decoding. $i',
          'status': 'OPEN',
          'timestamp': '2026-10-20T12:00:00.000Z',
          'tags': ['operations', 'region-${i % 20}', 'active'],
          'owner': {'id': 'owner-${i % 100}', 'name': 'Owner ${i % 100}'},
          'priority': -i,
          'score': i + 0.125,
          'active': i.isEven,
          'note': i.isEven ? null : '',
        },
      ),
    };
    final value = shalomJsonValue(json);
    final writes = <int>[];
    final encodes = <int>[];
    final reads = <int>[];
    for (var iteration = 0; iteration < 8; iteration++) {
      final watch = Stopwatch()..start();
      final int encodeMicros;
      if (retained != null) {
        retained.write('Items', json);
        encodeMicros = watch.elapsedMicroseconds;
      } else if (native != null) {
        native.write(handle, 'Items', json, null);
        encodeMicros = watch.elapsedMicroseconds;
      } else {
        final pending = runtime.writeOperation(
          handle: handle,
          name: 'Items',
          data: shalomJsonValue(json),
        );
        encodeMicros = watch.elapsedMicroseconds;
        await pending;
      }
      final writeMicros = watch.elapsedMicroseconds;
      watch.reset();
      final result = retained != null
          ? retained.read('Items')
          : native != null
          ? native.read(handle, 'Items', null)
          : (await runtime.readOperation(
                  handle: handle,
                  name: 'Items',
                ))?.toJsonValue()
                as JsonObject?;
      final readMicros = watch.elapsedMicroseconds;
      final items = result?['items'] as List?;
      if (items == null ||
          items.length != count ||
          items.first['title'] != 'Item 0 – שלום' ||
          items.first['note'] != null ||
          items[1]['note'] != '' ||
          items[1]['priority'] != -1 ||
          items[1]['score'] != 1.125 ||
          items[1]['active'] != false ||
          items.last['owner']['id'] != 'owner-${(count - 1) % 100}') {
        throw StateError('Incomplete result');
      }
      if (retained != null &&
          !identical(items.first['title'], json['items'][0]['title'])) {
        throw StateError('Retained read rebuilt a cached Dart string');
      }
      if (iteration >= 3) {
        encodes.add(encodeMicros);
        writes.add(writeMicros);
        reads.add(readMicros);
      }
    }
    String median(List<int> values) {
      values.sort();
      return (values[values.length ~/ 2] / 1000).toStringAsFixed(2);
    }

    print(
      '$count items: ${native == null ? 'Dart-side wrap + encode' : 'Dart isolate busy'}=${median(encodes)} ms, '
      'write=${median(writes)} ms, read=${median(reads)} ms',
    );
    final socket = ws.createWsSansIo();
    ws.wsOnMessage(sansio: socket, raw: '{"type":"connection_ack"}');
    ws.wsSubscribeFrame(
      sansio: socket,
      opId: 'bench',
      query: 'query Items { items { id } }',
    );
    final frame = jsonEncode({
      'id': 'bench',
      'type': 'next',
      'payload': {'data': value.toJsonValue()},
    });
    // No pending runtime request: the payload is dropped after handoff. This
    // measures protocol parsing and bridge transfer, excluding normalization.
    final handoffs = <int>[];
    final synchronous = <int>[];
    for (var iteration = 0; iteration < 8; iteration++) {
      final watch = Stopwatch()..start();
      final event =
          ws.wsOnMessage(sansio: socket, raw: frame).single
              as ws.WsLinkEvent_OperationResponse;
      final pending = runtime.pushBufferedResponse(
        handle: handle,
        requestId: BigInt.zero,
        response: event.response,
      );
      final syncMicros = watch.elapsedMicroseconds;
      await pending;
      if (iteration >= 3) {
        handoffs.add(watch.elapsedMicroseconds);
        synchronous.add(syncMicros);
      }
    }
    print(
      '  WS buffered: handoff=${median(handoffs)} ms, '
      'synchronous=${median(synchronous)} ms',
    );
    socket.dispose();
    retained?.dispose();
    if (subscriptionId != null) {
      await runtime.unsubscribe(handle: handle, subscriptionId: subscriptionId);
      await subscription!.cancel();
    }
    await requests?.cancel();
    handle.dispose();
  }
  RustLib.dispose();
  exit(0);
}

void _verifyRetainedCache(NativeJsonCache native) {
  final handle = runtime.initRuntime(
    schemaSdl: '''
      type Query { people(group: ID!): [Person!]! }
      type Person { id: ID!, name: String! }
    ''',
  );
  runtime.registerOperation(
    handle: handle,
    document:
        r'query People($group: ID!) { people(group: $group) { id name } }',
  );
  final cache = native.openRetained(handle);
  try {
    const variables = {'group': 'first'};
    final title = String.fromCharCodes([
      0x05E9,
      0x05DC,
      0x05D5,
      0x05DD,
      0x1F680,
    ]);
    final item = {'id': '1', 'name': title};
    final list = [item];
    final payload = {'people': list};
    cache.write('People', payload, variables: variables);
    item['name'] = 'mutated after write';
    list.clear();

    try {
      cache.write('People', {
        'people': [
          {'id': '1', 'name': 'must be rolled back'},
          'not an object',
        ],
      }, variables: variables);
      throw StateError('Malformed response was accepted');
    } on FormatException catch (error) {
      if (!error.message.contains('expected object')) rethrow;
    }

    final data = cache.read('People', variables: variables);
    final people = data?['people'] as List?;
    if (people == null ||
        people.length != 1 ||
        !identical(people.single['name'], title) ||
        cache.read('People', variables: {'group': 'second'}) != null) {
      throw StateError('Retained cache lost identity, isolation, or rollback');
    }
    print(
      'Retained cache string identity, container isolation, variables and rollback passed',
    );
  } finally {
    cache.dispose();
    handle.dispose();
  }
}
