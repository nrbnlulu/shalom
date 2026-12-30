import 'shalom_core_base.dart';

/// Used by mutation receipts to release owner-local replay history when
/// their rollback capability is explicitly released or garbage collected.
abstract interface class OptimisticLeaseOwner {
  void releaseOptimistic(BigInt writeId);
}

/// Only the observer which initiated a network write receives its response
/// metadata or a forced first/recovery delivery when no dependency changed.
typedef NetworkDelivery = ({
  int observer,
  List<JsonObject>? errors,
  JsonObject? extensions,
});

/// [field] is the response name of a query's `@connection` field. [after]
/// and [first] are the variables bound to its pagination arguments.
typedef ConnectionField = ({String field, String after, String? first});

/// Operations performed on the isolate that owns the retained values.
abstract interface class OpaqueCacheApi {
  JsonObject? read(
    String name, {
    JsonObject? variables,
    String? fragmentAnchor,
  });
  Stream<GraphQLData<JsonObject>> watch(
    String name, {
    required int observer,
    JsonObject? variables,
    String? fragmentAnchor,
  });
  void write(
    String name,
    JsonObject data, {
    NetworkDelivery? delivery,
    JsonObject? variables,
    String? fragmentAnchor,
  });
  Request requestFor(String name, JsonObject? variables);
  Future<void> writeAsync(
    String name,
    JsonObject data, {
    NetworkDelivery? delivery,
    JsonObject? variables,
    bool Function()? current,
  });
  bool delete(String id);
  bool upsertListItem(
    String name,
    List<String> path,
    JsonObject item, {
    String? parentId,
    JsonObject? variables,
  });

  /// The `@connection` field of [name], or null for any other operation.
  ConnectionField? connectionField(String name);

  /// Identifies the list of a connection that [variables] read.
  String connectionListKey(String name, {JsonObject? variables});

  /// The stored `pageInfo` of a connection, null until it is loaded.
  JsonObject? connectionPageInfo(String name, {JsonObject? variables});
  bool insertConnectionEdge(
    String name,
    JsonObject edge, {
    JsonObject? variables,
    bool atEnd = false,
  });
  bool removeConnectionNode(String name, String id, {JsonObject? variables});
  bool evict(String name, {JsonObject? variables});
  int collectGarbage();
  void checkpoint(int action);
  void batch(void Function() changes);
  List<String> keys();
  Map<String, int> stats();
  JsonObject? entry(String key);
  List<String> dependencies(String name, JsonObject? variables, String? anchor);
  JsonObject? observedResult(String name, JsonObject? variables);
  void dispose();
}
