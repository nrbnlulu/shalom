import 'package:shalom/shalom.dart';
import 'package:shalom/testing.dart';
import 'package:test/test.dart';

import '__graphql__/SiteList.shalom.dart';
import '__graphql__/SiteCards.shalom.dart';
import '__graphql__/AlertCard.shalom.dart';
import '__graphql__/Sites.shalom.dart';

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
      'sites': [
        {
          'id': 'A',
          'alerts': [
            {
              r'$AlertCard': {
                '__shalom_observed_ref': {
                  'observable_id': 'AlertCard',
                  'anchor': 'Alert:1',
                },
              },
            },
          ],
        },
      ],
    };
    final sites = SiteCardsData.fromShalomValue(shalomJsonValue(json)).sites;
    final alerts = sites.single.alerts!;
    expect(alerts, isA<ShalomListRef<AlertCardRef?>>());
    expect(
      alerts.single!.toJson()['__shalom_observed_ref']['anchor'],
      'Alert:1',
    );
  });
  test(
    'one-shot query strips the directive and returns an addressed empty list',
    () {
      final meta = RequestSiteList().getRequestMeta();
      expect(meta.request.query, isNot(contains('@updateable')));
      final sites = meta.parseFn({'sites': []}).sites;
      expect(sites, isA<ShalomListRef<SiteList_sites>>());
      expect(sites.path, ['sites']);
      expect(sites.parentId, isNull);
      expect(sites.operation.operationName, 'SiteList');
      expect(() => sites.clear(), throwsUnsupportedError);
    },
  );

  test(
    'generated read binds nested aliases and variables to the atomic write',
    () async {
      await ShalomRuntimeClient.initFlutterRustBridge(
        nativeLibPath: resolveNativeLibPath(),
      );
      final client = ShalomRuntimeClient.create(
        schemaSdl: 'type Query { sites: [Site!]!, tags: [String!]! } type Site { id: ID, alerts(kind:String!): [Alert] } type Alert { id: ID!, title: String! }',
        link: _IdleLink(),
        config: runtimeConfig(gcInterval: const Duration(hours: 1)),
      );
      addTearDown(client.dispose);
      client.registerOperation(
        document: r'query Sites($kind:String!) @updateable @observe { sites { id open_alerts:alerts(kind:$kind) { id title } } tags }',
      );
      const seed = {
        'sites': [
          {'id': 'A', 'open_alerts': <JsonObject>[]},
          {'id': 'B', 'open_alerts': null},
        ],
        'tags': ['tag'],
      };
      final cache = CacheProxy(client);
      for (final kind in ['open', 'closed']) {
        await client.writeJsonOperation(
          name: 'Sites',
          variables: {'kind': kind},
          data: seed,
        );
      }
      const vars = SitesVariables(kind: 'open');
      final response = await SitesObservable(variables: vars)
          .observe(client)
          .first;
      final data = (response as GraphQLData<SitesData>).data;
      final alerts = data.sites.first.open_alerts!;
      expect(identical(alerts.operation, data.sites.operation), isTrue);
      expect(alerts.parentId, 'A');
      expect(alerts.path, ['sites', 'open_alerts']);
      expect(alerts.operation.variables!.toJsonValue(), {'kind': 'open'});
      expect(data.sites.last.open_alerts, isNull);
      expect(data.tags, isNot(isA<ShalomListRef>()));
      expect(data.toShalomValue().toJsonValue(), seed);
      expect(data.toJson(), seed);
      final anonymous = SitesData.fromJson({
        'sites': [
          {'id': null, 'open_alerts': []},
        ],
        'tags': [],
      }, operation$: alerts.operation).sites.single.open_alerts!;
      expect(
        client.upsertJsonListItem(
          target: anonymous,
          item: {'id': '3', 'title': 'Missing parent'},
        ),
        isFalse,
      );
      expect(
        cache.upsertJsonListItem(
          target: alerts,
          item: {'id': '1', 'title': 'First'},
        ),
        isTrue,
      );
      expect(
        client.upsertJsonListItem(
          target: alerts,
          item: {'id': '2', 'title': 'Second'},
        ),
        isTrue,
      );
      expect(alerts, isEmpty);
      final now = (await SitesData.readFrom(cache, variables: vars))!;
      expect(now.sites.first.open_alerts!.map((a) => a!.title), [
        'First',
        'Second',
      ]);
      expect(
        await client.readJsonOperation(
          name: 'Sites',
          variables: {'kind': 'closed'},
        ),
        seed,
      );
    },
  );
}
