import 'dart:async';
import 'dart:convert';

import 'package:shalom/shalom.dart';

import 'native_json.dart' if (dart.library.js_interop) 'native_json_web.dart';
import 'native_library.dart'
    if (dart.library.js_interop) 'native_library_web.dart';
import 'rust/api/runtime.dart' as rs_runtime;
import 'retained_cache_api.dart';

export 'rust/api/runtime.dart'
    show
        ExecutionPolicyInput,
        ObservedRefInput,
        RuntimeConfigInput,
        ObserverInfo;

part 'retained_client.dart';

// Note: `RetryDelayInput` (the raw FRB type) is intentionally not exported —
// callers use the ergonomic [RetryDelay] wrapper instead.

// ---------------------------------------------------------------------------
// ObservedRefInput helpers (exported so codegen templates can use them via
// `shalom_core.observedRefInputFromJson(...)`)
// ---------------------------------------------------------------------------

/// Deserialise an [ObservedRefInput] from a JSON map produced by the Rust cache.
///
/// The cache serialises refs under `__shalom_observed_ref`, a reserved key that
/// GraphQL user fields cannot use.
rs_runtime.ObservedRefInput observedRefInputFromJson(JsonObject json) {
  final refJson = (json['__shalom_observed_ref'] as JsonObject?) ?? json;
  return rs_runtime.ObservedRefInput(
    observableId: refJson['observable_id'] as String,
    anchor: refJson['anchor'] as String,
  );
}

rs_runtime.ObservedRefInput observedRefInputFromShalomValue(
  ShalomJsonValue value,
) {
  final refValue = value.field('__shalom_observed_ref') ?? value;
  return rs_runtime.ObservedRefInput(
    observableId: refValue.field('observable_id')!.stringValue,
    anchor: refValue.field('anchor')!.stringValue,
  );
}

// ---------------------------------------------------------------------------
// RuntimeConfigInput helpers
// ---------------------------------------------------------------------------

/// Builds a [RuntimeConfigInput] from [Duration]s instead of raw millisecond
/// [BigInt]s.
///
/// - [gcInterval] controls how often the runtime sweeps the
///   normalized cache for unreferenced entries (must be positive; defaults
///   to 2 seconds).
/// - [retentionGrace] keeps a cache entry alive for a bit after its last
///   subscriber unsubscribes (e.g. during a widget rebuild or screen
///   transition) instead of evicting it on the very next GC sweep. Defaults
///   to `Duration.zero` (no grace period).
/// - [defaultRetryDelay] is the default delay before an operation (query,
///   mutation, or subscription) that failed with a transport error is
///   retried. Individual [ShalomRuntimeClient.request] calls can override
///   this via their `retryDelay` param. Defaults to no auto-retry.
rs_runtime.RuntimeConfigInput runtimeConfig({
  Duration? gcInterval,
  Duration? retentionGrace,
  Duration? defaultRetryDelay,
}) {
  return rs_runtime.RuntimeConfigInput(
    gcIntervalMs: gcInterval != null
        ? BigInt.from(gcInterval.inMilliseconds)
        : null,
    retentionGraceMs: retentionGrace != null
        ? BigInt.from(retentionGrace.inMilliseconds)
        : null,
    defaultRetryDelayMs: defaultRetryDelay != null
        ? BigInt.from(defaultRetryDelay.inMilliseconds)
        : null,
  );
}

/// Per-call override for [ShalomRuntimeClient.request]'s retry-on-transport-error
/// behavior. Defaults to [RetryDelay.inherit], which uses the runtime's
/// globally configured default (see [runtimeConfig]'s `defaultRetryDelay`).
sealed class RetryDelay {
  const RetryDelay();

  /// Use the runtime's globally configured default (which may itself be off).
  const factory RetryDelay.inherit() = _RetryDelayInherit;

  /// Disable auto-retry for this operation, regardless of the global default.
  const factory RetryDelay.disabled() = _RetryDelayDisabled;

  /// Retry after [duration], overriding the global default.
  const factory RetryDelay.after(Duration duration) = _RetryDelayAfter;

  rs_runtime.RetryDelayInput _toInput() => switch (this) {
    _RetryDelayInherit() => const rs_runtime.RetryDelayInput.inherit(),
    _RetryDelayDisabled() => const rs_runtime.RetryDelayInput.disabled(),
    _RetryDelayAfter(:final duration) => rs_runtime.RetryDelayInput.millis(
      BigInt.from(duration.inMilliseconds),
    ),
  };
}

class _RetryDelayInherit extends RetryDelay {
  const _RetryDelayInherit();
}

class _RetryDelayDisabled extends RetryDelay {
  const _RetryDelayDisabled();
}

class _RetryDelayAfter extends RetryDelay {
  final Duration duration;
  const _RetryDelayAfter(this.duration);
}

// ---------------------------------------------------------------------------
// ShalomRuntimeClient
// ---------------------------------------------------------------------------

class ShalomRuntimeClient {
  final rs_runtime.RuntimeHandle _handle;
  final GraphQLLink _link;
  final Map<int, StreamSubscription<GraphQLResponse<GraphQLLinkPayload>>>
  _activeRequests = {};
  StreamSubscription<rs_runtime.TransportEventInput>? _requestStream;
  bool _disposed = false;

  ShalomRuntimeClient._(this._handle, this._link);

  static NativeJsonCache? _nativeJsonCache;

  /// Whether this isolate can use the experimental direct JSON cache API.
  static bool get hasNativeJsonCache => _nativeJsonCache != null;

  bool get usesRetainedCache => false;

  /// Persistent Dart handles owned by this client's native cache, if enabled.
  Map<String, int>? get retainedCacheStats => null;

  /// Initialize the Flutter-Rust bridge. On web, serve the Shalom module at
  /// `pkg/shalom_ffi.js` and `pkg/shalom_ffi_bg.wasm` relative to the app's base
  /// URL. [nativeLibPath] optionally overrides the native library. Native
  /// cache capabilities are probed on the same library used by the bridge.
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
    _nativeJsonCache = await initializeRuntimeLibrary(nativeLibPath);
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
  /// [useRetainedCache] opts this client into isolate-owned native records
  /// when built with the `retained-dart-json` Cargo feature and the JSON DL
  /// SDK. Unsupported targets use FRB. Inspect [usesRetainedCache] to check.
  static ShalomRuntimeClient create({
    required String schemaSdl,
    rs_runtime.RuntimeConfigInput? config,
    required GraphQLLink link,
    rs_runtime.LogLevel? logLevel,
    bool useRetainedCache = const bool.fromEnvironment('SHALOM_RETAINED_CACHE'),
  }) {
    final handle = rs_runtime.initRuntime(schemaSdl: schemaSdl, config: config);
    final native = _nativeJsonCache;
    if (useRetainedCache && native != null && native.supportsRetained) {
      return _RetainedClient(handle, link, native, config);
    }
    final client = ShalomRuntimeClient._(handle, link);
    client._bindRequests();
    return client;
  }

  // -------------------------------------------------------------------------
  // Registration
  // -------------------------------------------------------------------------

  /// Replace the GraphQL schema with a new SDL.
  ///
  /// Clears all registered operations/fragments and invalidates the cache.
  /// Call this on hot-reload before [registerOperation]/[registerFragment]
  /// when the schema file itself has changed.
  void reloadSchema({required String schemaSdl}) {
    rs_runtime.reloadSchema(handle: _handle, schemaSdl: schemaSdl);
  }

  /// Pre-register a GraphQL operation SDL so it can be executed by name
  /// via [request].
  void registerOperation({required String document}) =>
      rs_runtime.registerOperation(handle: _handle, document: document);

  /// Pre-register a GraphQL fragment SDL so it can be subscribed to via
  /// [subscribeToFragment].
  void registerFragment({required String document}) =>
      rs_runtime.registerFragment(handle: _handle, document: document);

  // -------------------------------------------------------------------------
  // Operation subscription — network + cache
  // -------------------------------------------------------------------------

  /// Trigger a network fetch for a pre-registered operation named [name] and
  /// open a cache subscription. Returns a stream of [GraphQLResponse<T>] values.
  ///
  /// The first emission arrives after the network response is normalised.
  /// Subsequent emissions are triggered by cache writes to any ref touched by
  /// this operation. Cancelling the returned stream unsubscribes immediately.
  ///
  /// The stream emits:
  /// - [GraphQLData<T>] on successful data (may include partial errors)
  /// - [GraphQLError<T>] on GraphQL-level errors
  /// - [LinkExceptionResponse<T>] on transport/network errors
  ///
  /// [retryDelay] controls whether a transport error automatically re-issues
  /// this operation after a delay (the error is still emitted on the stream
  /// either way). Defaults to [RetryDelay.inherit], i.e. the runtime's global
  /// default configured via [runtimeConfig]. Retrying stops as soon as the
  /// returned stream is cancelled.
  ///
  /// [autoRefetch], if set, re-issues this operation on a timer as long as
  /// the returned stream is still listened to — a plain polling refetch,
  /// independent of [retryDelay]'s error handling. Only meaningful for
  /// queries (subscriptions stay open on their own; mutations shouldn't be
  /// repeated on a timer).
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
    return _observeSubscription<T>(
      subscribe: () => rs_runtime.request(
        handle: _handle,
        name: name,
        variables:
            variables ??
            (jsonVariables == null ? null : shalomJsonValue(jsonVariables)),
        executionPolicy: executionPolicy,
        retryDelay: retryDelay._toInput(),
        refetchIntervalMs: autoRefetch != null
            ? BigInt.from(autoRefetch.inMilliseconds)
            : null,
      ),
      decoder: decoder,
      debugName: name,
    );
  }

  // -------------------------------------------------------------------------
  // Mutations
  // -------------------------------------------------------------------------

  /// Fire a pre-registered mutation named [name] exactly once and return the
  /// normalised result as [GraphQLResponse<T>].
  ///
  /// Unlike [request], this never registers a reactive cache subscription —
  /// it executes the mutation directly and returns its own response, so it
  /// can't be resolved with a stale value from some unrelated concurrent
  /// cache write (or an optimistic write) racing ahead of the real network
  /// response. The response is still written into the shared entity cache,
  /// triggering reactive updates on any *other* query subscriptions that
  /// watch the same entities.
  ///
  /// Auto-retry is disabled by default (mutations have side effects, so
  /// silently re-sending one after a transport error is unsafe unless the
  /// caller opts in explicitly via [retryDelay]).
  Future<GraphQLResponse<T>> mutate<T extends MutationInterface>({
    required String name,
    ShalomJsonValue? variables,
    required T Function(ShalomJsonValue) decoder,
    T Function(JsonObject)? jsonDecoder,
    JsonObject? jsonVariables,
    RetryDelay retryDelay = const RetryDelay.disabled(),
  }) async {
    final event = await rs_runtime.mutate(
      handle: _handle,
      name: name,
      variables:
          variables ??
          (jsonVariables == null ? null : shalomJsonValue(jsonVariables)),
      retryDelay: retryDelay._toInput(),
    );
    return _eventToResponse<T>(event, decoder);
  }

  /// Write [data] to the cache immediately as an optimistic response for the
  /// mutation named [name].  Returns an opaque write ID that can be passed to
  /// [rollbackOptimistic] to undo the write if the real response indicates
  /// failure.
  Future<BigInt> writeOptimistic({
    required String name,
    required MutationInterface data,
  }) => rs_runtime.writeOptimistic(
    handle: _handle,
    opName: name,
    data: data.toShalomValue(),
  );

  /// Undo a previous [writeOptimistic] call, restoring the cache to its
  /// pre-write state and re-notifying affected subscribers.  Idempotent — safe
  /// to call more than once for the same [writeId].
  Future<void> rollbackOptimistic(BigInt writeId) =>
      rs_runtime.rollbackOptimistic(handle: _handle, writeId: writeId);

  // -------------------------------------------------------------------------
  // Fragment subscription — cache only
  // -------------------------------------------------------------------------

  /// Subscribe to cache updates for a pre-registered fragment at the anchor
  /// identified by [ref].
  ///
  /// Emits the current cached value immediately if available, then re-emits
  /// whenever the underlying cache entries change. Returns a stream of
  /// [GraphQLResponse<T>] carrying either success or error states.
  Stream<GraphQLResponse<T>> subscribeToFragment<T extends StreamCompat>({
    required rs_runtime.ObservedRefInput ref,
    required T Function(ShalomJsonValue) decoder,
    T Function(JsonObject)? jsonDecoder,
  }) {
    return _observeSubscription<T>(
      subscribe: () =>
          rs_runtime.observeFragment(handle: _handle, refInput: ref),
      decoder: decoder,
    );
  }

  /// Rebind an existing fragment subscription identified by [subscriptionId]
  /// to [newRef].
  ///
  /// - Same `observable_id`: fast anchor swap — the Rust side atomically swaps
  ///   the anchor and pushes the new cached value. Returns the SAME
  ///   [subscriptionId]; reconnect the [listenSubscription] stream if needed.
  /// - Different `observable_id`: full teardown + new subscription. Returns a
  ///   new subscription ID.
  ///
  /// Use [subscribeToFragment] directly if you don't need the optimised swap.
  /// Returns a stream of [GraphQLResponse<T>].
  Stream<GraphQLResponse<T>>
  rebindFragmentSubscription<T extends StreamCompat>({
    required BigInt subscriptionId,
    required rs_runtime.ObservedRefInput newRef,
    required T Function(ShalomJsonValue) decoder,
  }) {
    return _observeSubscription<T>(
      subscribe: () => rs_runtime.rebindSubscription(
        handle: _handle,
        subscriptionId: subscriptionId,
        newRef: newRef,
      ),
      decoder: decoder,
    );
  }

  // -------------------------------------------------------------------------
  // Dispose
  // -------------------------------------------------------------------------

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final stream = _requestStream;
    if (stream != null) {
      unawaited(stream.cancel());
    }
    final subs = _activeRequests.values.toList(growable: false);
    _activeRequests.clear();
    for (final sub in subs) {
      await sub.cancel();
    }
  }

  // -------------------------------------------------------------------------
  // Private subscription helper
  // -------------------------------------------------------------------------

  /// Shared plumbing for [request], [subscribeToFragment] and
  /// [rebindFragmentSubscription]: opens a cache subscription lazily on
  /// [StreamController.onListen] via [subscribe], tears it down again via
  /// [rs_runtime.unsubscribe] if the stream is cancelled before or after the
  /// subscribe call resolves, and otherwise binds it with
  /// [_bindSubscriptionStream].
  Stream<GraphQLResponse<T>> _observeSubscription<T extends StreamCompat>({
    required Future<BigInt> Function() subscribe,
    required T Function(ShalomJsonValue) decoder,
    String? debugName,
  }) {
    BigInt? subId;
    var cancelled = false;
    final controller = StreamController<GraphQLResponse<T>>();

    controller.onListen = () {
      Future.microtask(() async {
        try {
          subId = await subscribe();
          if (cancelled || controller.isClosed) {
            if (subId != null) {
              await rs_runtime.unsubscribe(
                handle: _handle,
                subscriptionId: subId!,
              );
            }
            return;
          }
          _bindSubscriptionStream(
            subId: subId!,
            controller: controller,
            decoder: decoder,
            debugName: debugName,
          );
        } catch (e, st) {
          if (!cancelled && !controller.isClosed) controller.addError(e, st);
        }
      });
    };

    controller.onCancel = () async {
      cancelled = true;
      final id = subId;
      if (id == null) return;
      await rs_runtime.unsubscribe(handle: _handle, subscriptionId: id);
    };

    return controller.stream;
  }

  void _bindSubscriptionStream<T extends StreamCompat>({
    required BigInt subId,
    required StreamController<GraphQLResponse<T>> controller,
    required T Function(ShalomJsonValue) decoder,
    String? debugName,
  }) {
    rs_runtime
        .listenSubscription(handle: _handle, subscriptionId: subId)
        .listen(
          (event) {
            if (controller.isClosed) return;
            try {
              controller.add(_eventToResponse<T>(event, decoder));
            } catch (e, st) {
              controller.addError(e, st);
            }
          },
          onError: (Object e, StackTrace st) {
            if (!controller.isClosed) controller.addError(e, st);
          },
          onDone: () {
            if (!controller.isClosed) controller.close();
          },
        );
  }

  /// Shared conversion from the FRB [rs_runtime.SubscriptionEvent] wire type
  /// to the public [GraphQLResponse<T>], used by both the reactive stream
  /// path ([_bindSubscriptionStream]) and the one-shot [mutate] call.
  GraphQLResponse<T> _eventToResponse<T>(
    rs_runtime.SubscriptionEvent event,
    T Function(ShalomJsonValue) decoder,
  ) {
    switch (event) {
      case rs_runtime.SubscriptionEvent_Data(data: final data):
        return GraphQLData<T>(data: decoder(data));
      case rs_runtime.SubscriptionEvent_GraphQlError(
        errors: final errors,
        extensions: final extensions,
      ):
        return GraphQLError<T>(
          errors: errors
              .map((error) => error.toJsonValue() as JsonObject)
              .toList(growable: false),
          extensions: extensions?.toJsonValue() as JsonObject?,
        );
      case rs_runtime.SubscriptionEvent_TransportError(
        code: final code,
        message: final message,
        details: final details,
      ):
        return LinkExceptionResponse<T>([
          ShalomTransportException(
            message: message,
            code: code,
            details: details?.toJsonValue() as JsonObject?,
          ),
        ]);
    }
  }

  // -------------------------------------------------------------------------
  // Host link plumbing (internal)
  // -------------------------------------------------------------------------

  void _bindRequests() {
    final stream = rs_runtime.listenTransportEvents(handle: _handle);
    _requestStream = stream.listen((event) {
      switch (event) {
        case rs_runtime.TransportEventInput_Request(:final envelope):
          // Runs synchronously up to link subscription, so a following
          // cancel event always finds the registered subscription.
          unawaited(_handleRequestEnvelope(envelope).catchError((_) {}));
        case rs_runtime.TransportEventInput_Cancel(:final requestId):
          unawaited(_cancelTransportRequest(requestId.toInt()));
      }
    }, onError: (_) {});
  }

  Future<void> _cancelTransportRequest(int requestId) async {
    final subscription = _activeRequests.remove(requestId);
    if (subscription == null) return;
    try {
      await subscription.cancel();
    } catch (_) {
      // Keep the handle so client disposal retries the cleanup.
      if (!_disposed) {
        _activeRequests.putIfAbsent(requestId, () => subscription);
      }
    }
  }

  Future<void> _handleRequestEnvelope(
    rs_runtime.RequestEnvelopeInput envelope,
  ) async {
    if (_disposed) return;
    final requestId = envelope.id.toInt();
    final previous = _activeRequests.remove(requestId);
    if (previous != null) {
      // Do not await: request setup must not yield before registering the
      // new subscription, otherwise a queued cancel event would miss it.
      unawaited(previous.cancel().catchError((_) {}));
    }
    final request = Request(
      query: envelope.query,
      variables: envelope.variables.toJsonValue() as JsonObject,
      opType: _parseOperationType(envelope.operationType),
      opName: envelope.operationName,
    );

    var pendingDispatch = Future<void>.value();

    void enqueueDispatch(Future<void> Function() dispatch) {
      pendingDispatch = pendingDispatch
          .catchError((_) {})
          .then((_) {
            if (_disposed) return null;
            return dispatch();
          })
          .catchError((_) {});
    }

    final subscription = _link
        .request(request: request)
        .listen(
          (response) =>
              enqueueDispatch(() => _dispatchResponse(requestId, response)),
          onError: (error) =>
              enqueueDispatch(() => _dispatchTransportError(requestId, error)),
          onDone: () async {
            await pendingDispatch.catchError((_) {});
            _activeRequests.remove(requestId);
            if (_disposed) return;
            await rs_runtime.completeTransport(
              handle: _handle,
              requestId: envelope.id,
            );
          },
        );
    _activeRequests[requestId] = subscription;
  }

  Future<void> _dispatchResponse(
    int requestId,
    GraphQLResponse<GraphQLLinkPayload> response,
  ) async {
    switch (response) {
      case GraphQLData(:final data, :final errors, :final extensions):
        return switch (data) {
          DartGraphQLLinkPayload(:final data) => rs_runtime.pushResponseValue(
            handle: _handle,
            requestId: BigInt.from(requestId),
            response: rs_runtime.GraphQlResponseInput.data(
              data: shalomJsonValue(data),
              errors: errors?.map(shalomJsonValue).toList(growable: false),
              extensions: extensions == null
                  ? null
                  : shalomJsonValue(extensions),
            ),
          ),
          RawGraphQLLinkPayload(:final json) => _pushResponse(requestId, json),
          ParsedGraphQLLinkPayload(:final bufferedResponse)
              when bufferedResponse != null =>
            rs_runtime.pushBufferedResponse(
              handle: _handle,
              requestId: BigInt.from(requestId),
              response: bufferedResponse,
            ),
          ParsedGraphQLLinkPayload(:final response) =>
            rs_runtime.pushResponseValue(
              handle: _handle,
              requestId: BigInt.from(requestId),
              response: response,
            ),
        };
      case GraphQLError():
        return rs_runtime.pushGraphqlError(
          handle: _handle,
          requestId: BigInt.from(requestId),
          errors: response.errors.map(shalomJsonValue).toList(growable: false),
          extensions: response.extensions == null
              ? null
              : shalomJsonValue(response.extensions),
        );
      case LinkExceptionResponse():
        await _dispatchTransportError(requestId, response.errors);
    }
  }

  Future<void> _pushResponse(int requestId, String responseJson) {
    return rs_runtime.pushResponse(
      handle: _handle,
      requestId: BigInt.from(requestId),
      responseJson: responseJson,
    );
  }

  Future<void> _dispatchTransportError(int requestId, Object error) {
    final transport = _toTransportError(error);
    return rs_runtime.pushTransportError(
      handle: _handle,
      requestId: BigInt.from(requestId),
      message: transport.message,
      code: transport.code,
      details: transport.details,
    );
  }

  // -------------------------------------------------------------------------
  // Cache read / write (Apollo-style cache update API)
  // -------------------------------------------------------------------------

  /// Read the current cache for operation [name] and decode it as [T].
  ///
  /// Returns `null` when the data is absent or incomplete in the cache.
  /// Use inside [CacheProxy.readOperation] or directly when you need a
  /// one-shot cache read without opening a subscription.
  Future<T?> readOperation<T>({
    required String name,
    required T Function(ShalomJsonValue) decoder,
    T Function(JsonObject)? jsonDecoder,
    ShalomJsonValue? variables,
  }) async {
    final value = await rs_runtime.readOperation(
      handle: _handle,
      name: name,
      variables: variables,
    );
    if (value == null) return null;
    return decoder(value);
  }

  /// Read an operation as ordinary Dart JSON values.
  ///
  /// On the experimental native bridge this walks the result on the calling
  /// isolate; stock runtimes use the asynchronous FRB bridge.
  Future<JsonObject?> readJsonOperation({
    required String name,
    JsonObject? variables,
  }) async {
    final native = _nativeJsonCache;
    if (native != null) return native.read(_handle, name, variables);
    return readOperation(
      name: name,
      variables: variables == null ? null : shalomJsonValue(variables),
      decoder: (value) => value.toJsonValue() as JsonObject,
    );
  }

  /// Write ordinary Dart JSON values to a registered operation.
  Future<void> writeJsonOperation({
    required String name,
    required JsonObject data,
    JsonObject? variables,
  }) async {
    final native = _nativeJsonCache;
    if (native != null) {
      native.write(_handle, name, data, variables);
      return;
    }
    return rs_runtime.writeOperation(
      handle: _handle,
      name: name,
      data: shalomJsonValue(data),
      variables: variables == null ? null : shalomJsonValue(variables),
    );
  }

  /// Write [data] to the cache for its generated operation, normalizing it
  /// and notifying any active subscribers.
  ///
  /// This is a permanent write (no rollback).  The typical use-case is inside
  /// a mutation's `executeWithCacheUpdate` callback to keep a cached list in
  /// sync after an add / remove mutation.
  Future<void> writeOperation<T extends OperationInterface>({
    required T data,
    ShalomJsonValue? variables,
  }) {
    return rs_runtime.writeOperation(
      handle: _handle,
      name: data.operation$Name(),
      data: data.toShalomValue(),
      variables: variables,
    );
  }

  /// Evict operation [name]'s cached root field(s) (matched by [variables])
  /// and signal active subscriptions to refetch fresh data from the network.
  ///
  /// Only unlinks the operation's own root entry — entities it referenced
  /// are reclaimed by the next GC sweep if nothing else keeps them
  /// reachable. Active subscriptions remain open and receive the fresh
  /// response on their existing streams. Returns `false` if no matching
  /// cache entry existed.
  Future<bool> evictOperation({
    required String name,
    ShalomJsonValue? variables,
  }) {
    return rs_runtime.evictOperation(
      handle: _handle,
      name: name,
      variables: variables,
    );
  }

  /// Delete a normalized entity record from the cache by its [id].
  ///
  /// Removes the record from the cache, unlinks any references to it across other
  /// cached records and lists, and notifies all affected subscribers.
  ///
  /// Returns `true` if an entity with the given id was present and removed,
  /// or `false` if it was not found in the cache.
  Future<bool> delete(String id) => rs_runtime.delete(handle: _handle, id: id);

  /// Read an entity from the cache through [fragment_name]'s selection set.
  ///
  /// Returns `null` when the entity is absent or has missing refs.
  Future<T?> readFragment<T>({
    required String fragmentName,
    required String entityKey,
    required T Function(ShalomJsonValue) decoder,
    T Function(JsonObject)? jsonDecoder,
  }) async {
    final value = await rs_runtime.readFragment(
      handle: _handle,
      fragmentName: fragmentName,
      entityKey: entityKey,
    );
    if (value == null) return null;
    return decoder(value);
  }

  /// Write [data] to the cache, using [FragmentInterface]'s selection set,
  /// notifying all affected subscribers.
  ///
  /// The target entity's cache key is derived from [data]'s `entity$Type()`
  /// and `entity$Id()` (i.e. `'$entity$Type:$entity$Id'`).
  Future<void> writeFragment<T extends FragmentInterface>({required T data}) {
    return rs_runtime.writeFragment(
      handle: _handle,
      fragmentName: data.fragment$Name(),
      entityKey: '${data.entity$Type()}:${data.entity$Id()}',
      data: data.toShalomValue(),
    );
  }

  // -------------------------------------------------------------------------
  // Debug / cache inspection
  // -------------------------------------------------------------------------

  /// Returns all keys currently stored in the normalized cache, sorted
  /// alphabetically.
  Future<List<String>> getCacheKeys() =>
      rs_runtime.getCacheKeys(handle: _handle);

  /// Returns a pretty-printed JSON string for the cache entry at [key],
  /// or `null` if the key is not present.
  ///
  /// Refs in the cache are serialised as `{"__ref": "<key>"}`.
  Future<String?> getCacheEntry(String key) =>
      rs_runtime.getCacheEntry(handle: _handle, key: key);

  /// Returns a map of cache-key → active observer count.
  Future<Map<String, int>> getObserverCounts() =>
      rs_runtime.getObserverCounts(handle: _handle);

  /// Returns info about every active observer currently watching [key].
  Future<List<rs_runtime.ObserverInfo>> getKeyObservers(String key) =>
      rs_runtime.getKeyObservers(handle: _handle, key: key);

  /// Returns info about ALL active observers in the runtime.
  Future<List<rs_runtime.ObserverInfo>> getAllObservers() =>
      rs_runtime.getAllObservers(handle: _handle);
}

// ---------------------------------------------------------------------------
// Private helpers
// ---------------------------------------------------------------------------

OperationType _parseOperationType(String raw) => switch (raw) {
  'Query' => OperationType.Query,
  'Mutation' => OperationType.Mutation,
  'Subscription' => OperationType.Subscription,
  _ => throw FormatException('unknown operation type: $raw'),
};

class _TransportError {
  final String message;
  final String code;
  final ShalomJsonValue? details;

  const _TransportError({
    required this.message,
    required this.code,
    this.details,
  });
}

_TransportError _toTransportError(Object error) {
  if (error is ShalomTransportException) {
    return _TransportError(
      message: error.message,
      code: error.code,
      details: error.details == null ? null : shalomJsonValue(error.details),
    );
  }
  if (error is List<Exception>) {
    if (error.isNotEmpty) {
      final first = error.first;
      if (first is ShalomTransportException) {
        return _TransportError(
          message: first.message,
          code: first.code,
          details: first.details == null
              ? null
              : shalomJsonValue(first.details),
        );
      }
    }
    final message = error.isEmpty
        ? 'Unknown transport error'
        : error.join('; ');
    return _TransportError(message: message, code: 'LINK_ERROR');
  }
  return _TransportError(message: error.toString(), code: 'LINK_ERROR');
}
