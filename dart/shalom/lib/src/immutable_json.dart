import 'dart:collection';

import 'shalom_core_base.dart' show JsonObject;

/// Prepare stable input for a cache write that may yield. Caller-owned
/// containers are copied once; leaves and previously prepared subtrees are
/// reused. Ordinary unmodifiable views are copied because their backing
/// containers may still be mutable.
JsonObject immutableCacheData(JsonObject data) =>
    snapshotJson(data) as JsonObject;

Object? snapshotJson(Object? value, [int depth = 0]) {
  if (depth > 128) throw const FormatException('JSON nesting exceeds 128');
  if (value == null || value is bool || value is String || value is int) {
    return value;
  }
  if (value is double) return value.isFinite ? value : null;
  if (value is _FrozenList || value is _FrozenMap) return value;
  if (value is List) {
    return _FrozenList(
      value.map((v) => snapshotJson(v, depth + 1)).toList(growable: false),
    );
  }
  if (value is Map) {
    return _FrozenMap({
      for (final entry in value.entries)
        entry.key as String: snapshotJson(entry.value, depth + 1),
    });
  }
  throw const FormatException('Not a JSON value');
}

// Only the projection reader may transfer a fresh, otherwise inaccessible
// container to these factories. Expose only immutableCacheData to clients.
List<Object?> sealOwnedList(List<Object?> owned) => _FrozenList(owned);
JsonObject sealOwnedMap(JsonObject owned) => _FrozenMap(owned);

final class _FrozenList extends UnmodifiableListView<Object?> {
  _FrozenList(List<Object?> super.source);
}

final class _FrozenMap extends UnmodifiableMapView<String, dynamic> {
  _FrozenMap(super.source);
}

bool equalCacheValues(Object? left, Object? right) {
  if (identical(left, right)) return true;
  if (left is List && right is List) {
    if (left.length != right.length) return false;
    for (var i = 0; i < left.length; i++) {
      if (!equalCacheValues(left[i], right[i])) return false;
    }
    return true;
  }
  if (left is Map && right is Map) {
    return left.length == right.length &&
        left.keys.every(
          (key) =>
              right.containsKey(key) && equalCacheValues(left[key], right[key]),
        );
  }
  if (left is double && right is double && left == 0 && right == 0) {
    return left.isNegative == right.isNegative;
  }
  return (left is int) == (right is int) && left == right;
}
