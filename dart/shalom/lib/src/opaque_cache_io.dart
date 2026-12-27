import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'immutable_json.dart';
import 'opaque_cache.dart';
import 'packed_cache_input.dart';
import 'rust/api/runtime.dart';
import 'rust/frb_generated.dart';
import 'shalom_core_base.dart';
part 'dart_value_callbacks.dart';

typedef _Reply = Handle Function(Pointer<Uint8>, UintPtr);
typedef _Call = Handle Function(
  Pointer<Void>,
  Pointer<Uint8>,
  UintPtr,
  Pointer<Uint8>,
  UintPtr,
  Handle,
  Pointer<NativeFunction<_Reply>>,
);
Object? _decodeReply(Pointer<Uint8> bytes, int length) =>
    jsonDecode(utf8.decode(bytes.asTypedList(length)));

class NativeCacheBridge implements CacheBridge, Finalizable {
  final Object? Function(
    Pointer<Void>,
    Pointer<Uint8>,
    int,
    Pointer<Uint8>,
    int,
    Object?,
    Pointer<NativeFunction<_Reply>>,
  )
  _call;
  final void Function(Pointer<Void>) _close;
  final Pointer<Void> _cache;
  static final _finalizer =
      Finalizer<(Pointer<Void>, void Function(Pointer<Void>))>(
        (s) => s.$2(s.$1),
      );
  NativeCacheBridge(DynamicLibrary lib, RuntimeHandle runtime, Duration grace)
    : _call = lib
          .lookupFunction<
            _Call,
            Object? Function(
              Pointer<Void>,
              Pointer<Uint8>,
              int,
              Pointer<Uint8>,
              int,
              Object?,
              Pointer<NativeFunction<_Reply>>,
            )
          >('shalom_packed_cache_call'),
      _close = lib
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('shalom_opaque_close'),
      _cache = using((arena) {
        final open = lib
            .lookupFunction<
              Pointer<Void> Function(UintPtr, Uint64, Pointer<_Callbacks>),
              Pointer<Void> Function(int, int, Pointer<_Callbacks>)
            >('shalom_packed_cache_open_v2');
        return open(
          // ignore: invalid_use_of_internal_member
          (runtime as RuntimeHandleImpl).frbInternalCstEncode(move: false),
          grace.inMilliseconds,
          _Callbacks.create(arena),
        );
      }) {
    _finalizer.attach(this, (_cache, _close), detach: this);
  }

  @override
  Object prepareStagedWrite(JsonObject data) =>
      PackedCacheInput(data, staged: true);

  @override
  Object? call(String text, String op, Object? data, {int? start}) {
    final PackedCacheInput? input;
    if (op == 'upsertListItem' ||
        op == 'insertEdge' ||
        (op == 'write' && (start ?? -1) <= 0)) {
      input = data is PackedCacheInput
          ? data
          : PackedCacheInput(data as JsonObject, staged: false);
    } else {
      input = null;
    }
    final bytes = utf8.encode(text);
    return using((arena) {
      final p = arena<Uint8>(bytes.length);
      p.asTypedList(bytes.length).setAll(0, bytes);
      final tree = input?.tree;
      final pointer = tree == null
          ? nullptr.cast<Uint8>()
          : arena<Uint8>(tree.length);
      if (tree != null) pointer.asTypedList(tree.length).setAll(0, tree);
      final raw = _call(
        _cache,
        p,
        bytes.length,
        pointer,
        tree?.length ?? 0,
        input == null ? null : [input.chunks, input.containers],
        Pointer.fromFunction<_Reply>(_decodeReply),
      );
      if ((op == 'read' ||
              op == 'partial' ||
              op == 'entry' ||
              op == 'pageInfo') &&
          (raw == null || raw is JsonObject)) {
        return raw;
      }
      final result = raw as List;
      if (result.first != true) throw FormatException(result.last as String);
      return result.last;
    });
  }

  @override
  void dispose() {
    _finalizer.detach(this);
    _close(_cache);
  }
}
