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
import 'package:shalom_flutter/shalom_flutter.dart';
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

/// What a state holds, written the same way for every data type.
String _describe<T>(ShalomDataState<T> state, String Function(T data) name) =>
    switch (state) {
      ShalomLoading() => 'loading',
      ShalomLoaded(:final data) => 'loaded ${name(data)}',
      ShalomFailed(:final failure) => 'failed ${_kind(failure)}',
      ShalomFailedWithData(:final data, :final failure) =>
        'failed ${_kind(failure)} with ${name(data)}',
      ShalomLoadingWithPrevious(:final previous) =>
        'previous(${_describe(previous, name)})',
    };

/// Exhaustive without a default: a failure is one of these two.
String _kind(GraphQLFailure failure) => switch (failure) {
  GraphQLError(:final errors) => 'graphql:${errors.single['message']}',
  LinkExceptionResponse(:final errors) =>
    'link:${(errors.single as ShalomTransportException).code}',
};

/// Opts in and shows exactly what `buildState` receives.
class _StateUser extends _PlainUser {
  const _StateUser({required super.variables, super.executionPolicy});

  @override
  Widget buildState(
    BuildContext context,
    ShalomDataState<UserWidgetData> state,
  ) => Text(_describe(state, (data) => '${data.user?.name}'));
}

class _StateShelter extends _PlainShelter {
  const _StateShelter({super.retryDelay});

  @override
  Widget buildState(
    BuildContext context,
    ShalomDataState<ShelterSubscriptionData> state,
  ) => Text(_describe(state, (data) => data.shelterAnimals.$__typename));
}

class _StatePet extends _PlainPet {
  const _StatePet({required super.ref});

  @override
  Widget buildState(
    BuildContext context,
    ShalomDataState<PetWidgetData> state,
  ) => Text(_describe(state, (data) => data.name));
}

/// The widget example from the docs: keep the rows and add a notice.
class _NoticeUser extends _PlainUser {
  const _NoticeUser({required super.variables});

  @override
  Widget buildState(
    BuildContext context,
    ShalomDataState<UserWidgetData> state,
  ) => switch (state) {
    ShalomFailedWithData(:final data) => Column(
      children: [const Text('refresh failed'), buildData(context, data)],
    ),
    _ => super.buildState(context, state),
  };
}

/// The same, and a notice while new variables load.
class _PreviousUser extends _PlainUser {
  const _PreviousUser({required super.variables});

  @override
  Widget buildState(
    BuildContext context,
    ShalomDataState<UserWidgetData> state,
  ) => switch (state) {
    ShalomFailedWithData(:final data) => Column(
      children: [const Text('refresh failed'), buildData(context, data)],
    ),
    ShalomLoadingWithPrevious(:final previous) => Column(
      children: [const Text('loading new rows'), buildState(context, previous)],
    ),
    _ => super.buildState(context, state),
  };
}

/// The non-generic mixin of the t5hob app, with one `buildState` for every
/// widget it is mixed into. It does not know the data type.
mixin class _AppMixin {
  Widget buildLoading(BuildContext context) => const Text('app loading');

  Widget buildError(BuildContext context, Object error) =>
      Text('app error ${_reason(error)}');

  Widget buildState(BuildContext context, ShalomDataState<Object?> state) {
    final widget = this as ShalomDataBuilders<Object?>;
    return switch (state) {
      ShalomFailedWithData(:final data) => Column(
        children: [
          const Text('refresh failed'),
          widget.buildData(context, data),
        ],
      ),
      _ => widget.buildDefaultState(context, state),
    };
  }
}

class _AppUser extends $UserWidget with _AppMixin {
  const _AppUser({required super.variables});

  @override
  Widget buildData(BuildContext context, UserWidgetData data) =>
      Text('name ${data.user?.name}');
}

class _AppShelter extends $ShelterSubscription with _AppMixin {
  const _AppShelter({super.retryDelay});

  @override
  Widget buildData(BuildContext context, ShelterSubscriptionData data) =>
      Text('animal ${data.shelterAnimals.$__typename}');
}

class _AppPet extends $PetWidget with _AppMixin {
  const _AppPet({required super.ref});

  @override
  Widget buildData(BuildContext context, PetWidgetData data) =>
      Text('pet ${data.name}');
}

/// The mixin as the t5hob app has it today, without `buildState`.
mixin class _OldAppMixin {
  Widget buildLoading(BuildContext context) => const Text('app loading');

  Widget buildError(BuildContext context, Object error) =>
      Text('app error ${_reason(error)}');
}

class _OldAppUser extends $UserWidget with _OldAppMixin {
  const _OldAppUser({required super.variables});

  @override
  Widget buildData(BuildContext context, UserWidgetData data) =>
      Text('name ${data.user?.name}');
}

/// The generic mixin as the t5hob app has it today, without `buildState`.
mixin _OldPageQuery<TData, TItem> {
  TItem page(TData data);

  Widget buildLoading(BuildContext context) => const Text('page loading');

  Widget buildError(BuildContext context, Object error) =>
      Text('page failed ${_reason(error)}');

  Widget buildData(BuildContext context, TData data) =>
      Text('page ${page(data)}');
}

class _OldPageUser extends $UserWidget
    with _OldPageQuery<UserWidgetData, String?> {
  const _OldPageUser({required super.variables});

  @override
  String? page(UserWidgetData data) => data.user?.name;
}

/// The generic mixin of the t5hob app. It declares the three builders itself
/// and has no `on` clause, so its `buildState` cannot call super.
mixin _PageQuery<TData, TItem> {
  TItem page(TData data);

  Widget buildLoading(BuildContext context) => const Text('page loading');

  Widget buildError(BuildContext context, Object error) =>
      Text('page failed ${_reason(error)}');

  Widget buildData(BuildContext context, TData data) =>
      Text('page ${page(data)}');

  Widget buildState(BuildContext context, ShalomDataState<TData> state) =>
      switch (state) {
        ShalomLoading() => buildLoading(context),
        ShalomLoaded(:final data) => buildData(context, data),
        ShalomFailed(:final failure) => buildError(context, failure),
        ShalomFailedWithData(:final data, :final failure) => Text(
          'page ${page(data)} stale after ${_kind(failure)}',
        ),
        ShalomLoadingWithPrevious(:final previous) => buildState(
          context,
          previous,
        ),
      };
}

class _PageUser extends $UserWidget with _PageQuery<UserWidgetData, String?> {
  const _PageUser({required super.variables});

  @override
  String? page(UserWidgetData data) => data.user?.name;
}

/// A generic mixin with an `on` clause can call super. Its type argument is
/// inferred where it is applied.
mixin _KeepsRows<TData> on ShalomDataBuilders<TData> {
  @override
  Widget buildState(BuildContext context, ShalomDataState<TData> state) =>
      switch (state) {
        ShalomFailedWithData(:final data) => Column(
          children: [const Text('refresh failed'), buildData(context, data)],
        ),
        _ => super.buildState(context, state),
      };
}

class _KeepsRowsUser extends _PlainUser with _KeepsRows {
  const _KeepsRowsUser({required super.variables});
}

class _Screen {
  _Screen(this.tester, this.client, this.link);
  final WidgetTester tester;
  final ShalomRuntimeClient client;
  final _Link link;

  // The client's streams and timers must not belong to the fake clock.
  //
  // A widget subscribes in the zone it is first built in. [uncaught] receives
  // what that subscription does not handle.
  Future<void> show(Widget widget, {void Function(Object error)? uncaught}) {
    Future<void> pump() => tester.pumpWidget(
      ShalomProvider(
        client: client,
        child: Directionality(textDirection: TextDirection.ltr, child: widget),
      ),
    );
    return tester.runAsync(
      uncaught == null
          ? pump
          : () async => runZonedGuarded(pump, (error, _) => uncaught(error)),
    );
  }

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
    testWidgets('query: every state', (tester) async {
      await run(tester, (screen) async {
        // First load.
        await screen.show(const _StateUser(variables: one));
        expect(screen.text, 'loading');
        // Data.
        await screen.answer(_user('1', 'Alice'), 'loaded Alice');
        // A failure after data for the same variables: both.
        await screen.refetch();
        await screen.answer(_denied, 'failed graphql:denied with Alice');
        // Recovered, with the data it had before the failure.
        await screen.refetch();
        await screen.answer(_user('1', 'Alice'), 'loaded Alice');
        await screen.refetch();
        await screen.answer(_offline, 'failed link:OFFLINE with Alice');
        // Variables changed and loading: what is held is wrapped.
        await screen.show(const _StateUser(variables: two));
        await screen.requested(5);
        expect(screen.text, 'previous(failed link:OFFLINE with Alice)');
        await screen.answer(_user('2', 'Bob'), 'loaded Bob');
        await screen.show(const _StateUser(variables: three));
        await screen.requested(6);
        expect(screen.text, 'previous(loaded Bob)');
        // Variables changed and failed: the previous data is not handed over
        // with a failure that belongs to other variables.
        await screen.answer(_denied, 'failed graphql:denied');
        // Variables changed while a failure without data is held.
        await screen.show(const _StateUser(variables: four));
        await screen.requested(7);
        expect(screen.text, 'previous(failed graphql:denied)');
        await screen.answer(_user('4', 'Dan'), 'loaded Dan');
        // The same variables observed again are not previous variables.
        await screen.show(
          const _StateUser(variables: four, executionPolicy: .networkFirst),
        );
        await screen.requested(8);
        expect(screen.text, 'loaded Dan');
        // A failure for them keeps their data.
        await screen.answer(_denied, 'failed graphql:denied with Dan');
      });
    });

    testWidgets('query: nothing is wrapped as previous when nothing is held', (
      tester,
    ) async {
      await run(tester, (screen) async {
        await screen.show(const _StateUser(variables: one));
        await screen.requested(1);
        await screen.show(const _StateUser(variables: two));
        await screen.requested(2);
        expect(screen.text, 'loading');
        // A failure with no data.
        await screen.answer(_offline, 'failed link:OFFLINE');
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
        await screen.answer(_user('1', 'Alice'), 'loaded Alice');
        await screen.show(
          const _StateUser(variables: two, executionPolicy: .networkFirst),
        );
        await screen.requested(2);
        expect(screen.text, 'previous(loaded Alice)');
        await screen.show(
          const _StateUser(variables: one, executionPolicy: .networkFirst),
        );
        await screen.requested(3);
        expect(screen.text, 'loaded Alice');
      });
    });

    testWidgets('subscription: every state it can hold', (tester) async {
      await run(tester, (screen) async {
        await screen.show(
          const _StateShelter(
            retryDelay: RetryDelay.after(Duration(milliseconds: 20)),
          ),
        );
        expect(screen.text, 'loading');
        await screen.requested(1);
        // A failure with no data.
        await screen.answer(_denied, 'failed graphql:denied');
        await tester.runAsync(
          () => screen.client.evictOperation(name: 'ShelterSubscription'),
        );
        await screen.requested(2);
        await screen.answer(_animal('Dog'), 'loaded Dog');
        // A failure after data keeps the data.
        await screen.answer(_offline, 'failed link:OFFLINE with Dog');
        await screen.requested(3);
        await screen.answer(_animal('Cat'), 'loaded Cat');
        // It has no variables, so new settings are not previous variables.
        await screen.show(const _StateShelter());
        await screen.requested(4);
        expect(screen.text, 'loaded Cat');
      });
    });

    testWidgets('fragment: every state', (tester) async {
      await run(tester, (screen) async {
        await screen.writePet('1', 'Rex');
        await screen.writePet('2', 'Bella');
        // Nothing in the cache for the ref.
        await screen.show(_StatePet(ref: PetWidgetRef.fromId('9')));
        await screen.settle();
        expect(screen.text, 'loading');
        await screen.show(_StatePet(ref: PetWidgetRef.fromId('1')));
        await screen.shows('loaded Rex');
        await screen.writePet('1', 'Max');
        await screen.shows('loaded Max');
        // The entity is deleted: the failure arrives with the last data.
        await screen.deletePet('1');
        await screen.shows('failed graphql:entity deleted: Pet:1 with Max');
        // Another ref, not answered yet.
        await screen.show(_StatePet(ref: PetWidgetRef.fromId('9')));
        await screen.settle();
        expect(
          screen.text,
          'previous(failed graphql:entity deleted: Pet:1 with Max)',
        );
        await screen.show(_StatePet(ref: PetWidgetRef.fromId('2')));
        await screen.shows('loaded Bella');
        await screen.show(_StatePet(ref: PetWidgetRef.fromId('9')));
        await screen.settle();
        expect(screen.text, 'previous(loaded Bella)');
        // Back to the ref the data belongs to.
        await screen.show(_StatePet(ref: PetWidgetRef.fromId('2')));
        await screen.shows('loaded Bella');
      });
    });

    testWidgets('fragment scope: the state constructor', (tester) async {
      await run(tester, (screen) async {
        await screen.writePet('1', 'Rex');
        Widget scope(String id) => PetWidgetScope.state(
          ref: PetWidgetRef.fromId(id),
          builder: (context, state) =>
              Text(_describe(state, (data) => data.name)),
        );
        await screen.show(scope('9'));
        await screen.settle();
        expect(screen.text, 'loading');
        await screen.show(scope('1'));
        await screen.shows('loaded Rex');
        await screen.deletePet('1');
        await screen.shows('failed graphql:entity deleted: Pet:1 with Rex');
        await screen.show(scope('9'));
        await screen.settle();
        expect(
          screen.text,
          'previous(failed graphql:entity deleted: Pet:1 with Rex)',
        );
      });
    });

    testWidgets(
      'scope: a failure of a new identity is not held with old data',
      (tester) async {
        final streams = {
          'a': StreamController<GraphQLResponse<String?>>(sync: true),
          'b': StreamController<GraphQLResponse<String?>>(sync: true),
        };
        await run(tester, (screen) async {
          Widget scope(String identity) => ShalomDataScope<String?>.state(
            identity: identity,
            observe: (_) => streams[identity]!.stream,
            builder: (context, state) =>
                Text(_describe(state, (data) => '$data')),
          );
          await screen.show(scope('a'));
          expect(screen.text, 'loading');
          // Null is data here, not the absence of data.
          streams['a']!.add(const GraphQLData(data: null));
          await tester.pump();
          expect(screen.text, 'loaded null');
          streams['a']!.add(const GraphQLData(data: 'first'));
          await tester.pump();
          expect(screen.text, 'loaded first');
          await screen.show(scope('b'));
          expect(screen.text, 'previous(loaded first)');
          streams['b']!.add(
            const LinkExceptionResponse([
              ShalomTransportException(message: 'offline', code: 'OFFLINE'),
            ]),
          );
          await tester.pump();
          expect(screen.text, 'failed link:OFFLINE');
          streams['b']!.add(const GraphQLData(data: 'second'));
          await tester.pump();
          expect(screen.text, 'loaded second');
        });
      },
    );

    testWidgets('an error that is not a response does not become a state', (
      tester,
    ) async {
      await run(tester, (screen) async {
        final uncaught = <Object>[];
        await screen.show(
          const _StateUser(variables: one),
          uncaught: uncaught.add,
        );
        await screen.requested(1);
        // The data cannot be decoded: `user.id` is not a string. The client
        // reports that as a stream error, and the widget has no handler.
        await tester.runAsync(
          () async => screen.link.answer(
            GraphQLData(
              data: DartGraphQLLinkPayload(
                data: {
                  'user': {'id': 7, 'name': 'Alice'},
                },
              ),
            ),
          ),
        );
        await screen.settle();
        expect(screen.text, 'loading');
        expect(uncaught.single, isA<TypeError>());
      });
    });
  });

  group('buildState overrides', () {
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
        await screen.refetch();
        await screen.answer(_offline, 'refresh failed | name Alicia');
        // New variables: the override is applied to what was held before.
        await screen.show(const _NoticeUser(variables: two));
        await screen.requested(5);
        expect(screen.text, 'refresh failed | name Alicia');
        // The new variables fail: no rows of other variables under the error.
        await screen.answer(_offline, 'error OFFLINE');
      });
    });

    testWidgets('a notice while new variables load', (tester) async {
      await run(tester, (screen) async {
        await screen.show(const _PreviousUser(variables: one));
        await screen.answer(_user('1', 'Alice'), 'name Alice');
        await screen.show(const _PreviousUser(variables: two));
        await screen.requested(2);
        expect(screen.text, 'loading new rows | name Alice');
        await screen.answer(_user('2', 'Bob'), 'name Bob');
        await screen.refetch();
        await screen.answer(_denied, 'refresh failed | name Bob');
        await screen.show(const _PreviousUser(variables: three));
        await screen.requested(4);
        expect(screen.text, 'loading new rows | refresh failed | name Bob');
      });
    });

    testWidgets('a non-generic mixin: one override for a query', (
      tester,
    ) async {
      await run(tester, (screen) async {
        await screen.show(const _AppUser(variables: one));
        expect(screen.text, 'app loading');
        await screen.answer(_user('1', 'Alice'), 'name Alice');
        await screen.refetch();
        await screen.answer(_denied, 'refresh failed | name Alice');
        await screen.show(const _AppUser(variables: two));
        await screen.requested(3);
        expect(screen.text, 'refresh failed | name Alice');
        await screen.answer(_offline, 'app error OFFLINE');
        await screen.refetch();
        await screen.answer(_user('2', 'Bob'), 'name Bob');
      });
    });

    testWidgets('a non-generic mixin: the same override for a subscription', (
      tester,
    ) async {
      await run(tester, (screen) async {
        await screen.show(
          const _AppShelter(
            retryDelay: RetryDelay.after(Duration(milliseconds: 20)),
          ),
        );
        expect(screen.text, 'app loading');
        await screen.requested(1);
        await screen.answer(_animal('Dog'), 'animal Dog');
        await screen.answer(_offline, 'refresh failed | animal Dog');
      });
    });

    testWidgets('a non-generic mixin: the same override for a fragment', (
      tester,
    ) async {
      await run(tester, (screen) async {
        await screen.writePet('1', 'Rex');
        await screen.show(_AppPet(ref: PetWidgetRef.fromId('9')));
        await screen.settle();
        expect(screen.text, 'app loading');
        await screen.show(_AppPet(ref: PetWidgetRef.fromId('1')));
        await screen.shows('pet Rex');
        await screen.deletePet('1');
        await screen.shows('refresh failed | pet Rex');
      });
    });

    testWidgets('a non-generic mixin without buildState builds as before', (
      tester,
    ) async {
      await run(tester, (screen) async {
        await screen.show(const _OldAppUser(variables: one));
        expect(screen.text, 'app loading');
        await screen.answer(_user('1', 'Alice'), 'name Alice');
        await screen.refetch();
        await screen.answer(_denied, 'app error denied');
        await screen.show(const _OldAppUser(variables: two));
        await screen.requested(3);
        expect(screen.text, 'app error denied');
      });
    });

    testWidgets('a generic mixin without buildState builds as before', (
      tester,
    ) async {
      await run(tester, (screen) async {
        await screen.show(const _OldPageUser(variables: one));
        expect(screen.text, 'page loading');
        await screen.answer(_user('1', 'Alice'), 'page Alice');
        await screen.refetch();
        await screen.answer(_denied, 'page failed denied');
      });
    });

    testWidgets('a generic mixin: data typed as its type parameter', (
      tester,
    ) async {
      await run(tester, (screen) async {
        await screen.show(const _PageUser(variables: one));
        expect(screen.text, 'page loading');
        await screen.answer(_user('1', 'Alice'), 'page Alice');
        await screen.refetch();
        await screen.answer(_denied, 'page Alice stale after graphql:denied');
        await screen.show(const _PageUser(variables: two));
        await screen.requested(3);
        expect(screen.text, 'page Alice stale after graphql:denied');
        await screen.answer(_offline, 'page failed OFFLINE');
      });
    });

    testWidgets('a generic mixin with an on clause calls super', (
      tester,
    ) async {
      await run(tester, (screen) async {
        await screen.show(const _KeepsRowsUser(variables: one));
        expect(screen.text, 'loading');
        await screen.answer(_user('1', 'Alice'), 'name Alice');
        await screen.refetch();
        await screen.answer(_offline, 'refresh failed | name Alice');
      });
    });
  });
}
