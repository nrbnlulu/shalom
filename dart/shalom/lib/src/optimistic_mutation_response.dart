import 'package:shalom/shalom.dart' show GraphQLResponse;

import 'runtime_client.dart' show ShalomRuntimeClient;
import 'retained_cache_api.dart' show OptimisticLeaseOwner;

/// Returned by `$<MutationName>.executeOptimistic()`.
///
/// Carries the real server response (wrapped in [GraphQLResponse<T>]) together
/// with a handle to undo the optimistic cache write that was applied before
/// the network call.
class OptimisticMutationResponse<T> {
  static final _leases =
      Finalizer<(WeakReference<OptimisticLeaseOwner>, BigInt)>(
        (token) => token.$1.target?.releaseOptimisticLease(token.$2),
      );
  OptimisticMutationResponse({
    required this.response,
    required this.wasRolledBack,
    required this.client,
    required this.writeId,
  }) : _rolledBack = wasRolledBack {
    if (client case final OptimisticLeaseOwner owner when !wasRolledBack) {
      _leases.attach(this, (WeakReference(owner), writeId), detach: this);
    }
  }

  /// The GraphQL server response (success, GraphQL error, or transport error).
  final GraphQLResponse<T> response;

  /// `true` if the `rollbackWhen` predicate fired and the optimistic write was
  /// already undone before this object was returned to the caller.
  final bool wasRolledBack;

  final ShalomRuntimeClient client;
  final BigInt writeId;
  bool _rolledBack;
  bool _released = false;

  /// Give up the option to roll back. On the retained backend this allows
  /// the client to reclaim the optimistic checkpoint and replay history.
  void release() {
    if (_released || _rolledBack) return;
    if (client case final OptimisticLeaseOwner owner) {
      owner.releaseOptimisticLease(writeId);
      _leases.detach(this);
    }
    _released = true;
  }

  /// Undo the optimistic cache write, restoring the pre-write state and
  /// re-notifying all affected subscribers.
  ///
  /// Idempotent — safe to call even if `wasRolledBack` is already `true` or
  /// if this method has already been called.
  Future<void> rollback() async {
    if (_rolledBack || _released) return;
    _rolledBack = true;
    try {
      await client.rollbackOptimistic(writeId);
      _leases.detach(this);
    } catch (_) {
      _rolledBack = false;
      rethrow;
    }
  }
}
