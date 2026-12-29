part of 'runtime_client.dart';

/// A client was disposed before an operation could complete. For mutations
/// this does not establish whether the server committed the write.
class ShalomClientDisposedError extends StateError {
  ShalomClientDisposedError({this.drainTimedOut = false})
    : super(
        drainTimedOut ? 'Mutation drain timed out' : 'Client has been disposed',
      );

  /// True for a mutation still outstanding at the requested drain deadline.
  final bool drainTimedOut;
}

/// A worker failed to start or exited without acknowledging shutdown.
class ShalomWorkerExitedError extends StateError {
  ShalomWorkerExitedError({required String? reason})
    : super(reason ?? 'Shalom worker isolate exited');
}

// Only direct .first consumers need an error on disposal. Sending an error to
// every listener would turn normal subscription teardown into a zone error.
class _WorkerStream<T> extends StreamView<T> {
  _WorkerStream({required Stream<T> stream, required this._disposed})
    : super(stream);
  final bool Function() _disposed;

  @override
  Future<T> get first => firstWhere(
    (_) => true,
    orElse: () {
      if (_disposed()) throw ShalomClientDisposedError();
      throw StateError('No element');
    },
  );
}

typedef _Open = Stream<GraphQLResponse<Object?>> Function(
  ShalomRuntimeClient client,
);
typedef _Run = Future<Object?> Function(ShalomRuntimeClient client);
typedef _LinkResponse = GraphQLResponse<GraphQLLinkPayload>;

// ---- UI -> worker ----

class _Boot {
  const _Boot({
    required this.schemaSdl,
    required this.config,
    required this.nativeLibPath,
  });
  final String schemaSdl;
  final rs_runtime.RuntimeConfigInput? config;
  final String? nativeLibPath;
}

/// Build a stream now, to be listened to by a later [_Watch].
class _Prepare {
  const _Prepare({required this.id, required this.open});
  final int id;
  final _Open open;
}

class _Watch {
  const _Watch({required this.id, this.open});
  final int id;

  /// Absent for a prepared stream.
  final _Open? open;
}

class _Unwatch {
  const _Unwatch({required this.id});
  final int id;
}

class _Call {
  const _Call({required this.id, required this.run});
  final int id;
  final _Run run;
}

class _LinkEvent {
  const _LinkEvent({required this.id, required this.response});
  final int id;
  final _LinkResponse response;
}

class _LinkFailed {
  const _LinkFailed({required this.id, required this.error});
  final int id;
  final Object error;
}

class _LinkDone {
  const _LinkDone({required this.id});
  final int id;
}

class _Shutdown {
  const _Shutdown();
}

// ---- worker -> UI ----

class _Value {
  const _Value({required this.id, required this.response});
  final int id;
  final GraphQLResponse<Object?> response;
}

class _WatchError {
  const _WatchError({
    required this.id,
    required this.error,
    required this.stack,
  });
  final int id;
  final Object error;
  final String stack;
}

class _WatchDone {
  const _WatchDone({required this.id});
  final int id;
}

class _Reply {
  const _Reply({required this.id, required this.value, this.error, this.stack});
  final int id;
  final Object? value;
  final Object? error;
  final String? stack;
}

class _LinkRequest {
  const _LinkRequest({
    required this.id,
    required this.request,
    required this.headers,
  });
  final int id;
  final Request request;
  final HeadersType? headers;
}

class _LinkCancel {
  const _LinkCancel({required this.id});
  final int id;
}

class _Stopped {
  const _Stopped();
}

/// The UI side of the worker isolate.
class _WorkerHost {
  _WorkerHost(_Boot boot, this._link) {
    unawaited(
      startWorker(
            _runWorker,
            onMessage: _receive,
            onError: Zone.current.handleUncaughtError,
            onExit: _exited,
          )
          .then<void>((worker) {
            if (_stopped.isCompleted) {
              worker.$2();
              return;
            }
            _closeChannel = worker.$2;
            final send = _send = worker.$1;
            send(boot);
            _queued.forEach(_deliver);
            _queued.clear();
          })
          .catchError((Object e) => _exited('$e')),
    );
  }

  final GraphQLLink _link;
  void Function()? _closeChannel;
  final _watches = <int, StreamController<Object?>>{};
  final _calls = <int, Completer<Object?>>{};
  final _links = <int, StreamSubscription<_LinkResponse>>{};
  final _stopped = Completer<void>();
  final _mutations = <int>{};
  Completer<void>? _drained;
  Future<void>? _closing;
  bool _shuttingDown = false;
  int _next = 1;
  bool get _closed => _closing != null;
  ShalomWorkerExitedError? _failure;
  late final _abandoned = Finalizer<int>((id) => _post(_Unwatch(id: id)));

  ChannelSend? _send;
  final _queued = <Object>[];

  /// Whether messages are copied to the worker as soon as they are posted.
  bool get ready => _send != null;

  /// Messages keep their order, including those posted before the worker is up.
  void _post(Object message) {
    if (_stopped.isCompleted) return;
    if (ready) {
      _deliver(message);
    } else {
      _queued.add(message);
    }
  }

  void _deliver(Object message) {
    try {
      _send!(message);
    } catch (error, stack) {
      _unsendable(message, error, stack);
    }
  }

  void _unsendable(Object message, Object error, StackTrace stack) {
    switch (message) {
      case _Watch(:final id) || _Prepare(:final id):
        final controller = _watches.remove(id);
        controller?.addError(error, stack);
        unawaited(controller?.close());
      case _Call(:final id):
        _takeCall(id)?.completeError(error, stack);
      case _LinkEvent(:final id, :final response):
        // A link's own error object may not be sendable; its text always is.
        if (response case LinkExceptionResponse(:final errors)) {
          _post(
            _LinkEvent(
              id: id,
              response: LinkExceptionResponse([
                for (final cause in errors) Exception('$cause'),
              ]),
            ),
          );
        } else {
          _post(_LinkFailed(id: id, error: Exception('$error')));
        }
      case _LinkFailed(:final id, error: final cause):
        _post(_LinkFailed(id: id, error: Exception('$cause')));
      default:
        Zone.current.handleUncaughtError(error, stack);
    }
  }

  /// [eagerly] builds the stream in the worker at call time rather than on
  /// listen, for calls that depend on what is being observed at that moment.
  Stream<GraphQLResponse<T>> watch<T>(
    Stream<GraphQLResponse<T>> Function(ShalomRuntimeClient) open, {
    bool eagerly = false,
  }) {
    final id = _next++;
    if (eagerly && !_closed) _post(_Prepare(id: id, open: open));
    final controller = StreamController<GraphQLResponse<T>>();
    if (eagerly) _abandoned.attach(controller, id, detach: controller);
    controller.onListen = () {
      _abandoned.detach(controller);
      if (_closed || _failure != null) {
        controller.addError(_failure ?? ShalomClientDisposedError());
        unawaited(controller.close());
        return;
      }
      _watches[id] = controller;
      _post(_Watch(id: id, open: eagerly ? null : open));
    };
    controller.onCancel = () {
      if (_watches.remove(id) != null) _post(_Unwatch(id: id));
    };
    return _WorkerStream(stream: controller.stream, disposed: () => _closed);
  }

  Completer<Object?>? _takeCall(int id) {
    if (_mutations.remove(id) && _mutations.isEmpty) _drained?.complete();
    return _calls.remove(id);
  }

  Future<R> call<R>(
    Future<R> Function(ShalomRuntimeClient) run, {
    bool mutation = false,
  }) async {
    if (_failure case final failure?) throw failure;
    if (_closed) throw ShalomClientDisposedError();
    final id = _next++;
    if (mutation) _mutations.add(id);
    final completer = _calls[id] = Completer<Object?>();
    _post(_Call(id: id, run: run));
    return await completer.future as R;
  }

  void _receive(Object? message) {
    switch (message) {
      case _Value(:final id, :final response):
        _watches[id]?.add(response);
      case _WatchError(:final id, :final error, :final stack):
        _watches[id]?.addError(error, StackTrace.fromString(stack));
      case _WatchDone(:final id):
        unawaited(_watches.remove(id)?.close());
      case _Reply(:final id, :final value, :final error, :final stack):
        final completer = _takeCall(id);
        if (error == null) {
          completer?.complete(value);
        } else {
          completer?.completeError(
            error,
            stack == null ? null : StackTrace.fromString(stack),
          );
        }
      case _LinkRequest(:final id, :final request, :final headers):
        // A queued mutation can reach the link after its deadline. Never
        // start transport work once the drain has ended.
        if (_shuttingDown || _stopped.isCompleted) return;
        try {
          _links[id] = _link
              .request(request: request, headers: headers)
              .listen(
                (response) =>
                    _post(_LinkEvent(id: id, response: _sendable(response))),
                onError: (Object e) => _post(_LinkFailed(id: id, error: e)),
                onDone: () {
                  _links.remove(id);
                  _post(_LinkDone(id: id));
                },
              );
        } catch (e) {
          _post(_LinkFailed(id: id, error: e));
          _post(_LinkDone(id: id));
        }
      case _LinkCancel(:final id):
        _cancelLink(id);
      case _Stopped():
        if (!_stopped.isCompleted) _stopped.complete();
    }
  }

  /// Buffered responses hold a Rust handle owned by this isolate.
  static _LinkResponse _sendable(_LinkResponse response) {
    if (response
        case GraphQLData(
          data: final ParsedGraphQLLinkPayload payload,
          :final errors,
          :final extensions,
        )
        when payload.bufferedResponse != null) {
      return GraphQLData(
        data: ParsedGraphQLLinkPayload(response: payload.response),
        errors: errors,
        extensions: extensions,
      );
    }
    return response;
  }

  void _exited(String? error) {
    if (_stopped.isCompleted) return;
    _stopped.complete();
    _failure = ShalomWorkerExitedError(reason: error);
    _finish(_failure!);
  }

  void _finish(StateError failure) {
    _closeChannel?.call();
    _closeChannel = null;
    _queued.clear();
    for (final completer in _calls.values) {
      completer.completeError(failure);
    }
    _calls.clear();
    _mutations.clear();
    if (_drained case final drain? when !drain.isCompleted) drain.complete();
    for (final controller in _watches.values.toList()) {
      if (_failure != null) controller.addError(failure);
      unawaited(controller.close());
    }
    _watches.clear();
    // Transport cleanup can fail or never settle. It must not hold the host
    // open or cause an uncaught error after the operation has ended.
    for (final id in _links.keys.toList()) {
      _cancelLink(id);
    }
  }

  void _cancelLink(int id) {
    final link = _links.remove(id);
    if (link != null) Future<void>.sync(link.cancel).ignore();
  }

  Future<void> close(Duration timeout) => _closing ??= _shutdown(timeout);

  Future<void> _shutdown(Duration timeout) async {
    if (_mutations.isNotEmpty && timeout > Duration.zero) {
      _drained = Completer<void>();
      await _drained!.future.timeout(
        timeout,
        onTimeout: () {
          for (final id in _mutations.toList()) {
            _takeCall(id)
                ?.completeError(ShalomClientDisposedError(drainTimedOut: true));
          }
        },
      );
    }
    _shuttingDown = true;
    _post(const _Shutdown());
    // Keep replies already in flight, but bound teardown even if a decoder
    // blocks the worker. A late startup must also release its ports.
    await _stopped.future.timeout(
      const Duration(seconds: 2),
      onTimeout: () {
        _stopped.complete();
      },
    );
    if (_failure == null) _finish(ShalomClientDisposedError());
  }
}

/// Stands in for the UI isolate's link inside the worker.
class _ForwardingLink extends GraphQLLink {
  _ForwardingLink(this._send);
  final ChannelSend _send;
  final open = <int, StreamController<_LinkResponse>>{};
  int _next = 1;

  @override
  Stream<_LinkResponse> request({
    required Request request,
    HeadersType? headers,
  }) {
    final id = _next++;
    late final StreamController<_LinkResponse> controller;
    controller = StreamController<_LinkResponse>(
      onListen: () {
        open[id] = controller;
        _send(_LinkRequest(id: id, request: request, headers: headers));
      },
      onCancel: () {
        if (open.remove(id) != null) _send(_LinkCancel(id: id));
      },
    );
    return controller.stream;
  }
}

Future<void> _runWorker(ChannelSend send, Stream<Object?> inbox) async {
  final messages = StreamIterator(inbox);
  await messages.moveNext();
  final boot = messages.current as _Boot;
  await ShalomRuntimeClient.initFlutterRustBridge(
    nativeLibPath: boot.nativeLibPath,
  );
  final link = _ForwardingLink(send);
  final client = ShalomRuntimeClient.create(
    schemaSdl: boot.schemaSdl,
    config: boot.config,
    link: link,
  );

  // Errors keep their type when the object can cross isolates.
  void sendWatchError(int id, Object error, StackTrace stack) {
    try {
      send(_WatchError(id: id, error: error, stack: '$stack'));
    } catch (_) {
      send(_WatchError(id: id, error: StateError('$error'), stack: '$stack'));
    }
  }

  final watches = <int, StreamSubscription<GraphQLResponse<Object?>>>{};
  final prepared = <int, Stream<GraphQLResponse<Object?>>>{};
  while (await messages.moveNext()) {
    final message = messages.current;
    if (message is _Shutdown) break;
    switch (message) {
      case _Prepare(:final id, :final open):
        try {
          prepared[id] = open(client);
        } catch (e, st) {
          prepared[id] = Stream.error(e, st);
        }
      case _Watch(:final id, :final open):
        try {
          final stream =
              open?.call(client) ??
              prepared.remove(id) ??
              (throw StateError('The decoder could not be sent to the worker'));
          watches[id] = stream.listen(
            (response) {
              try {
                send(_Value(id: id, response: response));
              } catch (e, st) {
                sendWatchError(id, StateError('$e'), st);
              }
            },
            onError: (Object e, StackTrace st) => sendWatchError(id, e, st),
            onDone: () {
              watches.remove(id);
              send(_WatchDone(id: id));
            },
          );
        } catch (e, st) {
          sendWatchError(id, e, st);
          send(_WatchDone(id: id));
        }
      case _Unwatch(:final id):
        prepared.remove(id);
        unawaited(watches.remove(id)?.cancel());
      case _Call(:final id, :final run):
        unawaited(
          Future.sync(() => run(client)).then(
            (value) {
              try {
                send(_Reply(id: id, value: value));
              } catch (e, st) {
                send(
                  _Reply(
                    id: id,
                    value: null,
                    error: StateError('$e'),
                    stack: '$st',
                  ),
                );
              }
            },
            onError: (Object e, StackTrace st) {
              try {
                send(_Reply(id: id, value: null, error: e, stack: '$st'));
              } catch (_) {
                send(
                  _Reply(
                    id: id,
                    value: null,
                    error: StateError('$e'),
                    stack: '$st',
                  ),
                );
              }
            },
          ),
        );
      case _LinkEvent(:final id, :final response):
        link.open[id]?.add(response);
      case _LinkFailed(:final id, :final error):
        link.open[id]?.addError(error);
      case _LinkDone(:final id):
        unawaited(link.open.remove(id)?.close());
    }
  }
  for (final subscription in watches.values.toList()) {
    await subscription.cancel();
  }
  await client.dispose();
  RustLib.dispose();
  send(const _Stopped());
}

/// What a typed write reads from its model, taken on the caller's isolate.
class _FragmentSnapshot implements FragmentInterface {
  _FragmentSnapshot({
    required this.name,
    required this.type,
    required this.id,
    required this.json,
  });
  final String name;
  final String type;
  final String id;
  final JsonObject json;

  @override
  String fragment$Name() => name;
  @override
  String entity$Type() => type;
  @override
  String entity$Id() => id;
  @override
  JsonObject toJson() => json;
  @override
  ShalomJsonValue toShalomValue() => shalomJsonValue(json);
}

class _MutationSnapshot implements MutationInterface {
  _MutationSnapshot({required this.name, required this.json});
  final String name;
  final JsonObject json;

  @override
  String operation$Name() => name;
  @override
  JsonObject toJson() => json;
  @override
  ShalomJsonValue toShalomValue() => shalomJsonValue(json);
}

// Top-level builders keep each closure's captured state to its arguments, so it
// can be sent to the worker.

Stream<GraphQLResponse<T>> Function(ShalomRuntimeClient)
_openRequest<T extends StreamCompat>(
  String name,
  ShalomJsonValue? variables,
  T Function(ShalomJsonValue) decoder,
  T Function(JsonObject)? jsonDecoder,
  JsonObject? jsonVariables,
  rs_runtime.ExecutionPolicyInput executionPolicy,
  RetryDelay retryDelay,
  Duration? autoRefetch,
) =>
    (client) => client.request<T>(
      name: name,
      variables: variables,
      decoder: decoder,
      jsonDecoder: jsonDecoder,
      jsonVariables: jsonVariables,
      executionPolicy: executionPolicy,
      retryDelay: retryDelay,
      autoRefetch: autoRefetch,
    );

Stream<GraphQLResponse<T>> Function(ShalomRuntimeClient) _openUncached<T>(
  String name,
  T Function(JsonObject) decoder,
  JsonObject? variables,
) =>
    (client) => client.requestUncached<T>(
      name: name,
      decoder: decoder,
      variables: variables,
    );

Stream<GraphQLResponse<T>> Function(ShalomRuntimeClient)
_openFragment<T extends StreamCompat>(
  String observableId,
  String anchor,
  T Function(ShalomJsonValue) decoder,
  T Function(JsonObject)? jsonDecoder,
) =>
    (client) => client.subscribeToFragment<T>(
      ref: rs_runtime.ObservedRefInput(
        observableId: observableId,
        anchor: anchor,
      ),
      decoder: decoder,
      jsonDecoder: jsonDecoder,
    );

Stream<GraphQLResponse<T>> Function(ShalomRuntimeClient)
_openRebind<T extends StreamCompat>(
  BigInt subscriptionId,
  String observableId,
  String anchor,
  T Function(ShalomJsonValue) decoder,
) =>
    (client) => client.rebindFragmentSubscription<T>(
      subscriptionId: subscriptionId,
      newRef: rs_runtime.ObservedRefInput(
        observableId: observableId,
        anchor: anchor,
      ),
      decoder: decoder,
    );

_Run _register(String document, {required bool fragment}) => (client) async {
  if (fragment) {
    client.registerFragment(document: document);
  } else {
    client.registerOperation(document: document);
  }
  return null;
};

_Run _reload(String schemaSdl) => (client) async {
  client.reloadSchema(schemaSdl: schemaSdl);
  return null;
};

Future<GraphQLResponse<T>> Function(ShalomRuntimeClient)
_mutation<T extends MutationInterface>(
  String name,
  ShalomJsonValue? variables,
  T Function(ShalomJsonValue) decoder,
  T Function(JsonObject)? jsonDecoder,
  JsonObject? jsonVariables,
  RetryDelay retryDelay,
) =>
    (client) => client.mutate<T>(
      name: name,
      variables: variables,
      decoder: decoder,
      jsonDecoder: jsonDecoder,
      jsonVariables: jsonVariables,
      retryDelay: retryDelay,
    );

Future<T?> Function(ShalomRuntimeClient) _readOperation<T>(
  String name,
  T Function(ShalomJsonValue) decoder,
  T Function(JsonObject)? jsonDecoder,
  ShalomJsonValue? variables,
) =>
    (client) => client.readOperation<T>(
      name: name,
      decoder: decoder,
      jsonDecoder: jsonDecoder,
      variables: variables,
    );

Future<T?> Function(ShalomRuntimeClient) _readFragment<T>(
  String fragmentName,
  String entityKey,
  T Function(ShalomJsonValue) decoder,
  T Function(JsonObject)? jsonDecoder,
) =>
    (client) => client.readFragment<T>(
      fragmentName: fragmentName,
      entityKey: entityKey,
      decoder: decoder,
      jsonDecoder: jsonDecoder,
    );

_Run _readJson(String name, JsonObject? variables) =>
    (client) => client.readJsonOperation(name: name, variables: variables);

_Run _writeJson(String name, JsonObject data, JsonObject? variables) =>
    (client) =>
        client.writeJsonOperation(name: name, data: data, variables: variables);

_Run _writeFragment(FragmentInterface data) =>
    (client) => client.writeFragment(data: data);

Future<bool> Function(ShalomRuntimeClient) _upsert(
  ShalomListRef<Object?>? target,
  String? name,
  List<String>? path,
  String? parentId,
  JsonObject item,
  JsonObject? variables,
) =>
    (client) => client.upsertJsonListItemAsync(
      target: target,
      name: name,
      path: path,
      parentId: parentId,
      item: item,
      variables: variables,
    );

Future<GraphQLResponse<bool>> Function(ShalomRuntimeClient) _nextPage(
  String name,
  ShalomJsonValue? variables,
  JsonObject? jsonVariables,
) =>
    (client) => client.fetchNextPage(
      name: name,
      variables: variables,
      jsonVariables: jsonVariables,
    );

Future<bool> Function(ShalomRuntimeClient) _insertEdge(
  String name,
  JsonObject? variables,
  JsonObject edge,
  bool atEnd,
) =>
    (client) => client.insertJsonConnectionEdgeAsync(
      name: name,
      variables: variables,
      edge: edge,
      atEnd: atEnd,
    );

Future<bool> Function(ShalomRuntimeClient) _removeNode(
  String name,
  JsonObject? variables,
  String id,
) =>
    (client) => client.removeConnectionNodeAsync(
      name: name,
      variables: variables,
      id: id,
    );

Future<BigInt> Function(ShalomRuntimeClient) _optimistic(
  String name,
  MutationInterface data,
) =>
    (client) => client.writeOptimistic(name: name, data: data);

_Run _rollback(BigInt writeId) =>
    (client) => client.rollbackOptimistic(writeId);

_Run _release(BigInt writeId) => (client) async {
  client.releaseOptimistic(writeId);
  return null;
};

Future<bool> Function(ShalomRuntimeClient) _deleteEntity(String id) =>
    (client) => client.delete(id);

Future<bool> Function(ShalomRuntimeClient) _evict(
  String name,
  ShalomJsonValue? variables,
) =>
    (client) => client.evictOperation(name: name, variables: variables);

Future<Map<String, int>> Function(ShalomRuntimeClient) _cacheStats() =>
    (client) => client.getOpaqueCacheStats();

Future<List<String>> Function(ShalomRuntimeClient) _cacheKeys() =>
    (client) => client.getCacheKeys();

Future<String?> Function(ShalomRuntimeClient) _cacheEntry(String key) =>
    (client) => client.getCacheEntry(key);

Future<Map<String, int>> Function(ShalomRuntimeClient) _observerCounts() =>
    (client) => client.getObserverCounts();

Future<List<rs_runtime.ObserverInfo>> Function(ShalomRuntimeClient)
_observerList(String? key) =>
    (client) =>
        key == null ? client.getAllObservers() : client.getKeyObservers(key);

/// The cache is pinned to the isolate that owns its values, so the whole client
/// lives in the worker and only the link stays here. Every public member of
/// [ShalomRuntimeClient] that touches the cache must be overridden.
class _WorkerClient extends ShalomRuntimeClient {
  _WorkerClient(super.link, _Boot boot)
    : _host = _WorkerHost(boot, link),
      super._remote();

  final _WorkerHost _host;

  // Arguments belong to the caller again once a call returns. Posting copies
  // them, so a call only needs a copy while the worker is still starting; a
  // stream posts on listen, so it always needs one.

  JsonObject _owned(JsonObject data) => _host.ready ? data : _snapshot(data);

  JsonObject? _ownedOrNull(JsonObject? data) =>
      data == null ? null : _owned(data);

  ShalomJsonValue? _ownedValue(ShalomJsonValue? value) =>
      _host.ready ? value : _snapshotValue(value);

  static ShalomJsonValue? _snapshotValue(ShalomJsonValue? value) =>
      value == null ? null : shalomJsonValue(value.toJsonValue());

  static JsonObject _snapshot(JsonObject data) {
    try {
      return immutableCacheData(data);
    } on FormatException {
      // Too deep to freeze; the cache in the worker applies its own limits.
      return _detach(data) as JsonObject;
    }
  }

  static Object? _detach(Object? value) => switch (value) {
    JsonObject() => <String, dynamic>{
      for (final entry in value.entries) entry.key: _detach(entry.value),
    },
    List<Object?>() => value.map(_detach).toList(),
    _ => value,
  };

  @override
  Map<String, int> get opaqueCacheStats => throw UnsupportedError(
    'A worker client cannot answer synchronously; use getOpaqueCacheStats',
  );

  @override
  Future<Map<String, int>> getOpaqueCacheStats() => _host.call(_cacheStats());

  @override
  void registerOperation({required String document}) =>
      _send(_register(document, fragment: false));

  @override
  void registerFragment({required String document}) =>
      _send(_register(document, fragment: true));

  @override
  void reloadSchema({required String schemaSdl}) => _send(_reload(schemaSdl));

  /// Report registration errors, without duplicating a worker exit as an
  /// uncaught error for every outstanding registration.
  void _send(_Run run) {
    _live();
    if (_host._failure case final failure?) throw failure;
    unawaited(
      _host
          .call(run)
          .then<void>(
            (_) {},
            onError: (Object error, StackTrace stack) {
              if (!_disposed && error is! ShalomWorkerExitedError) {
                Zone.current.handleUncaughtError(error, stack);
              }
            },
          ),
    );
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
  }) => _host.watch(
    _openRequest<T>(
      name,
      _snapshotValue(variables),
      decoder,
      jsonDecoder,
      jsonVariables == null ? null : _snapshot(jsonVariables),
      executionPolicy,
      retryDelay,
      autoRefetch,
    ),
  );

  @override
  Stream<GraphQLResponse<T>> requestUncached<T>({
    required String name,
    required T Function(JsonObject) decoder,
    JsonObject? variables,
  }) => _host.watch(
    _openUncached<T>(
      name,
      decoder,
      variables == null ? null : _snapshot(variables),
    ),
  );

  @override
  Stream<GraphQLResponse<T>> subscribeToFragment<T extends StreamCompat>({
    required rs_runtime.ObservedRefInput ref,
    required T Function(ShalomJsonValue) decoder,
    T Function(JsonObject)? jsonDecoder,
  }) => _host.watch(
    _openFragment<T>(ref.observableId, ref.anchor, decoder, jsonDecoder),
  );

  @override
  Stream<GraphQLResponse<T>>
  rebindFragmentSubscription<T extends StreamCompat>({
    required BigInt subscriptionId,
    required rs_runtime.ObservedRefInput newRef,
    required T Function(ShalomJsonValue) decoder,
  }) => _host.watch(
    _openRebind<T>(subscriptionId, newRef.observableId, newRef.anchor, decoder),
    eagerly: true,
  );

  @override
  Future<GraphQLResponse<T>> mutate<T extends MutationInterface>({
    required String name,
    ShalomJsonValue? variables,
    required T Function(ShalomJsonValue) decoder,
    T Function(JsonObject)? jsonDecoder,
    JsonObject? jsonVariables,
    RetryDelay retryDelay = const RetryDelay.disabled(),
  }) => _host.call(
    _mutation<T>(
      name,
      _ownedValue(variables),
      decoder,
      jsonDecoder,
      _ownedOrNull(jsonVariables),
      retryDelay,
    ),
    mutation: true,
  );

  @override
  Future<T?> readOperation<T>({
    required String name,
    required T Function(ShalomJsonValue) decoder,
    T Function(JsonObject)? jsonDecoder,
    ShalomJsonValue? variables,
  }) => _host.call(
    _readOperation<T>(name, decoder, jsonDecoder, _ownedValue(variables)),
  );

  @override
  Future<T?> readFragment<T>({
    required String fragmentName,
    required String entityKey,
    required T Function(ShalomJsonValue) decoder,
    T Function(JsonObject)? jsonDecoder,
  }) => _host.call(
    _readFragment<T>(fragmentName, entityKey, decoder, jsonDecoder),
  );

  @override
  Future<JsonObject?> readJsonOperation({
    required String name,
    JsonObject? variables,
  }) async =>
      await _host.call(_readJson(name, _ownedOrNull(variables))) as JsonObject?;

  @override
  Future<void> writeJsonOperation({
    required String name,
    required JsonObject data,
    JsonObject? variables,
  }) => _host.call(_writeJson(name, _owned(data), _ownedOrNull(variables)));

  @override
  Future<void> writeOperation<T extends OperationInterface>({
    required T data,
    ShalomJsonValue? variables,
  }) => writeJsonOperation(
    name: data.operation$Name(),
    data: data.toJson(),
    variables: variables?.toJsonValue() as JsonObject?,
  );

  @override
  Future<void> writeFragment<T extends FragmentInterface>({required T data}) =>
      _host.call(
        _writeFragment(
          _FragmentSnapshot(
            name: data.fragment$Name(),
            type: data.entity$Type(),
            id: data.entity$Id(),
            json: _owned(data.toJson()),
          ),
        ),
      );

  @override
  bool upsertJsonListItem({
    ShalomListRef<Object?>? target,
    String? name,
    List<String>? path,
    String? parentId,
    required JsonObject item,
    JsonObject? variables,
  }) => throw UnsupportedError(
    'A worker client cannot answer synchronously; use upsertJsonListItemAsync',
  );

  @override
  Future<bool> upsertJsonListItemAsync({
    ShalomListRef<Object?>? target,
    String? name,
    List<String>? path,
    String? parentId,
    required JsonObject item,
    JsonObject? variables,
  }) => _host.call(
    _upsert(
      _address(target),
      name,
      path == null ? null : List.of(path),
      parentId,
      _owned(item),
      _ownedOrNull(variables),
    ),
  );

  @override
  Future<GraphQLResponse<bool>> fetchNextPage({
    required String name,
    ShalomJsonValue? variables,
    JsonObject? jsonVariables,
  }) => _host.call(
    _nextPage(name, _ownedValue(variables), _ownedOrNull(jsonVariables)),
  );

  @override
  bool insertJsonConnectionEdge({
    required String name,
    JsonObject? variables,
    required JsonObject edge,
    bool atEnd = false,
  }) => throw UnsupportedError(
    'A worker client cannot answer synchronously; '
    'use insertJsonConnectionEdgeAsync',
  );

  @override
  Future<bool> insertJsonConnectionEdgeAsync({
    required String name,
    JsonObject? variables,
    required JsonObject edge,
    bool atEnd = false,
  }) => _host.call(
    _insertEdge(name, _ownedOrNull(variables), _owned(edge), atEnd),
  );

  @override
  bool removeConnectionNode({
    required String name,
    JsonObject? variables,
    required String id,
  }) => throw UnsupportedError(
    'A worker client cannot answer synchronously; '
    'use removeConnectionNodeAsync',
  );

  @override
  Future<bool> removeConnectionNodeAsync({
    required String name,
    JsonObject? variables,
    required String id,
  }) => _host.call(_removeNode(name, _ownedOrNull(variables), id));

  /// A target is the list itself; only its address needs to cross isolates.
  ShalomListRef<Object?>? _address(ShalomListRef<Object?>? target) =>
      target == null
      ? null
      : ShalomListRef<Object?>(
          items: const [],
          operation: OperationRef(
            operationName: target.operation.operationName,
            variables: _ownedValue(target.operation.variables),
          ),
          path: target.path,
          parentId: target.parentId,
        );

  @override
  Future<BigInt> writeOptimistic({
    required String name,
    required MutationInterface data,
  }) => _host.call(
    _optimistic(
      name,
      _MutationSnapshot(
        name: data.operation$Name(),
        json: _owned(data.toJson()),
      ),
    ),
  );

  @override
  Future<void> rollbackOptimistic(BigInt writeId) =>
      _host.call(_rollback(writeId));

  @override
  void releaseOptimistic(BigInt writeId) {
    if (_disposed) return;
    _send(_release(writeId));
  }

  @override
  Future<bool> delete(String id) => _host.call(_deleteEntity(id));

  @override
  Future<bool> evictOperation({
    required String name,
    ShalomJsonValue? variables,
  }) => _host.call(_evict(name, _ownedValue(variables)));

  @override
  Future<List<String>> getCacheKeys() => _host.call(_cacheKeys());

  @override
  Future<String?> getCacheEntry(String key) => _host.call(_cacheEntry(key));

  @override
  Future<Map<String, int>> getObserverCounts() => _host.call(_observerCounts());

  @override
  Future<List<rs_runtime.ObserverInfo>> getKeyObservers(String key) =>
      _host.call(_observerList(key));

  @override
  Future<List<rs_runtime.ObserverInfo>> getAllObservers() =>
      _host.call(_observerList(null));

  @override
  Future<void> dispose({Duration mutationDrainTimeout = Duration.zero}) {
    _disposed = true;
    return _host.close(mutationDrainTimeout);
  }
}
