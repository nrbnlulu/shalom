import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_tests/fragment/__graphql__/PetWidget.shalom.dart';
import 'package:flutter_tests/graphql/__graphql__/shalom_init.shalom.dart'
    show registerShalomDefinitions, ShalomProvider;
import 'package:flutter_tests/query/user_widget.dart';
import 'package:flutter_tests/query/__graphql__/UserWidget.widget.shalom.dart';
import 'package:flutter_tests/shared_fragment_subscription/__graphql__/ShelterSubscription.widget.shalom.dart';
import 'package:flutter_tests/shared_fragment_subscription/shelter_subscription.dart';
import 'package:shalom/shalom.dart';
import 'helpers/test_env.dart';

/// Gives every request its own stream, answered by the test.
class _Link extends GraphQLLink {
  final requests = <Request>[];
  final _streams = <StreamController<GraphQLResponse<GraphQLLinkPayload>>>[];

  @override
  Stream<GraphQLResponse<GraphQLLinkPayload>> request({
    required Request request,
    HeadersType? headers,
  }) {
    requests.add(request);
    final controller = StreamController<GraphQLResponse<GraphQLLinkPayload>>();
    _streams.add(controller);
    return controller.stream;
  }

  void answer(GraphQLResponse<GraphQLLinkPayload> response) =>
      _streams.last.add(response);
}

GraphQLResponse<GraphQLLinkPayload> _user(String id, String name) =>
    GraphQLData(
      data: DartGraphQLLinkPayload(
        data: {
          'user': {'id': id, 'name': name},
        },
      ),
    );

GraphQLResponse<GraphQLLinkPayload> _animal(String typename) => GraphQLData(
  data: DartGraphQLLinkPayload(
    data: {
      'shelterAnimals': {
        '__typename': typename,
        'id': '1',
        if (typename == 'Dog') ...{'name': 'Rex', 'breed': 'Collie'},
      },
    },
  ),
);

const _denied = GraphQLError<GraphQLLinkPayload>(
  errors: [
    {'message': 'denied'},
  ],
);

const _offline = LinkExceptionResponse<GraphQLLinkPayload>([
  ShalomTransportException(message: 'offline', code: 'OFFLINE'),
]);

String _reason(Object error) => switch (error) {
  GraphQLError(:final errors) => '${errors.single['message']}',
  LinkExceptionResponse(:final errors) =>
    (errors.single as ShalomTransportException).code,
  _ => '$error',
};

/// Overrides what every generated widget had before, and nothing else.
class _PlainUser extends $UserWidget {
  const _PlainUser({required super.variables, super.executionPolicy});

  @override
  Widget buildLoading(BuildContext context) => const Text('loading');

  @override
  Widget buildError(BuildContext context, Object error) =>
      Text('error ${_reason(error)}');

  @override
  Widget buildData(BuildContext context, UserWidgetData data) =>
      Text('name ${data.user?.name}');
}

class _PlainShelter extends $ShelterSubscription {
  const _PlainShelter({super.retryDelay});

  @override
  Widget buildLoading(BuildContext context) => const Text('loading');

  @override
  Widget buildError(BuildContext context, Object error) =>
      Text('error ${_reason(error)}');

  @override
  Widget buildData(BuildContext context, ShelterSubscriptionData data) =>
      Text('animal ${data.shelterAnimals.$__typename}');
}

class _PlainPet extends $PetWidget {
  const _PlainPet({required super.ref});

  @override
  Widget buildLoading(BuildContext context) => const Text('loading');

  @override
  Widget buildError(BuildContext context, Object error) =>
      Text('error ${_reason(error)}');

  @override
  Widget buildData(BuildContext context, PetWidgetData data) =>
      Text('pet ${data.name}');
}

/// Opts in and shows exactly what `buildState` receives.
class _StateUser extends _PlainUser {
  const _StateUser({required super.variables, super.executionPolicy});

  @override
  Widget buildState(
    BuildContext context, {
    required UserWidgetData? data,
    required Object? error,
    required bool fromPreviousVariables,
  }) => Text(
    'data=${data?.user?.name} '
    'error=${error == null ? null : _reason(error)} '
    'previous=$fromPreviousVariables',
  );
}

class _StateShelter extends _PlainShelter {
  const _StateShelter({super.retryDelay});

  @override
  Widget buildState(
    BuildContext context, {
    required ShelterSubscriptionData? data,
    required Object? error,
    required bool fromPreviousVariables,
  }) => Text(
    'data=${data?.shelterAnimals.$__typename} '
    'error=${error == null ? null : _reason(error)} '
    'previous=$fromPreviousVariables',
  );
}

/// The example from the docs: keep the rows and add a notice.
class _NoticeUser extends _PlainUser {
  const _NoticeUser({required super.variables});

  @override
  Widget buildState(
    BuildContext context, {
    required UserWidgetData? data,
    required Object? error,
    required bool fromPreviousVariables,
  }) {
    if (data == null) {
      return super.buildState(
        context,
        data: data,
        error: error,
        fromPreviousVariables: fromPreviousVariables,
      );
    }
    return Column(
      children: [
        if (fromPreviousVariables)
          const Text('loading new rows')
        else if (error != null)
          const Text('refresh failed'),
        buildData(context, data),
      ],
    );
  }
}

class _Screen {
  _Screen(this.tester, this.client, this.link);
  final WidgetTester tester;
  final ShalomRuntimeClient client;
  final _Link link;

  // The client's streams and timers must not belong to the fake clock.
  Future<void> show(Widget widget) => tester.runAsync(
    () => tester.pumpWidget(
      ShalomProvider(
        client: client,
        child: Directionality(textDirection: TextDirection.ltr, child: widget),
      ),
    ),
  );

  List<String> get texts => [
    for (final text in tester.widgetList<Text>(find.byType(Text))) text.data!,
  ];

  String get text => texts.join(' | ');

  Future<void> _until(bool Function() done, String what) async {
    for (var i = 0; i < 300 && !done(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    if (!done()) fail('Timed out waiting for $what; showing "$text"');
  }

  Future<void> shows(String expected) =>
      _until(() => text == expected, '"$expected"');

  Future<void> requested(int count) =>
      _until(() => link.requests.length == count, 'request $count');

  /// Answers the latest request and waits for what the widget then shows.
  Future<void> answer(
    GraphQLResponse<GraphQLLinkPayload> response,
    String expected,
  ) async {
    await tester.runAsync(() async => link.answer(response));
    await shows(expected);
  }

  /// Writes a pet into the cache, as another operation would.
  Future<void> writePet(String id, String name) => tester.runAsync(
    () => CacheProxy(client).writeFragment(
      data: PetWidgetData(id: id, name: name),
    ),
  );

  Future<void> deletePet(String id) => tester.runAsync(() => client.delete(id));

  /// Lets a response that should change nothing arrive.
  Future<void> settle() async {
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
  }

  /// Requests the observed query again, as a refresh does.
  Future<void> refetch() async {
    final next = link.requests.length + 1;
    await tester.runAsync(() => client.evictOperation(name: 'UserWidget'));
    await requested(next);
  }
}

void main() {
  setUpAll(initTestEnv);

  /// Runs [body] and unmounts before the client is disposed.
  Future<void> run(
    WidgetTester tester,
    Future<void> Function(_Screen screen) body,
  ) async {
    final link = _Link();
    final client = ShalomRuntimeClient.create(
      schemaSdl: loadSchemaSdl(),
      link: link,
      config: runtimeConfig(gcInterval: const Duration(hours: 1)),
    );
    registerShalomDefinitions(client);
    try {
      await body(_Screen(tester, client, link));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(client.dispose);
    }
  }

  const one = UserWidgetVariables(id: '1');
  const two = UserWidgetVariables(id: '2');
  const three = UserWidgetVariables(id: '3');
  const four = UserWidgetVariables(id: '4');

  group('a widget that overrides only the three original builders', () {
    testWidgets('query: shows what it showed before in every state', (
      tester,
    ) async {
      await run(tester, (screen) async {
        // First load.
        await screen.show(const _PlainUser(variables: one));
        expect(screen.text, 'loading');
        // Data.
        await screen.answer(_user('1', 'Alice'), 'name Alice');
        // An error after data replaces the data.
        await screen.refetch();
        await screen.answer(_denied, 'error denied');
        // Recovered, with the data it had before the error.
        await screen.refetch();
        await screen.answer(_user('1', 'Alice'), 'name Alice');
        await screen.refetch();
        await screen.answer(_offline, 'error OFFLINE');
        // New variables while an error is shown: the error stays.
        await screen.show(const _PlainUser(variables: two));
        await screen.requested(5);
        expect(screen.text, 'error OFFLINE');
        await screen.answer(_user('2', 'Bob'), 'name Bob');
        // New variables while data is shown: the data stays.
        await screen.show(const _PlainUser(variables: three));
        await screen.requested(6);
        expect(screen.text, 'name Bob');
        // The new variables fail.
        await screen.answer(_denied, 'error denied');
        // New variables while an error without data is shown.
        await screen.show(const _PlainUser(variables: four));
        await screen.requested(7);
        expect(screen.text, 'error denied');
        await screen.answer(_user('4', 'Dan'), 'name Dan');
        // The same variables observed again with other settings.
        await screen.show(
          const _PlainUser(variables: four, executionPolicy: .networkFirst),
        );
        await screen.requested(8);
        expect(screen.text, 'name Dan');
      });
    });

    testWidgets('query: an error with no data, then data', (tester) async {
      await run(tester, (screen) async {
        await screen.show(const _PlainUser(variables: one));
        await screen.requested(1);
        await screen.answer(_offline, 'error OFFLINE');
        await screen.refetch();
        await screen.answer(_user('1', 'Alice'), 'name Alice');
      });
    });

    testWidgets('subscription: an error after data replaces the data', (
      tester,
    ) async {
      await run(tester, (screen) async {
        await screen.show(
          const _PlainShelter(
            retryDelay: RetryDelay.after(Duration(milliseconds: 20)),
          ),
        );
        expect(screen.text, 'loading');
        await screen.requested(1);
        await screen.answer(_animal('Dog'), 'animal Dog');
        await screen.answer(_offline, 'error OFFLINE');
        await screen.requested(2);
        await screen.answer(_animal('Cat'), 'animal Cat');
      });
    });

    testWidgets('the checked-in UserWidget and ShelterSubscription build', (
      tester,
    ) async {
      await run(tester, (screen) async {
        await screen.show(const UserWidget(variables: one));
        await screen.requested(1);
        await screen.answer(_user('1', 'Alice'), 'name: Alice');
        await screen.show(const ShelterSubscription());
        await screen.requested(2);
        await screen.answer(_animal('Dog'), 'Dog');
      });
    });

    testWidgets('fragment: shows what it showed before in every state', (
      tester,
    ) async {
      await run(tester, (screen) async {
        await screen.writePet('1', 'Rex');
        await screen.writePet('2', 'Bella');
        // Nothing in the cache for the ref.
        await screen.show(_PlainPet(ref: PetWidgetRef.fromId('9')));
        await screen.settle();
        expect(screen.text, 'loading');
        // Data, and a later change of it.
        await screen.show(_PlainPet(ref: PetWidgetRef.fromId('1')));
        await screen.shows('pet Rex');
        await screen.writePet('1', 'Max');
        await screen.shows('pet Max');
        // The entity is deleted: the error replaces the data.
        await screen.deletePet('1');
        await screen.shows('error entity deleted: Pet:1');
        // Another ref while an error is shown: the error stays.
        await screen.show(_PlainPet(ref: PetWidgetRef.fromId('9')));
        await screen.settle();
        expect(screen.text, 'error entity deleted: Pet:1');
        await screen.show(_PlainPet(ref: PetWidgetRef.fromId('2')));
        await screen.shows('pet Bella');
        // Another ref while data is shown: the data of the other ref stays.
        await screen.show(_PlainPet(ref: PetWidgetRef.fromId('9')));
        await screen.settle();
        expect(screen.text, 'pet Bella');
      });
    });

    testWidgets(
      'fragment scope: three callbacks, with and without errorBuilder',
      (tester) async {
        await run(tester, (screen) async {
          await screen.writePet('1', 'Rex');
          Widget data(BuildContext context, PetWidgetData pet) =>
              Text('pet ${pet.name}');
          Widget scopes(String id) => Column(
            children: [
              PetWidgetScope(ref: PetWidgetRef.fromId(id), builder: data),
              PetWidgetScope(
                ref: PetWidgetRef.fromId(id),
                builder: data,
                loadingBuilder: (_) => const Text('loading'),
                errorBuilder: (_, error) => Text('error ${_reason(error)}'),
              ),
            ],
          );
          // Without a loadingBuilder the first scope builds nothing.
          await screen.show(scopes('9'));
          await screen.settle();
          expect(screen.text, 'loading');
          await screen.show(scopes('1'));
          await screen.shows('pet Rex | pet Rex');
          // Without an errorBuilder the first scope keeps building the data.
          await screen.deletePet('1');
          await screen.shows('pet Rex | error entity deleted: Pet:1');
        });
      },
    );
  });

  group('buildState receives', () {
    testWidgets('query: held data with the error, and whose data it is', (
      tester,
    ) async {
      await run(tester, (screen) async {
        // First load.
        await screen.show(const _StateUser(variables: one));
        expect(screen.text, 'data=null error=null previous=false');
        // Data.
        await screen.answer(
          _user('1', 'Alice'),
          'data=Alice error=null previous=false',
        );
        // An error after data for the same variables: both.
        await screen.refetch();
        await screen.answer(_denied, 'data=Alice error=denied previous=false');
        // Recovered, with the data it had before the error.
        await screen.refetch();
        await screen.answer(
          _user('1', 'Alice'),
          'data=Alice error=null previous=false',
        );
        await screen.refetch();
        await screen.answer(
          _offline,
          'data=Alice error=OFFLINE previous=false',
        );
        // Variables changed and loading: what is held is marked as previous.
        await screen.show(const _StateUser(variables: two));
        await screen.requested(5);
        expect(screen.text, 'data=Alice error=OFFLINE previous=true');
        await screen.answer(
          _user('2', 'Bob'),
          'data=Bob error=null previous=false',
        );
        await screen.show(const _StateUser(variables: three));
        await screen.requested(6);
        expect(screen.text, 'data=Bob error=null previous=true');
        // Variables changed and failed: the previous data is not handed over
        // with an error that belongs to other variables.
        await screen.answer(_denied, 'data=null error=denied previous=false');
        // Variables changed while an error without data is held.
        await screen.show(const _StateUser(variables: four));
        await screen.requested(7);
        expect(screen.text, 'data=null error=denied previous=true');
        await screen.answer(
          _user('4', 'Dan'),
          'data=Dan error=null previous=false',
        );
        // The same variables observed again are not previous variables.
        await screen.show(
          const _StateUser(variables: four, executionPolicy: .networkFirst),
        );
        await screen.requested(8);
        expect(screen.text, 'data=Dan error=null previous=false');
        // An error for them keeps their data.
        await screen.answer(_denied, 'data=Dan error=denied previous=false');
      });
    });

    testWidgets('query: nothing marked as previous when nothing is held', (
      tester,
    ) async {
      await run(tester, (screen) async {
        await screen.show(const _StateUser(variables: one));
        await screen.requested(1);
        await screen.show(const _StateUser(variables: two));
        await screen.requested(2);
        expect(screen.text, 'data=null error=null previous=false');
        // An error with no data.
        await screen.answer(_offline, 'data=null error=OFFLINE previous=false');
      });
    });

    testWidgets('query: going back to the variables the data belongs to', (
      tester,
    ) async {
      await run(tester, (screen) async {
        await screen.show(
          const _StateUser(variables: one, executionPolicy: .networkFirst),
        );
        await screen.requested(1);
        await screen.answer(
          _user('1', 'Alice'),
          'data=Alice error=null previous=false',
        );
        await screen.show(
          const _StateUser(variables: two, executionPolicy: .networkFirst),
        );
        await screen.requested(2);
        expect(screen.text, 'data=Alice error=null previous=true');
        await screen.show(
          const _StateUser(variables: one, executionPolicy: .networkFirst),
        );
        await screen.requested(3);
        expect(screen.text, 'data=Alice error=null previous=false');
      });
    });

    testWidgets('subscription: held data with the error', (tester) async {
      await run(tester, (screen) async {
        await screen.show(
          const _StateShelter(
            retryDelay: RetryDelay.after(Duration(milliseconds: 20)),
          ),
        );
        expect(screen.text, 'data=null error=null previous=false');
        await screen.requested(1);
        await screen.answer(
          _animal('Dog'),
          'data=Dog error=null previous=false',
        );
        await screen.answer(_offline, 'data=Dog error=OFFLINE previous=false');
        await screen.requested(2);
        await screen.answer(
          _animal('Cat'),
          'data=Cat error=null previous=false',
        );
      });
    });

    testWidgets('the docs example keeps the rows and adds a notice', (
      tester,
    ) async {
      await run(tester, (screen) async {
        await screen.show(const _NoticeUser(variables: one));
        expect(screen.texts, ['loading']);
        await screen.answer(_user('1', 'Alice'), 'name Alice');
        await screen.refetch();
        await screen.answer(_denied, 'refresh failed | name Alice');
        await screen.refetch();
        await screen.answer(_user('1', 'Alicia'), 'name Alicia');
        await screen.show(const _NoticeUser(variables: two));
        await screen.requested(4);
        expect(screen.texts, ['loading new rows', 'name Alicia']);
        // The new variables fail: no rows of other variables under the error.
        await screen.answer(_offline, 'error OFFLINE');
      });
    });
  });
}
