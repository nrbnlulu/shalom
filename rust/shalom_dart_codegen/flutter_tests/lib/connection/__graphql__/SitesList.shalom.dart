// ignore_for_file: constant_identifier_names, non_constant_identifier_names, unused_import, camel_case_types, unnecessary_this, unnecessary_non_null_assertion, depend_on_referenced_packages, empty_statements, annotate_overrides, no_leading_underscores_for_local_identifiers, unnecessary_cast, camel_case_extensions

import "../../graphql/__graphql__/schema.shalom.dart";

import 'dart:async' show Stream;

import 'package:shalom/shalom.dart' as shalom_core;
import 'package:collection/collection.dart';

// Fragment imports

// ------------ OBJECT DEFINITIONS -------------
class SitesListData
    implements shalom_core.OperationInterface, shalom_core.StreamCompat {
  static String G__typename = "query";

  /// class members

  final SitesList_sitesConnection sitesConnection;

  // Getter for typename (public accessor for static __typename field)
  String get $__typename => G__typename;

  // keywordargs constructor
  SitesListData({required this.sitesConnection});

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is SitesListData && sitesConnection == other.sitesConnection);
  }

  @override
  int get hashCode =>
      Object.hashAll([sitesConnection, SitesListData.G__typename]);

  shalom_core.JsonObject toJson() {
    return {'sitesConnection': this.sitesConnection.toJson()};
  }

  shalom_core.ShalomJsonValue toShalomValue() => shalom_core.shalomJsonObject({
    'sitesConnection': this.sitesConnection!.toShalomValue(),
  });

  static SitesListData fromJson(shalom_core.JsonObject data) {
    final SitesList_sitesConnection sitesConnection$value =
        SitesList_sitesConnection.fromJson(
          data['sitesConnection'] as shalom_core.JsonObject,
        );

    return SitesListData(sitesConnection: sitesConnection$value);
  }

  static SitesListData fromShalomValue(shalom_core.ShalomJsonValue data) {
    final shalom_core.ShalomJsonValue? sitesConnection$raw = data.field(
      'sitesConnection',
    );
    final SitesList_sitesConnection sitesConnection$value =
        SitesList_sitesConnection.fromShalomValue(sitesConnection$raw!);
    return SitesListData(sitesConnection: sitesConnection$value);
  }

  @override
  String operation$Name() => 'SitesList';

  /// Reads this operation's current cache entry through [cache], decoding
  /// it as [SitesListData]. Returns `null` when absent or incomplete.
  static Future<SitesListData?> readFrom(
    shalom_core.CacheProxy cache, {
    SitesListVariables? variables,
  }) async {
    return await cache.readOperation<SitesListData>(
      name: 'SitesList',
      decoder: fromShalomValue,
      jsonDecoder: fromJson,

      variables: variables?.toShalomValue(),
    );
  }

  /// Evicts this operation's cached entry (matched by [variables]) through
  /// [cache], notifying any active subscribers. Returns `false` if no
  /// matching cache entry existed.
  static Future<bool> evictFrom(
    shalom_core.CacheProxy cache, {
    SitesListVariables? variables,
  }) {
    return cache.evictOperation(
      name: 'SitesList',

      variables: variables?.toShalomValue(),
    );
  }

  /// Inserts [edge] into the loaded list of this query, without a request.
  /// A new edge goes to the start of the list, or to its end with [atEnd].
  /// If its node is already listed, that edge is updated where it is.
  /// Completes with `false` when the list is not loaded.
  static Future<bool> insertEdgeInto(
    shalom_core.CacheProxy cache, {

    required SitesListVariables variables,

    required SitesList_sitesConnection_edges edge,
    bool atEnd = false,
  }) {
    return cache.insertJsonConnectionEdgeAsync(
      name: 'SitesList',

      variables: variables.toJson(),

      edge: edge.toJson(),
      atEnd: atEnd,
    );
  }

  /// Removes the edge of the node with [id] from the loaded list of this
  /// query. The entity stays in the cache and in every other list.
  /// Completes with `false` when the node is not listed.
  static Future<bool> removeNodeFrom(
    shalom_core.CacheProxy cache, {

    required SitesListVariables variables,

    required String id,
  }) {
    return cache.removeConnectionNodeAsync(
      name: 'SitesList',

      variables: variables.toJson(),

      id: id,
    );
  }
}

class SitesList_sitesConnection {
  static String G__typename = "SiteConnection";

  /// class members

  final List<SitesList_sitesConnection_edges> edges;

  final SitesList_sitesConnection_pageInfo pageInfo;

  final int totalCount;

  // Getter for typename (public accessor for static __typename field)
  String get $__typename => G__typename;

  // keywordargs constructor
  SitesList_sitesConnection({
    required this.edges,

    required this.pageInfo,

    required this.totalCount,
  });

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is SitesList_sitesConnection &&
            const ListEquality().equals(edges, other.edges) &&
            pageInfo == other.pageInfo &&
            totalCount == other.totalCount);
  }

  @override
  int get hashCode => Object.hashAll([
    edges,

    pageInfo,

    totalCount,

    SitesList_sitesConnection.G__typename,
  ]);

  shalom_core.JsonObject toJson() {
    return {
      'edges': this.edges.map((e) => e.toJson()).toList(),

      'pageInfo': this.pageInfo.toJson(),

      'totalCount': this.totalCount,
    };
  }

  shalom_core.ShalomJsonValue toShalomValue() => shalom_core.shalomJsonObject({
    'edges': shalom_core.shalomJsonArray(
      this.edges!.map((e) => e!.toShalomValue()),
    ),

    'pageInfo': this.pageInfo!.toShalomValue(),

    'totalCount': shalom_core.shalomJsonValue(this.totalCount!),
  });

  static SitesList_sitesConnection fromJson(shalom_core.JsonObject data) {
    final List<SitesList_sitesConnection_edges> edges$value =
        (data['edges'] as List<dynamic>)
            .map(
              (e) => SitesList_sitesConnection_edges.fromJson(
                e as shalom_core.JsonObject,
              ),
            )
            .toList();

    final SitesList_sitesConnection_pageInfo pageInfo$value =
        SitesList_sitesConnection_pageInfo.fromJson(
          data['pageInfo'] as shalom_core.JsonObject,
        );

    final int totalCount$value = data['totalCount'] as int;

    return SitesList_sitesConnection(
      edges: edges$value,

      pageInfo: pageInfo$value,

      totalCount: totalCount$value,
    );
  }

  static SitesList_sitesConnection fromShalomValue(
    shalom_core.ShalomJsonValue data,
  ) {
    final shalom_core.ShalomJsonValue? edges$raw = data.field('edges');
    final List<SitesList_sitesConnection_edges> edges$value = edges$raw!
        .listValue
        .map((e) => SitesList_sitesConnection_edges.fromShalomValue(e!))
        .toList();
    final shalom_core.ShalomJsonValue? pageInfo$raw = data.field('pageInfo');
    final SitesList_sitesConnection_pageInfo pageInfo$value =
        SitesList_sitesConnection_pageInfo.fromShalomValue(pageInfo$raw!);
    final shalom_core.ShalomJsonValue? totalCount$raw = data.field(
      'totalCount',
    );
    final int totalCount$value = totalCount$raw!.intValue;
    return SitesList_sitesConnection(
      edges: edges$value,
      pageInfo: pageInfo$value,
      totalCount: totalCount$value,
    );
  }
}

class SitesList_sitesConnection_edges {
  static String G__typename = "SiteEdge";

  /// class members

  final String cursor;

  final SitesList_sitesConnection_edges_node node;

  // Getter for typename (public accessor for static __typename field)
  String get $__typename => G__typename;

  // keywordargs constructor
  SitesList_sitesConnection_edges({required this.cursor, required this.node});

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is SitesList_sitesConnection_edges &&
            cursor == other.cursor &&
            node == other.node);
  }

  @override
  int get hashCode => Object.hashAll([
    cursor,

    node,

    SitesList_sitesConnection_edges.G__typename,
  ]);

  shalom_core.JsonObject toJson() {
    return {'cursor': this.cursor, 'node': this.node.toJson()};
  }

  shalom_core.ShalomJsonValue toShalomValue() => shalom_core.shalomJsonObject({
    'cursor': shalom_core.shalomJsonValue(this.cursor!),

    'node': this.node!.toShalomValue(),
  });

  static SitesList_sitesConnection_edges fromJson(shalom_core.JsonObject data) {
    final String cursor$value = data['cursor'] as String;

    final SitesList_sitesConnection_edges_node node$value =
        SitesList_sitesConnection_edges_node.fromJson(
          data['node'] as shalom_core.JsonObject,
        );

    return SitesList_sitesConnection_edges(
      cursor: cursor$value,

      node: node$value,
    );
  }

  static SitesList_sitesConnection_edges fromShalomValue(
    shalom_core.ShalomJsonValue data,
  ) {
    final shalom_core.ShalomJsonValue? cursor$raw = data.field('cursor');
    final String cursor$value = cursor$raw!.stringValue;
    final shalom_core.ShalomJsonValue? node$raw = data.field('node');
    final SitesList_sitesConnection_edges_node node$value =
        SitesList_sitesConnection_edges_node.fromShalomValue(node$raw!);
    return SitesList_sitesConnection_edges(
      cursor: cursor$value,
      node: node$value,
    );
  }
}

class SitesList_sitesConnection_edges_node {
  static String G__typename = "Site";

  /// class members

  final String id;

  final String name;

  // Getter for typename (public accessor for static __typename field)
  String get $__typename => G__typename;

  // keywordargs constructor
  SitesList_sitesConnection_edges_node({required this.id, required this.name});

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is SitesList_sitesConnection_edges_node &&
            id == other.id &&
            name == other.name);
  }

  @override
  int get hashCode => Object.hashAll([
    id,

    name,

    SitesList_sitesConnection_edges_node.G__typename,
  ]);

  shalom_core.JsonObject toJson() {
    return {'id': this.id, 'name': this.name};
  }

  shalom_core.ShalomJsonValue toShalomValue() => shalom_core.shalomJsonObject({
    'id': shalom_core.shalomJsonValue(this.id!),

    'name': shalom_core.shalomJsonValue(this.name!),
  });

  static SitesList_sitesConnection_edges_node fromJson(
    shalom_core.JsonObject data,
  ) {
    final String id$value = data['id'] as String;

    final String name$value = data['name'] as String;

    return SitesList_sitesConnection_edges_node(id: id$value, name: name$value);
  }

  static SitesList_sitesConnection_edges_node fromShalomValue(
    shalom_core.ShalomJsonValue data,
  ) {
    final shalom_core.ShalomJsonValue? id$raw = data.field('id');
    final String id$value = id$raw!.stringValue;
    final shalom_core.ShalomJsonValue? name$raw = data.field('name');
    final String name$value = name$raw!.stringValue;
    return SitesList_sitesConnection_edges_node(id: id$value, name: name$value);
  }
}

class SitesList_sitesConnection_pageInfo {
  static String G__typename = "PageInfo";

  /// class members

  final String? endCursor;

  final bool hasNextPage;

  // Getter for typename (public accessor for static __typename field)
  String get $__typename => G__typename;

  // keywordargs constructor
  SitesList_sitesConnection_pageInfo({
    this.endCursor,

    required this.hasNextPage,
  });

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is SitesList_sitesConnection_pageInfo &&
            endCursor == other.endCursor &&
            hasNextPage == other.hasNextPage);
  }

  @override
  int get hashCode => Object.hashAll([
    endCursor,

    hasNextPage,

    SitesList_sitesConnection_pageInfo.G__typename,
  ]);

  shalom_core.JsonObject toJson() {
    return {'endCursor': this.endCursor, 'hasNextPage': this.hasNextPage};
  }

  shalom_core.ShalomJsonValue toShalomValue() => shalom_core.shalomJsonObject({
    'endCursor': this.endCursor == null
        ? shalom_core.shalomJsonValue(null)
        : shalom_core.shalomJsonValue(this.endCursor!),

    'hasNextPage': shalom_core.shalomJsonValue(this.hasNextPage!),
  });

  static SitesList_sitesConnection_pageInfo fromJson(
    shalom_core.JsonObject data,
  ) {
    final String? endCursor$value = data['endCursor'] as String?;

    final bool hasNextPage$value = data['hasNextPage'] as bool;

    return SitesList_sitesConnection_pageInfo(
      endCursor: endCursor$value,

      hasNextPage: hasNextPage$value,
    );
  }

  static SitesList_sitesConnection_pageInfo fromShalomValue(
    shalom_core.ShalomJsonValue data,
  ) {
    final shalom_core.ShalomJsonValue? endCursor$raw = data.field('endCursor');
    final String? endCursor$value =
        endCursor$raw == null || endCursor$raw!.isNull
        ? null
        : endCursor$raw!.stringValue;
    final shalom_core.ShalomJsonValue? hasNextPage$raw = data.field(
      'hasNextPage',
    );
    final bool hasNextPage$value = hasNextPage$raw!.boolValue;
    return SitesList_sitesConnection_pageInfo(
      endCursor: endCursor$value,
      hasNextPage: hasNextPage$value,
    );
  }
}

// ------------ END OBJECT DEFINITIONS -------------

// ------------ UNION DEFINITIONS -------------

// ------------ END UNION DEFINITIONS -------------

// ------------ INTERFACE DEFINITIONS -------------

// ------------ END INTERFACE DEFINITIONS -------------

// ------------ MULTI-TYPE LIST EXTENSIONS -------------

// ------------ END MULTI-TYPE LIST EXTENSIONS -------------

// ------------ widget API -------------

final class SitesListObservable {
  final shalom_core.ExecutionPolicyInput executionPolicy;
  final shalom_core.RetryDelay retryDelay;
  final Duration? autoRefetch;

  final SitesListVariables variables;

  const SitesListObservable({
    required this.variables,

    this.executionPolicy = shalom_core.ExecutionPolicyInput.cacheFirst,
    this.retryDelay = const shalom_core.RetryDelay.inherit(),
    this.autoRefetch,
  });

  String operation$Name() => 'SitesList';

  Stream<shalom_core.GraphQLResponse<SitesListData>> observe(
    shalom_core.ShalomRuntimeClient client,
  ) {
    return client.request<SitesListData>(
      name: operation$Name(),

      variables: client.usesOpaqueCache ? null : variables.toShalomValue(),
      jsonVariables: client.usesOpaqueCache ? variables.toJson() : null,

      decoder: SitesListData.fromShalomValue,
      jsonDecoder: SitesListData.fromJson,
      executionPolicy: executionPolicy,
      retryDelay: retryDelay,
      autoRefetch: autoRefetch,
    );
  }

  /// Requests the page after the loaded ones and merges it into the list
  /// that [observe] delivers. See [shalom_core.ShalomRuntimeClient.fetchNextPage].
  Future<shalom_core.GraphQLResponse<bool>> fetchNextPage(
    shalom_core.ShalomRuntimeClient client,
  ) {
    return client.fetchNextPage(
      name: operation$Name(),

      jsonVariables: variables.toJson(),
    );
  }
}

final class SitesListVariables {
  final shalom_core.Maybe<String?> filter;

  final int first;

  const SitesListVariables({
    this.filter = const shalom_core.None(),

    required this.first,
  });

  shalom_core.JsonObject toJson() {
    shalom_core.JsonObject data = {};

    if (filter.isSome()) {
      final value = this.filter.some();
      data["filter"] = value;
    }
    data["first"] = this.first;

    return data;
  }

  shalom_core.ShalomJsonValue toShalomValue() {
    final $data = <String, shalom_core.ShalomJsonValue>{};
    if (filter.isSome()) {
      final $value = this.filter.some();
      $data["filter"] = $value == null
          ? shalom_core.shalomJsonValue(null)
          : shalom_core.shalomJsonValue($value!);
    }
    $data["first"] = shalom_core.shalomJsonValue(this.first!);
    return shalom_core.shalomJsonObject($data);
  }

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is SitesListVariables &&
            this.filter == other.filter &&
            this.first == other.first);
  }

  @override
  int get hashCode => Object.hashAll([filter, first]);
}

// ------------ END widget API -------------
