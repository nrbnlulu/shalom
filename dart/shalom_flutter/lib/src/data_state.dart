import 'package:flutter/foundation.dart' show nonVirtual;
import 'package:flutter/widgets.dart';
import 'package:shalom/shalom.dart' show ConnectionPaging, GraphQLFailure;

/// What a generated `@Query`, `@Subscription` or `@Fragment` widget holds.
///
/// The cases a `switch` has to cover:
///
/// - [ShalomLoading]: nothing received yet.
/// - [ShalomLoaded]: data, and no failure since.
/// - [ShalomFailed]: a failure, and no data.
/// - [ShalomFailedWithData]: a failure after data was received for the same
///   variables.
/// - [ShalomLoadingWithPrevious]: the variables (for a fragment, the ref)
///   changed and the new ones have not answered. It wraps what was held for
///   the previous ones.
///
/// A `@connection` query widget builds through [ShalomConnectionBuilders],
/// whose `buildState` also receives the paging.
///
/// A widget calls `buildState` with [ShalomLoaded], [ShalomFailed] or
/// [ShalomFailedWithData] only for the variables it observes now. What was
/// received for other variables arrives inside [ShalomLoadingWithPrevious].
sealed class ShalomDataState<TData> {
  const ShalomDataState();

  /// The state of a widget that holds [data] and [failure].
  ///
  /// [hasData] says whether [data] was received. It defaults to
  /// `data != null` and is needed only where null is valid data.
  /// [fromPrevious] says that what is held was received for other variables
  /// than the ones observed now. With nothing held the state is
  /// [ShalomLoading] either way.
  factory ShalomDataState.held({
    TData? data,
    bool? hasData,
    GraphQLFailure? failure,
    bool fromPrevious = false,
  }) {
    final ShalomSettled<TData> held;
    if (hasData ?? data != null) {
      held = failure == null
          ? ShalomLoaded(data: data as TData)
          : ShalomFailedWithData(data: data as TData, failure: failure);
    } else if (failure != null) {
      held = ShalomFailed(failure: failure);
    } else {
      return ShalomLoading<TData>();
    }
    return fromPrevious ? ShalomLoadingWithPrevious(previous: held) : held;
  }
}

/// Nothing was received yet.
final class ShalomLoading<TData> extends ShalomDataState<TData> {
  const ShalomLoading();
}

/// The variables (for a fragment, the ref) changed and the new ones have not
/// answered. [previous] is what was held for the previous ones.
///
/// When the new variables answer, the state becomes [ShalomLoaded] or
/// [ShalomFailed]. Data of the previous variables is never combined with a
/// failure of the new ones.
final class ShalomLoadingWithPrevious<TData> extends ShalomDataState<TData> {
  const ShalomLoadingWithPrevious({required this.previous});
  final ShalomSettled<TData> previous;
}

/// A state with an answer: [ShalomLoaded], [ShalomFailed] or
/// [ShalomFailedWithData].
sealed class ShalomSettled<TData> extends ShalomDataState<TData> {
  const ShalomSettled();
}

/// Data was received, and no request has failed since.
final class ShalomLoaded<TData> extends ShalomSettled<TData> {
  const ShalomLoaded({required this.data});
  final TData data;
}

/// A request failed and there is no data.
final class ShalomFailed<TData> extends ShalomSettled<TData> {
  const ShalomFailed({required this.failure});
  final GraphQLFailure failure;
}

/// A request failed after data was received for the same variables. [data] is
/// that data. The next data clears [failure].
final class ShalomFailedWithData<TData> extends ShalomSettled<TData> {
  const ShalomFailedWithData({required this.data, required this.failure});
  final TData data;
  final GraphQLFailure failure;
}

typedef ShalomStateWidgetBuilder<TData> = Widget Function(
    BuildContext context, ShalomDataState<TData> state);

/// The builders of a generated `@Query`, `@Subscription` or `@Fragment`
/// widget. Every such widget mixes this in with its own data type.
///
/// A mixin shared by many widgets can override [buildState] in two ways:
///
/// ```dart
/// // Typed: the data type is inferred where the mixin is applied.
/// mixin KeepsRows<TData> on ShalomDataBuilders<TData> {
///   @override
///   Widget buildState(BuildContext context, ShalomDataState<TData> state) =>
///       switch (state) {
///         ShalomFailedWithData(:final data) => Column(
///           children: [const Text('Refresh failed'), buildData(context, data)],
///         ),
///         _ => super.buildState(context, state),
///       };
/// }
///
/// // Without a type parameter: reaches the widget through this mixin.
/// mixin class KeepsRows {
///   Widget buildState(BuildContext context, ShalomDataState<Object?> state) {
///     final widget = this as ShalomDataBuilders<Object?>;
///     return switch (state) {
///       ShalomFailedWithData(:final data) => Column(
///         children: [
///           const Text('Refresh failed'),
///           widget.buildData(context, data),
///         ],
///       ),
///       _ => widget.buildDefaultState(context, state),
///     };
///   }
/// }
/// ```
///
/// A widget can use one of the two forms, not both: the typed override is
/// not a valid override of the untyped one.
mixin ShalomDataBuilders<TData> {
  Widget buildLoading(BuildContext context);
  Widget buildError(BuildContext context, Object error);
  Widget buildData(BuildContext context, TData data);

  /// Chooses what to build for [state]. Without an override it builds
  /// [buildDefaultState].
  ///
  /// An override that does not handle [ShalomLoadingWithPrevious] and leaves
  /// it to [buildDefaultState] is called again with what was held for the
  /// previous variables, and so builds them as it builds current ones.
  Widget buildState(BuildContext context, ShalomDataState<TData> state) =>
      buildDefaultState(context, state);

  /// What the widget built before [buildState] existed: [buildError] when a
  /// failure is held, with or without data, [buildData] when only data is
  /// held, and [buildLoading] when nothing is.
  ///
  /// For [ShalomLoadingWithPrevious] it calls [buildState] with what was held
  /// before, so the widget keeps building what it built until the new
  /// variables answer, also when [buildState] is overridden.
  @nonVirtual
  Widget buildDefaultState(
    BuildContext context,
    ShalomDataState<TData> state,
  ) =>
      switch (state) {
        ShalomLoading() => buildLoading(context),
        ShalomLoadingWithPrevious(:final previous) =>
          buildState(context, previous),
        ShalomLoaded(:final data) => buildData(context, data),
        ShalomFailed(:final failure) ||
        ShalomFailedWithData(:final failure) =>
          buildError(context, failure),
      };
}

/// The builders of a generated `@connection` query widget: those of
/// [ShalomDataBuilders], with a [ConnectionPaging] as a further argument of
/// [buildData], [buildState] and [buildDefaultState].
///
/// A mixin that overrides [buildState] for both kinds of widget declares the
/// argument as optional, which is a valid override of either:
///
/// ```dart
/// mixin class AppMixin {
///   Widget buildState(
///     BuildContext context,
///     ShalomDataState<Object?> state, [
///     ConnectionPaging? paging,
///   ]) { ... }
/// }
/// ```
mixin ShalomConnectionBuilders<TData> {
  Widget buildLoading(BuildContext context);
  Widget buildError(BuildContext context, Object error);
  Widget buildData(BuildContext context, TData data, ConnectionPaging paging);

  /// Chooses what to build for [state]. Without an override it builds
  /// [buildDefaultState].
  Widget buildState(
    BuildContext context,
    ShalomDataState<TData> state,
    ConnectionPaging paging,
  ) =>
      buildDefaultState(context, state, paging);

  /// [buildError] when a failure is held, with or without data, [buildData]
  /// when only data is held, and [buildLoading] when nothing is. For
  /// [ShalomLoadingWithPrevious] it calls [buildState] with what was held
  /// before.
  @nonVirtual
  Widget buildDefaultState(
    BuildContext context,
    ShalomDataState<TData> state,
    ConnectionPaging paging,
  ) =>
      switch (state) {
        ShalomLoading() => buildLoading(context),
        ShalomLoadingWithPrevious(:final previous) =>
          buildState(context, previous, paging),
        ShalomLoaded(:final data) => buildData(context, data, paging),
        ShalomFailed(:final failure) ||
        ShalomFailedWithData(:final failure) =>
          buildError(context, failure),
      };
}
