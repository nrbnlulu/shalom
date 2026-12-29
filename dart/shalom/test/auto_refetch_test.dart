import 'dart:async';
import 'dart:collection';

import 'package:shalom/shalom.dart';
import 'package:shalom/src/rust/api/runtime.dart' as rs_runtime;
import 'package:shalom/testing.dart';
import 'package:test/test.dart';

const _schema = '''
type Query { version: String! user: User }
type Mutation { bump: String! }
type Subscription { version: String! }
type User { id: ID!, name: String! }
''';

const _interval = Duration(milliseconds: 30);

/// Long enough for several polls, so a request that should not happen shows.
const _quiet = Duration(milliseconds: 200);

typedef _Reply = Stream<GraphQLResponse<GraphQLLinkPayload>>;

class _Data extends MapView<String, dynamic> implements StreamCompat {
  _Data(super.map);
}

_Data _decode(ShalomJsonValue value) =>
    _Data(value.toJsonValue() as JsonObject);

_Reply _data(JsonObject data) =>
    Stream.value(GraphQLData(data: DartGraphQLLinkPayload(data: data)));

_Reply _version(String version) => _data({'version': version});

_Reply _graphqlError() => Stream.value(
  const GraphQLError(
    errors: [
      {'message': 'denied'},
    ],
  ),
);

const _offline = ShalomTransportException(message: 'offline', code: 'OFFLINE');

_Reply _linkException() =>
    Stream.value(const LinkExceptionResponse([_offline]));

_Reply _streamError() => Stream.error(_offline);

_Reply _throws() => throw _offline;

// `user` selects fields, so a string cannot be normalized.
_Reply _malformed() => _data({'user': 'not a user'});

/// Answers request N with the Nth reply; the last reply repeats.
class _ScriptedLink extends GraphQLLink {
  _ScriptedLink(this.script);
  final List<_Reply Function()> script;
  final times = <Duration>[];
  final _clock = Stopwatch()..start();

  int get calls => times.length;

  @override
  _Reply request({required Request request, HeadersType? headers}) {
    final call = times.length;
    times.add(_clock.elapsed);
    return script[call < script.length ? call : script.length - 1]();
  }
}

class _Observed {
  _Observed(Stream<GraphQLResponse<_Data>> stream) {
    subscription = stream.listen((event) => events.add(_describe(event)));
  }
  final events = <String>[];
  late final StreamSubscription<void> subscription;
}

String _describe(GraphQLResponse<_Data> response) => switch (response) {
  GraphQLData(:final data) => 'data ${data['version'] ?? data['user']}',
  GraphQLError(:final errors) => 'graphql error ${errors.single['message']}',
  LinkExceptionResponse(:final errors) => switch (errors.single) {
    ShalomTransportException(:final code) => 'link exception $code',
    final other => 'link exception $other',
  },
};

Future<void> _until(
  bool Function() done,
  String what, [
  String Function()? state,
]) async {
  final deadline = Stopwatch()..start();
  while (!done()) {
    if (deadline.elapsed > const Duration(seconds: 5)) {
      fail('Timed out waiting for $what${state == null ? '' : '; ${state()}'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

void main() {
  tearDownAll(RustLib.dispose);
  setUpAll(() async {
    await ShalomRuntimeClient.initFlutterRustBridge(
      nativeLibPath: resolveNativeLibPath(),
    );
  });

  (ShalomRuntimeClient, _ScriptedLink) create(
    List<_Reply Function()> script, {
    Duration? defaultRetryDelay,
  }) {
    final link = _ScriptedLink(script);
    final client = ShalomRuntimeClient.create(
      schemaSdl: _schema,
      link: link,
      config: runtimeConfig(
        gcInterval: const Duration(hours: 1),
        defaultRetryDelay: defaultRetryDelay,
      ),
    );
    addTearDown(client.dispose);
    for (final document in [
      'query Version { version }',
      'query GetUser { user { id name } }',
      'mutation Bump { bump }',
      'subscription Ticks { version }',
    ]) {
      client.registerOperation(document: document);
    }
    return (client, link);
  }

  _Observed observe(
    ShalomRuntimeClient client, {
    String name = 'Version',
    Duration? autoRefetch = _interval,
    RetryDelay retryDelay = const RetryDelay.inherit(),
    rs_runtime.ExecutionPolicyInput executionPolicy = .networkFirst,
  }) {
    final observed = _Observed(
      client.request<_Data>(
        name: name,
        decoder: _decode,
        executionPolicy: executionPolicy,
        retryDelay: retryDelay,
        autoRefetch: autoRefetch,
      ),
    );
    addTearDown(observed.subscription.cancel);
    return observed;
  }

  group('autoRefetch keeps polling after', () {
    final failures = <String, (_Reply Function(), String, String)>{
      'a GraphQL error': (_graphqlError, 'graphql error denied', 'Version'),
      'a link exception response': (
        _linkException,
        'link exception OFFLINE',
        'Version',
      ),
      'a link stream error': (
        _streamError,
        'link exception OFFLINE',
        'Version',
      ),
      'a link that throws': (_throws, 'link exception OFFLINE', 'Version'),
      'a normalization failure': (
        _malformed,
        'link exception NORMALIZATION_ERROR',
        'GetUser',
      ),
    };
    for (final MapEntry(key: what, value: (failure, event, name))
        in failures.entries) {
      test(what, () async {
        _Reply good(String version) => name == 'Version'
            ? _version(version)
            : _data({
                'user': {'id': '1', 'name': version},
              });
        String shown(String version) => name == 'Version'
            ? 'data $version'
            : 'data ${{'id': '1', 'name': version}}';
        final (client, link) = create([
          () => good('v1'),
          failure,
          () => good('v2'),
        ]);
        final observed = observe(
          client,
          name: name,
          retryDelay: const RetryDelay.disabled(),
        );
        await _until(
          () => observed.events.contains(shown('v2')),
          'data after the failed attempt',
          () => 'got ${observed.events} from ${link.calls} requests',
        );
        expect(observed.events, [shown('v1'), event, shown('v2')]);
        expect(link.times[2] - link.times[1], greaterThanOrEqualTo(_interval));
      });
    }

    test('repeated failures, one event and one request per interval', () async {
      final (client, link) = create([
        () => _version('v1'),
        _graphqlError,
        _linkException,
        _graphqlError,
        () => _version('v2'),
      ]);
      final observed = observe(client, retryDelay: const RetryDelay.disabled());
      await _until(
        () => observed.events.contains('data v2'),
        'recovery',
        () => 'got ${observed.events} from ${link.calls} requests',
      );
      expect(observed.events, [
        'data v1',
        'graphql error denied',
        'link exception OFFLINE',
        'graphql error denied',
        'data v2',
      ]);
      // Polling goes on after the recovery, so only the first five are checked.
      for (var i = 1; i < 5; i++) {
        expect(
          link.times[i] - link.times[i - 1],
          greaterThanOrEqualTo(_interval),
        );
      }
    });

    test('a failure of the first request', () async {
      final (client, link) = create([_graphqlError, () => _version('v1')]);
      final observed = observe(client);
      await _until(
        () => observed.events.contains('data v1'),
        'data',
        () => 'got ${observed.events} from ${link.calls} requests',
      );
      expect(observed.events, ['graphql error denied', 'data v1']);
    });
  });

  group('a success after a failure delivers data equal to the last data', () {
    for (final policy in rs_runtime.ExecutionPolicyInput.values) {
      for (final MapEntry(key: what, value: (failure, event))
          in <String, (_Reply Function(), String)>{
            'GraphQL error': (_graphqlError, 'graphql error denied'),
            'link exception': (_linkException, 'link exception OFFLINE'),
          }.entries) {
        test('$what, ${policy.name}', () async {
          final (client, link) = create([
            () => _version('same'),
            failure,
            () => _version('same'),
          ]);
          final observed = observe(
            client,
            executionPolicy: policy,
            retryDelay: const RetryDelay.disabled(),
          );
          await _until(
            () => observed.events.length >= 3,
            'data after the failed attempt',
            () => 'got ${observed.events} from ${link.calls} requests',
          );
          // Later polls return the same data and are not delivered again.
          await _until(() => link.calls >= 5, 'two more polls');
          expect(observed.events, ['data same', event, 'data same']);
        });
      }
    }
  });

  group('a retry delay takes the place of the refetch interval', () {
    test('for a link exception, with one request per attempt', () async {
      const refetch = Duration(seconds: 1);
      final open = StreamController<GraphQLResponse<GraphQLLinkPayload>>();
      addTearDown(open.close);
      final (client, link) = create([
        _linkException,
        // Stays open, so no refetch is due after it.
        () => open.stream,
      ]);
      final observed = observe(
        client,
        autoRefetch: refetch,
        retryDelay: const RetryDelay.after(Duration(milliseconds: 20)),
      );
      await _until(() => link.calls == 2, 'the retry');
      expect(link.times[1] - link.times[0], lessThan(refetch));
      open.add(
        GraphQLData(data: DartGraphQLLinkPayload(data: {'version': 'v1'})),
      );
      await _until(() => observed.events.length == 2, 'data');
      // Past the refetch interval counted from the failed attempt.
      await Future<void>.delayed(refetch * 1.5);
      expect(link.calls, 2);
      expect(observed.events, ['link exception OFFLINE', 'data v1']);
    });

    test('from the runtime default as well', () async {
      const refetch = Duration(seconds: 1);
      final (client, link) = create([
        _linkException,
        () => _version('v1'),
      ], defaultRetryDelay: const Duration(milliseconds: 20));
      final observed = observe(client, autoRefetch: refetch);
      await _until(() => observed.events.length == 2, 'data');
      expect(link.times[1] - link.times[0], lessThan(refetch));
      expect(observed.events, ['link exception OFFLINE', 'data v1']);
    });

    test('but not for a GraphQL error, which is never retried', () async {
      final (client, link) = create([_graphqlError, () => _version('v1')]);
      final observed = observe(
        client,
        retryDelay: const RetryDelay.after(Duration(seconds: 30)),
      );
      await _until(
        () => observed.events.contains('data v1'),
        'data',
        () => 'got ${observed.events} from ${link.calls} requests',
      );
      expect(observed.events, ['graphql error denied', 'data v1']);
    });
  });

  group('without autoRefetch a failed attempt', () {
    for (final MapEntry(key: what, value: failure)
        in <String, _Reply Function()>{
          'GraphQL error': _graphqlError,
          'link exception': _linkException,
          'normalization failure': _malformed,
        }.entries) {
      test('is not requested again: $what', () async {
        final (client, link) = create([failure, () => _version('v1')]);
        final observed = observe(
          client,
          name: failure == _malformed ? 'GetUser' : 'Version',
          autoRefetch: null,
        );
        await _until(() => observed.events.isNotEmpty, 'the failure');
        await Future<void>.delayed(_quiet);
        expect(link.calls, 1);
        expect(observed.events, hasLength(1));
      });
    }

    test(
      'is retried after the retry delay when it is a link exception',
      () async {
        const retry = Duration(milliseconds: 30);
        final (client, link) = create([_linkException, () => _version('v1')]);
        final observed = observe(
          client,
          autoRefetch: null,
          retryDelay: const RetryDelay.after(retry),
        );
        await _until(() => observed.events.length == 2, 'the retry');
        await Future<void>.delayed(_quiet);
        expect(observed.events, ['link exception OFFLINE', 'data v1']);
        expect(link.calls, 2);
        expect(link.times[1] - link.times[0], greaterThanOrEqualTo(retry));
      },
    );

    test('is not retried when it is a GraphQL error', () async {
      final (client, link) = create([_graphqlError, () => _version('v1')]);
      final observed = observe(
        client,
        autoRefetch: null,
        retryDelay: const RetryDelay.after(Duration(milliseconds: 30)),
      );
      await _until(() => observed.events.isNotEmpty, 'the failure');
      await Future<void>.delayed(_quiet);
      expect(link.calls, 1);
      expect(observed.events, ['graphql error denied']);
    });
  });

  group('autoRefetch sends nothing more', () {
    test('after the stream is cancelled following a failure', () async {
      final (client, link) = create([() => _version('v1'), _graphqlError]);
      final observed = observe(client);
      await _until(() => observed.events.length == 2, 'the failure');
      await observed.subscription.cancel();
      final calls = link.calls;
      await Future<void>.delayed(_quiet);
      expect(link.calls, calls);
      expect(observed.events, ['data v1', 'graphql error denied']);
    });

    test('after the client is disposed following a failure', () async {
      final (client, link) = create([_linkException]);
      final observed = observe(client, retryDelay: const RetryDelay.disabled());
      await _until(() => observed.events.isNotEmpty, 'the failure');
      await client.dispose();
      final calls = link.calls;
      await Future<void>.delayed(_quiet);
      expect(link.calls, calls);
    });

    for (final name in ['Ticks', 'Bump']) {
      for (final MapEntry(key: what, value: failure)
          in <String, _Reply Function()>{
            'GraphQL error': _graphqlError,
            'link exception': _linkException,
          }.entries) {
        test('for $name, which is not a query, after a $what', () async {
          final (client, link) = create([failure]);
          final observed = observe(
            client,
            name: name,
            retryDelay: const RetryDelay.disabled(),
          );
          await _until(() => observed.events.isNotEmpty, 'the failure');
          await Future<void>.delayed(_quiet);
          expect(link.calls, 1);
          expect(observed.events, hasLength(1));
        });
      }
    }
  });
}
