import 'dart:convert';
import 'dart:js_interop';

import 'immutable_json.dart';
import 'opaque_cache.dart';
import 'rust/api/runtime.dart';
import 'rust/frb_generated.dart';
import 'shalom_core_base.dart';

@JS('wasm_bindgen.WebOpaqueCache')
extension type _WasmCache._(JSObject _) implements JSObject {
  external factory _WasmCache(int runtime, double grace, JSFunction host);
  external JSAny command(String text, int root);
  external void free();
}

/// The Wasm owner holds boxed Dart leaves. Slot indices are only valid inside
/// one synchronous command; slot zero denotes null. No response tree is jsified.
class WebCacheBridge implements CacheBridge {
  final _host = _WebValues();
  late final _WasmCache _owner;
  WebCacheBridge(RuntimeHandle runtime, Duration grace) {
    // Transfer one cloned FRB reference, consumed by the Wasm constructor.
    // ignore: invalid_use_of_internal_member
    final ptr = (runtime as RuntimeHandleImpl).frbInternalCstEncode(
      move: false,
    );
    _owner = _WasmCache(
      ptr,
      grace.inMilliseconds.toDouble(),
      _host.dispatch.toJS,
    );
  }
  @override
  Object prepareStagedWrite(JsonObject data) => immutableCacheData(data);

  @override
  Object? call(String text, String op, Object? data, {int? start}) {
    try {
      final result = _owner.command(text, _host.slot(data));
      if (result.isA<JSNumber>()) return _host.value(result);
      final reply = jsonDecode((result as JSString).toDart) as List;
      if (reply.first != true) throw FormatException(reply.last as String);
      return reply.last;
    } on FormatException {
      rethrow;
    } catch (error) {
      throw FormatException(error.toString());
    } finally {
      _host.clear();
    }
  }

  @override
  void dispose() => _owner.free();
}

// Separate from the JS owner so the Wasm callback cannot keep its own
// wasm-bindgen finalizer target alive.
class _WebValues {
  final _slots = <Object?>[null];
  void clear() {
    _slots.length = 1;
  }

  int slot(Object? value) {
    if (value == null) return 0;
    _slots.add(value);
    return _slots.length - 1;
  }

  Object? value(JSAny? slot) => _slots[(slot as JSNumber).toDartInt];
  JSAny? dispatch(JSString operation, JSAny? a, JSAny? b) {
    switch (operation.toDart) {
      case 'equal':
        return equalCacheValues(
          (a as JSBoxedDartObject).toDart,
          (b as JSBoxedDartObject).toDart,
        ).toJS;
      case 'local':
        return slot((a as JSBoxedDartObject).toDart).toJS;
      case 'retain':
        return snapshotJson(value(a))?.toJSBox;
      case 'keep':
        // A value that cannot be frozen is still delivered, just not reused.
        try {
          return snapshotJson(value(a))?.toJSBox;
        } on FormatException {
          return null;
        }
      case 'isMap':
        return (value(a) is Map).toJS;
      case 'field':
        final map = value(a) as Map;
        final key = (b as JSString).toDart;
        if (map.containsKey(key)) return slot(map[key]).toJS;
        final marker = map.length == 1 ? map['__shalom_observed_ref'] : null;
        return (marker is Map &&
                    marker['observable_id'] is String &&
                    marker['anchor'] is String
                ? -2
                : -1)
            .toJS;
      case 'length':
        final item = value(a);
        return item is List ? item.length.toJS : null;
      case 'at':
        return slot((value(a) as List)[(b as JSNumber).toDartInt]).toJS;
      case 'string':
        final item = value(a);
        return item is String ? item.toJS : null;
      case 'id':
        final item = value(a);
        if (item is double && !item.isFinite) return null;
        if (item is double && item.abs() > 9007199254740991) {
          throw const FormatException(
            'Unsafe numeric entity id; send a quoted ID',
          );
        }
        return item is String || item is num ? item.toString().toJS : null;
      case 'literal':
        return slot(jsonDecode((a as JSString).toDart)).toJS;
      case 'list':
        return slot([
          for (final index in (a as JSArray<JSNumber>).toDart) value(index),
        ]).toJS;
      case 'map':
        final entries = (a as JSArray<JSAny>).toDart;
        return slot(<String, dynamic>{
          for (var i = 0; i < entries.length; i += 2)
            (entries[i] as JSString).toDart: value(entries[i + 1]),
        }).toJS;
      default:
        throw StateError('Unknown Wasm cache operation: $operation');
    }
  }
}
