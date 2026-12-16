part of 'opaque_cache_io.dart';

// Layout matches dart_value::Callbacks. Rust copies the table when opening
// the cache; trampolines belong to this isolate, never to a worker thread.
typedef _Length = IntPtr Function(Handle);
typedef _At = Handle Function(Handle, IntPtr);
typedef _Bytes = Handle Function(Pointer<Uint8>, UintPtr);
typedef _Freeze = Handle Function(Handle, Pointer<Int8>);
typedef _Unary = Handle Function(Handle);
typedef _Equal = Bool Function(Handle, IntPtr, Handle, IntPtr);
typedef _List = Handle Function(UintPtr);
typedef _Set = Handle Function(Handle, UintPtr, Handle, IntPtr);
typedef _Prune = Void Function(Handle, Uint64, Uint64);

final class _Callbacks extends Struct {
  external Pointer<NativeFunction<_Length>> length;
  external Pointer<NativeFunction<_At>> at;
  external Pointer<NativeFunction<_Bytes>> key;
  external Pointer<NativeFunction<_Freeze>> freeze;
  external Pointer<NativeFunction<_Equal>> equal;
  external Pointer<NativeFunction<_Bytes>> literal;
  external Pointer<NativeFunction<_List>> list;
  external Pointer<NativeFunction<_Set>> set;
  external Pointer<NativeFunction<_Unary>> object;
  external Pointer<NativeFunction<_Prune>> prune;

  static Pointer<_Callbacks> create(Arena arena) {
    final table = arena<_Callbacks>();
    table.ref
      ..length = Pointer.fromFunction<_Length>(_length, -1)
      ..at = Pointer.fromFunction<_At>(_at)
      ..key = Pointer.fromFunction<_Bytes>(_key)
      ..freeze = Pointer.fromFunction<_Freeze>(_freeze)
      ..equal = Pointer.fromFunction<_Equal>(_equal, false)
      ..literal = Pointer.fromFunction<_Bytes>(_literal)
      ..list = Pointer.fromFunction<_List>(_list)
      ..set = Pointer.fromFunction<_Set>(_set)
      ..object = Pointer.fromFunction<_Unary>(_object)
      ..prune = Pointer.fromFunction<_Prune>(_prune);
    return table;
  }

  static int _length(List value) => value.length;
  static Object? _at(List value, int index) => value[index];
  static void _prune(List chunk, int low, int high) {
    for (var index = 0; index < chunk.length; index++) {
      final mask = index < 64 ? low : high;
      if ((mask & (1 << (index % 64))) == 0) chunk[index] = null;
    }
  }

  static String _key(Pointer<Uint8> bytes, int len) =>
      utf8.decode(bytes.asTypedList(len));
  static Object? _value(Object? value, int slot) =>
      slot < 0 ? value : (value as List)[slot];

  static bool _equal(Object? a, int i, Object? b, int j) =>
      equalCacheValues(_value(a, i), _value(b, j));

  static Object? _freeze(Object? value, Pointer<Int8> ok) {
    try {
      final result = snapshotJson(value);
      ok.value = 1;
      return result;
    } catch (_) {
      ok.value = 0;
      return null;
    }
  }

  static Object? _literal(Pointer<Uint8> bytes, int len) =>
      jsonDecode(_key(bytes, len));
  static List<Object?> _list(int length) => List<Object?>.filled(length, null);
  static Object? _set(List<Object?> list, int index, Object? value, int slot) {
    list[index] = _value(value, slot);
    return null;
  }

  static JsonObject _object(List<Object?> entries) => {
    for (int i = 0; i < entries.length; i += 2)
      entries[i] as String: entries[i + 1],
  };
}
