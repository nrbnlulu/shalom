import 'package:shalom/shalom.dart';
import 'package:shalom/testing.dart';
import 'package:test/test.dart';

import '__graphql__/ChatRoomList.shalom.dart';
import '__graphql__/ChatRoomCards.shalom.dart';
import '__graphql__/MessageCard.shalom.dart';
import '__graphql__/ChatRooms.shalom.dart';

class _IdleLink extends GraphQLLink {
  @override
  Stream<GraphQLResponse<GraphQLLinkPayload>> request({
    required Request request,
    HeadersType? headers,
  }) => const Stream.empty();
}

void main() {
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
      await ShalomRuntimeClient.initFlutterRustBridge(
        nativeLibPath: resolveNativeLibPath(),
      );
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
