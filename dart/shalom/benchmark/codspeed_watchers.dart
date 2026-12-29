import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:shalom/shalom.dart';

import 'subscribers.dart' as fixture;

class _Items implements OperationInterface, StreamCompat {
  const _Items({required this.data});
  final JsonObject data;
  @override
  String operation$Name() => 'Items';
  @override
  JsonObject toJson() => data;
  @override
  ShalomJsonValue toShalomValue() => shalomJsonValue(data);
}

class _IdleLink extends GraphQLLink {
  @override
  Stream<GraphQLResponse<GraphQLLinkPayload>> request({
    required Request request,
    HeadersType? headers,
  }) => const Stream.empty();
}

// Keep the client warm across rounds. The harness sends one "write" and
// waits for one acknowledgment; registration and teardown are not timed.
Future<void> main(List<String> args) async {
  final count = int.parse(args[1]);
  const watchers = 10;
  final items = List.generate(
    count,
    (i) => <String, dynamic>{
      'id': '$i',
      'title': 'item $i',
      'description': 'description $i – שלום',
      'status': 'OPEN',
      'tags': ['tag', 'region-${i % 20}'],
      'owner': {'id': 'owner-${i % 100}', 'name': 'owner ${i % 100}'},
    },
  );
  final payload = _Items(data: {'items': items});
  await ShalomRuntimeClient.initFlutterRustBridge(nativeLibPath: args.first);
  final client = ShalomRuntimeClient.create(
    schemaSdl: fixture.schema,
    link: _IdleLink(),
  );
  final subscriptions = <StreamSubscription<GraphQLResponse<_Items>>>[];
  final seen = List.filled(watchers, -1);
  var revision = 0;
  var delivered = 0;
  var done = Completer<void>();
  const timeout = Duration(seconds: 90);
  try {
    if (!client.usesOpaqueCache) {
      throw StateError('Requested cache backend is unavailable');
    }
    client.registerOperation(document: fixture.query);
    for (var i = 0; i < watchers; ++i) {
      subscriptions.add(
        client
            .request<_Items>(
              name: 'Items',
              executionPolicy: .cacheFirst,
              retryDelay: const RetryDelay.disabled(),
              decoder: (value) =>
                  _Items(data: value.toJsonValue() as JsonObject),
              jsonDecoder: (data) => _Items(data: data),
            )
            .listen((event) {
              if (event is! GraphQLData<_Items>) {
                throw StateError('Unexpected $event');
              }
              final rows = event.data.data['items'] as List;
              if (rows.length != count ||
                  rows.first['title'] != 'revision $revision' ||
                  seen[i] == revision) {
                throw StateError(
                  'Incorrect or duplicate delivery to watcher $i',
                );
              }
              seen[i] = revision;
              if (++delivered == watchers) done.complete();
            }),
      );
    }
    final setup = Stopwatch()..start();
    while ((await client.getAllObservers()).length != watchers) {
      if (setup.elapsed > timeout) throw TimeoutException('Observer setup');
      await Future<void>.delayed(Duration.zero);
    }
    stdout.writeln('ready');
    await for (final command
        in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
      if (command != 'write' && command != 'upsert') {
        throw FormatException('Unknown command: $command');
      }
      done = Completer<void>();
      delivered = 0;
      items.first['title'] = 'revision ${++revision}';
      final clock = Stopwatch()..start();
      var previous = 0;
      var longest = 0;
      void tick() {
        final now = clock.elapsedMicroseconds;
        longest = math.max(longest, now - previous);
        previous = now;
      }

      final probe = Timer.periodic(
        const Duration(milliseconds: 1),
        (_) => tick(),
      );
      try {
        // The first warm-up populates the cache for both workloads.
        if (command == 'write' || revision == 1) {
          await client.writeOperation(data: payload).timeout(timeout);
        } else if (!client.upsertJsonListItem(
          name: 'Items',
          path: const ['items'],
          item: items.first,
        )) {
          throw StateError('Missing seeded list');
        }
        await done.future.timeout(timeout);
        tick();
      } finally {
        probe.cancel();
      }
      stdout.writeln('$revision ${clock.elapsedMicroseconds} $longest');
    }
  } finally {
    for (final sub in subscriptions) {
      await sub.cancel();
    }
    await client.dispose();
    RustLib.dispose();
  }
  exit(0);
}
