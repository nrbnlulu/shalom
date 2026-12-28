import 'dart:async';
import 'dart:convert';

import 'package:shalom/shalom.dart';

import 'isolate_channel.dart'
    if (dart.library.js_interop) 'isolate_channel_web.dart';
import 'opaque_cache.dart';
import 'native_library.dart'
    if (dart.library.js_interop) 'native_library_web.dart';
import 'rust/api/runtime.dart' as rs_runtime;
import 'opaque_cache_api.dart';

export 'rust/api/runtime.dart'
    show
        ExecutionPolicyInput,
        ObservedRefInput,
        RuntimeConfigInput,
        ObserverInfo;

part 'opaque_client.dart';
part 'worker_client.dart';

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
