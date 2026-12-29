import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dart_tests/point.dart';
import 'package:shalom/shalom.dart';

import '__graphql__/Alerts.shalom.dart';

class IdleLink extends GraphQLLink {
  @override
  Stream<GraphQLResponse<GraphQLLinkPayload>> request({
    required Request request,
    HeadersType? headers,
  }) => const Stream.empty();
}

JsonObject alert(int i, String text, {String? source}) => {
  'id': '$i',
  'text': text,
  'location': 'POINT ($i, 42)',
  'source': {
    '__typename': i.isEven ? 'Sensor' : 'Camera',
    'id': '${i % 100}',
    'name': source ?? 'source ${i % 100}',
  },
};

ShalomRuntimeClient createClient() {
  final dir = Directory('test/updateable');
  final client = ShalomRuntimeClient.create(
    schemaSdl: File('${dir.path}/schema.graphql').readAsStringSync(),
    link: IdleLink(),
    config: runtimeConfig(gcInterval: const Duration(hours: 1)),
  );
  client.registerOperation(
    document: File('${dir.path}/operations.graphql')
        .readAsStringSync()
        .split('query ChatRooms')
        .first,
  );
  return client;
}

// Run from dart_tests after generating the updateable use case.
Future<void> main(List<String> args) async {
  await ShalomRuntimeClient.initFlutterRustBridge(nativeLibPath: args.first);
  final samples = int.parse(args[1]);
  for (final n in [100, 3000, 10000]) {
    for (final watchers in [0, 1, 10]) {
      final client = createClient();
      await client.writeJsonOperation(
        name: 'Alerts',
        data: {'alerts': List.generate(n, (i) => alert(i, 'initial'))},
      );
      final subs = <StreamSubscription<dynamic>>[];
      var ready = Completer<void>();
      var remaining = watchers;
      var index = 0;
      var text = 'initial';
      for (var w = 0; w < watchers; w++) {
        subs.add(
          const AlertsObservable().observe(client).listen((event) {
            final rows = (event as GraphQLData<AlertsData>).data.alerts;
            if (rows[index].text != text || --remaining < 0) {
              throw StateError('bad delivery');
            }
            if (remaining == 0) ready.complete();
          }),
        );
      }
      if (watchers > 0) await ready.future.timeout(const Duration(seconds: 30));
      final sync = <int>[], total = <int>[], tail = <int>[];
      var decodes = 0;
      for (var i = -4; i <= samples; i++) {
        index = i == samples ? n : (i % 5) * (n ~/ 5);
        text = 'revision $i';
        final item = alert(index, text);
        ready = Completer<void>();
        remaining = watchers;
        pointDecodes = 0;
        final clock = Stopwatch()..start();
        if (!client.upsertJsonListItem(
          name: 'Alerts',
          path: ['alerts'],
          item: item,
        )) {
          throw StateError('missing list');
        }
        final elapsed = clock.elapsedMicroseconds;
        if (watchers > 0) {
          await ready.future.timeout(const Duration(seconds: 30));
        }
        final end = clock.elapsedMicroseconds;
        if (i >= 0 && i < samples) {
          sync.add(elapsed);
          total.add(end);
          tail.add(end - elapsed);
          decodes += pointDecodes;
        }
        if (i == samples) {
          List<int> stats(List<int> times) {
            times.sort();
            return [
              for (final q in [.5, .95]) times[(samples * q).ceil() - 1],
            ];
          }

          print(
            jsonEncode({
              'n': n,
              'watchers': watchers,
              'sync': stats(sync),
              'total': stats(total),
              'tail': stats(tail),
              'decodes': decodes / samples,
              'append': end,
              'appendDecodes': pointDecodes,
            }),
          );
        }
        client.upsertJsonListItem(name: 'Alerts', path: ['alerts'], item: item);
        await Future<void>.delayed(Duration.zero);
      }
      for (final sub in subs) {
        await sub.cancel();
      }
      client.dispose();
    }
  }
  exit(0);
}
