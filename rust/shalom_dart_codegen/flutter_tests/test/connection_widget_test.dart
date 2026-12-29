import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_tests/connection/sites_list.dart';
import 'package:flutter_tests/connection/__graphql__/SitesList.shalom.dart';
import 'package:flutter_tests/graphql/__graphql__/shalom_init.shalom.dart'
    show registerShalomDefinitions, ShalomProvider;
import 'package:shalom/shalom.dart';
import 'helpers/test_env.dart';

/// Serves two rows per page, named after the requested filter.
class _PagedLink extends GraphQLLink {
  final requests = <Request>[];
  bool fail = false;

  /// While set, a next-page request waits for it before answering.
  Completer<void>? hold;

  @override
  Stream<GraphQLResponse<GraphQLLinkPayload>> request({
    required Request request,
    HeadersType? headers,
  }) {
    requests.add(request);
    final response = _respond(request);
    final hold = this.hold;
    return hold == null || request.variables['after'] == null
        ? Stream.value(response)
        : Stream.fromFuture(hold.future.then((_) => response));
  }

  GraphQLResponse<GraphQLLinkPayload> _respond(Request request) {
    if (fail) {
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

void main() {
  setUpAll(initTestEnv);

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
