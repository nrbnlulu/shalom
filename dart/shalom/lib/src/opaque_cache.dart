import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'immutable_json.dart';
import 'rust/api/runtime.dart';
import 'opaque_cache_api.dart';
import 'rust/frb_generated.dart';
import 'shalom_core_base.dart';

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
  final listeners = <int, StreamController<GraphQLData<JsonObject>>>{};
  bool hasEmitted = false;
  int validatedAt = -1;
  JsonObject? current;
}

class _PendingWrite {
  _PendingWrite({
    required this.name,
    required this.data,
    this.variables,
    required this.length,
    this.current,
    this.delivery,
  });
  final String name;
  final JsonObject data;
  final JsonObject? variables;
  final int length;
  final bool Function()? current;
  final NetworkDelivery? delivery;
  int next = 0;
  int chunk = 32;
  final done = Completer<void>();
}

typedef _Equal = Bool Function(Int64, Uint32, Int64, Uint32);
typedef _Reply = Handle Function(Pointer<Uint8>, UintPtr);
typedef _Call = Handle Function(
  Pointer<Void>,
  Pointer<Uint8>,
  UintPtr,
  Pointer<UintPtr>,
  UintPtr,
  Pointer<NativeFunction<_Reply>>,
);

/// The stock FRB runtime retains chunks, not individual Dart handles. Keep
/// only weak lookups here: removing cache records or dropping a checkpoint
/// lets Rust release the last strong reference to each chunk.
class _Slots {
  static const chunkSize = 128; // Matches CHUNK in opaque_cache.rs.
  static int next = 1;
  static final live = <int, WeakReference<List<Object?>>>{};
  static final cleanup = Finalizer<int>((id) => live.remove(id));
  static List<Object?> get(int id) => live[id]!.target!;
  static bool equal(int a, int i, int b, int j) {
    final left = get(a)[i], right = get(b)[j];
    if (left is double && right is double && left == 0 && right == 0) {
      return left.isNegative == right.isNegative;
    }
    return (left is int) == (right is int) && left == right;
  }

  static final compare = NativeCallable<_Equal>.isolateLocal(
    equal,
    exceptionalReturn: false,
  )..keepIsolateAlive = false;
  static final reply = NativeCallable<_Reply>.isolateLocal(_decode)
    ..keepIsolateAlive = false;
  static Object? _decode(Pointer<Uint8> bytes, int size) =>
      jsonDecode(utf8.decode(bytes.asTypedList(size)));
}

class _Input {
  final chunks = <List<Object?>>[];
  int offset = 0;
  Object? pack(Object? value, {bool metadata = false, int depth = 0}) {
    if (depth > 128) throw const FormatException('JSON nesting exceeds 128');
    if (value == null || value is bool) return value;
    if (value is double && !value.isFinite) return null;
    if (value is Map) {
      return <String, Object?>{
        for (final e in value.entries)
          e.key as String: pack(
            e.value,
            metadata: e.key == 'id' || e.key == '__typename',
            depth: depth + 1,
          ),
      };
    }
    if (value is List) {
      return [for (final e in value) pack(e, depth: depth + 1)];
    }
    if (value is! String && value is! num) {
      throw const FormatException('Not a JSON value');
    }
    if (metadata) return value is String ? 's$value' : 'n$value';
    if (offset % _Slots.chunkSize == 0) chunks.add([]);
    chunks.last.add(value);
    return offset++;
  }
}

class OpaqueCacheLibrary {
  final DynamicLibrary library;
  OpaqueCacheLibrary._(this.library);
  static OpaqueCacheLibrary? fromLibrary(DynamicLibrary lib) =>
      lib.providesSymbol('shalom_opaque_open')
      ? OpaqueCacheLibrary._(lib)
      : null;
  OpaqueCacheApi openCache(
    RuntimeHandle runtime, {
    Duration retentionGrace = Duration.zero,
  }) => _OpaqueCache._(library, runtime, retentionGrace);
}

final class _OpaqueCache implements Finalizable, OpaqueCacheApi {
  final _byKey = <(String, String, String?), _Projection>{};
  final _byId = <int, _Projection>{};
  bool _batch = false, _closed = false, _busy = false;
  int _nextId = 1;
  // Reuse a projection only if it was read from this exact committed state.
  // Even an unobserved change invalidates reuse; a staged window does not.
  int _revision = 0;
  _PendingWrite? _pending;
  final Object? Function(
    Pointer<Void>,
    Pointer<Uint8>,
    int,
    Pointer<UintPtr>,
    int,
    Pointer<NativeFunction<_Reply>>,
  )
  _call;
  final void Function(Pointer<Void>) _close;
  final Pointer<Void> _cache;
  static final _finalizer =
      Finalizer<(Pointer<Void>, void Function(Pointer<Void>))>(
        (s) => s.$2(s.$1),
      );
  _OpaqueCache._(DynamicLibrary lib, RuntimeHandle runtime, Duration grace)
    : _call = lib
          .lookupFunction<
            _Call,
            Object? Function(
              Pointer<Void>,
              Pointer<Uint8>,
              int,
              Pointer<UintPtr>,
              int,
              Pointer<NativeFunction<_Reply>>,
            )
          >('shalom_opaque_call'),
      _close = lib
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('shalom_opaque_close'),
      _cache =
          lib.lookupFunction<
            Pointer<Void> Function(
              UintPtr,
              Uint64,
              Pointer<NativeFunction<_Equal>>,
            ),
            Pointer<Void> Function(int, int, Pointer<NativeFunction<_Equal>>)
          >('shalom_opaque_open')(
            // ignore: invalid_use_of_internal_member
            (runtime as RuntimeHandleImpl).frbInternalCstEncode(move: false),
            grace.inMilliseconds,
            _Slots.compare.nativeFunction,
          ) {
    _finalizer.attach(this, (_cache, _close), detach: this);
  }

  Object? _command(
    String op, {
    String? name,
    JsonObject? vars,
    String? anchor,
    int? watch,
    int? start,
    int? end,
    bool? last,
    JsonObject? data,
  }) {
    final input = _Input();
    final tree = data == null ? null : input.pack(data);
    final first = _Slots.next;
    _Slots.next += input.chunks.length;
    final bytes = utf8.encode(
      jsonEncode({
        'op': op,
        'name': ?name,
        'vars': ?vars,
        'anchor': ?anchor,
        'watch': ?watch,
        'start': ?start,
        'end': ?end,
        'last': ?last,
        'tree': ?tree,
        'firstBatch': first,
      }),
    );
    return using((arena) {
      final p = arena<Uint8>(bytes.length);
      p.asTypedList(bytes.length).setAll(0, bytes);
      final count = input.chunks.length;
      final handles = count == 0
          ? nullptr.cast<UintPtr>()
          : arena<UintPtr>(count);
      // Use the owning FRB isolate’s handler port for DartOpaque disposal.
      // ignore: invalid_use_of_internal_member
      final api = RustLib.instance.api as RustLibApiImpl;
      for (var i = 0; i < count; i++) {
        final chunk = input.chunks[i];
        _Slots.live[first + i] = WeakReference(chunk);
        _Slots.cleanup.attach(chunk, first + i);
        handles[i] = api.generalizedFrbRustBinding
            .dartOpaqueDart2RustEncode(chunk, api.portManager.dartHandlerPort)
            .address;
      }
      final result = _call(
        _cache,
        p,
        bytes.length,
        handles,
        count,
        _Slots.reply.nativeFunction,
      ) as List;
      if (result.first != true) throw FormatException(result.last as String);
      return result.last;
    });
  }

  Object? _project(Object? node, {required bool freeze}) {
    if (node is int) {
      return _Slots.get(node ~/ _Slots.chunkSize)[node % _Slots.chunkSize];
    }
    if (node is List) {
      if (node.first == false) return node[1];
      final values = [
        for (var i = 1; i < node.length; i++) _project(node[i], freeze: freeze),
      ];
      return freeze ? sealOwnedList(values) : values;
    }
    if (node is JsonObject) {
      final values = node.map<String, dynamic>(
        (k, v) => MapEntry(k, _project(v, freeze: freeze)),
      );
      return freeze ? sealOwnedMap(values) : values;
    }
    return node;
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
    if (left is double && right is double && left == 0 && right == 0) {
      return left.isNegative == right.isNegative;
    }
    return (left is int) == (right is int) && left == right;
  }

  @override
  JsonObject? read(
    String name, {
    JsonObject? variables,
    String? fragmentAnchor,
  }) {
    _enter();
    try {
      final group = _byKey[(name, _variablesKey(variables), fragmentAnchor)];
      if (group != null && group.validatedAt == _revision) {
        return _mutableCopy(group.current) as JsonObject?;
      }
      final result = _project(
        _command('read', name: name, vars: variables, anchor: fragmentAnchor),
        freeze: false,
      );
      return result as JsonObject?;
    } finally {
      _busy = false;
    }
  }

  static Object? _mutableCopy(Object? value) {
    if (value is List) return value.map(_mutableCopy).toList();
    if (value is JsonObject) {
      return value.map((key, child) => MapEntry(key, _mutableCopy(child)));
    }
    return value;
  }

  /// Replay a complete cached value and publish immutable snapshots only
  /// after committed writes affecting this operation's dependencies.
  @override
  Stream<GraphQLData<JsonObject>> watch(
    String name, {
    required int observer,
    JsonObject? variables,
    String? fragmentAnchor,
  }) {
    final vars = snapshotJson(variables) as JsonObject?;
    final key = (name, _variablesKey(vars), fragmentAnchor);
    late final StreamController<GraphQLData<JsonObject>> controller;
    _Projection? projection;
    controller = StreamController<GraphQLData<JsonObject>>(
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
            group.listeners[observer] = controller;
            if (_byId[group.id] == null) {
              _byId[group.id] = group;
              _refresh(group);
            } else if (group.current case final current?) {
              controller.add(GraphQLData(data: current));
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
        if (identical(group.listeners[observer], controller)) {
          group.listeners.remove(observer);
        }
        if (group.listeners.isEmpty && identical(_byId[group.id], group)) {
          _byId.remove(group.id);
          _byKey.remove(key);
          _command('unwatch', watch: group.id);
        }
      },
    );
    return controller.stream;
  }

  void _refresh(
    _Projection group, {
    bool compare = false,
    NetworkDelivery? delivery,
    bool onlyOrigin = false,
  }) {
    final result = _project(
      _command(
        'read',
        name: group.name,
        vars: group.variables,
        anchor: group.anchor,
        watch: group.id,
      ),
      freeze: true,
    );
    final snapshot = result as JsonObject?;
    group.validatedAt = _revision;
    final deleted =
        snapshot == null &&
        group.hasEmitted &&
        group.anchor != null &&
        _command('hasAnchor', name: group.anchor) == false;
    if (!deleted && compare && _equalValues(snapshot, group.current)) return;
    group.current = snapshot;
    if (deleted) {
      _byId.remove(group.id);
      _byKey.remove((group.name, _variablesKey(group.variables), group.anchor));
      _command('unwatch', watch: group.id);
      for (final listener in group.listeners.values) {
        listener.addError(
          ShalomTransportException(
            message: 'Entity deleted: ${group.anchor}',
            code: 'ENTITY_DELETED',
          ),
        );
        unawaited(listener.close());
      }
    }
    if (snapshot != null) group.hasEmitted = true;
    for (final entry in group.listeners.entries) {
      if (delivery != null && entry.key == delivery.observer) {
        final data =
            snapshot ??
            (delivery.errors == null
                ? null
                : _project(
                    _command(
                      'partial',
                      name: group.name,
                      vars: group.variables,
                    ),
                    freeze: true,
                  ) as JsonObject?);
        if (data != null) {
          entry.value.add(
            GraphQLData(
              data: data,
              errors: delivery.errors,
              extensions: delivery.extensions,
            ),
          );
        }
      } else if (!onlyOrigin && snapshot != null) {
        entry.value.add(GraphQLData(data: snapshot));
      }
    }
  }

  @override
  void write(
    String name,
    JsonObject data, {
    NetworkDelivery? delivery,
    JsonObject? variables,
    String? fragmentAnchor,
  }) {
    _finishPending();
    _enter();
    try {
      _commit(name, data, variables, fragmentAnchor, -1, 0, true, delivery);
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
    bool last, [
    NetworkDelivery? delivery,
  ]) {
    if (last && start != -2) _revision++;
    _publish(
      start == -2
          ? _command('cancel')
          : _command(
              'write',
              name: name,
              vars: vars,
              anchor: anchor,
              data: start <= 0 ? data : null,
              start: start,
              end: end,
              last: last,
            ),
      source: last && delivery != null
          ? _byKey[(name, _variablesKey(vars), anchor)]
          : null,
      delivery: delivery,
    );
  }

  @override
  Future<void> writeAsync(
    String name,
    JsonObject data, {
    NetworkDelivery? delivery,
    JsonObject? variables,
    bool Function()? current,
  }) async {
    final root = data.length == 1 ? data.values.first : null;
    if (root is! List || root.length < 512 || root.first is! Map) {
      write(name, data, variables: variables, delivery: delivery);
      return;
    }
    _finishPending();
    _enter();
    late final _PendingWrite pending;
    try {
      // Take ownership before the first yield: callers may mutate the original.
      final stable = immutableCacheData(data);
      pending = _PendingWrite(
        name: name,
        data: stable,
        variables: snapshotJson(variables) as JsonObject?,
        length: (stable.values.single as List).length,
        current: current,
        delivery: delivery,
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
        pending.delivery,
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
            pending.delivery,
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
      _revision++;
      final result = _command('delete', name: id);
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
      _revision++;
      final result = _command('evict', name: name, vars: variables);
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
      final result = _command('document', name: name);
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
      _revision++;
      final result = _command('gc');
      return result as int;
    } finally {
      _busy = false;
    }
  }

  void _publish(
    Object? result, {
    _Projection? source,
    NetworkDelivery? delivery,
  }) {
    if (_batch) return;
    if (result is List) {
      for (final id in result) {
        final group = _byId[id];
        if (group == null) continue;
        try {
          _refresh(
            group,
            compare: group.anchor != null,
            delivery: identical(group, source) ? delivery : null,
          );
        } catch (error, stack) {
          group.validatedAt = -1;
          group.current = null;
          for (final listener in group.listeners.values) {
            listener.addError(error, stack);
          }
        }
      }
    }
    if (source != null &&
        delivery != null &&
        source.listeners.containsKey(delivery.observer) &&
        !(result is List && result.contains(source.id))) {
      _refresh(source, delivery: delivery, onlyOrigin: true);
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
      // Refreshing can retire a deleted fragment and remove it from _byId.
      for (final group in _byId.values.toList()) {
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
      if (action == 1) _revision++;
      _command('checkpoint', watch: action);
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
      final result = _command('stats');
      return (result as Map).cast<String, int>();
    } finally {
      _busy = false;
    }
  }

  List<String> _inspectKeys(int? watch) {
    _enter();
    try {
      final result = _command(watch == null ? 'keys' : 'deps', watch: watch);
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
    final result = _project(_command('entry', name: key), freeze: false);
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
      for (final listener in group.listeners.values) {
        unawaited(listener.close());
      }
    }
    _byKey.clear();
    _byId.clear();
    _finalizer.detach(this);
    _close(_cache);
  }
}
