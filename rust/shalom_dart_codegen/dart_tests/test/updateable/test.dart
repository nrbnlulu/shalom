import 'dart:async';

import 'package:dart_tests/point.dart';
import 'package:shalom/shalom.dart';
import 'package:shalom/testing.dart';
import 'package:test/test.dart';

import '__graphql__/ChatRoomList.shalom.dart';
import '__graphql__/ChatRoomCards.shalom.dart';
import '__graphql__/MessageCard.shalom.dart';
import '__graphql__/ChatRooms.shalom.dart';
import '__graphql__/Alerts.shalom.dart';
import 'benchmark.dart' show alert, createClient;

class _IdleLink extends GraphQLLink {
  @override
  Stream<GraphQLResponse<GraphQLLinkPayload>> request({
    required Request request,
    HeadersType? headers,
  }) => const Stream.empty();
}

void main() {
  setUpAll(
    () => ShalomRuntimeClient.initFlutterRustBridge(
      nativeLibPath: resolveNativeLibPath(),
    ),
  );
  test(
    'typed snapshots decode only changed occurrences from the first upsert',
    () async {
      final client = createClient();
      addTearDown(client.dispose);
      Future<void> seed(List<int> ids) => client.writeJsonOperation(
        name: 'Alerts',
        data: {
          'alerts': [for (final i in ids) alert(i, 'initial')],
        },
      );
      await seed([0, 1, 100, 1, 2]);
      final events = StreamIterator(const AlertsObservable().observe(client));
      addTearDown(events.cancel);
      Future<ShalomListRef<Alerts_alerts>> next() async {
        expect(
          await events.moveNext().timeout(const Duration(seconds: 3)),
          isTrue,
        );
        return (events.current as GraphQLData<AlertsData>).data.alerts;
      }

      final first = await next();
      void upsert(JsonObject item) {
        pointDecodes = 0;
        expect(client.upsertJsonListItem(target: first, item: item), isTrue);
      }

      upsert(alert(2, 'changed'));
      final second = await next();
      expect(pointDecodes, 1);
      expect(second.last.text, 'changed');
      expect(first.last.text, 'initial');
      for (var i = 0; i < 4; i++) {
        expect(second[i], same(first[i]));
      }
      expect(() => second.clear(), throwsUnsupportedError);
      upsert(alert(2, 'changed'));
      upsert(alert(1, 'duplicate'));
      final third = await next();
      expect([third[1].text, third[3].text], ['duplicate', 'duplicate']);
      expect(third.last, same(second.last));
      upsert(alert(0, 'initial', source: 'renamed'));
      final fourth = await next();
      expect(pointDecodes, 2);
      for (final i in [0, 2]) {
        expect(fourth[i].source.toJson()['name'], 'renamed');
        expect(third[i].source.toJson()['name'], 'source 0');
      }
      expect(fourth[1], same(third[1]));
      upsert(alert(3, 'append'));
      final appended = await next();
      expect(appended.last.id, '3');
      expect(pointDecodes, 1);
      expect(appended[0], same(fourth[0]));
      await seed([2, 0, 1]);
      final reordered = await next();
      expect(reordered.map((e) => e.id), ['2', '0', '1']);
      upsert(alert(2, 'new position'));
      final moved = await next();
      expect(moved.first.text, 'new position');
      expect(moved[1], same(reordered[1]));
      await events.cancel();
      await client.evictOperation(name: 'Alerts');
      await seed([3, 1]);
      final fresh = await const AlertsObservable().observe(client).first;
      expect((fresh as GraphQLData<AlertsData>).data.alerts.map((e) => e.id), [
        '3',
        '1',
      ]);
    },
  );

  test('observed fragment elements stay refs inside an updateable list', () {
    final json = {
      'chatRooms': [
        {
          'id': 'general',
          'messages': [
            {
              r'$MessageCard': {
                '__shalom_observed_ref': {
                  'observable_id': 'MessageCard',
                  'anchor': 'Message:1',
                },
              },
            },
          ],
        },
      ],
    };
    final chatRooms = ChatRoomCardsData.fromShalomValue(shalomJsonValue(json))
        .chatRooms;
    final messages = chatRooms.single.messages!;
    expect(messages, isA<ShalomListRef<MessageCardRef?>>());
    expect(
      messages.single!.toJson()['__shalom_observed_ref']['anchor'],
      'Message:1',
    );
  });
  test(
    'one-shot query strips the directive and returns an addressed empty list',
    () {
      final meta = RequestChatRoomList().getRequestMeta();
      expect(meta.request.query, isNot(contains('@updateable')));
      final chatRooms = meta.parseFn({'chatRooms': []}).chatRooms;
      expect(chatRooms, isA<ShalomListRef<ChatRoomList_chatRooms>>());
      expect(chatRooms.path, ['chatRooms']);
      expect(chatRooms.parentId, isNull);
      expect(chatRooms.operation.operationName, 'ChatRoomList');
      expect(() => chatRooms.clear(), throwsUnsupportedError);
    },
  );

  test(
    'generated read binds nested aliases and variables to the atomic write',
    () async {
      final client = ShalomRuntimeClient.create(
        schemaSdl: 'type Query { chatRooms: [ChatRoom!]!, tags: [String!]! } type ChatRoom { id: ID, messages(kind:String!): [Message] } type Message { id: ID!, text: String! }',
        link: _IdleLink(),
        config: runtimeConfig(gcInterval: const Duration(hours: 1)),
      );
      addTearDown(client.dispose);
      client.registerOperation(
        document: r'query ChatRooms($kind:String!) @updateable @observe { chatRooms { id unread_messages:messages(kind:$kind) { id text } } tags }',
      );
      const seed = {
        'chatRooms': [
          {'id': 'general', 'unread_messages': <JsonObject>[]},
          {'id': 'random', 'unread_messages': null},
        ],
        'tags': ['tag'],
      };
      final cache = CacheProxy(client);
      for (final kind in ['unread', 'read']) {
        await client.writeJsonOperation(
          name: 'ChatRooms',
          variables: {'kind': kind},
          data: seed,
        );
      }
      const vars = ChatRoomsVariables(kind: 'unread');
      final response = await ChatRoomsObservable(variables: vars)
          .observe(client)
          .first;
      final data = (response as GraphQLData<ChatRoomsData>).data;
      final messages = data.chatRooms.first.unread_messages!;
      expect(identical(messages.operation, data.chatRooms.operation), isTrue);
      expect(messages.parentId, 'general');
      expect(messages.path, ['chatRooms', 'unread_messages']);
      expect(messages.operation.variables!.toJsonValue(), {'kind': 'unread'});
      expect(data.chatRooms.last.unread_messages, isNull);
      expect(data.tags, isNot(isA<ShalomListRef>()));
      expect(data.toShalomValue().toJsonValue(), seed);
      expect(data.toJson(), seed);
      final anonymous = ChatRoomsData.fromJson({
        'chatRooms': [
          {'id': null, 'unread_messages': []},
        ],
        'tags': [],
      }, operation$: messages.operation).chatRooms.single.unread_messages!;
      expect(
        client.upsertJsonListItem(
          target: anonymous,
          item: {'id': '3', 'text': 'Missing parent'},
        ),
        isFalse,
      );
      expect(
        cache.upsertJsonListItem(
          target: messages,
          item: {'id': '1', 'text': 'First'},
        ),
        isTrue,
      );
      expect(
        client.upsertJsonListItem(
          target: messages,
          item: {'id': '2', 'text': 'Second'},
        ),
        isTrue,
      );
      expect(messages, isEmpty);
      final now = (await ChatRoomsData.readFrom(cache, variables: vars))!;
      expect(now.chatRooms.first.unread_messages!.map((a) => a!.text), [
        'First',
        'Second',
      ]);
      expect(
        await client.readJsonOperation(
          name: 'ChatRooms',
          variables: {'kind': 'read'},
        ),
        seed,
      );
    },
  );
}
