import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ferry_cache/ferry_cache.dart';
import 'package:ferry_exec/ferry_exec.dart';
import 'package:flutter/widgets.dart';
import 'package:gql/language.dart';
import 'package:gql_exec/gql_exec.dart' show Operation;
import 'package:shalom/shalom.dart';

const schema = '''
  type Query { items: [Item!]! }
  type Item {
    id: ID!, title: String!, description: String!, status: String!,
    timestamp: String!, tags: [String!]!, owner: Owner!
  }
  type Owner { id: ID!, name: String! }
''';
const query = '''
  query Items {
    __typename
    items {
      __typename id title description status timestamp tags
      owner { __typename id name }
    }
  }
''';
const operationName = 'Items';
const watcherItems = 200;

JsonObject payload(int count) => {
  '__typename': 'Query',
  'items': List.generate(
    count,
    (i) => {
      '__typename': 'Item',
      'id': '$i',
      'title': 'Item $i',
      'description': 'An incident with enough text to exercise decoding. $i',
      'status': 'OPEN',
      'timestamp': '2026-10-20T12:00:00.000Z',
      'tags': ['operations', 'region-${i % 20}', 'active'],
      'owner': {
        '__typename': 'Owner',
        'id': 'owner-${i % 100}',
        'name': 'Owner ${i % 100}',
      },
    },
  ),
};

abstract interface class BenchmarkCache {
  FutureOr<void> write(JsonObject data);
  FutureOr<JsonObject?> read();
  Stream<JsonObject> watch();
  Future<void> dispose();
}

class FerryCache implements BenchmarkCache {
  FerryCache({required this.request});

  final JsonOperationRequest request;
  final _cache = Cache();

  @override
  void write(JsonObject data) => _cache.writeQuery(request, data);

  @override
  JsonObject? read() => _cache.readQuery(request);

  @override
  Stream<JsonObject> watch() => _cache
      .watchQuery(request)
      .where((data) => data != null)
      .cast<JsonObject>();

  @override
  Future<void> dispose() => _cache.dispose();
}

class ShalomCache implements BenchmarkCache {
  final _client = ShalomRuntimeClient.create(
    schemaSdl: schema,
    config: runtimeConfig(gcInterval: const Duration(hours: 1)),
    link: _CacheOnlyLink(),
  )..registerOperation(document: query);

  @override
  Future<void> write(JsonObject data) =>
      _client.writeJsonOperation(name: operationName, data: data);

  @override
  Future<JsonObject?> read() => _client.readJsonOperation(name: operationName);

  @override
  Stream<JsonObject> watch() => _client
      .request<_WatchedData>(
        name: operationName,
        executionPolicy: .cacheFirst,
        decoder: (value) =>
            _WatchedData(data: value.toJsonValue() as JsonObject),
        jsonDecoder: (data) => _WatchedData(data: data),
      )
      .where((event) => event is GraphQLData<_WatchedData>)
      .map((event) => (event as GraphQLData<_WatchedData>).data.data);

  @override
  Future<void> dispose() => _client.dispose();
}

class _WatchedData implements StreamCompat {
  const _WatchedData({required this.data});

  final JsonObject data;
}

class _CacheOnlyLink extends GraphQLLink {
  @override
  Stream<GraphQLResponse<GraphQLLinkPayload>> request({
    required Request request,
    HeadersType? headers,
  }) => throw StateError('Unexpected network request for $operationName');
}

Future<List<int>> measure({
  required int warmups,
  required int samples,
  Future<void> Function()? setup,
  required FutureOr<void> Function() body,
}) async {
  final durations = <int>[];
  for (var i = 0; i < warmups + samples; i++) {
    if (setup != null) await setup();
    final timer = Stopwatch()..start();
    await body();
    timer.stop();
    if (i >= warmups) durations.add(timer.elapsedMicroseconds);
  }
  return durations;
}

String? firstTitle(JsonObject? data, int count) {
  final items = data?['items'] as List?;
  if (items == null || items.length != count) {
    throw StateError('Expected $count items, got ${items?.length}');
  }
  return (items.first as JsonObject)['title'] as String?;
}

Future<Map<String, Object>> measureSize(
  BenchmarkCache Function() openCache,
  int count,
) async {
  final data = payload(count);
  final warmups = count >= 10000 ? 1 : 3;
  final samples = count >= 10000 ? 3 : 11;
  var cache = openCache();
  try {
    final emptyWrite = await measure(
      warmups: warmups,
      samples: samples,
      setup: () async {
        await cache.dispose();
        cache = openCache();
      },
      body: () => cache.write(data),
    );
    final identicalWrite = await measure(
      warmups: warmups,
      samples: samples,
      body: () => cache.write(data),
    );
    final read = await measure(
      warmups: warmups,
      samples: samples,
      body: () async {
        if (firstTitle(await cache.read(), count) != 'Item 0') {
          throw StateError('Read returned the wrong title');
        }
      },
    );
    return {
      'items': count,
      'empty_write_us': emptyWrite,
      'identical_write_us': identicalWrite,
      'read_us': read,
    };
  } finally {
    await cache.dispose();
  }
}

Future<Map<String, Object>> measureWatchers(
  BenchmarkCache Function() openCache,
  int count,
) async {
  final data = payload(watcherItems);
  final first = (data['items'] as List).first as JsonObject;
  final cache = openCache();
  final subscriptions = <StreamSubscription<JsonObject>>[];
  late String expectedTitle;
  late Set<int> remaining;
  late Completer<void> ready;

  Future<int> deliver(String title, FutureOr<void> Function() trigger) async {
    expectedTitle = title;
    remaining = {for (var index = 0; index < count; index++) index};
    ready = Completer<void>();
    final timer = Stopwatch()..start();
    await trigger();
    await ready.future.timeout(
      const Duration(seconds: 60),
      onTimeout: () => throw StateError(
        '${remaining.length} of $count watchers did not receive "$title"',
      ),
    );
    return timer.elapsedMicroseconds;
  }

  try {
    await cache.write(data);
    final rssBefore = ProcessInfo.currentRss;
    final subscribe = await deliver('Item 0', () {
      for (var index = 0; index < count; index++) {
        subscriptions.add(
          cache.watch().listen((result) {
            if (firstTitle(result, watcherItems) == expectedTitle &&
                remaining.remove(index) &&
                remaining.isEmpty) {
              ready.complete();
            }
          }),
        );
      }
    });

    // Ferry emits the initial read before its listeners finish attaching.
    // Give both backends the same untimed settling period.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    const warmups = 3;
    const samples = 7;
    final changedWrite = <int>[];
    for (var i = 0; i < warmups + samples; i++) {
      final title = 'Revision $i';
      first['title'] = title;
      final elapsed = await deliver(title, () => cache.write(data));
      if (i >= warmups) changedWrite.add(elapsed);
    }

    return {
      'items': watcherItems,
      'watchers': count,
      'subscribe_us': subscribe,
      'changed_write_us': changedWrite,
      'rss_growth_bytes': ProcessInfo.currentRss - rssBefore,
    };
  } finally {
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
    await cache.dispose();
  }
}

List<int> counts(String variable, String defaults) {
  final value = Platform.environment[variable] ?? defaults;
  if (value.isEmpty) return [];
  final result = value.split(',').map(int.parse).toList();
  if (result.any((count) => count <= 0)) {
    throw ArgumentError('$variable must contain positive integers');
  }
  return result;
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SizedBox.shrink());
  await WidgetsBinding.instance.waitUntilFirstFrameRasterized;

  try {
    final backend = Platform.environment['BENCH_BACKEND'];
    final sizes = counts('BENCH_SIZES', '1000,4000,10000');
    final watchers = counts('BENCH_SUBS', '10,50,100');
    if (sizes.isEmpty && watchers.isEmpty) {
      throw ArgumentError('Choose at least one size or watcher count');
    }
    final BenchmarkCache Function() openCache;
    switch (backend) {
      case 'ferry':
        final request = JsonOperationRequest(
          operation: Operation(
            document: parseString(query),
            operationName: operationName,
          ),
          vars: const {},
          fetchPolicy: FetchPolicy.CacheFirst,
        );
        openCache = () => FerryCache(request: request);
      case 'shalom':
        await ShalomRuntimeClient.initFlutterRustBridge();
        openCache = ShalomCache.new;
      default:
        throw ArgumentError('Set BENCH_BACKEND to ferry or shalom');
    }

    print(
      jsonEncode({
        'backend': backend,
        'sizes': [for (final size in sizes) await measureSize(openCache, size)],
        'watchers': [
          for (final count in watchers) await measureWatchers(openCache, count),
        ],
      }),
    );
    exit(0);
  } catch (error, stack) {
    stderr.writeln('$error\n$stack');
    exit(1);
  }
}
