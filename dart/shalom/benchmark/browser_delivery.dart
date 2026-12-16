// Run explicitly with `dart test -p chrome benchmark/browser_delivery.dart`
// after building the matching Wasm module into benchmark/pkg.
import 'dart:async';
import 'dart:convert';

import 'package:shalom/shalom.dart';
import 'package:test/test.dart';

class _Idle extends GraphQLLink {
  @override
  Stream<GraphQLResponse<GraphQLLinkPayload>> request({
    required Request request,
    HeadersType? headers,
  }) => const Stream.empty();
}

class _Items implements StreamCompat {
  final JsonObject data;
  const _Items({required this.data});
}

void main() {
  setUpAll(ShalomRuntimeClient.initFlutterRustBridge);
  tearDownAll(RustLib.dispose);
  for (final count in [1000, 10000]) {
    test('browser write to 10 watchers, $count items', () async {
      final client = ShalomRuntimeClient.create(
        schemaSdl: 'type Query {items:[Item!]!} type Item {id:ID!,title:String!,description:String!,status:String!,tags:[String!]!,owner:Owner!} type Owner {id:ID!,name:String!}',
        link: _Idle(),
      );
      client.registerOperation(
        document: 'query Items {items{id title description status tags owner{id name}}}',
      );
      final items = List.generate(
        count,
        (i) => <String, dynamic>{
          'id': '$i',
          'title': 'Item $i',
          'description': 'description $i – שלום',
          'status': 'OPEN',
          'tags': ['tag', 'region-${i % 20}'],
          'owner': {'id': 'owner-${i % 100}', 'name': 'owner ${i % 100}'},
        },
      );
      final payload = <String, dynamic>{'items': items};
      final seen = List.filled(10, -1);
      final subs = <StreamSubscription>[];
      int revision = 0, delivered = 0;
      var ready = Completer<void>();
      try {
        for (var i = 0; i < 10; i++) {
          subs.add(
            client
                .request<_Items>(
                  name: 'Items',
                  executionPolicy: .cacheFirst,
                  retryDelay: const RetryDelay.disabled(),
                  decoder: (v) => _Items(data: v.toJsonValue() as JsonObject),
                  jsonDecoder: (data) => _Items(data: data),
                )
                .listen((e) {
                  if (e is! GraphQLData<_Items>) {
                    throw StateError('Expected data: $e');
                  }
                  final rows = e.data.data['items'] as List;
                  if (rows.length != count ||
                      rows.first['title'] != 'revision $revision' ||
                      seen[i] == revision) {
                    throw StateError('Invalid delivery');
                  }
                  seen[i] = revision;
                  if (++delivered == 10) ready.complete();
                }),
          );
        }
        final deadline = Stopwatch()..start();
        while ((await client.getAllObservers()).length != 10) {
          if (deadline.elapsed.inSeconds > 30) {
            throw StateError('Observer setup timeout');
          }
          await Future<void>.delayed(Duration.zero);
        }
        final samples = <int>[];
        for (var i = 0; i < 8; i++) {
          revision++;
          delivered = 0;
          ready = Completer<void>();
          items.first['title'] = 'revision $revision';
          final clock = Stopwatch()..start();
          await client.writeJsonOperation(name: 'Items', data: payload);
          await ready.future.timeout(const Duration(seconds: 60));
          if (i >= 3) samples.add(clock.elapsedMicroseconds);
        }
        print(
          'SHALOM_BROWSER_RESULT ${jsonEncode({'items': count, 'opaque': client.usesOpaqueCache, 'samples_us': samples})}',
        );
      } finally {
        for (final sub in subs) {
          await sub.cancel();
        }
        await client.dispose();
      }
    }, timeout: const Timeout(Duration(minutes: 4)));
  }
}
