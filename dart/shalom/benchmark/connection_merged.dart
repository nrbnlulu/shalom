// One `@connection` query: the cache holds one merged edge list and a single
// observer receives it as pages load.
import 'dart:async';

import 'package:shalom/shalom.dart';

import 'connection_fixture.dart';

class MergedArm implements Arm {
  late ShalomRuntimeClient _client;
  late Server _server;
  StreamSubscription<GraphQLResponse<Data>>? _observer;
  static const _variables = <String, dynamic>{'first': pageSize};

  @override
  String get name => 'connection';

  @override
  bool get editsCache => true;

  @override
  List<String> get documents => [
    'query Sites(\$first: Int!, \$after: String) { '
        'sites(first: \$first, after: \$after) @connection { $selection } }',
  ];

  @override
  void open(
    ShalomRuntimeClient client,
    Server server,
    ListWatcher watcher, {
    Duration? autoRefetch,
  }) {
    _client = client;
    _server = server;
    _observer = client
        .request<Data>(
          name: 'Sites',
          jsonVariables: _variables,
          decoder: Data.decode,
          jsonDecoder: Data.new,
          executionPolicy: .cacheFirst,
          autoRefetch: autoRefetch,
        )
        .listen((event) {
          if (event case GraphQLData(:final data)) {
            watcher.deliver((data.json['sites'] as Map)['edges'] as List);
          }
        });
  }

  @override
  void loadNext() {
    unawaited(
      _client.fetchNextPage(name: 'Sites', jsonVariables: _variables).then((
        response,
      ) {
        if (response is! GraphQLData<bool> || !response.data) {
          throw StateError('The next page was not loaded: $response');
        }
      }),
    );
  }

  // The list has one timer, and it refetches the first page.
  @override
  Future<void> poll() => _client.writeJsonOperation(
    name: 'Sites',
    variables: _variables,
    data: _server.response(null),
  );

  @override
  Future<void> inserted(int id) async {
    if (!_client.insertJsonConnectionEdge(
      name: 'Sites',
      variables: _variables,
      edge: _server.edgeOf(id),
    )) {
      throw StateError('The list is not loaded');
    }
  }

  @override
  Future<void> removed(int id) async {
    if (!_client.removeConnectionNode(
      name: 'Sites',
      variables: _variables,
      id: '$id',
    )) {
      throw StateError('The row is not listed');
    }
  }

  @override
  Future<void> close() async => _observer?.cancel();
}

Future<void> main(List<String> args) => runArm(MergedArm.new, args);
