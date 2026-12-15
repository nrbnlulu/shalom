import 'dart:convert';

import 'package:shalom/shalom.dart';

import 'subscribers.dart' show IdleBenchLink;

import 'package:shalom/src/rust/api/ws.dart' as ws;

// Run against a release native library, preferably as a compiled Dart executable.
// Pass the absolute library path as the first argument.
Future<void> main(List<String> args) async {
  await ShalomRuntimeClient.initFlutterRustBridge(nativeLibPath: args.single);
  for (final count in [1000, 4000, 10000]) {
    final handle = ShalomRuntimeClient.create(
      link: IdleBenchLink(),
      schemaSdl: '''
        type Query { items: [Item!]! }
        type Item {
          id: ID!, title: String!, description: String!, status: String!,
          timestamp: String!, tags: [String!]!, owner: Owner!
        }
        type Owner { id: ID!, name: String! }
      ''',
    );
    handle.registerOperation(
      document: '''
        query Items {
          items { id title description status timestamp tags owner { id name } }
        }
      ''',
    );
    final value = <String, dynamic>{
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
        },
      ),
    };
    final writes = <int>[];
    final beforeYield = <int>[];
    final reads = <int>[];
    for (var iteration = 0; iteration < 8; iteration++) {
      final watch = Stopwatch()..start();
      final pending = handle.writeJsonOperation(name: 'Items', data: value);
      final beforeYieldMicros = watch.elapsedMicroseconds;
      await pending;
      final writeMicros = watch.elapsedMicroseconds;
      watch.reset();
      final result = await handle.readJsonOperation(name: 'Items');
      final readMicros = watch.elapsedMicroseconds;
      if ((result!['items'] as List).length != count) {
        throw StateError('Incomplete result');
      }
      if (iteration >= 3) {
        beforeYield.add(beforeYieldMicros);
        writes.add(writeMicros);
        reads.add(readMicros);
      }
    }
    String median(List<int> values) {
      values.sort();
      return (values[values.length ~/ 2] / 1000).toStringAsFixed(2);
    }

    print(
      '$count items: before-yield=${median(beforeYield)} ms, '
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
      'payload': {'data': value},
    });
    // Measure explicit materialization in the low-level protocol API only.
    final handoffs = <int>[];
    final synchronous = <int>[];
    for (var iteration = 0; iteration < 8; iteration++) {
      final watch = Stopwatch()..start();
      final event =
          ws.wsOnMessage(sansio: socket, raw: frame).single
              as ws.WsLinkEvent_OperationResponse;
      event.response.materialize();
      event.response.dispose();
      final syncMicros = watch.elapsedMicroseconds;
      if (iteration >= 3) {
        handoffs.add(watch.elapsedMicroseconds);
        synchronous.add(syncMicros);
      }
    }
    print(
      '  WS protocol: materialize=${median(handoffs)} ms, '
      'synchronous=${median(synchronous)} ms',
    );
    socket.dispose();
    await handle.dispose();
  }
  RustLib.dispose();
}
