import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:shalom/shalom.dart';

import 'subscribers.dart' as fixture;

class _Data implements StreamCompat, OperationInterface {
  final JsonObject data;
  const _Data({required this.data});
  static _Data decode(ShalomJsonValue value) =>
      _Data(data: value.toJsonValue() as JsonObject);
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

// Run in a fresh process for each backend. Include the same plain JSON
// input, read output and observer payload inspection on both paths.
Future<void> main(List<String> args) async {
  print(jsonEncode(await runObservedCache(args)));
  exit(0);
}

Future<Map<String, Object?>> runObservedCache(List<String> args) async {
  if (args.isEmpty ||
      args.length > 2 ||
      (args.length == 2 && !{'rewrite', 'delta'}.contains(args[1]))) {
    throw ArgumentError(
      'Expected native library path and optional rewrite|delta',
    );
  }
  final mode = args.length == 2 ? args[1] : 'write';
  final count = int.parse(Platform.environment['BENCH_ITEMS'] ?? '1000');
  final samples = int.parse(Platform.environment['BENCH_SAMPLES'] ?? '20');
  final watchers = int.parse(Platform.environment['BENCH_WATCHERS'] ?? '10');
  if (samples < 1 || watchers < 1 || count < 1) {
    throw ArgumentError('Invalid workload');
  }
  await ShalomRuntimeClient.initFlutterRustBridge(nativeLibPath: args.first);
  final client = ShalomRuntimeClient.create(
    schemaSdl: fixture.schema,
    link: _IdleLink(),
  );
  if (!client.usesOpaqueCache) {
    throw StateError('Requested backend is unavailable');
  }
  client.registerOperation(document: fixture.query);
  final subs = <StreamSubscription<dynamic>>[];
  var delivered = 0;
  var revision = -1;
  var expected = -1;
  var ready = Completer<void>();
  JsonObject? previous;
  final payload = <String, dynamic>{
    'items': List.generate(
      count,
      (i) => {
        'id': '$i',
        'title': 'item $i',
        'description': 'description $i – שלום',
        'status': 'OPEN',
        'tags': ['tag', 'region-${i % 20}'],
        'owner': {'id': 'owner-${i % 100}', 'name': 'owner ${i % 100}'},
      },
    ),
  };
  final lastRevision = List.filled(watchers, -2);
  void receive(int watcher, JsonObject data) {
    if (data['items'][0]['title'] != 'revision $expected') {
      throw StateError('Out-of-order projection');
    }
    if (lastRevision[watcher] == expected) {
      throw StateError('Duplicate delivery to watcher $watcher');
    }
    lastRevision[watcher] = expected;
    if (previous != null &&
        previous!['items'][0]['title'] != 'revision ${expected - 1}') {
      throw StateError('Previous snapshot mutated');
    }
    delivered++;
    if (delivered == watchers) {
      previous = data;
      ready.complete();
    }
  }

  Future<void> rewrite(JsonObject item) async {
    final data = (await client.readJsonOperation(name: 'Items'))!;
    final items = data['items'] as List;
    items[items.indexWhere((row) => row['id'] == item['id'])] = item;
    await client.writeJsonOperation(name: 'Items', data: data);
  }

  Future<void> write() {
    if (revision == 0 || mode == 'write') {
      return client.writeOperation(data: _Data(data: payload));
    }
    final item = payload['items'][0] as JsonObject;
    if (mode == 'rewrite') return rewrite(item);
    if (!client.upsertJsonListItem(
      name: 'Items',
      path: const ['items'],
      item: item,
    )) {
      throw StateError('Missing seeded list');
    }
    return Future.value();
  }

  final measure = <String, List<int>>{
    'changed_write': [],
    'isolate_before_yield': [],
    'last_watcher': [],
    'read': [],
    'longest_timer_delay': [],
  };
  final rssBefore = ProcessInfo.currentRss;
  double? coldWrite;
  try {
    for (var i = 0; i < watchers; i++) {
      subs.add(
        client
            .request<_Data>(
              name: 'Items',
              decoder: _Data.decode,
              jsonDecoder: (data) => _Data(data: data),
              executionPolicy: .cacheFirst,
              retryDelay: const RetryDelay.disabled(),
            )
            .listen((event) {
              if (event is GraphQLData<_Data>) receive(i, event.data.data);
            }),
      );
    }
    // Both clients register lazily; don't count a late initial cache replay
    // as delivery of the first write.
    final deadline = Stopwatch()..start();
    while ((await client.getAllObservers()).length != watchers) {
      if (deadline.elapsed > const Duration(seconds: 30)) {
        throw StateError('Observer setup timed out');
      }
      await Future<void>.delayed(Duration.zero);
    }
    for (var iteration = 0; iteration < samples + 3; iteration++) {
      expected = ++revision;
      delivered = 0;
      ready = Completer<void>();
      payload['items'][0]['title'] = 'revision $revision';
      final timer = Stopwatch()..start();
      var previousTick = 0;
      var worstDelay = 0;
      void tick() {
        final now = timer.elapsedMicroseconds;
        if (now - previousTick > worstDelay) worstDelay = now - previousTick;
        previousTick = now;
      }

      final probe = Timer.periodic(
        const Duration(milliseconds: 1),
        (_) => tick(),
      );
      final pending = write();
      final busy = timer.elapsedMicroseconds;
      await pending;
      final commit = timer.elapsedMicroseconds;
      await ready.future.timeout(const Duration(seconds: 30));
      final last = timer.elapsedMicroseconds;
      if (iteration == 0) coldWrite = last / 1000;
      probe.cancel();
      tick();
      timer.reset();
      final result = (await client.readOperation<_Data>(
        name: 'Items',
        decoder: _Data.decode,
        jsonDecoder: (data) => _Data(data: data),
      ))?.data;
      final read = timer.elapsedMicroseconds;
      if (result?['items'].length != count) throw StateError('Incomplete read');
      if (iteration >= 3) {
        measure['changed_write']!.add(commit);
        measure['isolate_before_yield']!.add(busy);
        measure['last_watcher']!.add(last);
        measure['longest_timer_delay']!.add(worstDelay);
        measure['read']!.add(read);
      }
    }
    final same = Stopwatch()..start();
    await write();
    same.stop();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    if (delivered != watchers) {
      throw StateError('Identical write emitted an event');
    }
    final rssGrowth = ProcessInfo.currentRss - rssBefore;
    if (!const DeepCollectionEquality().equals(previous, payload)) {
      throw StateError('Projection differs from the full input fixture');
    }
    return {
      'backend': 'callbacks',
      if (mode != 'write') 'mode': mode,
      'items': count,
      'watchers': watchers,
      'unit': 'ms',
      'samples': samples,
      'raw_us': {
        for (final e in measure.entries) e.key: [...e.value],
      },
      'cold_first_delivery_ms': coldWrite,
      'identical_write_ms': same.elapsedMicroseconds / 1000,
      'rss_growth_bytes': rssGrowth,
      for (final entry in measure.entries)
        entry.key: (() {
          final values = entry.value..sort();
          return {
            'median': values[values.length ~/ 2] / 1000,
            'p95': values[(values.length * .95).ceil() - 1] / 1000,
          };
        })(),
    };
  } finally {
    for (final sub in subs) {
      await sub.cancel();
    }
    await client.dispose();
    RustLib.dispose();
  }
}
