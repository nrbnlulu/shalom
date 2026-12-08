import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';

import 'immutable_json.dart';
import 'rust/api/runtime.dart';
import 'retained_cache_api.dart';
import 'rust/frb_generated.dart';
import 'shalom_core_base.dart';

typedef _MapFactory = Pointer<NativeFunction<Handle Function(Handle)>>;
typedef _Read = Handle Function(UintPtr, Handle, Handle, _MapFactory);
typedef _Write = Handle Function(UintPtr, Handle, Handle, Handle);
typedef _LookupField = Handle Function(Handle, Handle, Pointer<Uint8>);
typedef _StringEquals = Bool Function(Handle, Handle);
typedef _ListFactory = Pointer<NativeFunction<Handle Function(Handle)>>;
typedef _RetainedRead = Handle Function(
  Pointer<Void>,
  Handle,
  Handle,
  _MapFactory,
  Int64,
  Handle,
  _ListFactory,
);
typedef _RetainedWrite = Handle Function(
  Pointer<Void>,
  Handle,
  Handle,
  Handle,
  Pointer<NativeFunction<_LookupField>>,
  Pointer<NativeFunction<_StringEquals>>,
  Pointer<NativeFunction<Handle Function(Handle)>>,
  Handle,
  IntPtr,
  IntPtr,
  Bool,
);

String _variablesKey(JsonObject? variables) {
  Object? sorted(Object? value) {
    if (value is Map) {
      return SplayTreeMap<String, dynamic>.from({
        for (final entry in value.entries)
          entry.key as String: sorted(entry.value),
      });
    }
    if (value is List) return value.map(sorted).toList();
    return value;
  }

  return jsonEncode(sorted(variables ?? const {}));
}

class _Projection {
  _Projection(this.id, this.name, this.variables, this.anchor);
  final int id;
  final String name;
  final JsonObject? variables;
  final String? anchor;
  final listeners = <StreamController<JsonObject>>{};
  JsonObject? current;
}

class _PendingWrite {
  _PendingWrite(
    this.name,
    this.data,
    this.variables,
    this.length,
    this.current,
  );
  final String name;
  final JsonObject data;
  final JsonObject? variables;
  final int length;
  final bool Function()? current;
  int next = 0;
  int chunk = 32;
  final done = Completer<void>();
}

/// Experimental direct JSON cache bridge for a Dart VM with the JSON DL API.
class NativeJsonCache {
  final Object? Function(int, String, JsonObject?, _MapFactory) _read;
  final Object? Function(int, String, JsonObject, JsonObject?) _write;
  final DynamicLibrary _library;

  NativeJsonCache._(this._library)
    : _read = _library
          .lookupFunction<
            _Read,
            Object? Function(int, String, JsonObject?, _MapFactory)
          >('shalom_native_json_cache_read'),
      _write = _library
          .lookupFunction<
            _Write,
            Object? Function(int, String, JsonObject, JsonObject?)
          >('shalom_native_json_cache_write');

  static NativeJsonCache? tryOpen(String path) {
    return fromLibrary(DynamicLibrary.open(path));
  }

  static NativeJsonCache? fromLibrary(DynamicLibrary library) {
    try {
      final init = library
          .lookupFunction<
            Bool Function(Pointer<Void>),
            bool Function(Pointer<Void>)
          >('shalom_native_json_init');
      return init(NativeApi.initializeApiDLData)
          ? NativeJsonCache._(library)
          : null;
    } on ArgumentError {
      return null;
    }
  }

  static JsonObject _makeMap(List<Object?> entries) => {
    for (var index = 0; index < entries.length; index += 2)
      entries[index] as String: entries[index + 1],
  };

  JsonObject? read(RuntimeHandle handle, String name, JsonObject? variables) {
    final factory = NativeCallable<Handle Function(Handle)>.isolateLocal(
      _makeMap,
    );
    try {
      final result = _read(
        _retain(handle),
        name,
        variables,
        factory.nativeFunction,
      );
      if (result is String) throw FormatException(result);
      return result as JsonObject?;
    } finally {
      factory.close();
    }
  }

  void write(
    RuntimeHandle handle,
    String name,
    JsonObject data,
    JsonObject? variables,
  ) {
    final result = _write(_retain(handle), name, data, variables);
    if (result is String) throw FormatException(result);
  }

  /// Open a separate isolate-owned normalized cache using [runtime]'s
  /// registered operations. Dispose it before reloading the runtime's schema.
  NativeRetainedJsonCache openRetained(
    RuntimeHandle runtime, {
    Duration retentionGrace = Duration.zero,
  }) => NativeRetainedJsonCache._(_library, runtime, retentionGrace);

  bool get supportsRetained =>
      _library.providesSymbol('shalom_retained_cache_create');

  late final _consume = _library
      .lookupFunction<
        Handle Function(UintPtr, _MapFactory),
        Object? Function(int, _MapFactory)
      >('shalom_retained_consume_response');

  JsonObject consume(BufferedGraphQlResponse response) {
    final consume = _consume;
    // ignore: invalid_use_of_internal_member
    final raw = (response as BufferedGraphQlResponseImpl).frbInternalCstEncode(
      move: true,
    );
    final result = consume(
      raw,
      NativeRetainedJsonCache._makeMap.nativeFunction,
    );
    if (result is String) throw FormatException(result);
    return result as JsonObject;
  }

  // Transfer one cloned FRB reference to the matching Rust native entry point.
  static int _retain(RuntimeHandle handle) =>
      // ignore: invalid_use_of_internal_member
      (handle as RuntimeHandleImpl).frbInternalCstEncode(move: false);
}

/// Experimental cache that retains the original Dart strings. This cache's
/// records are private to this isolate and do not feed FRB subscriptions.
final class NativeRetainedJsonCache implements Finalizable, RetainedCacheApi {
  static final _lookup = NativeCallable<_LookupField>.isolateLocal(_getField)
    ..keepIsolateAlive = false;
  static final _equal = NativeCallable<_StringEquals>.isolateLocal(
    _equalValues,
    exceptionalReturn: false,
  )..keepIsolateAlive = false;
  static Object? _freezeScalar(Object? value) {
    try {
      return snapshotJson(value);
    } catch (_) {
      return null;
    }
  }

  static final _freeze = NativeCallable<Handle Function(Handle)>.isolateLocal(
    _freezeScalar,
  )..keepIsolateAlive = false;
  static final _makeMap = NativeCallable<Handle Function(Handle)>.isolateLocal(
    NativeJsonCache._makeMap,
  )..keepIsolateAlive = false;
  static final _frozenMap =
      NativeCallable<Handle Function(Handle)>.isolateLocal(
        (List<Object?> entries) =>
            sealOwnedMap(NativeJsonCache._makeMap(entries)),
      )..keepIsolateAlive = false;
  static final _frozenList =
      NativeCallable<Handle Function(Handle)>.isolateLocal(sealOwnedList)
        ..keepIsolateAlive = false;

  static final _finalizer =
      Finalizer<(Pointer<Void>, void Function(Pointer<Void>))>(
        (state) => state.$2(state.$1),
      );

  final Object? Function(
    Pointer<Void>,
    String,
    JsonObject?,
    _MapFactory,
    int,
    String?,
    _ListFactory,
  )
  _read;
  final Object? Function(
    Pointer<Void>,
    String,
    JsonObject,
    JsonObject?,
    Pointer<NativeFunction<_LookupField>>,
    Pointer<NativeFunction<_StringEquals>>,
    Pointer<NativeFunction<Handle Function(Handle)>>,
    String?,
    int,
    int,
    bool,
  )
  _write;
  final void Function(Pointer<Void>) _close;
  final void Function(Pointer<Void>, int) _unwatch;
  final _byKey = <(String, String, String?), _Projection>{};
  final Object? Function(Pointer<Void>, String) _delete;
  final Object? Function(Pointer<Void>, String) _document;
  final Object? Function(Pointer<Void>, String, JsonObject?) _evict;
  final Object? Function(Pointer<Void>) _sweep;
  final Object? Function(Pointer<Void>, int) _checkpoint;
  final Object? Function(Pointer<Void>, String?, int, _MapFactory) _inspect;
  bool _batch = false;
  final _byId = <int, _Projection>{};
  int _nextId = 1;
  late final Pointer<Void> _cache;
  bool _closed = false;
  bool _busy = false;
  _PendingWrite? _pending;

  NativeRetainedJsonCache._(
    DynamicLibrary library,
    RuntimeHandle runtime,
    Duration grace,
  ) : _read = library
          .lookupFunction<
            _RetainedRead,
            Object? Function(
              Pointer<Void>,
              String,
              JsonObject?,
              _MapFactory,
              int,
              String?,
              _ListFactory,
            )
          >('shalom_retained_cache_project'),
      _write = library
          .lookupFunction<
            _RetainedWrite,
            Object? Function(
              Pointer<Void>,
              String,
              JsonObject,
              JsonObject?,
              Pointer<NativeFunction<_LookupField>>,
              Pointer<NativeFunction<_StringEquals>>,
              Pointer<NativeFunction<Handle Function(Handle)>>,
              String?,
              int,
              int,
              bool,
            )
          >('shalom_retained_cache_commit'),
      _checkpoint = library
          .lookupFunction<
            Handle Function(Pointer<Void>, Uint8),
            Object? Function(Pointer<Void>, int)
          >('shalom_retained_cache_checkpoint'),
      _inspect = library
          .lookupFunction<
            Handle Function(Pointer<Void>, Handle, Int64, _MapFactory),
            Object? Function(Pointer<Void>, String?, int, _MapFactory)
          >('shalom_retained_cache_inspect'),
      _document = library
          .lookupFunction<
            Handle Function(Pointer<Void>, Handle),
            Object? Function(Pointer<Void>, String)
          >('shalom_retained_cache_document'),
      _evict = library
          .lookupFunction<
            Handle Function(Pointer<Void>, Handle, Handle),
            Object? Function(Pointer<Void>, String, JsonObject?)
          >('shalom_retained_cache_evict'),
      _delete = library
          .lookupFunction<
            Handle Function(Pointer<Void>, Handle),
            Object? Function(Pointer<Void>, String)
          >('shalom_retained_cache_delete'),
      _sweep = library
          .lookupFunction<
            Handle Function(Pointer<Void>),
            Object? Function(Pointer<Void>)
          >('shalom_retained_cache_sweep'),
      _unwatch = library
          .lookupFunction<
            Void Function(Pointer<Void>, Int64),
            void Function(Pointer<Void>, int)
          >('shalom_retained_cache_unwatch'),
      _close = library
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('shalom_retained_cache_close') {
    final open = library
        .lookupFunction<
          Pointer<Void> Function(UintPtr, Uint64),
          Pointer<Void> Function(int, int)
        >('shalom_retained_cache_create');
    if (grace.isNegative) throw ArgumentError.value(grace, 'retentionGrace');
    _cache = open(NativeJsonCache._retain(runtime), grace.inMilliseconds);
    _finalizer.attach(this, (_cache, _close), detach: this);
  }

  static bool _equalValues(Object? left, Object? right) {
    if (identical(left, right)) return true;
    if (left is List && right is List) {
      if (left.length != right.length) return false;
      for (var i = 0; i < left.length; i++) {
        if (!_equalValues(left[i], right[i])) return false;
      }
      return true;
    }
    if (left is Map && right is Map) {
      return left.length == right.length &&
          left.keys.every(
            (key) =>
                right.containsKey(key) && _equalValues(left[key], right[key]),
          );
    }
    return (left is int) == (right is int) && left == right;
  }

  static Object? _getField(
    Map<Object?, Object?> map,
    String key,
    Pointer<Uint8> status,
  ) {
    try {
      final value = map[key];
      if (value == null && !map.containsKey(key)) {
        final marker = map.length == 1 ? map['__shalom_observed_ref'] : null;
        status.value =
            marker is Map &&
                marker['observable_id'] is String &&
                marker['anchor'] is String
            ? 3
            : 0;
      }
      return value;
    } catch (_) {
      status.value = 2;
      return null;
    }
  }

  @override
  JsonObject? read(
    String name, {
    JsonObject? variables,
    String? fragmentAnchor,
  }) {
    _enter();
    try {
      final result = _read(
        _cache,
        name,
        variables,
        _makeMap.nativeFunction,
        0,
        fragmentAnchor,
        nullptr,
      );
      if (result is String) throw FormatException(result);
      return result as JsonObject?;
    } finally {
      _busy = false;
    }
  }

  /// Replay a complete cached value and publish immutable snapshots only
  /// after committed writes affecting this operation's dependencies.
  @override
  Stream<JsonObject> watch(
    String name, {
    JsonObject? variables,
    String? fragmentAnchor,
  }) {
    final vars = snapshotJson(variables) as JsonObject?;
    final key = (name, _variablesKey(vars), fragmentAnchor);
    late final StreamController<JsonObject> controller;
    _Projection? projection;
    controller = StreamController<JsonObject>(
      onListen: () {
        try {
          _enter();
          try {
            final group = _byKey[key] ??= _Projection(
              _nextId++,
              name,
              vars,
              fragmentAnchor,
            );
            projection = group;
            group.listeners.add(controller);
            if (_byId[group.id] == null) {
              _byId[group.id] = group;
              _refresh(group);
            } else if (group.current case final current?) {
              controller.add(current);
            }
          } finally {
            _busy = false;
          }
        } catch (error, stack) {
          controller.addError(error, stack);
          unawaited(controller.close());
        }
      },
      onCancel: () {
        final group = projection;
        if (group == null || _closed) return;
        group.listeners.remove(controller);
        if (group.listeners.isEmpty) {
          _byId.remove(group.id);
          _byKey.remove(key);
          _unwatch(_cache, group.id);
        }
      },
    );
    return controller.stream;
  }

  void _refresh(_Projection group, {bool compare = false}) {
    final result = _read(
      _cache,
      group.name,
      group.variables,
      _frozenMap.nativeFunction,
      group.id,
      group.anchor,
      _frozenList.nativeFunction,
    );
    if (result is String) throw FormatException(result);
    final snapshot = result as JsonObject?;
    if (compare && _equalValues(snapshot, group.current)) return;
    final deleted =
        snapshot == null &&
        group.current != null &&
        group.anchor != null &&
        _entryUnsafe(group.anchor!) == null;
    group.current = snapshot;
    if (deleted) {
      for (final listener in group.listeners) {
        listener.addError(
          ShalomTransportException(
            message: 'Entity deleted: ${group.anchor}',
            code: 'ENTITY_DELETED',
          ),
        );
        unawaited(listener.close());
      }
    }
    if (snapshot != null) {
      for (final listener in group.listeners) {
        listener.add(snapshot);
      }
    }
  }

  @override
  void write(
    String name,
    JsonObject data, {
    JsonObject? variables,
    String? fragmentAnchor,
  }) {
    _finishPending();
    _enter();
    try {
      _commit(name, data, variables, fragmentAnchor, -1, 0, true);
    } finally {
      _busy = false;
    }
  }

  void _commit(
    String name,
    JsonObject data,
    JsonObject? vars,
    String? anchor,
    int start,
    int end,
    bool last,
  ) {
    _publish(
      _write(
        _cache,
        name,
        data,
        vars,
        _lookup.nativeFunction,
        _equal.nativeFunction,
        _freeze.nativeFunction,
        anchor,
        start,
        end,
        last,
      ),
    );
  }

  @override
  Future<void> writeAsync(
    String name,
    JsonObject data, {
    JsonObject? variables,
    bool Function()? current,
  }) async {
    final root = data.length == 1 ? data.values.first : null;
    if (root is! List || root.length < 512 || root.first is! Map) {
      write(name, data, variables: variables);
      return;
    }
    _finishPending();
    _enter();
    late final _PendingWrite pending;
    try {
      // Take ownership before the first yield: callers may mutate the original.
      final stable = immutableCacheData(data);
      pending = _PendingWrite(
        name,
        stable,
        snapshotJson(variables) as JsonObject?,
        (stable.values.single as List).length,
        current,
      );
      _pending = pending;
    } finally {
      _busy = false;
    }
    _advance(pending);
    return pending.done.future;
  }

  void _advance(_PendingWrite pending, {bool drain = false}) {
    if (!identical(_pending, pending)) return;
    _enter();
    try {
      if (pending.current?.call() == false) {
        _commit(pending.name, pending.data, null, null, -2, 0, false);
        _pending = null;
        pending.done.complete();
        return;
      }
      final end = drain
          ? pending.length
          : (pending.next + pending.chunk).clamp(0, pending.length);
      final timer = Stopwatch()..start();
      _commit(
        pending.name,
        pending.data,
        pending.variables,
        null,
        pending.next,
        end,
        end == pending.length,
      );
      pending.next = end;
      if (end == pending.length) {
        _pending = null;
        pending.done.complete();
      } else {
        pending.chunk =
            (pending.chunk * 4000 ~/ (timer.elapsedMicroseconds + 1)).clamp(
              1,
              256,
            );
        Timer.run(() => _advance(pending));
      }
    } catch (error, stack) {
      _pending = null;
      _commit(pending.name, pending.data, null, null, -2, 0, false);
      if (error is FormatException &&
          error.message ==
              'Operation is not eligible for sliced normalization') {
        try {
          _commit(
            pending.name,
            pending.data,
            pending.variables,
            null,
            -1,
            0,
            true,
          );
          pending.done.complete();
        } catch (e, st) {
          pending.done.completeError(e, st);
        }
      } else {
        pending.done.completeError(error, stack);
      }
    } finally {
      _busy = false;
    }
  }

  void _finishPending() {
    final pending = _pending;
    if (pending != null) _advance(pending, drain: true);
  }

  @override
  bool delete(String id) {
    _finishPending();
    _enter();
    try {
      final result = _delete(_cache, id);
      if (result == false) return false;
      _publish(result);
      return true;
    } finally {
      _busy = false;
    }
  }

  @override
  bool evict(String name, {JsonObject? variables}) {
    _finishPending();
    _enter();
    try {
      final result = _evict(_cache, name, variables);
      if (result == false) return false;
      _publish(result);
      return true;
    } finally {
      _busy = false;
    }
  }

  @override
  Request requestFor(String name, JsonObject? variables) {
    _enter();
    try {
      final result = _document(_cache, name);
      if (result is String) throw FormatException(result);
      final fields = result as List;
      return Request(
        query: fields[0] as String,
        opName: name,
        opType: OperationType.values.byName(fields[1] as String),
        variables: variables ?? const {},
      );
    } finally {
      _busy = false;
    }
  }

  @override
  int collectGarbage() {
    if (_pending != null) return 0;
    _enter();
    try {
      final result = _sweep(_cache);
      if (result is String) throw FormatException(result);
      return result as int;
    } finally {
      _busy = false;
    }
  }

  void _publish(Object? result) {
    if (result is String) throw FormatException(result);
    if (_batch) return;
    if (result is List) {
      for (final id in result) {
        final group = _byId[id];
        if (group == null) continue;
        try {
          _refresh(group);
        } catch (error, stack) {
          group.current = null;
          for (final listener in group.listeners) {
            listener.addError(error, stack);
          }
        }
      }
    }
  }

  @override
  void batch(void Function() changes) {
    if (_busy || _closed || _batch) throw StateError('Cache unavailable');
    _batch = true;
    try {
      changes();
    } finally {
      _batch = false;
    }
    _enter();
    try {
      for (final group in _byId.values) {
        _refresh(group, compare: true);
      }
    } finally {
      _busy = false;
    }
  }

  @override
  void checkpoint(int action) {
    _finishPending();
    _enter();
    try {
      final result = _checkpoint(_cache, action);
      if (result is String) throw FormatException(result);
    } finally {
      _busy = false;
    }
  }

  @override
  List<String> keys() => _inspectKeys(null);

  @override
  Map<String, int> stats() {
    _enter();
    try {
      final result = _inspect(_cache, null, -1, _makeMap.nativeFunction);
      if (result is String) throw FormatException(result);
      return (result as Map).cast<String, int>();
    } finally {
      _busy = false;
    }
  }

  List<String> _inspectKeys(int? watch) {
    _enter();
    try {
      final result = _inspect(
        _cache,
        null,
        watch ?? 0,
        _makeMap.nativeFunction,
      );
      if (result is String) throw FormatException(result);
      return (result as List).cast<String>().toList()..sort();
    } finally {
      _busy = false;
    }
  }

  @override
  List<String> dependencies(
    String name,
    JsonObject? variables,
    String? anchor,
  ) {
    final group = _byKey[(name, _variablesKey(variables), anchor)];
    return group == null ? [] : _inspectKeys(group.id);
  }

  @override
  JsonObject? observedResult(String name, JsonObject? variables) =>
      _byKey[(name, _variablesKey(variables), null)]?.current;

  JsonObject? _entryUnsafe(String key) {
    final result = _inspect(_cache, key, 0, _makeMap.nativeFunction);
    if (result is String) throw FormatException(result);
    return result as JsonObject?;
  }

  @override
  JsonObject? entry(String key) {
    _enter();
    try {
      return _entryUnsafe(key);
    } finally {
      _busy = false;
    }
  }

  void _enter() {
    if (_closed) throw StateError('The retained cache has been disposed');
    if (_busy) throw StateError('The retained cache is already in use');
    _busy = true;
  }

  @override
  void dispose() {
    if (_closed) return;
    if (_busy) throw StateError('The retained cache is already in use');
    _closed = true;
    _pending?.done.completeError(StateError('Cache closed during write'));
    _pending = null;
    for (final group in _byId.values) {
      for (final listener in group.listeners) {
        unawaited(listener.close());
      }
    }
    _byKey.clear();
    _byId.clear();
    _finalizer.detach(this);
    _close(_cache);
  }
}
