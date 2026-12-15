part of 'opaque_cache_io.dart';

// Layout matches dart_value::Callbacks. Rust copies the table when opening
// the cache; trampolines belong to this isolate, never to a worker thread.
typedef _Kind = Int32 Function(Handle);
typedef _Field = Handle Function(Handle, Handle, Pointer<Int8>);
typedef _Length = IntPtr Function(Handle);
typedef _At = Handle Function(Handle, IntPtr);
typedef _Bytes = Handle Function(Pointer<Uint8>, UintPtr);
typedef _Resize = Pointer<Uint8> Function(Pointer<Void>, UintPtr);
typedef _Metadata = Int32 Function(
  Handle,
  Pointer<Void>,
  Pointer<NativeFunction<_Resize>>,
);
typedef _Freeze = Handle Function(Handle, Pointer<Int8>);
typedef _FreezeCompare = Handle Function(Handle, Handle, Handle, Pointer<Int8>);
typedef _FinishComparisons = Int32 Function(Handle, Pointer<Uint8>, UintPtr);
typedef _Unary = Handle Function(Handle);
typedef _Equal = Bool Function(Handle, Handle);
typedef _List = Handle Function(UintPtr);
typedef _Set = Handle Function(Handle, UintPtr, Handle);

final class _Callbacks extends Struct {
  external Pointer<NativeFunction<_Kind>> kind;
  external Pointer<NativeFunction<_Field>> field;
  external Pointer<NativeFunction<_Length>> length;
  external Pointer<NativeFunction<_At>> at;
  external Pointer<NativeFunction<_Bytes>> key;
  external Pointer<NativeFunction<_Metadata>> metadata;
  external Pointer<NativeFunction<_Freeze>> freeze;
  external Pointer<NativeFunction<_Equal>> equal;
  external Pointer<NativeFunction<_Bytes>> literal;
  external Pointer<NativeFunction<_List>> list;
  external Pointer<NativeFunction<_Set>> set;
  external Pointer<NativeFunction<_Unary>> object;
  external Pointer<NativeFunction<_FreezeCompare>> freezeCompare;
  external Pointer<NativeFunction<_FinishComparisons>> finishComparisons;

  static Pointer<_Callbacks> create(Arena arena) {
    final table = arena<_Callbacks>();
    table.ref
      ..kind = Pointer.fromFunction<_Kind>(_kind, -1)
      ..field = Pointer.fromFunction<_Field>(_field)
      ..length = Pointer.fromFunction<_Length>(_length, -1)
      ..at = Pointer.fromFunction<_At>(_at)
      ..key = Pointer.fromFunction<_Bytes>(_key)
      ..metadata = Pointer.fromFunction<_Metadata>(_metadata, -1)
      ..freeze = Pointer.fromFunction<_Freeze>(_freeze)
      ..equal = Pointer.fromFunction<_Equal>(equalCacheValues, false)
      ..literal = Pointer.fromFunction<_Bytes>(_literal)
      ..list = Pointer.fromFunction<_List>(_list)
      ..set = Pointer.fromFunction<_Set>(_set)
      ..object = Pointer.fromFunction<_Unary>(_object)
      ..freezeCompare = Pointer.fromFunction<_FreezeCompare>(_freezeCompare)
      ..finishComparisons = Pointer.fromFunction<_FinishComparisons>(
        _finishComparisons,
        -1,
      );
    return table;
  }

  static int _kind(Object? value) => switch (value) {
    null => 0,
    Map() => 1,
    List() => 2,
    String() => 3,
    int() => 4,
    double() => 5,
    bool() => 6,
    _ => -1,
  };
  static Object? _field(Map value, String key, Pointer<Int8> status) {
    if (!value.containsKey(key)) {
      final marker = value.length == 1 ? value['__shalom_observed_ref'] : null;
      status.value =
          marker is Map &&
              marker['observable_id'] is String &&
              marker['anchor'] is String
          ? 2
          : 1;
      return null;
    }
    status.value = 0;
    return value[key];
  }

  static int _length(List value) => value.length;
  static Object? _at(List value, int index) => value[index];
  static String _key(Pointer<Uint8> bytes, int len) =>
      utf8.decode(bytes.asTypedList(len));
  static int _metadata(
    Object value,
    Pointer<Void> buffer,
    Pointer<NativeFunction<_Resize>> resize,
  ) {
    final bytes = utf8.encode(value.toString());
    if (bytes.isNotEmpty) {
      final dest =
          resize.asFunction<Pointer<Uint8> Function(Pointer<Void>, int)>()(
            buffer,
            bytes.length,
          );
      dest.asTypedList(bytes.length).setAll(0, bytes);
    }
    return 0;
  }

  static Object? _freeze(Object? value, Pointer<Int8> ok) {
    final result = snapshotJson(value);
    ok.value = 1;
    return result;
  }

  static Object? _freezeCompare(
    Object? value,
    Object old,
    List<Object?> pairs,
    Pointer<Int8> status,
  ) {
    // Collect during the retention callback; Rust never needs to populate a
    // Dart argument list through a second round of FFI calls.
    final stable = snapshotJson(value);
    if (stable == null) {
      status.value = 1;
    } else {
      pairs.add(old);
      pairs.add(stable);
      status.value = 2;
    }
    return stable;
  }

  static int _finishComparisons(
    List<Object?> pairs,
    Pointer<Uint8> changes,
    int count,
  ) {
    if (pairs.length != count * 2) return -1;
    final result = changes.asTypedList(count);
    for (var i = 0; i < count; i++) {
      result[i] = equalCacheValues(pairs[2 * i], pairs[2 * i + 1]) ? 0 : 1;
    }
    return 0;
  }

  static Object? _literal(Pointer<Uint8> bytes, int len) =>
      jsonDecode(_key(bytes, len));
  static List<Object?> _list(int length) => List<Object?>.filled(length, null);
  static Object? _set(List<Object?> list, int index, Object? value) {
    list[index] = value;
    return null;
  }

  static JsonObject _object(List<Object?> entries) => {
    for (int i = 0; i < entries.length; i += 2)
      entries[i] as String: entries[i + 1],
  };
}
