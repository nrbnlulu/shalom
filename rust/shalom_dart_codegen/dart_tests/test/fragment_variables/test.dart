import 'dart:io';

import 'package:shalom/shalom.dart';
import 'package:shalom/testing.dart';
import 'package:test/test.dart';

import '__graphql__/SiteLabel.shalom.dart';
import '__graphql__/SiteLabels.shalom.dart';
import '__graphql__/SiteLabelsDefault.shalom.dart';
import '__graphql__/SiteLabelsRequired.shalom.dart';
import '__graphql__/SiteNested.shalom.dart';

class _IdleLink extends GraphQLLink {
  @override
  Stream<GraphQLResponse<GraphQLLinkPayload>> request({
    required Request request,
    HeadersType? headers,
  }) => const Stream.empty();
}

JsonObject _sites(String label) => {
  'sites': [
    {'id': '1', 'label': label},
  ],
};

void main() {
  setUpAll(
    () => ShalomRuntimeClient.initFlutterRustBridge(
      nativeLibPath: resolveNativeLibPath(),
    ),
  );

  group(
    'variables class of an operation that only uses them in a fragment',
    () {
      test('nullable without a default is a Maybe', () {
        expect(const SiteLabelsVariables().toJson(), <String, dynamic>{});
        expect(const SiteLabelsVariables(lang: Some('en')).toJson(), {
          'lang': 'en',
        });
        expect(const SiteLabelsVariables(lang: Some(null)).toJson(), {
          'lang': null,
        });
        expect(
          const SiteLabelsVariables(lang: Some('en')),
          const SiteLabelsVariables(lang: Some('en')),
        );
        expect(
          const SiteLabelsVariables(lang: Some('en')),
          isNot(const SiteLabelsVariables(lang: Some('fr'))),
        );
      });

      test('each operation keeps its own declaration', () {
        expect(SiteLabelsDefaultVariables().toJson(), {'lang': 'en'});
        expect(SiteLabelsDefaultVariables(lang: 'fr').toJson(), {'lang': 'fr'});
        expect(SiteLabelsRequiredVariables(lang: 'en').toJson(), {
          'lang': 'en',
        });
      });
    },
  );

  test('request sends the variable and the fragment that uses it', () {
    final request = RequestSiteLabelsRequired(
      variables: SiteLabelsRequiredVariables(lang: 'en'),
    ).toRequest();
    expect(request.variables, {'lang': 'en'});
    expect(
      request.query,
      contains(r'query SiteLabelsRequired($lang: String!)'),
    );
    expect(request.query, contains('fragment SiteLabel on Site'));
    expect(request.query, contains(r'label(lang: $lang)'));
  });

  test('data implements the fragment', () {
    final data = SiteLabelsData.fromJson(_sites('Hello'));
    final SiteLabel site = data.sites.single;
    expect(site.label, 'Hello');
    expect(data.toJson(), _sites('Hello'));
  });

  group('cache', () {
    late ShalomRuntimeClient client;

    setUp(() {
      const dir = 'test/fragment_variables';
      client = ShalomRuntimeClient.create(
        schemaSdl: File('$dir/schema.graphql').readAsStringSync(),
        link: _IdleLink(),
        config: runtimeConfig(gcInterval: const Duration(hours: 1)),
      );
      addTearDown(client.dispose);
      client.registerOperation(
        document: File('$dir/operations.graphql').readAsStringSync(),
      );
    });

    Future<String?> label(SiteLabelsVariables variables) async {
      final response = await SiteLabelsObservable(variables: variables)
          .observe(client)
          .first;
      return (response as GraphQLData<SiteLabelsData>).data.sites.single.label;
    }

    test('a variable used only in a fragment selects the entry', () async {
      for (final (lang, text) in [('en', 'Hello'), ('fr', 'Bonjour')]) {
        await client.writeJsonOperation(
          name: 'SiteLabels',
          variables: {'lang': lang},
          data: _sites(text),
        );
      }
      expect(await label(const SiteLabelsVariables(lang: Some('en'))), 'Hello');
      expect(
        await label(const SiteLabelsVariables(lang: Some('fr'))),
        'Bonjour',
      );
      expect(
        await client.readJsonOperation(
          name: 'SiteLabels',
          variables: {'lang': 'de'},
        ),
        isNull,
      );
    });

    test('operations that share the fragment share its entries', () async {
      await client.writeJsonOperation(
        name: 'SiteLabels',
        variables: {'lang': 'en'},
        data: _sites('Hello'),
      );
      final response = await SiteLabelsDefaultObservable(
        variables: SiteLabelsDefaultVariables(),
      ).observe(client).first;
      expect(
        (response as GraphQLData<SiteLabelsDefaultData>)
            .data
            .sites
            .single
            .label,
        'Hello',
      );
      // An omitted variable is its declared default.
      expect(
        await client.readJsonOperation(name: 'SiteLabelsDefault'),
        _sites('Hello'),
      );
      expect(await client.readJsonOperation(name: 'SiteLabels'), isNull);
    });

    test('a variable nested in a list or an input object', () async {
      const data = {
        'sites': [
          {
            'id': '1',
            'name': 'Site',
            'labels': ['Hello'],
            'search': 'hit',
          },
        ],
      };
      await client.writeJsonOperation(
        name: 'SiteNested',
        variables: {'lang': 'en'},
        data: data,
      );
      final response = await SiteNestedObservable(
        variables: const SiteNestedVariables(lang: Some('en')),
      ).observe(client).first;
      final site = (response as GraphQLData<SiteNestedData>).data.sites.single;
      expect(site.labels, ['Hello']);
      expect(site.search, 'hit');
      expect(
        await client.readJsonOperation(
          name: 'SiteNested',
          variables: {'lang': 'fr'},
        ),
        isNull,
      );
    });
  });
}
