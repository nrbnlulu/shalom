// ignore_for_file: constant_identifier_names, non_constant_identifier_names, unused_import, camel_case_types, unnecessary_this, unnecessary_non_null_assertion, depend_on_referenced_packages, empty_statements, annotate_overrides, no_leading_underscores_for_local_identifiers, unnecessary_cast, camel_case_extensions

// Re-export all generated types so importers only need this file.
export 'StreetSubscription.shalom.dart';

import 'package:flutter/widgets.dart';
import 'package:shalom/shalom.dart' as shalom_core;
import 'package:shalom_flutter/shalom_flutter.dart';
import 'StreetSubscription.shalom.dart';
import 'DogFrag.shalom.dart';

abstract class $StreetSubscription extends StatefulWidget
    with ShalomDataBuilders<StreetSubscriptionData> {
  static String operation$Name() => 'StreetSubscription';

  final shalom_core.ExecutionPolicyInput executionPolicy;
  final shalom_core.RetryDelay retryDelay;
  final Duration? autoRefetch;

  const $StreetSubscription({
    super.key,
    this.executionPolicy = .cacheFirst,
    this.retryDelay = const .inherit(),
    this.autoRefetch,
  });

  Widget buildLoading(BuildContext context);
  Widget buildError(BuildContext context, Object error);
  Widget buildData(BuildContext context, StreetSubscriptionData data);

  @override
  State<$StreetSubscription> createState() => _$StreetSubscriptionState();
}

class _$StreetSubscriptionState extends State<$StreetSubscription>
    with ShalomObservingState<StreetSubscriptionData, $StreetSubscription> {
  StreetSubscriptionData? _data;
  shalom_core.GraphQLFailure? _error;

  @override
  void reassemble() {
    super.reassemble();
    setState(() {
      _data = null;
      _error = null;
    });
  }

  @override
  void didUpdateWidget(covariant $StreetSubscription oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.executionPolicy != oldWidget.executionPolicy ||
        widget.retryDelay != oldWidget.retryDelay ||
        widget.autoRefetch != oldWidget.autoRefetch) {
      resubscribe();
    }
  }

  @override
  Stream<shalom_core.GraphQLResponse<StreetSubscriptionData>> observe(
    shalom_core.ShalomRuntimeClient client,
  ) => StreetSubscriptionObservable(
    executionPolicy: widget.executionPolicy,
    retryDelay: widget.retryDelay,
    autoRefetch: widget.autoRefetch,
  ).observe(client);

  @override
  void onResponse(
    shalom_core.GraphQLResponse<StreetSubscriptionData> response,
  ) {
    setState(() {
      switch (response) {
        case shalom_core.GraphQLData(data: final data):
          _data = data;
          _error = null;
        case final shalom_core.GraphQLFailure failure:
          _error = failure;
      }
    });
  }

  @override
  Widget build(BuildContext context) => widget.buildState(
    context,
    ShalomDataState.held(data: _data, failure: _error),
  );
}
