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
class ShalomRuntimeClient implements OptimisticLeaseOwner {
  late final rs_runtime.RuntimeHandle _handle;
  final GraphQLLink _link;
  bool _disposed = false;
  static OpaqueCacheLibrary? _opaqueCacheLibrary;
  static String? _nativeLibPath;

  /// Initialize the Flutter-Rust bridge. On web, serve the Shalom module at
  /// `pkg/shalom_ffi.js` and `pkg/shalom_ffi_bg.wasm` relative to the app's base
  /// URL. [nativeLibPath] optionally overrides the native library on native
  /// platforms only; leave it null on web. Native
  /// cache callbacks are registered on the isolate that owns the client.
  ///
  /// Call this once in `main()` before creating any links or the runtime:
  /// ```dart
  /// void main() async {
  ///   WidgetsFlutterBinding.ensureInitialized();
  ///   await ShalomRuntimeClient.initFlutterRustBridge();
  ///   final client = ShalomRuntimeClient.create(schemaSdl: ..., link: ...);
  ///   registerShalomDefinitions(client);
  ///   runApp(ShalomProvider(client: client, child: const MyApp()));
  /// }
  /// ```
  static Future<void> initFlutterRustBridge({
    String? nativeLibPath,
    rs_runtime.LogLevel? logLevel,
  }) async {
    _nativeLibPath = nativeLibPath;
    _opaqueCacheLibrary = await initializeRuntimeLibrary(nativeLibPath);
    if (logLevel != null) {
      rs_runtime.setLogLevel(level: logLevel);
    }
  }

  /// Create a runtime for [schemaSdl]. Synchronous init only; operational APIs
  /// are async after construction. Call after
  /// [initFlutterRustBridge] has completed.
  ///
  /// Register operations/fragments via [registerOperation] /
  /// [registerFragment] (or the generated `registerShalomDefinitions(client)`).
  ///
  /// Use [runtimeConfig] to build [config] from [Duration]s (e.g. to tune the
  /// GC sweep interval or retention grace period).
  ///
  /// All clients use the opaque-value cache: FFI on native and JS/Wasm interop on web.
  ///
  /// [useWorkerIsolate] keeps the cache and typed decoding in a second isolate,
  /// so cache work does not block this one. [link] stays here. Ignored on the
  /// web. With it on:
  ///
  /// * decoders and the values they return must be sendable between isolates,
  ///   and a decoder cannot change state that this isolate reads;
  /// * statics set up at run time, such as a custom scalar configured in
  ///   `main`, are not set in the worker;
  /// * [link] is called in the zone the client was created in;
  /// * registration errors arrive as uncaught asynchronous errors;
  /// * [upsertJsonListItem], [insertJsonConnectionEdge],
  ///   [removeConnectionNode] and [opaqueCacheStats] throw, so use
  ///   [upsertJsonListItemAsync], [insertJsonConnectionEdgeAsync],
  ///   [removeConnectionNodeAsync] and [getOpaqueCacheStats];
  /// * every result is copied to this isolate, so items that did not change are
  ///   not `identical` between two results.
  ///
  /// Call [dispose] to stop the worker.
  static ShalomRuntimeClient create({
    required String schemaSdl,
    rs_runtime.RuntimeConfigInput? config,
    required GraphQLLink link,
    rs_runtime.LogLevel? logLevel,
    bool useWorkerIsolate = false,
  }) {
    final library = _opaqueCacheLibrary;
    if (library == null) {
      throw StateError('Call initFlutterRustBridge before creating a client');
    }
    if (useWorkerIsolate && workersSupported) {
      return _WorkerClient(
        link,
        _Boot(
          schemaSdl: schemaSdl,
          config: config,
          nativeLibPath: _nativeLibPath,
        ),
      );
    }
    final handle = rs_runtime.initRuntime(schemaSdl: schemaSdl, config: config);
    return ShalomRuntimeClient._(handle, link, library, config);
  }

  bool get usesOpaqueCache => true;
  Map<String, int> get opaqueCacheStats => _cache.stats();
  Future<Map<String, int>> getOpaqueCacheStats() async => opaqueCacheStats;
  late final OpaqueCacheLibrary _library;
  final rs_runtime.RuntimeConfigInput? _config;
  late OpaqueCacheApi _cache;
  late final Timer _gc;
  final _observers = <int, _OwnerObserver>{};
  final _mutations = <Future<void> Function()>{};
  final _journal = <_OwnerWrite>[];
  int _next = 1;
  int _generation = 0;
  final _readWork = Stopwatch();
  Future<void>? _readBreak;
  final _connections = <String, ConnectionField?>{};
  final _nextPages = <String, Future<GraphQLResponse<bool>>>{};

  /// For a client whose cache lives in another isolate.
  ShalomRuntimeClient._remote(this._link) : _config = null;

  ShalomRuntimeClient._(
    rs_runtime.RuntimeHandle handle,
    this._link,
    OpaqueCacheLibrary library,
    this._config,
  ) {
    _handle = handle;
    _library = library;
    _cache = _open();
    _gc = _scheduleGc(
      WeakReference(this),
      Duration(milliseconds: _config?.gcIntervalMs?.toInt() ?? 2000),
    );
  }

  static Timer _scheduleGc(
    WeakReference<ShalomRuntimeClient> owner,
    Duration interval,
  ) => Timer.periodic(interval, (timer) {
    final client = owner.target;
    if (client == null || client._disposed) {
      timer.cancel();
    } else if (client._journal.isEmpty) {
      client._cache.collectGarbage();
    }
  });

  OpaqueCacheApi _open() => _library.openCache(
    _handle,
    retentionGrace: Duration(
      milliseconds: _config?.retentionGraceMs?.toInt() ?? 0,
    ),
  );

  static JsonObject? _vars(ShalomJsonValue? value) =>
      value?.toJsonValue() as JsonObject?;
  static JsonObject? _requestVars(
    ShalomJsonValue? variables,
    JsonObject? jsonVariables,
  ) => variables != null
      ? _vars(variables)
      : jsonVariables == null
      ? null
      : _copy(jsonVariables);

  static JsonObject _copy(JsonObject value) => immutableCacheData(value);

  void _live() {
    if (_disposed) throw ShalomClientDisposedError();
  }

  ConnectionField? _connection(String name) {
    _live();
    return _connections.containsKey(name)
        ? _connections[name]
        : _connections[name] = _cache.connectionField(name);
  }

  /// The variables that identify the list of a `@connection` query. Shalom
  /// supplies its `after` variable: an observed list starts at the first
  /// page and grows through [fetchNextPage].
  JsonObject? _listVars(String name, JsonObject? vars, {bool strict = true}) {
    final after = _connection(name)?.after;
    if (after == null || vars == null || !vars.containsKey(after)) return vars;
    if (strict && vars[after] != null) {
      throw ArgumentError.value(
        vars[after],
        after,
        'Shalom sets the cursor of a @connection query. Use fetchNextPage '
        'to load the page after the loaded ones',
      );
    }
    return {
      for (final entry in vars.entries)
        if (entry.key != after) entry.key: entry.value,
    };
  }

  void _record(void Function() change, [BigInt? optimistic]) {
    _live();
    final first = optimistic != null && _journal.isEmpty;
    if (first) _cache.checkpoint(0);
    try {
      change();
    } catch (_) {
      if (first) _cache.checkpoint(2);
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
        final data = _cache.read(fragment, fragmentAnchor: anchor);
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
    NetworkDelivery? delivery,
  }) {
    final keep = optimistic != null || _journal.isNotEmpty;
    final payload = keep ? _copy(data) : data;
    final vars = keep && variables != null ? _copy(variables) : variables;
    _record(() {
      try {
        _cache.write(
          name,
          payload,
          variables: vars,
          fragmentAnchor: anchor,
          delivery: delivery,
        );
      } on FormatException catch (error) {
        if (!error.message.contains('observed fragment ref')) rethrow;
        _cache.write(
          name,
          _copy(_resolve(payload, {}, 0) as JsonObject),
          variables: vars,
          fragmentAnchor: anchor,
          delivery: delivery,
        );
      }
      // A journal replay is a cache change, not another network response.
      delivery = null;
    }, optimistic);
  }

  Future<JsonObject?> readJsonOperation({
    required String name,
    JsonObject? variables,
  }) async {
    // Capture the point-in-time result before yielding. This keeps a later
    // write from changing what an already issued read will return.
    _readWork.start();
    final JsonObject? snapshot;
    try {
      snapshot = _cache.read(name, variables: variables);
    } finally {
      _readWork.stop();
    }
    // Awaiting an already-completed Future resumes in a microtask. Under a
    // read/merge/write burst that can keep due input and timers waiting for
    // the whole backlog. Charge actual projection time, not time spent idle.
    if (_readWork.elapsedMicroseconds >= 4000) {
      await (_readBreak ??= Future<void>.delayed(
        const Duration(milliseconds: 1),
        () {
          _readWork.reset();
          _readBreak = null;
        },
      ));
    }
    return snapshot;
  }

  Future<void> writeJsonOperation({
    required String name,
    required JsonObject data,
    JsonObject? variables,
  }) => _writeAsync(name, data, variables);

  /// Use [target] from an `@updateable` query or supply [name] and [path].
  /// Normalize [item] using the list's item selection in the query, and
  /// append its reference if absent, in a single cache commit. For example,
  /// `path: ['chatRooms', 'messages'], parentId: 'general'` targets `ChatRoom:general.messages`.
  /// Supply [parentId] for nested lists and omit it for query-root lists.
  /// Use the response alias in [path] when a field is aliased.
  /// [variables] resolve arguments on the selected list and its items. The
  /// item must be a full response for the selected concrete type with an `id`.
  ///
  /// Existing positions (including duplicates) are preserved. Replaying
  /// identical data does not emit another snapshot. Returns false if the
  /// parent or list is missing or null, without writing the item.
  bool upsertJsonListItem({
    ShalomListRef<Object?>? target,
    String? name,
    List<String>? path,
    String? parentId,
    required JsonObject item,
    JsonObject? variables,
  }) {
    _live();
    if (target != null) {
      if (name != null ||
          path != null ||
          parentId != null ||
          variables != null) {
        throw ArgumentError(
          'Provide a target or an explicit list address, not both',
        );
      }
      // An object with a nullable ID can be returned as an embedded record.
      // It has no entity key to write to, even though its list is readable.
      if (target.path.length > 1 && target.parentId == null) return false;
      name = target.operation.operationName;
      path = target.path;
      parentId = target.parentId;
      variables = _vars(target.operation.variables);
    }
    if (name == null || path == null) {
      throw ArgumentError('Provide a target or both name and path');
    }
    final operationName = name;
    final keep = _journal.isNotEmpty;
    final fields = keep ? List<String>.of(path) : path;
    final payload = keep ? _copy(item) : item;
    final vars = keep && variables != null ? _copy(variables) : variables;
    bool apply() => _cache.upsertListItem(
      operationName,
      fields,
      payload,
      parentId: parentId,
      variables: vars,
    );
    final present = apply();
    if (present && keep) {
      _journal.add(
        _OwnerWrite(null, () {
          if (!apply()) {
            throw StateError(
              'Cannot replay list upsert: target no longer exists',
            );
          }
        }),
      );
    }
    return present;
  }

  /// [upsertJsonListItem] for code that must also work with a worker isolate.
  Future<bool> upsertJsonListItemAsync({
    ShalomListRef<Object?>? target,
    String? name,
    List<String>? path,
    String? parentId,
    required JsonObject item,
    JsonObject? variables,
  }) async => upsertJsonListItem(
    target: target,
    name: name,
    path: path,
    parentId: parentId,
    item: item,
    variables: variables,
  );

  /// Insert [edge] into the loaded list of the `@connection` query [name]
  /// identified by [variables], without a request. [edge] is one item of the
  /// selected `edges`, complete with its `node`. A new edge goes to the start
  /// of the list, or to its end with [atEnd]. If the node is already listed,
  /// its edge is updated where it is.
  ///
  /// Returns false, writing nothing, when the list is not loaded. Throws a
  /// [FormatException] if [edge] lacks a selected non-null field.
  bool insertJsonConnectionEdge({
    required String name,
    JsonObject? variables,
    required JsonObject edge,
    bool atEnd = false,
  }) {
    _live();
    final keep = _journal.isNotEmpty;
    final payload = keep ? _copy(edge) : edge;
    final list = _listVars(name, variables);
    final vars = keep && list != null ? _copy(list) : list;
    bool apply() {
      try {
        return _cache.insertConnectionEdge(
          name,
          payload,
          variables: vars,
          atEnd: atEnd,
        );
      } on FormatException catch (error) {
        if (!error.message.contains('observed fragment ref')) rethrow;
        return _cache.insertConnectionEdge(
          name,
          _copy(_resolve(payload, {}, 0) as JsonObject),
          variables: vars,
          atEnd: atEnd,
        );
      }
    }

    final present = apply();
    if (present && keep) {
      _journal.add(
        _OwnerWrite(null, () {
          if (!apply()) {
            throw StateError(
              'Cannot replay edge insert: connection no longer exists',
            );
          }
        }),
      );
    }
    return present;
  }

  /// [insertJsonConnectionEdge] for code that must also work with a worker
  /// isolate.
  Future<bool> insertJsonConnectionEdgeAsync({
    required String name,
    JsonObject? variables,
    required JsonObject edge,
    bool atEnd = false,
  }) async => insertJsonConnectionEdge(
    name: name,
    variables: variables,
    edge: edge,
    atEnd: atEnd,
  );

  /// Remove the edge of the node with [id] from the loaded list of the
  /// `@connection` query [name] identified by [variables]. The entity stays
  /// in the cache and in every other list. Use [delete] to remove it from
  /// all of them. Returns false if the node is not listed.
  bool removeConnectionNode({
    required String name,
    JsonObject? variables,
    required String id,
  }) {
    final list = _listVars(name, variables);
    // A rollback replays the removal, after the caller may have reused its map.
    final vars = list == null ? null : _copy(list);
    var removed = false;
    _record(
      () => removed = _cache.removeConnectionNode(name, id, variables: vars),
    );
    return removed;
  }

  /// [removeConnectionNode] for code that must also work with a worker
  /// isolate.
  Future<bool> removeConnectionNodeAsync({
    required String name,
    JsonObject? variables,
    required String id,
  }) async => removeConnectionNode(name: name, variables: variables, id: id);

  /// Request the page after the last loaded one of the `@connection` query
  /// [name] and merge it into its list. Observers of the query then receive
  /// the grown list. [variables] are those of the observed query.
  ///
  /// Completes with `true` once the response is written, and with `false`,
  /// sending nothing, when the list is not loaded or has no next page. A
  /// failed request completes with [GraphQLError] or [LinkExceptionResponse]
  /// and leaves the loaded list as it is. Concurrent calls whose variables
  /// differ at most in the page size and in order share one request. A page
  /// that arrives after the list was replaced (its cursor is no longer the
  /// end of the list) is dropped.
  Future<GraphQLResponse<bool>> fetchNextPage({
    required String name,
    ShalomJsonValue? variables,
    JsonObject? jsonVariables,
  }) async {
    _live();
    final connection = _connection(name);
    if (connection == null) {
      throw ArgumentError.value(name, 'name', 'Not a @connection query');
    }
    final vars = _listVars(name, _requestVars(variables, jsonVariables));
    final pageInfo = _cache.connectionPageInfo(name, variables: vars);
    final cursor = pageInfo?['endCursor'];
    if (cursor == null || pageInfo?['hasNextPage'] != true) {
      return const GraphQLData(data: false);
    }
    // Calls for the same page that differ only in page size or in the order of
    // their variables share a request. Any other variable can change what is
    // selected.
    final key = jsonEncode([
      name,
      cursor,
      _canonical({
        for (final entry in (vars ?? const <String, dynamic>{}).entries)
          if (entry.key != connection.first) entry.key: entry.value,
      }),
    ]);
    return await (_nextPages[key] ??=
        _fetchNextPage(name, vars, connection, cursor)
        // A block body: returning the removed future would make it wait on itself.
        .whenComplete(() {
          _nextPages.remove(key);
        }));
  }

  Future<GraphQLResponse<bool>> _fetchNextPage(
    String name,
    JsonObject? vars,
    ConnectionField connection,
    Object cursor,
  ) async {
    final (:field, :after, first: _) = connection;
    final pageVars = <String, dynamic>{...?vars, after: cursor};
    final generation = _generation;
    bool current() => !_disposed && generation == _generation;
    const closed = LinkExceptionResponse<bool>([
      ShalomTransportException(
        message: 'Client closed during page request',
        code: 'CLIENT_CLOSED',
      ),
    ]);
    StreamIterator<GraphQLResponse<GraphQLLinkPayload>>? iterator;
    Future<void> stop() async => iterator?.cancel();
    _mutations.add(stop);
    final GraphQLResponse<JsonObject> response;
    try {
      final replies = iterator = StreamIterator(
        _link.request(request: _cache.requestFor(name, pageVars)),
      );
      final received = await replies.moveNext();
      if (!current()) return closed;
      if (!received) {
        return const LinkExceptionResponse([
          ShalomTransportException(
            message: 'Empty page response',
            code: 'EMPTY_RESPONSE',
          ),
        ]);
      }
      response = _response(replies.current);
    } catch (e) {
      return LinkExceptionResponse([e is Exception ? e : Exception('$e')]);
    } finally {
      _mutations.remove(stop);
      // A slow transport close must not hold up an already received reply.
      iterator?.cancel().ignore();
    }
    if (!current()) return closed;
    switch (response) {
      case GraphQLData(:final data, :final errors, :final extensions):
        if (data[field] == null) {
          return GraphQLError(
            errors:
                errors ??
                [
                  {'message': 'The page of $field is null'},
                ],
            extensions: extensions,
          );
        }
        try {
          await _writeAsync(name, data, pageVars, current: current);
        } catch (e) {
          return LinkExceptionResponse([
            ShalomTransportException(
              message: '$e',
              code: 'NORMALIZATION_ERROR',
            ),
          ]);
        }
        if (!current()) return closed;
        return GraphQLData(data: true, errors: errors, extensions: extensions);
      case GraphQLError(:final errors, :final extensions):
        return GraphQLError(errors: errors, extensions: extensions);
      case LinkExceptionResponse(:final errors):
        return LinkExceptionResponse(errors);
    }
  }

  Future<void> _writeAsync(
    String name,
    JsonObject data,
    JsonObject? variables, {
    bool Function()? current,
    NetworkDelivery? delivery,
  }) async {
    _live();
    if (_journal.isNotEmpty) {
      _write(name, data, variables, delivery: delivery);
      return;
    }
    try {
      await _cache.writeAsync(
        name,
        data,
        variables: variables,
        current: current,
        delivery: delivery,
      );
    } on FormatException catch (error) {
      if (!error.message.contains('observed fragment ref')) rethrow;
      if (current?.call() == false) return;
      _write(name, data, variables, delivery: delivery);
    }
  }

  Future<T?> readOperation<T>({
    required String name,
    required T Function(ShalomJsonValue) decoder,
    T Function(JsonObject)? jsonDecoder,
    ShalomJsonValue? variables,
  }) async {
    final vars = _vars(variables);
    final data = await readJsonOperation(name: name, variables: vars);
    if (data == null) return null;
    return jsonDecoder != null
        ? jsonDecoder(data)
        : decoder(shalomJsonValue(data));
  }

  Future<void> writeOperation<T extends OperationInterface>({
    required T data,
    ShalomJsonValue? variables,
  }) => writeJsonOperation(
    name: data.operation$Name(),
    data: data.toJson(),
    variables: _vars(variables),
  );

  Future<T?> readFragment<T>({
    required String fragmentName,
    required String entityKey,
    required T Function(ShalomJsonValue) decoder,
    T Function(JsonObject)? jsonDecoder,
  }) async {
    final result = _cache.read(fragmentName, fragmentAnchor: entityKey);
    return result == null
        ? null
        : jsonDecoder != null
        ? jsonDecoder(result)
        : decoder(shalomJsonValue(result));
  }

  Future<void> writeFragment<T extends FragmentInterface>({
    required T data,
  }) async => _write(
    data.fragment$Name(),
    data.toJson(),
    null,
    anchor: '${data.entity$Type()}:${data.entity$Id()}',
  );

  Future<BigInt> writeOptimistic({
    required String name,
    required MutationInterface data,
  }) async {
    final id = BigInt.from(_next++);
    _write(name, data.toJson(), null, optimistic: id);
    return id;
  }

  Future<void> rollbackOptimistic(BigInt writeId) async {
    _live();
    if (!_journal.any((write) => write.optimistic == writeId)) return;
    final keep = _journal
        .where((write) => write.optimistic != writeId)
        .toList();
    void replay(List<_OwnerWrite> writes) {
      _cache.checkpoint(1);
      for (final write in writes) {
        write.apply();
      }
    }

    _cache.batch(() {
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
      _cache.checkpoint(2);
    }
  }

  @override
  void releaseOptimistic(BigInt writeId) {
    if (_disposed) return;
    final index = _journal.indexWhere((entry) => entry.optimistic == writeId);
    if (index == -1) return;
    _journal[index] = _OwnerWrite(null, _journal[index].apply);
    if (!_journal.any((entry) => entry.optimistic != null)) {
      _cache.checkpoint(2);
      _journal.clear();
    }
  }

  Future<bool> delete(String id) async {
    var deleted = false;
    _record(() => deleted = _cache.delete(id));
    return deleted;
  }

  Future<bool> evictOperation({
    required String name,
    ShalomJsonValue? variables,
  }) async {
    final provided = _listVars(name, _vars(variables), strict: false);
    final vars = provided != null && provided.isNotEmpty ? provided : null;
    // A connection's observers are matched by the list they read, which
    // every page size shares.
    String? list(JsonObject? vars) => _connection(name) == null
        ? null
        : _cache.connectionListKey(name, variables: vars);
    final evictedList = vars == null ? null : list(vars);
    final sets = <String, JsonObject?>{jsonEncode(vars): vars};
    for (final observer in _observers.values.toList()) {
      if (observer.anchor != null || observer.name != name) continue;
      if (vars != null &&
          !(evictedList == null
              ? _sameVars(vars, observer.variables)
              : list(observer.variables) == evictedList)) {
        continue;
      }
      sets[jsonEncode(observer.variables)] = observer.variables;
      observer.refetch?.call();
    }
    var evicted = false;
    _record(() {
      for (final vars in sets.values) {
        if (_cache.evict(name, variables: vars)) evicted = true;
      }
    });
    return evicted;
  }

  static Object? _canonical(Object? value) => switch (value) {
    Map() => {
      for (final key in value.keys.cast<String>().toList()..sort())
        key: _canonical(value[key]),
    },
    List() => [for (final item in value) _canonical(item)],
    _ => value,
  };

  bool _sameVars(JsonObject a, JsonObject? b) =>
      shalomJsonValue(a) == shalomJsonValue(b ?? const {});

  Duration? _retry(RetryDelay retry) => switch (retry) {
    _RetryDelayAfter(:final duration) => duration,
    _RetryDelayInherit() when _config?.defaultRetryDelayMs != null => Duration(
      milliseconds: _config!.defaultRetryDelayMs!.toInt(),
    ),
    _ => null,
  };

  GraphQLResponse<JsonObject> _response(
    GraphQLResponse<GraphQLLinkPayload> response,
  ) => switch (response) {
    GraphQLData(
      data: DartGraphQLLinkPayload(
        :final data,
        errors: final payloadErrors,
        extensions: final payloadExtensions,
      ),
      :final errors,
      :final extensions,
    ) =>
      GraphQLData(
        data: data,
        errors: errors ?? payloadErrors,
        extensions: extensions ?? payloadExtensions,
      ),
    GraphQLData(:final data) => data.toJsonResponse(),
    GraphQLError(:final errors, :final extensions) => GraphQLError(
      errors: errors,
      extensions: extensions,
    ),
    LinkExceptionResponse(:final errors) => LinkExceptionResponse(errors),
  };

  Stream<GraphQLResponse<T>> request<T extends StreamCompat>({
    required String name,
    ShalomJsonValue? variables,
    required T Function(ShalomJsonValue) decoder,
    T Function(JsonObject)? jsonDecoder,
    JsonObject? jsonVariables,
    rs_runtime.ExecutionPolicyInput executionPolicy = .networkFirst,
    RetryDelay retryDelay = const RetryDelay.inherit(),
    Duration? autoRefetch,
  }) {
    var vars = _requestVars(variables, jsonVariables);
    try {
      vars = _listVars(name, vars);
    } on ArgumentError catch (error, stack) {
      return Stream.error(error, stack);
    } on FormatException {
      // An unregistered operation is reported to the listener, as before.
    } on StateError {
      // So is a closed client.
    }
    return _observeOwner(
      name,
      vars,
      null,
      jsonDecoder ?? (data) => decoder(shalomJsonValue(data)),
      cacheFirst: executionPolicy == .cacheFirst,
      retry: _retry(retryDelay),
      refetch: autoRefetch,
    );
  }

  /// Stream a registered operation directly from the link without reading or
  /// writing the cache. Use this when the caller must validate incoming data
  /// before committing it. The caller owns cancellation and retry.
  Stream<GraphQLResponse<T>> requestUncached<T>({
    required String name,
    required T Function(JsonObject) decoder,
    JsonObject? variables,
  }) async* {
    _live();
    yield* _link.request(request: _cache.requestFor(name, variables)).map((
      event,
    ) {
      return switch (_response(event)) {
        GraphQLData(:final data, :final errors, :final extensions) =>
          GraphQLData(
            data: decoder(data),
            errors: errors,
            extensions: extensions,
          ),
        GraphQLError(:final errors, :final extensions) => GraphQLError(
          errors: errors,
          extensions: extensions,
        ),
        LinkExceptionResponse(:final errors) => LinkExceptionResponse(errors),
      };
    });
  }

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

  Stream<GraphQLResponse<T>>
  rebindFragmentSubscription<T extends StreamCompat>({
    required BigInt subscriptionId,
    required rs_runtime.ObservedRefInput newRef,
    required T Function(ShalomJsonValue) decoder,
  }) {
    final old = _observers[subscriptionId.toInt()];
    if (old == null || old.anchor == null) {
      return Stream.error(StateError('No such fragment observer'));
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
    StreamSubscription<GraphQLData<JsonObject>>? values;
    StreamSubscription<void>? network;
    Timer? timer;
    var stopped = false;
    var serial = 0;
    var needsNetworkResult = true;
    late int generation;
    bool active() => !stopped && !_disposed && generation == _generation;
    void emit(GraphQLData<JsonObject> event) {
      if (!active()) return;
      try {
        controller.add(
          GraphQLData(
            data: decode(event.data),
            errors: event.errors,
            extensions: event.extensions,
          ),
        );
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
      try {
        await Future.wait([
          if (values != null) values!.cancel(),
          if (network != null) network!.cancel(),
        ]);
      } catch (error, stack) {
        if (controller.hasListener && !controller.isClosed) {
          controller.addError(error, stack);
        }
      } finally {
        unawaited(controller.close());
      }
    }

    Future<void> fetch() async {
      final token = ++serial;
      timer?.cancel();
      bool current() => active() && token == serial;
      var failed = false;
      // The refetch interval, once the request is known to be a query.
      Duration? poll;
      void schedule(Duration? delay) {
        timer?.cancel();
        if (delay != null) timer = Timer(delay, fetch);
      }

      void error(List<Exception> errors) {
        if (!current() || failed) return;
        failed = true;
        needsNetworkResult = true;
        network?.cancel().ignore();
        controller.add(LinkExceptionResponse(errors));
        schedule(retry ?? poll);
      }

      try {
        final previous = network;
        network = null;
        await previous?.cancel();
        if (!current()) return;
        final request = _cache.requestFor(name, vars);
        if (request.opType == OperationType.Query) poll = refetch;
        final transport = _link.request(request: request).asyncMap<void>((
          event,
        ) async {
          if (!current() || failed) return;
          try {
            switch (_response(event)) {
              case final GraphQLData<JsonObject> response:
                final deliver =
                    needsNetworkResult ||
                    response.errors != null ||
                    response.extensions != null;
                await _writeAsync(
                  name,
                  response.data,
                  vars,
                  current: current,
                  delivery: deliver
                      ? (
                          observer: observer.id,
                          errors: response.errors,
                          extensions: response.extensions,
                        )
                      : null,
                );
                if (current()) needsNetworkResult = false;
              case GraphQLError(:final errors, :final extensions):
                failed = true;
                needsNetworkResult = true;
                network?.cancel().ignore();
                controller.add(
                  GraphQLError(errors: errors, extensions: extensions),
                );
                schedule(poll);
              case LinkExceptionResponse(:final errors):
                error(errors);
            }
          } catch (e) {
            if (!current()) return;
            failed = true;
            needsNetworkResult = true;
            network?.cancel().ignore();
            controller.add(
              LinkExceptionResponse([
                ShalomTransportException(
                  message: '$e',
                  code: 'NORMALIZATION_ERROR',
                ),
              ]),
            );
            schedule(poll);
          }
        });
        network = transport.listen(
          (_) {},
          onError: (Object e) => error([e is Exception ? e : Exception('$e')]),
          onDone: () {
            if (current() && !failed) schedule(poll);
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
          generation = _generation;
          if (replaces != null &&
              !identical(_observers[replaces.id], replaces)) {
            throw StateError(
              'Fragment observer ${replaces.id} has already been replaced',
            );
          }
          _observers[observer.id] = observer;
          var skipReplay = false;
          values = _cache
              .watch(
                name,
                observer: observer.id,
                variables: vars,
                fragmentAnchor: anchor,
              )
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
          skipReplay = !cacheFirst && _cache.observedResult(name, vars) != null;
          needsNetworkResult =
              !cacheFirst || _cache.observedResult(name, vars) == null;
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

  Future<GraphQLResponse<T>> mutate<T extends MutationInterface>({
    required String name,
    ShalomJsonValue? variables,
    required T Function(ShalomJsonValue) decoder,
    T Function(JsonObject)? jsonDecoder,
    JsonObject? jsonVariables,
    RetryDelay retryDelay = const RetryDelay.disabled(),
  }) async {
    final vars = _requestVars(variables, jsonVariables);
    final request = _cache.requestFor(name, vars);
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
          final received = await iterator.moveNext();
          if (_disposed || generation != _generation) break;
          if (!received) {
            return const LinkExceptionResponse([
              ShalomTransportException(
                message: 'Empty mutation response',
                code: 'EMPTY_RESPONSE',
              ),
            ]);
          }
          try {
            response = _response(iterator.current);
          } catch (e) {
            return LinkExceptionResponse([
              ShalomTransportException(
                message: '$e',
                code: 'RESPONSE_DECODE_ERROR',
              ),
            ]);
          }
        } catch (e) {
          response = LinkExceptionResponse([
            e is Exception ? e : Exception('$e'),
          ]);
        } finally {
          // A slow transport close must not hold up an already received reply.
          iterator?.cancel().ignore();
          iterator = null;
        }
        if (_disposed || generation != _generation) break;
        switch (response) {
          case GraphQLData(:final data, :final errors, :final extensions):
            try {
              // Commit and read in the same isolate turn: another writer must
              // not replace the mutation's own result between these operations.
              _write(name, data, vars);
            } catch (e) {
              return LinkExceptionResponse([
                ShalomTransportException(
                  message: '$e',
                  code: 'NORMALIZATION_ERROR',
                ),
              ]);
            }
            if (_disposed || generation != _generation) {
              _live();
              throw StateError('Client closed during mutation');
            }
            final result = _cache.read(name, variables: vars) ?? data;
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
            if (errors.any(
              (error) =>
                  error is ShalomTransportException &&
                  error.code == 'RESPONSE_DECODE_ERROR',
            )) {
              return LinkExceptionResponse(errors);
            }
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
      _live();
      throw StateError('Client closed during mutation');
    } finally {
      _mutations.remove(stop);
    }
  }

  Future<List<String>> getCacheKeys() async => _cache.keys();
  Future<String?> getCacheEntry(String key) async {
    final value = _cache.entry(key);
    return value == null
        ? null
        : const JsonEncoder.withIndent('  ').convert(value);
  }

  Future<List<rs_runtime.ObserverInfo>> getAllObservers() async => [
    for (final o in _observers.values)
      rs_runtime.ObserverInfo(
        id: BigInt.from(o.id),
        kind: o.anchor == null ? 'operation' : 'fragment',
        name: o.name,
        anchor: o.anchor,
        variablesJson: o.variables == null ? null : jsonEncode(o.variables),
        opType: o.anchor == null
            ? _cache.requestFor(o.name, o.variables).opType.name.toLowerCase()
            : null,
        watchedKeys: _cache.dependencies(o.name, o.variables, o.anchor),
      ),
  ];
  Future<List<rs_runtime.ObserverInfo>> getKeyObservers(String key) async =>
      (await getAllObservers())
          .where((info) => info.watchedKeys.contains(key))
          .toList();
  Future<Map<String, int>> getObserverCounts() async {
    final counts = <String, int>{};
    for (final observer in await getAllObservers()) {
      for (final key in observer.watchedKeys) {
        counts.update(key, (n) => n + 1, ifAbsent: () => 1);
      }
    }
    return counts;
  }

  Future<void> _invalidate() {
    _generation++;
    _connections.clear();
    final pending = [
      for (final observer in _observers.values.toList()) observer.cancel(),
      for (final cancel in _mutations.toList()) cancel(),
    ];
    _journal.clear();
    _cache.dispose();
    return Future.wait(pending);
  }

  void _register(void Function() register) {
    _live();
    final previous = _cache.stats()['generation'];
    try {
      register();
    } finally {
      if (_cache.stats()['generation'] != previous) {
        _invalidate().ignore();
        _cache = _open();
      }
    }
  }

  void registerOperation({required String document}) => _register(
    () => rs_runtime.registerOperation(handle: _handle, document: document),
  );

  void registerFragment({required String document}) => _register(
    () => rs_runtime.registerFragment(handle: _handle, document: document),
  );

  void reloadSchema({required String schemaSdl}) {
    _live();
    rs_runtime.reloadSchema(handle: _handle, schemaSdl: schemaSdl);
    _invalidate().ignore();
    _cache = _open();
  }

  /// Stops accepting work immediately. On worker clients a positive
  /// [mutationDrainTimeout] gives already submitted mutations up to this long
  /// to reply before shutdown. The first dispose call sets the deadline.
  /// Other clients ignore the timeout. Shutdown never replays mutations.
  Future<void> dispose({Duration mutationDrainTimeout = Duration.zero}) async {
    if (_disposed) return;
    _disposed = true;
    _gc.cancel();
    try {
      await _invalidate();
    } finally {
      _handle.dispose();
    }
  }
}
