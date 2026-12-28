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
  if (value == null || value is bool || value is String) {
    return value;
  }
  if (value is num) return value.isFinite ? value : null;
  if (value is _FrozenList || value is _FrozenMap || value is SnapshotList) {
    return value;
  }
  if (value is List) {
    if (depth == 1 && value.isNotEmpty && value.first is Map) {
      return SnapshotList<Object?>.build(
        value.length,
        (i) => snapshotJson(value[i], depth + 1),
      );
    }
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

// Copy only the page directory and touched pages. No snapshot retains its
// predecessor, even if a watch receives an unbounded sequence of patches.
final class SnapshotList<T> extends UnmodifiableListView<T> {
  static const _size = 64;
  final List<List<T>> _pages;
  SnapshotList._(this._pages, int length) : super(_Pages<T>(_pages, length));

  factory SnapshotList.build(int length, T Function(int) item) =>
      SnapshotList._([
        for (var start = 0; start < length; start += _size)
          List<T>.generate(
            (length - start).clamp(0, _size),
            (i) => item(start + i),
            growable: false,
          ),
      ], length);

  SnapshotList<T> replace(Map<int, T> changes) {
    final pages = _pages.toList(growable: false);
    for (final entry in changes.entries) {
      final page = entry.key ~/ _size;
      if (identical(pages[page], _pages[page])) {
        pages[page] = pages[page].toList(growable: false);
      }
      pages[page][entry.key % _size] = entry.value;
    }
    return SnapshotList._(pages, length);
  }

  SnapshotList<R> decode<R>(Expando<Object> memo, R Function(T) decode) {
    List<R> page(List<T> input) {
      final cached = memo[input];
      if (cached is List<R>) return cached;
      final result = input
          .map<R>((item) {
            if (item is! JsonObject) return decode(item);
            final row = memo[item];
            if (row != null && row is R) return row as R;
            final value = decode(item);
            memo[item] = value as Object?;
            return value;
          })
          .toList(growable: false);
      memo[input] = result;
      return result;
    }

    return SnapshotList<R>._(_pages.map(page).toList(growable: false), length);
  }
}

final class _Pages<T> extends ListBase<T> {
  final List<List<T>> pages;
  @override
  final int length;
  _Pages(this.pages, this.length);
  @override
  T operator [](int index) {
    RangeError.checkValidIndex(index, this);
    return pages[index ~/ SnapshotList._size][index % SnapshotList._size];
  }

  @override
  void operator []=(int index, T value) =>
      throw UnsupportedError('Immutable snapshot');
  @override
  set length(int value) => throw UnsupportedError('Immutable snapshot');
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
