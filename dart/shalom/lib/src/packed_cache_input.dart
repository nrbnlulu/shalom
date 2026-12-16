import 'dart:convert';

import 'immutable_json.dart';
import 'shalom_core_base.dart' show JsonObject;

/// Wire nodes contain only shape, entity metadata, and slot addresses.
/// Container handles are temporary: only a container selected as a custom
/// scalar can survive normalization, independently of the scalar chunks.
final class PackedCacheInput {
  static const _chunkSize = 128; // Matches the native input cursor.
  static final _encoder = JsonUtf8Encoder();
  static final _surrogate = RegExp(r'[\uD800-\uDFFF]');
  final chunks = <List<Object?>>[];
  final containers = <Object>[];
  late final List<int> tree;
  final bool staged;
  int _nextSlot = 0;

  PackedCacheInput(JsonObject data, {required this.staged}) {
    tree = _encoder.convert(_pack(data).shape);
  }

  // Match the native metadata callback's UTF-8 conversion for unpaired
  // surrogates. The opaque Dart slot still carries the original scalar.
  static String _wireText(String value) =>
      _surrogate.hasMatch(value) ? utf8.decode(utf8.encode(value)) : value;

  ({Object? shape, Object? snapshot}) _pack(
    Object? value, {
    bool metadata = false,
    int depth = 0,
  }) {
    if (depth > 128) {
      if (staged) throw const FormatException('JSON nesting exceeds 128');
      return (shape: false, snapshot: value);
    }
    if (value == null) return (shape: null, snapshot: null);
    if (value is double && !value.isFinite) {
      return (shape: null, snapshot: null);
    }
    if (value is String || value is num || value is bool) {
      final slot = _nextSlot++;
      if (slot % _chunkSize == 0) chunks.add([]);
      chunks.last.add(value);
      if (metadata && (value is String || value is num)) {
        return (
          shape: value is String
              ? 's$slot:${_wireText(value)}'
              : '${value is double && value.abs() > 9007199254740991 ? 'u' : 'n'}$slot:$value',
          snapshot: value,
        );
      }
      return (shape: slot, snapshot: value);
    }
    if (value is List) {
      final shape = <Object?>[containers.length];
      final snapshot = staged ? <Object?>[] : null;
      final position = containers.length;
      containers.add(value);
      for (final item in value) {
        final child = _pack(item, depth: depth + 1);
        shape.add(child.shape);
        snapshot?.add(child.snapshot);
      }
      if (snapshot != null) containers[position] = sealOwnedList(snapshot);
      return (shape: shape, snapshot: containers[position]);
    }
    if (value is Map) {
      final position = containers.length;
      containers.add(value);
      final marker = value.length == 1 ? value['__shalom_observed_ref'] : null;
      final observed =
          marker is Map &&
          marker['observable_id'] is String &&
          marker['anchor'] is String;
      // Only wire keys are escaped. Projection of a JSON scalar uses the
      // original Dart keys, including NULs.
      final shape = <String, Object?>{
        '\u0000': observed ? -1 - position : position,
      };
      final snapshot = staged ? <String, dynamic>{} : null;
      for (final entry in value.entries) {
        final key = entry.key;
        if (key is! String) {
          if (staged) throw const FormatException('Not a JSON object key');
          continue;
        }
        final child = _pack(
          entry.value,
          metadata: key == 'id' || key == '__typename',
          depth: depth + 1,
        );
        final wireKey = _wireText(key);
        shape[wireKey.startsWith('\u0000') ? '\u0000$wireKey' : wireKey] =
            child.shape;
        snapshot?[key] = child.snapshot;
      }
      if (snapshot != null) containers[position] = sealOwnedMap(snapshot);
      return (shape: shape, snapshot: containers[position]);
    }
    if (staged) throw const FormatException('Not a JSON value');
    return (shape: false, snapshot: value);
  }
}
