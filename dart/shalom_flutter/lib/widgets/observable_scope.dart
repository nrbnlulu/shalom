import 'package:flutter/widgets.dart';
import 'package:shalom/shalom.dart'
    show ShalomRuntimeClient, GraphQLResponse, GraphQLData, GraphQLFailure;
import 'package:shalom_flutter/src/data_state.dart'
    show ShalomDataState, ShalomStateWidgetBuilder;
import 'package:shalom_flutter/src/observable_state_mixin.dart'
    show ShalomObservingState;

typedef ShalomObserve<TData> = Stream<GraphQLResponse<TData>> Function(
    ShalomRuntimeClient client);

typedef ShalomErrorBuilder = Widget Function(
    BuildContext context, Object error);

typedef ShalomDataWidgetBuilder<TData> = Widget Function(
    BuildContext context, TData data);

class ShalomDataScope<TData> extends StatefulWidget {
  final Object identity;
  final ShalomObserve<TData> observe;
  final ShalomDataWidgetBuilder<TData> builder;
  final WidgetBuilder? loadingBuilder;
  final ShalomErrorBuilder? errorBuilder;

  /// Set by [ShalomDataScope.state]. It builds every state; [builder],
  /// [loadingBuilder] and [errorBuilder] are then not called.
  final ShalomStateWidgetBuilder<TData>? stateBuilder;

  const ShalomDataScope({
    super.key,
    required this.identity,
    required this.observe,
    required this.builder,
    this.loadingBuilder,
    this.errorBuilder,
  }) : stateBuilder = null;

  /// Observes like the default constructor and builds every state with
  /// [builder]. The state says when data is held together with a failure,
  /// and when what is held belongs to a previous [identity].
  const ShalomDataScope.state({
    super.key,
    required this.identity,
    required this.observe,
    required ShalomStateWidgetBuilder<TData> builder,
  })  : stateBuilder = builder,
        builder = _unused,
        loadingBuilder = null,
        errorBuilder = null;

  static Widget _unused(BuildContext context, Object? data) =>
      const SizedBox.shrink();

  @override
  State<ShalomDataScope<TData>> createState() => _ShalomDataScopeState<TData>();
}

class _ShalomDataScopeState<TData> extends State<ShalomDataScope<TData>>
    with ShalomObservingState<TData, ShalomDataScope<TData>> {
  TData? _data;
  bool _hasData = false;
  GraphQLFailure? _error;
  // The identities that [_data] and the last response were received for.
  Object? _dataIdentity;
  Object? _heldIdentity;

  @override
  void reassemble() {
    super.reassemble();
    setState(() {
      _data = null;
      _hasData = false;
      _error = null;
      _dataIdentity = null;
      _heldIdentity = null;
    });
  }

  @override
  void didUpdateWidget(covariant ShalomDataScope<TData> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.identity != oldWidget.identity) {
      resubscribe();
    }
  }

  @override
  Stream<GraphQLResponse<TData>> observe(ShalomRuntimeClient client) =>
      widget.observe(client);

  @override
  void onResponse(GraphQLResponse<TData> response) {
    setState(() {
      switch (response) {
        case GraphQLData(data: final data):
          _data = data;
          _hasData = true;
          _error = null;
          _dataIdentity = widget.identity;
        case final GraphQLFailure failure:
          _error = failure;
      }
      _heldIdentity = widget.identity;
    });
  }

  @override
  Widget build(BuildContext context) {
    final stateBuilder = widget.stateBuilder;
    if (stateBuilder != null) {
      // Data of another identity is not held together with this failure.
      final hasData = _hasData && _dataIdentity == _heldIdentity;
      return stateBuilder(
        context,
        ShalomDataState.held(
          data: hasData ? _data : null,
          hasData: hasData,
          failure: _error,
          fromPrevious: _heldIdentity != widget.identity,
        ),
      );
    }
    final error = _error;
    if (error != null && widget.errorBuilder != null) {
      return widget.errorBuilder!(context, error);
    }
    if (!_hasData) {
      final loadingBuilder = widget.loadingBuilder;
      if (loadingBuilder != null) return loadingBuilder(context);
      return const SizedBox.shrink();
    }
    return widget.builder(context, _data as TData);
  }
}
