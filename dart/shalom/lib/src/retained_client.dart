part of 'runtime_client.dart';

class _OwnerObserver {
  _OwnerObserver(this.id, this.name, this.variables, this.anchor);
  final int id;
  final String name;
  final JsonObject? variables;
  final String? anchor;
  void Function()? refetch;
  late Future<void> Function() cancel;
}

class _OwnerWrite {
  const _OwnerWrite(this.optimistic, this.apply);
  final BigInt? optimistic;
  final void Function() apply;
}

/// Network subscriptions and timers deliver to this isolate. The FRB
/// runtime supplies the schema/operation registry only; it receives no writes.
class _RetainedClient extends ShalomRuntimeClient
    implements OptimisticLeaseOwner {
  @override
  bool get usesRetainedCache => true;
  @override
  Map<String, int> get retainedCacheStats => cache.stats();
  final NativeJsonCache native;
  final rs_runtime.RuntimeConfigInput? config;
  late RetainedCacheApi cache;
  late final Timer _gc;
  final _observers = <int, _OwnerObserver>{};
  final _mutations = <Future<void> Function()>{};
  final _journal = <_OwnerWrite>[];
  int _next = 1;
  int _generation = 0;

  _RetainedClient(super.handle, super.link, this.native, this.config)
    : super._() {
    cache = _open();
    _gc = _scheduleGc(
      WeakReference(this),
      Duration(milliseconds: config?.gcIntervalMs?.toInt() ?? 2000),
    );
  }

  static Timer _scheduleGc(
    WeakReference<_RetainedClient> owner,
    Duration interval,
  ) => Timer.periodic(interval, (timer) {
    final client = owner.target;
    if (client == null || client._disposed) {
      timer.cancel();
    } else if (client._journal.isEmpty) {
      client.cache.collectGarbage();
    }
  });

  RetainedCacheApi _open() => native.openRetained(
    _handle,
    retentionGrace: Duration(
      milliseconds: config?.retentionGraceMs?.toInt() ?? 0,
    ),
  );

  static JsonObject? _vars(ShalomJsonValue? value) =>
      value?.toJsonValue() as JsonObject?;
  static Object? _mutable(Object? value) {
    if (value is List) return value.map(_mutable).toList();
    if (value is JsonObject) {
      return value.map((key, item) => MapEntry(key, _mutable(item)));
    }
    return value;
  }

  static JsonObject _copy(JsonObject value) => immutableCacheData(value);

  void _live() {
    if (_disposed) throw StateError('Client has been disposed');
  }

  void _record(void Function() change, [BigInt? optimistic]) {
    _live();
    final first = optimistic != null && _journal.isEmpty;
    if (first) cache.checkpoint(0);
    try {
      change();
    } catch (_) {
      if (first) cache.checkpoint(2);
      rethrow;
    }
    if (optimistic != null || _journal.isNotEmpty) {
      _journal.add(_OwnerWrite(optimistic, change));
    }
  }

  Object? _resolve(Object? value, Set<(String, String)> visiting, int depth) {
    if (depth > 128) throw const FormatException('JSON nesting exceeds 128');
    if (value is List) {
      return value.map((v) => _resolve(v, visiting, depth + 1)).toList();
    }
    if (value is! Map) return value;
    final marker = value.length == 1 ? value['__shalom_observed_ref'] : null;
    if (marker case {
      'observable_id': String fragment,
      'anchor': String anchor,
    }) {
      final key = (fragment, anchor);
      if (!visiting.add(key)) {
        throw const FormatException('Cyclic observed fragment reference');
      }
      try {
        final data = cache.read(fragment, fragmentAnchor: anchor);
        if (data == null) {
          throw FormatException(
            'Incomplete observed fragment $fragment at $anchor',
          );
        }
        return _resolve(data, visiting, depth + 1);
      } finally {
        visiting.remove(key);
      }
    }
    return <String, dynamic>{
      for (final e in value.entries)
        e.key as String: _resolve(e.value, visiting, depth + 1),
    };
  }

  void _write(
    String name,
    JsonObject data,
    JsonObject? variables, {
    String? anchor,
    BigInt? optimistic,
  }) {
    final keep = optimistic != null || _journal.isNotEmpty;
    final payload = keep ? _copy(data) : data;
    final vars = keep && variables != null ? _copy(variables) : variables;
    _record(() {
      try {
        cache.write(name, payload, variables: vars, fragmentAnchor: anchor);
      } on FormatException catch (error) {
        if (!error.message.contains('observed fragment ref')) rethrow;
        cache.write(
          name,
          _resolve(payload, {}, 0) as JsonObject,
          variables: vars,
          fragmentAnchor: anchor,
        );
      }
    }, optimistic);
  }

  @override
  Future<JsonObject?> readJsonOperation({
    required String name,
    JsonObject? variables,
  }) async {
    final value =
        cache.observedResult(name, variables) ??
        cache.read(name, variables: variables);
    return _mutable(value) as JsonObject?;
  }

  @override
  Future<void> writeJsonOperation({
    required String name,
    required JsonObject data,
    JsonObject? variables,
  }) => _writeAsync(name, data, variables);

  Future<void> _writeAsync(
    String name,
    JsonObject data,
    JsonObject? variables, {
    bool Function()? current,
  }) async {
    _live();
    if (_journal.isNotEmpty) {
      _write(name, data, variables);
      return;
    }
    try {
      await cache.writeAsync(
        name,
        data,
        variables: variables,
        current: current,
      );
    } on FormatException catch (error) {
      if (!error.message.contains('observed fragment ref')) rethrow;
      _write(name, data, variables);
    }
  }

  @override
  Future<T?> readOperation<T>({
    required String name,
    required T Function(ShalomJsonValue) decoder,
    T Function(JsonObject)? jsonDecoder,
    ShalomJsonValue? variables,
  }) async {
    final vars = _vars(variables);
    final data =
        (jsonDecoder != null ? cache.observedResult(name, vars) : null) ??
        cache.read(name, variables: vars);
    if (data == null) return null;
    return jsonDecoder != null
        ? jsonDecoder(data)
        : decoder(shalomJsonValue(data));
  }

  @override
  Future<void> writeOperation<T extends OperationInterface>({
    required T data,
    ShalomJsonValue? variables,
  }) => writeJsonOperation(
    name: data.operation$Name(),
    data: data.toJson(),
    variables: _vars(variables),
  );

  @override
  Future<T?> readFragment<T>({
    required String fragmentName,
    required String entityKey,
    required T Function(ShalomJsonValue) decoder,
    T Function(JsonObject)? jsonDecoder,
  }) async {
    final result = cache.read(fragmentName, fragmentAnchor: entityKey);
    return result == null
        ? null
        : jsonDecoder != null
        ? jsonDecoder(result)
        : decoder(shalomJsonValue(result));
  }

  @override
  Future<void> writeFragment<T extends FragmentInterface>({
    required T data,
  }) async => _write(
    data.fragment$Name(),
    data.toJson(),
    null,
    anchor: '${data.entity$Type()}:${data.entity$Id()}',
  );

  @override
  Future<BigInt> writeOptimistic({
    required String name,
    required MutationInterface data,
  }) async {
    final id = BigInt.from(_next++);
    _write(name, data.toJson(), null, optimistic: id);
    return id;
  }

  @override
  Future<void> rollbackOptimistic(BigInt writeId) async {
    _live();
    if (!_journal.any((write) => write.optimistic == writeId)) return;
    final keep = _journal
        .where((write) => write.optimistic != writeId)
        .toList();
    void replay(List<_OwnerWrite> writes) {
      cache.checkpoint(1);
      for (final write in writes) {
        write.apply();
      }
    }

    cache.batch(() {
      try {
        replay(keep);
      } catch (_) {
        replay(_journal);
        rethrow;
      }
    });
    _journal.clear();
    if (keep.any((write) => write.optimistic != null)) {
      _journal.addAll(keep);
    } else {
      cache.checkpoint(2);
    }
  }

  @override
  void releaseOptimisticLease(BigInt writeId) {
    if (_disposed) return;
    final index = _journal.indexWhere((entry) => entry.optimistic == writeId);
    if (index == -1) return;
    _journal[index] = _OwnerWrite(null, _journal[index].apply);
    if (!_journal.any((entry) => entry.optimistic != null)) {
      cache.checkpoint(2);
      _journal.clear();
    }
  }

  @override
  Future<bool> delete(String id) async {
    var deleted = false;
    _record(() => deleted = cache.delete(id));
    return deleted;
  }

  @override
  Future<bool> evictOperation({
    required String name,
    ShalomJsonValue? variables,
  }) async {
    final vars = _vars(variables);
    final sets = <String, JsonObject?>{jsonEncode(vars): vars};
    for (final observer in _observers.values.toList()) {
      if (observer.anchor != null || observer.name != name) continue;
      if (vars != null && !_sameVars(vars, observer.variables)) continue;
      sets[jsonEncode(observer.variables)] = observer.variables;
      observer.refetch?.call();
    }
    var evicted = false;
    _record(() {
      for (final vars in sets.values) {
        if (cache.evict(name, variables: vars)) evicted = true;
      }
    });
    return evicted;
  }

  bool _sameVars(JsonObject a, JsonObject? b) =>
      shalomJsonValue(a) == shalomJsonValue(b ?? const {});

  Duration? _retry(RetryDelay retry) => switch (retry) {
    _RetryDelayAfter(:final duration) => duration,
    _RetryDelayInherit() when config?.defaultRetryDelayMs != null => Duration(
      milliseconds: config!.defaultRetryDelayMs!.toInt(),
    ),
    _ => null,
  };

  GraphQLResponse<JsonObject> _response(
    GraphQLResponse<GraphQLLinkPayload> response,
  ) => switch (response) {
    GraphQLData(
      data: DartGraphQLLinkPayload(:final data),
      :final errors,
      :final extensions,
    ) =>
      GraphQLData(data: data, errors: errors, extensions: extensions),
    GraphQLData(data: final ParsedGraphQLLinkPayload data)
        when data.bufferedResponse != null =>
      _consumeBuffer(data),
    GraphQLData(:final data) => data.toJsonResponse(),
    GraphQLError(:final errors, :final extensions) => GraphQLError(
      errors: errors,
      extensions: extensions,
    ),
    LinkExceptionResponse(:final errors) => LinkExceptionResponse(errors),
  };

  GraphQLResponse<JsonObject> _consumeBuffer(ParsedGraphQLLinkPayload payload) {
    final fields = native.consume(payload.bufferedResponse!);
    final errors = (fields['errors'] as List?)?.cast<JsonObject>();
    final extensions = fields['extensions'] as JsonObject?;
    if (fields['data'] case final JsonObject data) {
      return GraphQLData(data: data, errors: errors, extensions: extensions);
    }
    if (errors != null) {
      return GraphQLError(errors: errors, extensions: extensions);
    }
    return LinkExceptionResponse([
      ShalomTransportException(
        message: fields['message'] as String,
        code: fields['code'] as String,
        details: fields['details'] as JsonObject?,
      ),
    ]);
  }

  @override
  Stream<GraphQLResponse<T>> request<T extends StreamCompat>({
    required String name,
    ShalomJsonValue? variables,
    required T Function(ShalomJsonValue) decoder,
    T Function(JsonObject)? jsonDecoder,
    JsonObject? jsonVariables,
    rs_runtime.ExecutionPolicyInput executionPolicy = .networkFirst,
    RetryDelay retryDelay = const RetryDelay.inherit(),
    Duration? autoRefetch,
  }) => _observeOwner(
    name,
    jsonVariables == null ? _vars(variables) : _copy(jsonVariables),
    null,
    jsonDecoder ?? (data) => decoder(shalomJsonValue(data)),
    cacheFirst: executionPolicy == .cacheFirst,
    retry: _retry(retryDelay),
    refetch: autoRefetch,
  );

  @override
  Stream<GraphQLResponse<T>> subscribeToFragment<T extends StreamCompat>({
    required rs_runtime.ObservedRefInput ref,
    required T Function(ShalomJsonValue) decoder,
    T Function(JsonObject)? jsonDecoder,
  }) => _observeOwner(
    ref.observableId,
    null,
    ref.anchor,
    jsonDecoder ?? (data) => decoder(shalomJsonValue(data)),
    cacheFirst: true,
  );

  @override
  Stream<GraphQLResponse<T>>
  rebindFragmentSubscription<T extends StreamCompat>({
    required BigInt subscriptionId,
    required rs_runtime.ObservedRefInput newRef,
    required T Function(ShalomJsonValue) decoder,
  }) {
    final old = _observers[subscriptionId.toInt()];
    if (old == null || old.anchor == null) {
      throw StateError('No such fragment observer');
    }
    return _observeOwner<T>(
      newRef.observableId,
      null,
      newRef.anchor,
      (data) => decoder(shalomJsonValue(data)),
      cacheFirst: true,
      replaces: old,
    );
  }

  Stream<GraphQLResponse<T>> _observeOwner<T>(
    String name,
    JsonObject? vars,
    String? anchor,
    T Function(JsonObject) decode, {
    required bool cacheFirst,
    Duration? retry,
    Duration? refetch,
    _OwnerObserver? replaces,
  }) {
    late final StreamController<GraphQLResponse<T>> controller;
    final observer = _OwnerObserver(
      replaces?.name == name ? replaces!.id : _next++,
      name,
      vars,
      anchor,
    );
    StreamSubscription<JsonObject>? values;
    StreamSubscription<void>? network;
    Timer? timer;
    var stopped = false;
    var serial = 0;
    var needsRecovery = false;
    final generation = _generation;
    bool active() => !stopped && !_disposed && generation == _generation;
    void emit(JsonObject data) {
      if (!active()) return;
      try {
        controller.add(GraphQLData(data: decode(data)));
      } catch (error, stack) {
        controller.addError(error, stack);
      }
    }

    Future<void> stop() async {
      if (stopped) return;
      stopped = true;
      timer?.cancel();
      if (identical(_observers[observer.id], observer)) {
        _observers.remove(observer.id);
      }
      await Future.wait([
        if (values != null) values!.cancel(),
        if (network != null) network!.cancel(),
      ]);
      unawaited(controller.close());
    }

    Future<void> fetch() async {
      final token = ++serial;
      timer?.cancel();
      await network?.cancel();
      if (!active() || token != serial) return;
      bool current() => active() && token == serial;
      var failed = false;
      void error(List<Exception> errors) {
        if (!current() || failed) return;
        failed = true;
        needsRecovery = true;
        controller.add(LinkExceptionResponse(errors));
        if (retry != null) timer = Timer(retry, fetch);
      }

      try {
        final request = cache.requestFor(name, vars);
        final transport = _link.request(request: request).asyncMap<void>((
          event,
        ) async {
          if (!current() || failed) return;
          try {
            switch (_response(event)) {
              case GraphQLData(:final data):
                final before = needsRecovery
                    ? cache.observedResult(name, vars)
                    : null;
                await _writeAsync(name, data, vars, current: current);
                if (!current()) return;
                // An unchanged first network result, or recovery after an
                // error, still needs one event for the originating observer.
                if (needsRecovery &&
                    before != null &&
                    identical(before, cache.observedResult(name, vars))) {
                  emit(before);
                }
                needsRecovery = false;
              case GraphQLError(:final errors, :final extensions):
                failed = true;
                controller.add(
                  GraphQLError(errors: errors, extensions: extensions),
                );
              case LinkExceptionResponse(:final errors):
                error(errors);
            }
          } catch (e) {
            if (!current()) return;
            failed = true;
            controller.add(
              LinkExceptionResponse([
                ShalomTransportException(
                  message: '$e',
                  code: 'NORMALIZATION_ERROR',
                ),
              ]),
            );
          }
        });
        network = transport.listen(
          (_) {},
          onError: (Object e) => error([e is Exception ? e : Exception('$e')]),
          onDone: () {
            if (current() &&
                !failed &&
                refetch != null &&
                request.opType == OperationType.Query) {
              timer = Timer(refetch, fetch);
            }
          },
        );
      } catch (e) {
        error([e is Exception ? e : Exception('$e')]);
      }
    }

    observer.cancel = stop;
    controller = StreamController<GraphQLResponse<T>>(
      onListen: () {
        try {
          _live();
          _observers[observer.id] = observer;
          var skipReplay = false;
          values = cache
              .watch(name, variables: vars, fragmentAnchor: anchor)
              .listen(
                (data) {
                  if (skipReplay) {
                    skipReplay = false;
                    return;
                  }
                  emit(data);
                },
                onError: (Object e, StackTrace st) {
                  if (e is ShalomTransportException) {
                    if (e.code == 'ENTITY_DELETED') {
                      controller.add(
                        GraphQLError(
                          errors: [
                            {'message': 'entity deleted: $anchor'},
                          ],
                          extensions: {'code': e.code},
                        ),
                      );
                    } else {
                      controller.add(LinkExceptionResponse([e]));
                    }
                  } else {
                    controller.addError(e, st);
                  }
                },
                onDone: stop,
              );
          skipReplay = !cacheFirst && cache.observedResult(name, vars) != null;
          needsRecovery = skipReplay;
          if (anchor == null) {
            observer.refetch = () => unawaited(fetch());
            unawaited(fetch());
          }
          if (replaces != null) unawaited(replaces.cancel());
        } catch (e, st) {
          controller.addError(e, st);
          unawaited(stop());
        }
      },
      onCancel: stop,
    );
    return controller.stream;
  }

  @override
  Future<GraphQLResponse<T>> mutate<T extends MutationInterface>({
    required String name,
    ShalomJsonValue? variables,
    required T Function(ShalomJsonValue) decoder,
    T Function(JsonObject)? jsonDecoder,
    JsonObject? jsonVariables,
    RetryDelay retryDelay = const RetryDelay.disabled(),
  }) async {
    final vars = jsonVariables == null
        ? _vars(variables)
        : _copy(jsonVariables);
    final request = cache.requestFor(name, vars);
    final generation = _generation;
    final cancel = Completer<void>();
    StreamIterator<GraphQLResponse<GraphQLLinkPayload>>? iterator;
    Future<void> stop() async {
      if (!cancel.isCompleted) cancel.complete();
      await iterator?.cancel();
    }

    _mutations.add(stop);
    try {
      while (!_disposed && generation == _generation) {
        GraphQLResponse<JsonObject> response;
        try {
          iterator = StreamIterator(_link.request(request: request));
          if (!await iterator.moveNext()) {
            return const LinkExceptionResponse([
              ShalomTransportException(
                message: 'Empty mutation response',
                code: 'EMPTY_RESPONSE',
              ),
            ]);
          }
          response = _response(iterator.current);
        } catch (e) {
          response = LinkExceptionResponse([
            e is Exception ? e : Exception('$e'),
          ]);
        } finally {
          await iterator?.cancel();
          iterator = null;
        }
        if (_disposed || generation != _generation) break;
        switch (response) {
          case GraphQLData(:final data, :final errors, :final extensions):
            try {
              await _writeAsync(
                name,
                data,
                vars,
                current: () => !_disposed && generation == _generation,
              );
            } catch (e) {
              return LinkExceptionResponse([
                ShalomTransportException(
                  message: '$e',
                  code: 'NORMALIZATION_ERROR',
                ),
              ]);
            }
            if (_disposed || generation != _generation) {
              throw StateError('Client closed during mutation');
            }
            final result = cache.read(name, variables: vars) ?? data;
            return GraphQLData(
              data: jsonDecoder != null
                  ? jsonDecoder(result)
                  : decoder(shalomJsonValue(result)),
              errors: errors,
              extensions: extensions,
            );
          case GraphQLError(:final errors, :final extensions):
            return GraphQLError(errors: errors, extensions: extensions);
          case LinkExceptionResponse(:final errors):
            final delay = _retry(retryDelay);
            if (delay == null) return LinkExceptionResponse(errors);
            final wait = Completer<void>();
            final timer = Timer(delay, wait.complete);
            try {
              await Future.any([wait.future, cancel.future]);
            } finally {
              timer.cancel();
            }
        }
      }
      throw StateError('Client closed during mutation');
    } finally {
      _mutations.remove(stop);
    }
  }

  @override
  Future<List<String>> getCacheKeys() async => cache.keys();
  @override
  Future<String?> getCacheEntry(String key) async {
    final value = cache.entry(key);
    return value == null
        ? null
        : const JsonEncoder.withIndent('  ').convert(value);
  }

  @override
  Future<List<rs_runtime.ObserverInfo>> getAllObservers() async => [
    for (final o in _observers.values)
      rs_runtime.ObserverInfo(
        id: BigInt.from(o.id),
        kind: o.anchor == null ? 'operation' : 'fragment',
        name: o.name,
        anchor: o.anchor,
        variablesJson: o.variables == null ? null : jsonEncode(o.variables),
        opType: o.anchor == null
            ? cache.requestFor(o.name, o.variables).opType.name.toLowerCase()
            : null,
        watchedKeys: cache.dependencies(o.name, o.variables, o.anchor),
      ),
  ];
  @override
  Future<List<rs_runtime.ObserverInfo>> getKeyObservers(String key) async =>
      (await getAllObservers())
          .where((info) => info.watchedKeys.contains(key))
          .toList();
  @override
  Future<Map<String, int>> getObserverCounts() async {
    final counts = <String, int>{};
    for (final observer in await getAllObservers()) {
      for (final key in observer.watchedKeys) {
        counts.update(key, (n) => n + 1, ifAbsent: () => 1);
      }
    }
    return counts;
  }

  void _invalidate() {
    _generation++;
    for (final observer in _observers.values.toList()) {
      unawaited(observer.cancel());
    }
    for (final cancel in _mutations.toList()) {
      unawaited(cancel());
    }
    _journal.clear();
    cache.dispose();
  }

  void _register(void Function() register) {
    _live();
    final previous = cache.stats()['generation'];
    register();
    if (cache.stats()['generation'] != previous) {
      _invalidate();
      cache = _open();
    }
  }

  @override
  void registerOperation({required String document}) =>
      _register(() => super.registerOperation(document: document));

  @override
  void registerFragment({required String document}) =>
      _register(() => super.registerFragment(document: document));

  @override
  void reloadSchema({required String schemaSdl}) {
    _live();
    super.reloadSchema(schemaSdl: schemaSdl);
    _invalidate();
    cache = _open();
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _gc.cancel();
    _invalidate();
    _handle.dispose();
  }
}
