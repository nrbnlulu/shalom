import 'package:shalom/src/shalom_core_base.dart'
    show
        FragmentInterface,
        OperationInterface,
        ShalomJsonValue,
        JsonObject,
        ShalomListRef;

import 'runtime_client.dart' show ShalomRuntimeClient;

/// A focused cache interface passed to mutation `update` callbacks.
///
/// Mirrors Apollo's `cache` argument in `useMutation({ update(cache, data) })`:
/// read a query's current cached data, modify it, and write it back — all
/// within a single mutation response handler.
class CacheProxy {
  final ShalomRuntimeClient _client;

  const CacheProxy(this._client);

  /// Atomically upsert into a list returned by an `@updateable` query.
  bool upsertJsonListItem({
    required ShalomListRef<Object?> target,
    required JsonObject item,
  }) => _client.upsertJsonListItem(target: target, item: item);

  /// [upsertJsonListItem] for code that must also work with a worker isolate.
  Future<bool> upsertJsonListItemAsync({
    required ShalomListRef<Object?> target,
    required JsonObject item,
  }) => _client.upsertJsonListItemAsync(target: target, item: item);

  /// Insert [edge] into the loaded list of a `@connection` query, see
  /// [ShalomRuntimeClient.insertJsonConnectionEdge].
  bool insertJsonConnectionEdge({
    required String name,
    JsonObject? variables,
    required JsonObject edge,
    bool atEnd = false,
  }) => _client.insertJsonConnectionEdge(
    name: name,
    variables: variables,
    edge: edge,
    atEnd: atEnd,
  );

  /// Remove the edge of the node with [id] from the loaded list of a
  /// `@connection` query, see [ShalomRuntimeClient.removeConnectionNode].
  bool removeConnectionNode({
    required String name,
    JsonObject? variables,
    required String id,
  }) => _client.removeConnectionNode(name: name, variables: variables, id: id);

  /// [insertJsonConnectionEdge] for code that must also work with a worker
  /// isolate.
  Future<bool> insertJsonConnectionEdgeAsync({
    required String name,
    JsonObject? variables,
    required JsonObject edge,
    bool atEnd = false,
  }) => _client.insertJsonConnectionEdgeAsync(
    name: name,
    variables: variables,
    edge: edge,
    atEnd: atEnd,
  );

  /// [removeConnectionNode] for code that must also work with a worker
  /// isolate.
  Future<bool> removeConnectionNodeAsync({
    required String name,
    JsonObject? variables,
    required String id,
  }) => _client.removeConnectionNodeAsync(
    name: name,
    variables: variables,
    id: id,
  );

  /// Read the current cache for operation [name].
  ///
  /// Returns `null` when the data is absent or incomplete (missing refs).
  Future<T?> readOperation<T>({
    required String name,
    required T Function(ShalomJsonValue) decoder,
    T Function(JsonObject)? jsonDecoder,
    ShalomJsonValue? variables,
  }) => _client.readOperation(
    name: name,
    decoder: decoder,
    jsonDecoder: jsonDecoder,
    variables: variables,
  );

  /// Write [data] to the cache for its generated operation, normalizing it
  /// and notifying any active subscribers.
  Future<void> writeOperation<T extends OperationInterface>({
    required T data,
    ShalomJsonValue? variables,
  }) => _client.writeOperation(data: data, variables: variables);

  /// Evict operation [name]'s cached root field(s) (matched by [variables])
  /// and notify any active subscribers.
  ///
  /// Returns `false` if no matching cache entry existed.
  Future<bool> evictOperation({
    required String name,
    ShalomJsonValue? variables,
  }) => _client.evictOperation(name: name, variables: variables);

  /// Delete an entity record directly from the normalized cache by its [id].
  ///
  /// Removes the normalized record, unlinks references to it from other
  /// cached records and lists, and notifies matching observers.
  ///
  /// Returns `true` if an entity with the given id was present and removed,
  /// or `false` if it was not found in the cache.
  Future<bool> delete(String id) => _client.delete(id);

  /// Read an entity from the cache through the fragment's selection set.
  ///
  /// Returns `null` when the entity is absent or has missing refs.
  Future<T?> readFragment<T>({
    required String fragmentName,
    required String entityKey,
    required T Function(ShalomJsonValue) decoder,
    T Function(JsonObject)? jsonDecoder,
  }) => _client.readFragment(
    fragmentName: fragmentName,
    entityKey: entityKey,
    decoder: decoder,
    jsonDecoder: jsonDecoder,
  );

  /// Write [data] directly into the entity store using the fragment's
  /// selection set, then notify all affected subscribers.
  ///
  /// The target entity is derived from [data]'s `entity$Type()`/`entity$Id()`
  /// — no separate `entityKey` is needed.
  Future<void> writeFragment<T extends FragmentInterface>({required T data}) =>
      _client.writeFragment(data: data);
}
