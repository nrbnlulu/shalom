// Baseline: how a paginated connection has to be shown without `@connection`.
// One registered query per loaded page, each with its own observer and its
// own `after` variable. The next page is the query whose `after` is the end
// cursor of the page before it, so a moved cursor makes it a different query.
import 'dart:async';

import 'package:shalom/shalom.dart';

import 'connection_fixture.dart';

class _Page {
  final String? after;
  StreamSubscription<GraphQLResponse<Data>>? observer;
  JsonObject? data;
  _Page(this.after);

  JsonObject get info => (data!['sites'] as Map)['pageInfo'] as JsonObject;
}

class PerPageArm implements Arm {
  late ShalomRuntimeClient _client;
  late Server _server;
  late ListWatcher _watcher;
  Duration? _autoRefetch;
  final _pages = <_Page>[];
  int _requested = 1;

  @override
  String get name => 'per_page';

  @override
  bool get editsCache => false;

  @override
  List<String> get documents => [
    'query SitesPage(\$first: Int!, \$after: String) { '
        'sites(first: \$first, after: \$after) { $selection } }',
  ];

  JsonObject _variables(String? after) => {'first': pageSize, 'after': ?after};

  @override
  void open(
    ShalomRuntimeClient client,
    Server server,
    ListWatcher watcher, {
    Duration? autoRefetch,
  }) {
    _client = client;
    _server = server;
    _watcher = watcher;
    _autoRefetch = autoRefetch;
    _mount(null);
  }

  void _mount(String? after) {
    final page = _Page(after);
    _pages.add(page);
    page.observer = _client
        .request<Data>(
          name: 'SitesPage',
          jsonVariables: _variables(after),
          decoder: Data.decode,
          jsonDecoder: Data.new,
          executionPolicy: .cacheFirst,
          autoRefetch: _autoRefetch,
        )
        .listen((event) {
          if (event case GraphQLData(:final data)) _loaded(page, data.json);
        });
  }

  void _loaded(_Page page, JsonObject data) {
    final index = _pages.indexOf(page);
    if (index < 0) return;
    page.data = data;
    final end = page.info['endCursor'] as String?;
    final next = index + 1;
    // The cursor moved: the page after this one is now another query.
    if (next < _pages.length && _pages[next].after != end) {
      for (final stale in _pages.sublist(next)) {
        unawaited(stale.observer!.cancel());
      }
      _pages.length = next;
    }
    _mountNext();
    _publish();
  }

  void _mountNext() {
    final last = _pages.last;
    if (_pages.length < _requested &&
        last.data != null &&
        last.info['hasNextPage'] == true) {
      _mount(last.info['endCursor'] as String?);
    }
  }

  // The screen keeps its previous list until every requested page is back.
  void _publish() {
    if (_pages.any((page) => page.data == null)) return;
    if (_pages.length < _requested && _pages.last.info['hasNextPage'] == true) {
      return;
    }
    _watcher.deliver([
      for (final page in _pages)
        ...(page.data!['sites'] as Map)['edges'] as List,
    ]);
  }

  @override
  void loadNext() {
    _requested++;
    _mountNext();
  }

  @override
  Future<void> poll() async {
    // Every page has its own timer and refetches with its own cursor.
    for (final after in [for (final page in _pages) page.after]) {
      await _client.writeJsonOperation(
        name: 'SitesPage',
        variables: _variables(after),
        data: _server.response(after),
      );
    }
  }

  // List items without an `id` cannot be edited in place. Invalidating
  // refetches every loaded page.
  @override
  Future<void> inserted(int id) => _client.evictOperation(name: 'SitesPage');

  @override
  Future<void> removed(int id) => _client.evictOperation(name: 'SitesPage');

  @override
  Future<void> close() async {
    for (final page in _pages) {
      await page.observer?.cancel();
    }
  }
}

Future<void> main(List<String> args) => runArm(PerPageArm.new, args);
