// Shared workload for the two ways of showing a paginated Relay connection:
// `connection_per_page.dart` (one registered query per loaded page) and
// `connection_merged.dart` (one `@connection` query). See docs/benchmarks.md.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:shalom/shalom.dart';

const pageSize = 50;

const schema = '''
type Query { sites(first: Int!, after: String): SiteConnection! }
type Mutation { rename(id: ID!, title: String!): Site! }
type SiteConnection { totalCount: Int!, pageInfo: PageInfo!, edges: [SiteEdge!]! }
type SiteEdge { cursor: String!, node: Site! }
type PageInfo { hasNextPage: Boolean!, hasPreviousPage: Boolean!, startCursor: String, endCursor: String }
type Site { id: ID!, title: String!, description: String!, status: String!, alertCount: Int!, tags: [String!]!, owner: Owner! }
type Owner { id: ID!, name: String! }
''';

/// The connection selection, the same in both arms.
const selection = '''
    totalCount
    pageInfo { hasNextPage hasPreviousPage startCursor endCursor }
    edges { cursor node { id title description status alertCount tags owner { id name } } }
''';

const renameMutation =
    r'mutation Rename($id: ID!, $title: String!) { rename(id: $id, title: $title) { id title } }';

class Data implements StreamCompat {
  final JsonObject json;
  const Data(this.json);
  static Data decode(ShalomJsonValue value) =>
      Data(value.toJsonValue() as JsonObject);
}

/// An in-memory server with keyset cursors: a cursor is the sort key of its
/// row, so it stays valid when rows are added or removed around it.
class Server extends GraphQLLink {
  final rows = <({int key, int id})>[];
  final titles = <int, String>{};
  int requests = 0;
  int firstPageRequests = 0;
  int _nextId;

  /// While set, responses wait for it. Lets a sample start its clock at the
  /// moment the response is handed to the client.
  Completer<void>? gate;

  Server(int count) : _nextId = count {
    for (var i = 0; i < count; i++) {
      rows.add((key: (i + 1) * 1000, id: i));
    }
  }

  int insertTop() {
    final id = _nextId++;
    rows.insert(0, (key: rows.first.key - 1, id: id));
    return id;
  }

  void remove(int id) => rows.removeWhere((row) => row.id == id);

  JsonObject edge(({int key, int id}) row) => {
    'cursor': '${row.key}',
    'node': {
      'id': '${row.id}',
      'title': titles[row.id] ?? 'site ${row.id}',
      'description': 'description ${row.id} – שלום',
      'status': 'OPEN',
      'alertCount': row.id % 7,
      'tags': ['tag', 'region-${row.id % 20}'],
      'owner': {'id': 'owner-${row.id % 100}', 'name': 'owner ${row.id % 100}'},
    },
  };

  JsonObject edgeOf(int id) => edge(rows.firstWhere((row) => row.id == id));

  JsonObject response(String? after) {
    final key = after == null ? null : int.parse(after);
    final start = key == null ? 0 : rows.indexWhere((row) => row.key > key);
    final page = start < 0
        ? const <({int key, int id})>[]
        : rows.skip(start).take(pageSize).toList();
    return {
      'sites': {
        'totalCount': rows.length,
        'pageInfo': {
          'hasNextPage': start >= 0 && start + page.length < rows.length,
          'hasPreviousPage': start > 0,
          'startCursor': page.isEmpty ? null : '${page.first.key}',
          'endCursor': page.isEmpty ? null : '${page.last.key}',
        },
        'edges': [for (final row in page) edge(row)],
      },
    };
  }

  @override
  Stream<GraphQLResponse<GraphQLLinkPayload>> request({
    required Request request,
    HeadersType? headers,
  }) {
    requests++;
    final after = request.variables['after'] as String?;
    if (after == null) firstPageRequests++;
    GraphQLResponse<GraphQLLinkPayload> respond() =>
        GraphQLData(data: DartGraphQLLinkPayload(data: response(after)));
    final hold = gate;
    return hold == null
        ? Stream.value(respond())
        : Stream.fromFuture(hold.future.then((_) => respond()));
  }

  Future<void> arrived(int count) async {
    while (requests < count) {
      await Future<void>.delayed(Duration.zero);
    }
  }
}

/// The list a screen would render: every loaded row, in order.
class ListWatcher {
  List<Object?> rows = const [];
  int deliveries = 0;
  bool Function(List<Object?>)? _wanted;
  Completer<void>? _done;

  void deliver(List<Object?> list) {
    rows = list;
    deliveries++;
    if (_wanted?.call(list) ?? false) {
      _wanted = null;
      _done!.complete();
    }
  }

  Future<void> until(bool Function(List<Object?>) wanted) {
    if (wanted(rows)) return Future.value();
    _wanted = wanted;
    return (_done = Completer()).future.timeout(const Duration(seconds: 30));
  }
}

String rowId(Object? edge) => ((edge as Map)['node'] as Map)['id'] as String;

abstract class Arm {
  String get name;
  List<String> get documents;

  /// Observe the first page.
  void open(
    ShalomRuntimeClient client,
    Server server,
    ListWatcher watcher, {
    Duration? autoRefetch,
  });

  /// Show one more page.
  void loadNext();

  /// Write what one polling cycle delivers for the loaded pages.
  Future<void> poll();

  /// Make a row that the server already has (or no longer has) show up
  /// after a mutation, with the fewest requests this approach allows.
  Future<void> inserted(int id);
  Future<void> removed(int id);

  /// Whether [inserted] and [removed] edit the cache instead of refetching.
  bool get editsCache;
  Future<void> close();
}

int _median(List<int> values) => (values.toList()..sort())[values.length ~/ 2];

Future<void> runArm(Arm Function() create, List<String> args) async {
  if (args.length != 1) throw ArgumentError('Expected the native library path');
  final env = Platform.environment;
  final depths = (env['BENCH_DEPTHS'] ?? '1,5,10,20')
      .split(',')
      .map(int.parse)
      .toList();
  final samples = int.parse(env['BENCH_SAMPLES'] ?? '9');
  final warmups = int.parse(env['BENCH_WARMUPS'] ?? '2');
  await ShalomRuntimeClient.initFlutterRustBridge(nativeLibPath: args.single);

  final name = create().name;
  final result = <String, Object?>{
    'arm': name,
    'page_size': pageSize,
    'samples': samples,
    'unit': 'us',
    'depths': <String, Object?>{},
  };
  for (final depth in depths) {
    final times = <String, List<int>>{};
    final counts = <String, Object?>{};
    for (var iteration = 0; iteration < warmups + samples; iteration++) {
      final measured = iteration >= warmups;
      void record(String metric, Stopwatch clock) {
        if (measured) (times[metric] ??= []).add(clock.elapsedMicroseconds);
      }

      final arm = create();
      final server = Server(pageSize * (depth + 3));
      final watcher = ListWatcher();
      final client = ShalomRuntimeClient.create(
        schemaSdl: schema,
        link: server,
        config: runtimeConfig(gcInterval: const Duration(hours: 1)),
      );
      for (final document in [...arm.documents, renameMutation]) {
        client.registerOperation(document: document);
      }
      final clock = Stopwatch();
      void consistent(int atLeast) {
        final ids = watcher.rows.map(rowId).toList();
        final expected = [
          for (final row in server.rows.take(ids.length)) '${row.id}',
        ];
        if (ids.length < atLeast || ids.join(',') != expected.join(',')) {
          throw StateError('$name: the list differs from the server at $depth');
        }
      }

      try {
        // Load `depth` pages. The clock covers the last one, from the moment
        // its response is handed over to the list holding its rows.
        for (var page = 1; page <= depth; page++) {
          final last = page == depth;
          final sent = server.requests;
          if (last) server.gate = Completer();
          page == 1 ? arm.open(client, server, watcher) : arm.loadNext();
          if (last) {
            await server.arrived(sent + 1);
            clock
              ..reset()
              ..start();
            server.gate!.complete();
            server.gate = null;
          }
          await watcher.until((rows) => rows.length == pageSize * page);
          if (last) record('next_page', clock..stop());
        }
        consistent(pageSize * depth);
        final loaded = pageSize * depth;

        if (measured && iteration == warmups) {
          final observers = await client.getAllObservers();
          counts['observers'] = observers.length;
          counts['watched_keys'] = observers.fold<int>(
            0,
            (sum, observer) => sum + observer.watchedKeys.length,
          );
          counts['cache_records'] = (await client.getCacheKeys()).length;
          counts['root_query_json_bytes'] = utf8
              .encode((await client.getCacheEntry('ROOT_QUERY'))!)
              .length;
          counts['retained_dart_handles'] =
              client.opaqueCacheStats['liveHandles'];
        }

        // A polling cycle that finds nothing new.
        var delivered = watcher.deliveries;
        clock
          ..reset()
          ..start();
        await arm.poll();
        record('idle_poll', clock..stop());
        await Future<void>.delayed(Duration.zero);
        if (watcher.deliveries != delivered) {
          throw StateError('$name: an unchanged poll delivered a list');
        }

        // Another operation changes one field of a row in the middle.
        final index = loaded ~/ 2;
        final target = server.rows[index].id;
        final title = 'renamed $iteration';
        server.titles[target] = title;
        clock
          ..reset()
          ..start();
        await client.writeJsonOperation(
          name: 'Rename',
          variables: {'id': '$target', 'title': title},
          data: {
            'rename': {'id': '$target', 'title': title},
          },
        );
        await watcher.until(
          (rows) =>
              rows.length > index &&
              ((rows[index] as Map)['node'] as Map)['title'] == title,
        );
        record('item_change', clock..stop());

        // The next polling cycle finds a new row at the top.
        var top = server.insertTop();
        var sent = server.requests;
        clock
          ..reset()
          ..start();
        await arm.poll();
        await watcher.until(
          (rows) => rows.length >= loaded && rowId(rows.first) == '$top',
        );
        record('poll_new_top_row', clock..stop());
        consistent(loaded);
        counts['poll_new_top_row_cascade_requests'] = server.requests - sent;

        // A mutation created a row at the top.
        top = server.insertTop();
        sent = server.requests;
        clock
          ..reset()
          ..start();
        await arm.inserted(top);
        await watcher.until(
          (rows) => rows.length >= loaded && rowId(rows.first) == '$top',
        );
        record('insert', clock..stop());
        consistent(loaded);
        counts['insert_requests'] = server.requests - sent;

        // A mutation deleted a row of the first page.
        final gone = server.rows[10].id;
        server.remove(gone);
        sent = server.requests;
        clock
          ..reset()
          ..start();
        await arm.removed(gone);
        await watcher.until(
          (rows) =>
              rows.length >= loaded - 1 &&
              rows.every((row) => rowId(row) != '$gone'),
        );
        record('remove', clock..stop());
        consistent(loaded - 1);
        counts['remove_requests'] = server.requests - sent;
        counts['edits_cache'] = arm.editsCache;
      } finally {
        await arm.close();
        await client.dispose();
      }
    }

    // Requests sent by the polling timers themselves, with nothing changing.
    final arm = create();
    final server = Server(pageSize * (depth + 3));
    final watcher = ListWatcher();
    final client = ShalomRuntimeClient.create(
      schemaSdl: schema,
      link: server,
      config: runtimeConfig(gcInterval: const Duration(hours: 1)),
    );
    for (final document in arm.documents) {
      client.registerOperation(document: document);
    }
    try {
      const interval = Duration(milliseconds: 25);
      arm.open(client, server, watcher, autoRefetch: interval);
      for (var page = 1; page <= depth; page++) {
        if (page > 1) arm.loadNext();
        await watcher.until((rows) => rows.length == pageSize * page);
      }
      await Future<void>.delayed(interval * 2);
      final sent = server.requests;
      final cycles = server.firstPageRequests;
      await Future<void>.delayed(interval * 24);
      counts['timer_window_requests'] = server.requests - sent;
      counts['timer_window_cycles'] = server.firstPageRequests - cycles;
    } finally {
      await arm.close();
      await client.dispose();
    }

    (result['depths'] as Map)['$depth'] = {
      'counts': counts,
      'raw_us': times,
      'median_us': {
        for (final entry in times.entries) entry.key: _median(entry.value),
      },
    };
  }
  print(jsonEncode(result));
  RustLib.dispose();
  exit(0);
}
