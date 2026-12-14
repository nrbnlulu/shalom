// Benchmark-only, single isolate and one backend per process. Install ordinary
// synchronous FFI callbacks for the 20 JSON functions, before client init.
// Stock DL entries (errors, API scopes, persistent handles) still come from
// the VM. Never publish this isolate's trampolines to worker threads.
import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

final class _Table extends Struct {
  @Int32()
  external int major;
  @Int32()
  external int minor;
  external Pointer<_Entry> entries;
}

final class _Entry extends Struct {
  external Pointer<Utf8> name;
  external Pointer<Void> function;
}

typedef _Is = Bool Function(Handle);
bool _isBool(Object? v) => v is bool;
bool _isInt(Object? v) => v is int;
bool _isDouble(Object? v) => v is double;
bool _isString(Object? v) => v is String;
bool _isList(Object? v) => v is List;
bool _isMap(Object? v) => v is Map;
Object? _boolValue(bool v, Pointer<Bool> out) {
  out.value = v;
  return null;
}

Object? _intValue(int v, Pointer<Int64> out) {
  out.value = v;
  return null;
}

Object? _doubleValue(double v, Pointer<Double> out) {
  out.value = v;
  return null;
}

// Rust copies the UTF-8 bytes before making another accessor call. Reuse an
// isolate-local scratch buffer rather than allocating native memory per key.
Pointer<Uint8> _scratch = nullptr;
int _capacity = 0;
Object? _stringBytes(
  String v,
  Pointer<Pointer<Uint8>> out,
  Pointer<IntPtr> length,
) {
  final bytes = utf8.encode(v);
  if (bytes.length > _capacity) {
    final replacement = malloc<Uint8>(bytes.length);
    if (_scratch != nullptr) malloc.free(_scratch);
    _scratch = replacement;
    _capacity = bytes.length;
  }
  if (bytes.isNotEmpty) _scratch.asTypedList(bytes.length).setAll(0, bytes);
  out.value = _scratch;
  length.value = bytes.length;
  return null;
}

Object? _listLength(List v, Pointer<IntPtr> out) {
  out.value = v.length;
  return null;
}

Object? _listGet(List v, int i) => v[i];
Object? _mapKeys(Map v) => v.keys.toList(growable: false);
Object? _mapGet(Map v, Object? key) => v[key];
Object _newBool(bool v) => v;
Object _newInt(int v) => v;
Object _newDouble(double v) => v;
Object _newString(Pointer<Uint8> bytes, int length) =>
    length == 0 ? '' : utf8.decode(bytes.asTypedList(length));
Object _newList(int length) => List<Object?>.filled(length, null);
Object? _listSet(List v, int i, Object? value) {
  v[i] = value;
  return null;
}

bool installAccessors(String library, {required bool callbacks}) => using((
  arena,
) {
  final entries = <String, Pointer<Void>>{};
  final vm = NativeApi.initializeApiDLData.cast<_Table>().ref;
  for (var i = 0; vm.entries[i].name != nullptr; i++) {
    final e = vm.entries[i];
    entries[e.name.toDartString()] = e.function;
  }
  final overrides = <String, Pointer<Void>>{
    'Dart_IsBoolean': Pointer.fromFunction<_Is>(_isBool, false).cast(),
    'Dart_IsInteger': Pointer.fromFunction<_Is>(_isInt, false).cast(),
    'Dart_IsDouble': Pointer.fromFunction<_Is>(_isDouble, false).cast(),
    'Dart_IsString': Pointer.fromFunction<_Is>(_isString, false).cast(),
    'Dart_IsList': Pointer.fromFunction<_Is>(_isList, false).cast(),
    'Dart_IsMap': Pointer.fromFunction<_Is>(_isMap, false).cast(),
    'Dart_BooleanValue':
        Pointer.fromFunction<Handle Function(Handle, Pointer<Bool>)>(_boolValue)
            .cast(),
    'Dart_IntegerToInt64':
        Pointer.fromFunction<Handle Function(Handle, Pointer<Int64>)>(_intValue)
            .cast(),
    'Dart_DoubleValue':
        Pointer.fromFunction<Handle Function(Handle, Pointer<Double>)>(
          _doubleValue,
        ).cast(),
    'Dart_StringToUTF8':
        Pointer.fromFunction<
              Handle Function(Handle, Pointer<Pointer<Uint8>>, Pointer<IntPtr>)
            >(_stringBytes)
            .cast(),
    'Dart_ListLength':
        Pointer.fromFunction<Handle Function(Handle, Pointer<IntPtr>)>(
          _listLength,
        ).cast(),
    'Dart_ListGetAt': Pointer.fromFunction<Handle Function(Handle, IntPtr)>(
      _listGet,
    ).cast(),
    'Dart_MapKeys': Pointer.fromFunction<Handle Function(Handle)>(_mapKeys)
        .cast(),
    'Dart_MapGetAt': Pointer.fromFunction<Handle Function(Handle, Handle)>(
      _mapGet,
    ).cast(),
    'Dart_NewBoolean': Pointer.fromFunction<Handle Function(Bool)>(_newBool)
        .cast(),
    'Dart_NewInteger': Pointer.fromFunction<Handle Function(Int64)>(_newInt)
        .cast(),
    'Dart_NewDouble': Pointer.fromFunction<Handle Function(Double)>(_newDouble)
        .cast(),
    'Dart_NewStringFromUTF8':
        Pointer.fromFunction<Handle Function(Pointer<Uint8>, IntPtr)>(
          _newString,
        ).cast(),
    'Dart_NewList': Pointer.fromFunction<Handle Function(IntPtr)>(_newList)
        .cast(),
    'Dart_ListSetAt':
        Pointer.fromFunction<Handle Function(Handle, IntPtr, Handle)>(_listSet)
            .cast(),
  };
  final patched = overrides.keys.every(entries.containsKey);
  if (!callbacks && !patched) throw StateError('Missing JSON DL exports');
  if (callbacks) entries.addAll(overrides);
  final table = arena<_Table>();
  table.ref.major = vm.major;
  table.ref.minor = vm.minor;
  final array = arena<_Entry>(entries.length + 1);
  var i = 0;
  for (final entry in entries.entries) {
    array[i].name = entry.key.toNativeUtf8(allocator: arena);
    array[i++].function = entry.value;
  }
  array[i].name = nullptr;
  table.ref.entries = array;
  final init = DynamicLibrary.open(library)
      .lookupFunction<
        Bool Function(Pointer<Void>),
        bool Function(Pointer<Void>)
      >('shalom_native_json_init');
  if (!init(table.cast())) {
    throw StateError('Could not initialize accessor table');
  }
  return patched;
});
