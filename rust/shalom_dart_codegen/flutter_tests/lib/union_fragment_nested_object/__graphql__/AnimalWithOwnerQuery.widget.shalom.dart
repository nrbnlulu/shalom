// ignore_for_file: constant_identifier_names, non_constant_identifier_names, unused_import, camel_case_types, unnecessary_this, unnecessary_non_null_assertion, depend_on_referenced_packages, empty_statements, annotate_overrides, no_leading_underscores_for_local_identifiers, unnecessary_cast, camel_case_extensions

// Re-export all generated types so importers only need this file.
export 'AnimalWithOwnerQuery.shalom.dart';

import 'package:flutter/widgets.dart';
import 'package:shalom/shalom.dart' as shalom_core;
import 'package:shalom_flutter/shalom_flutter.dart';
import 'AnimalWithOwnerQuery.shalom.dart';
import 'AnimalWithOwnerWidget.shalom.dart';

abstract class $AnimalWithOwnerQuery extends StatefulWidget {
  static String operation$Name() => 'AnimalWithOwnerQuery';

  final shalom_core.ExecutionPolicyInput executionPolicy;
  final shalom_core.RetryDelay retryDelay;
  final Duration? autoRefetch;

  final AnimalWithOwnerQueryVariables variables;
  const $AnimalWithOwnerQuery({
    super.key,
    required this.variables,
    this.executionPolicy = .cacheFirst,
    this.retryDelay = const .inherit(),
    this.autoRefetch,
  });

  Widget buildLoading(BuildContext context);
  Widget buildError(BuildContext context, Object error);
  Widget buildData(BuildContext context, AnimalWithOwnerQueryData data);

  /// Chooses what to build. Without an override it builds what this widget
  /// built before this member existed: [buildError] when [error] is set,
  /// [buildLoading] when there is no [data], [buildData] otherwise.
  ///
  /// [data] is the last data received. It stays set when a later request
  /// for the same variables fails. [error] is the last failure, a
  /// `GraphQLError` or a `LinkExceptionResponse`. The next data clears it.
  ///
  /// [fromPreviousVariables] is true after `variables` changed, until the
  /// new variables answer: [data] and [error] were then received for other
  /// variables. When it is false they belong to the current variables. If
  /// the new variables fail, the previous data is dropped: [data] is null.
  Widget buildState(
    BuildContext context, {
    required AnimalWithOwnerQueryData? data,
    required Object? error,
    required bool fromPreviousVariables,
  }) {
    if (error != null) return buildError(context, error);
    if (data == null) return buildLoading(context);
    return buildData(context, data);
  }

  @override
  State<$AnimalWithOwnerQuery> createState() => _$AnimalWithOwnerQueryState();
}

class _$AnimalWithOwnerQueryState extends State<$AnimalWithOwnerQuery>
    with ShalomObservingState<AnimalWithOwnerQueryData, $AnimalWithOwnerQuery> {
  // The variables that [_data] and [_error] were received for.
  AnimalWithOwnerQueryVariables? _variables$;
  AnimalWithOwnerQueryData? _data;
  Object? _error;

  @override
  void reassemble() {
    super.reassemble();
    setState(() {
      _data = null;
      _error = null;
    });
  }

  @override
  void didUpdateWidget(covariant $AnimalWithOwnerQuery oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.executionPolicy != oldWidget.executionPolicy ||
        widget.retryDelay != oldWidget.retryDelay ||
        widget.autoRefetch != oldWidget.autoRefetch ||
        widget.variables != oldWidget.variables) {
      resubscribe();
    }
  }

  @override
  Stream<shalom_core.GraphQLResponse<AnimalWithOwnerQueryData>> observe(
    shalom_core.ShalomRuntimeClient client,
  ) => AnimalWithOwnerQueryObservable(
    variables: widget.variables,

    executionPolicy: widget.executionPolicy,
    retryDelay: widget.retryDelay,
    autoRefetch: widget.autoRefetch,
  ).observe(client);

  @override
  void onResponse(
    shalom_core.GraphQLResponse<AnimalWithOwnerQueryData> response,
  ) {
    setState(() {
      switch (response) {
        case shalom_core.GraphQLData(data: final data):
          _data = data;
          _error = null;
        case shalom_core.GraphQLError() || shalom_core.LinkExceptionResponse():
          if (_variables$ != widget.variables) _data = null;
          _error = response;
      }
      _variables$ = widget.variables;
    });
  }

  @override
  Widget build(BuildContext context) => widget.buildState(
    context,
    data: _data,
    error: _error,
    fromPreviousVariables:
        (_data != null || _error != null) && _variables$ != widget.variables,
  );
}
