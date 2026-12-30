import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_tests/connection/sites_list.dart';
import 'package:flutter_tests/query/user_widget.dart';
import 'package:flutter_tests/query/__graphql__/UserWidget.widget.shalom.dart';
import 'package:flutter_tests/connection/__graphql__/SitesList.shalom.dart';
import 'package:flutter_tests/graphql/__graphql__/shalom_init.shalom.dart'
    show registerShalomDefinitions, ShalomProvider;
import 'package:shalom/shalom.dart';
import 'package:shalom_flutter/shalom_flutter.dart';
import 'helpers/test_env.dart';

/// Serves two rows per page, named after the requested filter.
class _PagedLink extends GraphQLLink {
  final requests = <Request>[];
  bool fail = false;

  /// While set, a next-page request waits for it before answering.
  Completer<void>? hold;

  /// While set, first pages fail and next pages are still answered.
  bool failRefresh = false;

  /// Requests for this filter are never answered.
  String? silent;

  @override
  Stream<GraphQLResponse<GraphQLLinkPayload>> request({
    required Request request,
    HeadersType? headers,
  }) {
    requests.add(request);
    if (request.variables['filter'] == silent) {
      return StreamController<GraphQLResponse<GraphQLLinkPayload>>().stream;
    }
    final response = _respond(request);
    final hold = this.hold;
    return hold == null || request.variables['after'] == null
        ? Stream.value(response)
        : Stream.fromFuture(hold.future.then((_) => response));
  }

  GraphQLResponse<GraphQLLinkPayload> _respond(Request request) {
    if (fail || (failRefresh && request.variables['after'] == null)) {
      return const LinkExceptionResponse([
        ShalomTransportException(message: 'offline', code: 'NETWORK'),
      ]);
    }
    final filter = request.variables['filter'];
    final after = request.variables['after'] as String?;
    final start = after == null ? 1 : int.parse(after) + 1;
    final ids = [for (var id = start; id < start + 2 && id <= 5; id++) id];
    return GraphQLData(
      data: DartGraphQLLinkPayload(
        data: {
          'sitesConnection': {
            'totalCount': 5,
            'pageInfo': {
              'hasNextPage': ids.last < 5,
              'endCursor': '${ids.last}',
            },
            'edges': [
              for (final id in ids)
                {
                  'cursor': '$id',
                  'node': {'id': '$filter$id', 'name': '$filter$id'},
                },
            ],
          },
        },
      ),
    );
  }
}

/// The override of the docs: a failed refresh leaves the pages on screen.
class _KeepsPages extends SitesList {
  const _KeepsPages({required super.variables, super.autoRefetch});

  @override
  Widget buildState(
    BuildContext context,
    ShalomDataState<SitesListData> state,
    ConnectionPaging paging,
  ) => switch (state) {
    ShalomFailedWithData(:final data) => Column(
      children: [
        const Text('refresh failed'),
        buildData(context, data, paging),
      ],
    ),
    _ => super.buildState(context, state, paging),
  };
}

/// One mixin for connection widgets and ordinary ones: the paging argument
/// is optional, which is a valid override of both signatures.
mixin class _AppMixin {
  Widget buildState(
    BuildContext context,
    ShalomDataState<Object?> state, [
    ConnectionPaging? paging,
  ]) {
    final Object widget = this;
    if (widget is ShalomConnectionBuilders<Object?>) {
      return switch (state) {
        ShalomFailedWithData(:final data) => Column(
          children: [
            const Text('refresh failed'),
            widget.buildData(context, data, paging!),
          ],
        ),
        _ => widget.buildDefaultState(context, state, paging!),
      };
    }
    widget as ShalomDataBuilders<Object?>;
    return widget.buildDefaultState(context, state);
  }
}

class _MixedSites extends SitesList with _AppMixin {
  const _MixedSites({required super.variables, super.autoRefetch});
}

// Compiles: the same mixin on a widget without paging.
class _MixedUser extends UserWidget with _AppMixin {
  const _MixedUser({required super.variables});
}

/// A client, its link, and the widget under test.
class _Screen {
  _Screen(this.tester);
  final WidgetTester tester;
  final link = _PagedLink();
  late final client = ShalomRuntimeClient.create(
    schemaSdl: loadSchemaSdl(),
    link: link,
  );

  static SitesListVariables vars(String filter) =>
      SitesListVariables(first: 2, filter: Some(filter));

  // The client's streams and timers must not belong to the fake clock.
  Future<void> show(Widget widget) => tester.runAsync(
    () => tester.pumpWidget(
      ShalomProvider(
        client: client,
        child: Directionality(textDirection: TextDirection.ltr, child: widget),
      ),
    ),
  );

  String get text => [
    for (final text in tester.widgetList<Text>(find.byType(Text))) text.data!,
  ].join(' | ');

  Future<void> shows(String expected) async {
    for (var i = 0; i < 300 && text != expected; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    expect(text, expected);
  }

  Future<void> tap(String label) async {
    await tester.runAsync(() => tester.tap(find.text(label)));
    await tester.pump();
  }

  /// Runs [body] and unmounts before the client is disposed.
  static Future<void> run(
    WidgetTester tester,
    Future<void> Function(_Screen screen) body,
  ) async {
    final screen = _Screen(tester);
    registerShalomDefinitions(screen.client);
    try {
      await body(screen);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(screen.client.dispose);
    }
  }
}

const _poll = Duration(milliseconds: 30);
const _twoPages = 'rows: a1,a2,a3,a4 | load more';

void main() {
  setUpAll(initTestEnv);

  test('a mixin with an optional paging argument applies to both kinds', () {
    expect(
      const _MixedUser(variables: UserWidgetVariables(id: '1')),
      isA<ShalomDataBuilders<UserWidgetData>>(),
    );
  });

  testWidgets('a connection widget that overrides nothing: polled failures and '
      'new variables', (tester) async {
    await _Screen.run(tester, (screen) async {
      await screen.show(
        SitesList(variables: _Screen.vars('a'), autoRefetch: _poll),
      );
      await screen.shows('rows: a1,a2 | load more');
      await screen.tap('load more');
      await screen.shows(_twoPages);

      // A failed poll replaces the rows, and the next one brings them all back.
      screen.link.failRefresh = true;
      await screen.shows('error');
      screen.link.failRefresh = false;
      await screen.shows(_twoPages);

      // While new variables load, the old rows stay and offer no next page.
      screen.link.silent = 'b';
      await screen.show(
        SitesList(variables: _Screen.vars('b'), autoRefetch: _poll),
      );
      await screen.shows('rows: a1,a2,a3,a4 | end');
      final requests = screen.link.requests.length;
      await screen.tap('end');
      await screen.shows('rows: a1,a2,a3,a4 | end');
      expect(screen.link.requests, hasLength(requests));

      // New variables that fail leave no rows of other variables.
      screen.link.fail = true;
      await screen.show(
        SitesList(variables: _Screen.vars('c'), autoRefetch: _poll),
      );
      await screen.shows('error');
    });
  });

  for (final (what, build) in <(String, Widget Function())>[
    (
      'its own buildState',
      () => _KeepsPages(variables: _Screen.vars('a'), autoRefetch: _poll),
    ),
    (
      'a shared mixin',
      () => _MixedSites(variables: _Screen.vars('a'), autoRefetch: _poll),
    ),
  ]) {
    testWidgets('a connection widget keeps its pages through failed polls with '
        '$what', (tester) async {
      await _Screen.run(tester, (screen) async {
        await screen.show(build());
        await screen.shows('rows: a1,a2 | load more');
        await screen.tap('load more');
        await screen.shows(_twoPages);

        screen.link.failRefresh = true;
        await screen.shows('refresh failed | $_twoPages');
        // The kept rows can still be paged.
        await screen.tap('load more');
        await screen.shows('refresh failed | rows: a1,a2,a3,a4,a5 | end');

        screen.link.failRefresh = false;
        await screen.shows('rows: a1,a2,a3,a4,a5 | end');
      });
    });
  }

  late ShalomRuntimeClient client;
  late _PagedLink link;

  setUp(() {
    link = _PagedLink();
    client = ShalomRuntimeClient.create(schemaSdl: loadSchemaSdl(), link: link);
    registerShalomDefinitions(client);
  });

  tearDown(() => client.dispose());

  testWidgets('one query widget renders every loaded page and a footer', (
    tester,
  ) async {
    Future<void> settle() async {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
    }

    Widget app(String filter) => ShalomProvider(
      client: client,
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: SitesList(
          variables: SitesListVariables(first: 2, filter: Some(filter)),
        ),
      ),
    );

    try {
      await tester.runAsync(() => tester.pumpWidget(app('a')));
      expect(find.text('loading'), findsOneWidget);
      await settle();
      expect(find.text('rows: a1,a2'), findsOneWidget);

      // The footer shows the pending page while the loaded rows stay.
      link.hold = Completer();
      await tester.tap(find.text('load more'));
      await tester.pump();
      expect(find.text('loading more'), findsOneWidget);
      expect(find.text('rows: a1,a2'), findsOneWidget);
      // A second request for the same page is not sent.
      await tester.tap(find.text('loading more'));
      await tester.pump();
      expect(link.requests, hasLength(2));
      link.hold!.complete();
      link.hold = null;
      await settle();
      expect(find.text('rows: a1,a2,a3,a4'), findsOneWidget);
      expect(find.text('load more'), findsOneWidget);
      expect(link.requests.last.variables['after'], '2');

      // A failed page leaves the loaded rows on screen.
      link.fail = true;
      await tester.tap(find.text('load more'));
      await settle();
      expect(find.text('rows: a1,a2,a3,a4'), findsOneWidget);
      expect(find.text('failed, tap to retry'), findsOneWidget);
      expect(find.text('error'), findsNothing);

      link.fail = false;
      await tester.tap(find.text('failed, tap to retry'));
      await settle();
      expect(find.text('rows: a1,a2,a3,a4,a5'), findsOneWidget);
      expect(find.text('end'), findsOneWidget);
      final requests = link.requests.length;
      await tester.tap(find.text('end'));
      await settle();
      expect(link.requests, hasLength(requests));

      // A row removed from the cache leaves the list without a request.
      final removed = await tester.runAsync(
        () => SitesListData.removeNodeFrom(
          CacheProxy(client),
          variables: const SitesListVariables(first: 2, filter: Some('a')),
          id: 'a3',
        ),
      );
      expect(removed, isTrue);
      await settle();
      expect(find.text('rows: a1,a2,a4,a5'), findsOneWidget);
      expect(link.requests, hasLength(requests));

      // Another filter is another list, starting from its first page.
      await tester.runAsync(() => tester.pumpWidget(app('b')));
      await settle();
      expect(find.text('rows: b1,b2'), findsOneWidget);
      expect(find.text('load more'), findsOneWidget);
      expect(link.requests.last.variables, {'filter': 'b', 'first': 2});
    } finally {
      // A failed test keeps its widgets mounted, and a query widget whose
      // client is disposed under it resubscribes without end.
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}
