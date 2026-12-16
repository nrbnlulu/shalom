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
  bool upsertList(
    String name,
    String field,
    List<JsonObject> items, {
    JsonObject? variables,
    String? timestampField,
  });
  bool delete(String id);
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
