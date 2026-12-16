import 'dart:async';
import 'dart:io';

import 'package:shalom/shalom.dart';

class Idle extends GraphQLLink {
  @override
  Stream<GraphQLResponse<GraphQLLinkPayload>> request({
    required Request request,
    HeadersType? headers,
  }) => const Stream.empty();
}

class Data implements StreamCompat {
  final JsonObject json;
  const Data(this.json);
}

JsonObject row(int index, int revision) => {
  'id': '$index',
  'updateTime': DateTime.utc(2026, 12, 16, 0, 0, revision).toIso8601String(),
  'title': 'revision $revision',
  'tags': ['tag', 'region-${index % 10}'],
  'owner': {'id': 'owner-${index % 100}', 'name': 'owner ${index % 100}'},
};

Future<void> main(List<String> args) async {
  await ShalomRuntimeClient.initFlutterRustBridge(nativeLibPath: args.first);
  final mode = args[1];
  final client = ShalomRuntimeClient.create(
    schemaSdl: 'type Query {alerts:[Alert!]!} type Alert {id:ID!,updateTime:String!,title:String!,tags:[String!]!,owner:Owner!} type Owner{id:ID!,name:String!}',
    link: Idle(),
    config: runtimeConfig(gcInterval: const Duration(hours: 1)),
  );
  client.registerOperation(
    document: 'query Alerts {alerts{id updateTime title tags owner{id name}}}',
  );
  await client.writeJsonOperation(
    name: 'Alerts',
    data: {
      'alerts': [for (var i = 0; i < 1000; i++) row(i, 0)],
    },
  );
  final observer = StreamIterator(
    client.request<Data>(
      name: 'Alerts',
      decoder: (value) => Data(value.toJsonValue() as JsonObject),
      jsonDecoder: Data.new,
      executionPolicy: .cacheFirst,
    ),
  );
  await observer.moveNext();
  Future<void> expectDelivery(int index, int revision) async {
    if (!await observer.moveNext().timeout(const Duration(seconds: 5))) {
      throw StateError('missing delivery');
    }
    final list =
        (observer.current as GraphQLData<Data>).data.json['alerts'] as List;
    if (list.length != 1000 || list[index]['title'] != 'revision $revision') {
      throw StateError('incorrect delivery');
    }
  }

  Future<void> rewrite(List<JsonObject> deltas) async {
    final value = (await client.readJsonOperation(name: 'Alerts'))!;
    final items = value['alerts'] as List;
    for (final delta in deltas) {
      final index = items.indexWhere((item) => item['id'] == delta['id']);
      items[index] = delta;
    }
    await client.writeJsonOperation(name: 'Alerts', data: value);
  }

  final samples = <int>[];
  for (var revision = 1; revision <= 10; revision++) {
    final batch = [for (var i = 990; i < 1000; i++) row(i, revision)];
    final timer = Stopwatch()..start();
    switch (mode) {
      case 'individual':
        for (var i = 0; i < batch.length; i++) {
          await rewrite([batch[i]]);
          await expectDelivery(990 + i, revision);
        }
      case 'rewrite':
        await rewrite(batch);
        await expectDelivery(999, revision);
      case 'delta':
        if (!client.upsertJsonQueryList(
          name: 'Alerts',
          field: 'alerts',
          items: batch,
          timestampField: 'updateTime',
        )) {
          throw StateError('missing list');
        }
        await expectDelivery(999, revision);
      default:
        throw ArgumentError(mode);
    }
    if (revision > 3) samples.add(timer.elapsedMicroseconds);
  }
  print('$mode $samples');
  await observer.cancel();
  await client.dispose();
  RustLib.dispose();
  exit(0);
}
