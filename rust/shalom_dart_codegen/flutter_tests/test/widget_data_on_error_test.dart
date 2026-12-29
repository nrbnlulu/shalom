import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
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

  String get text => tester.widget<Text>(find.byType(Text)).data!;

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
  });
}
