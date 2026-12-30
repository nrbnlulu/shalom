import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'immutable_json.dart';
import 'rust/api/runtime.dart';
import 'opaque_cache_api.dart';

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
  final Object data;
  final JsonObject? variables;
  final int length;
  final bool Function()? current;
  final NetworkDelivery? delivery;
  int next = 0;
  int chunk = 32;
  final done = Completer<void>();
}

abstract interface class CacheBridge {
  Object prepareStagedWrite(JsonObject data);
  Object? call(String command, String op, Object? data, {int? start});
  void dispose();
}

class OpaqueCacheLibrary {
  final CacheBridge Function(RuntimeHandle, Duration) _open;
  OpaqueCacheLibrary(this._open);
  OpaqueCacheApi openCache(
    RuntimeHandle runtime, {
    Duration retentionGrace = Duration.zero,
  }) => _OpaqueCache(_open(runtime, retentionGrace));
}

final class _OpaqueCache implements OpaqueCacheApi {
  final _byKey = <(String, String, String?), _Projection>{};
  final _byId = <int, _Projection>{};
  bool _batch = false, _closed = false, _busy = false;
  int _nextId = 1;
  // Reuse a projection only if it was read from this exact committed state.
  // Even an unobserved change invalidates reuse; a staged window does not.
  int _revision = 0;
  _PendingWrite? _pending;
  final CacheBridge _bridge;
  _OpaqueCache(this._bridge);
  Object? _command(
    String op, {
    String? name,
    JsonObject? vars,
    String? anchor,
    List<String>? listPath,
    int? watch,
    bool patch = false,
    int? start,
    int? end,
    bool? last,
    Object? data,
  }) {
    final text = jsonEncode({
      'op': op,
      'name': ?name,
      'vars': ?vars,
      'anchor': ?anchor,
      'listPath': ?listPath,
      'watch': ?watch,
      if (patch) 'patch': true,
      'start': ?start,
      'end': ?end,
      'last': ?last,
    });
    return _bridge.call(text, op, data, start: start);
  }

  Object? _project(Object? node, {required bool freeze}) =>
      freeze ? snapshotJson(node) : _mutableCopy(node);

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
    bool patch = false,
    bool compare = false,
    NetworkDelivery? delivery,
    bool onlyOrigin = false,
  }) {
    final previous = group.current;
    final requestPatch =
        patch &&
        group.anchor == null &&
        previous != null &&
        previous.length == 1 &&
        previous.values.single is SnapshotList;
    var raw = _command(
      'read',
      name: group.name,
      vars: group.variables,
      anchor: group.anchor,
      watch: group.id,
      patch: requestPatch,
    );
    final JsonObject? snapshot;
    if (requestPatch && raw is JsonObject && raw[r'$rows'] is JsonObject) {
      final field = (raw[r'$rows'] as JsonObject).entries.single;
      final rows = previous[field.key] as SnapshotList<Object?>;
      final changes = <int, Object?>{};
      for (final entry in (field.value as JsonObject).entries) {
        final index = int.parse(entry.key);
        final value = snapshotJson(entry.value, 2);
        if (!equalCacheValues(rows[index], value)) changes[index] = value;
      }
      if (changes.isEmpty) {
        group.validatedAt = _revision;
        return;
      }
      compare = false;
      snapshot = sealOwnedMap({field.key: rows.replace(changes)});
    } else {
      // A structural fallback can re-project previously patched rows because
      // Rust's full-read memo still holds the last full snapshot. Preserve
      // equal rows in place so the next update keeps their typed identities.
      if (requestPatch && raw is JsonObject) {
        final field = previous.entries.single;
        final old = field.value as SnapshotList<Object?>;
        final next = raw[field.key];
        if (next is List) {
          final rows = List<Object?>.generate(next.length, (i) {
            final item = next[i];
            return i < old.length && equalCacheValues(old[i], item)
                ? old[i]
                : item;
          }, growable: false);
          raw = {...raw, field.key: rows};
        }
      }
      snapshot = _project(raw, freeze: true) as JsonObject?;
    }
    group.validatedAt = _revision;
    final deleted =
        snapshot == null &&
        group.hasEmitted &&
        group.anchor != null &&
        _command('hasAnchor', name: group.anchor) == false;
    if (!deleted && compare && equalCacheValues(snapshot, group.current)) {
      return;
    }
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
    Object data,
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
              data: data,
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
      final Object prepared;
      try {
        prepared = _bridge.prepareStagedWrite(data);
      } on FormatException catch (error) {
        if (error.message != 'JSON nesting exceeds 128') rethrow;
        // A selected scalar can fit the freeze limit even when the response
        // wrapping it does not. Use the same path as a smaller list.
        if (current?.call() == false) return;
        _commit(name, data, variables, null, -1, 0, true, delivery);
        return;
      }
      pending = _PendingWrite(
        name: name,
        data: prepared,
        variables: snapshotJson(variables) as JsonObject?,
        length: root.length,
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
  bool upsertListItem(
    String name,
    List<String> path,
    JsonObject item, {
    String? parentId,
    JsonObject? variables,
  }) {
    _finishPending();
    _enter();
    try {
      final result = _command(
        'upsertListItem',
        name: name,
        vars: variables,
        listPath: path,
        anchor: parentId,
        data: item,
        start: -1,
      );
      if (result == null) return false;
      _revision++;
      _publish(result, patch: true);
      return true;
    } finally {
      _busy = false;
    }
  }

  @override
  ConnectionField? connectionField(String name) {
    _enter();
    try {
      final result = _command('connection', name: name) as Map?;
      return result == null
          ? null
          : (
              field: result['field'] as String,
              after: result['after'] as String,
              first: result['first'] as String?,
            );
    } finally {
      _busy = false;
    }
  }

  @override
  String connectionListKey(String name, {JsonObject? variables}) {
    _enter();
    try {
      return _command('listKey', name: name, vars: variables) as String;
    } finally {
      _busy = false;
    }
  }

  @override
  JsonObject? connectionPageInfo(String name, {JsonObject? variables}) {
    _enter();
    try {
      return _command('pageInfo', name: name, vars: variables) as JsonObject?;
    } finally {
      _busy = false;
    }
  }

  @override
  bool insertConnectionEdge(
    String name,
    JsonObject edge, {
    JsonObject? variables,
    bool atEnd = false,
  }) {
    _finishPending();
    _enter();
    try {
      final result = _command(
        'insertEdge',
        name: name,
        vars: variables,
        data: edge,
        start: -1,
        last: atEnd,
      );
      if (result == null) return false;
      _revision++;
      _publish(result);
      return true;
    } finally {
      _busy = false;
    }
  }

  @override
  bool removeConnectionNode(String name, String id, {JsonObject? variables}) {
    _finishPending();
    _enter();
    try {
      _revision++;
      final result = _command(
        'removeEdge',
        name: name,
        vars: variables,
        anchor: id,
      );
      if (result == false) return false;
      _publish(result);
      return true;
    } finally {
      _busy = false;
    }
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
    bool patch = false,
    _Projection? source,
    NetworkDelivery? delivery,
  }) {
    if (_batch) return;
    if (result is List) {
      for (final id in result) {
        final group = _byId[id];
        if (group == null) continue;
        _refreshListeners(
          group,
          patch: patch,
          compare: group.anchor != null || patch,
          delivery: identical(group, source) ? delivery : null,
        );
      }
    }
    if (source != null &&
        delivery != null &&
        source.listeners.containsKey(delivery.observer) &&
        !(result is List && result.contains(source.id))) {
      _refreshListeners(source, delivery: delivery, onlyOrigin: true);
    }
  }

  void _refreshListeners(
    _Projection group, {
    bool patch = false,
    bool compare = false,
    NetworkDelivery? delivery,
    bool onlyOrigin = false,
  }) {
    try {
      _refresh(
        group,
        patch: patch,
        compare: compare,
        delivery: delivery,
        onlyOrigin: onlyOrigin,
      );
    } catch (error, stack) {
      group.validatedAt = -1;
      group.current = null;
      for (final listener in group.listeners.values) {
        listener.addError(error, stack);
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
      _enter();
      try {
        // Refresh even when replay throws after restoring the checkpoint.
        for (final group in _byId.values.toList()) {
          _refreshListeners(group, compare: true);
        }
      } finally {
        _busy = false;
      }
    }
  }

  @override
  void checkpoint(int action) {
    _finishPending();
    _enter();
    try {
      _command('checkpoint', watch: action);
      if (action == 1) {
        _revision++;
        if (!_batch) {
          for (final group in _byId.values.toList()) {
            _refreshListeners(group, compare: true);
          }
        }
      }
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
    _bridge.dispose();
  }
}
