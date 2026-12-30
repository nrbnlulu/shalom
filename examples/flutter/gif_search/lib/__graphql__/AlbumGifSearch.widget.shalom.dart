// ignore_for_file: constant_identifier_names, non_constant_identifier_names, unused_import, camel_case_types, unnecessary_this, unnecessary_non_null_assertion, depend_on_referenced_packages, empty_statements, annotate_overrides, no_leading_underscores_for_local_identifiers, unnecessary_cast, camel_case_extensions

// Re-export all generated types so importers only need this file.
export 'AlbumGifSearch.shalom.dart';

import 'package:flutter/widgets.dart';
import 'package:shalom/shalom.dart' as shalom_core;
import 'package:shalom_flutter/shalom_flutter.dart';

import 'AlbumGifSearch.shalom.dart';

abstract class $AlbumGifSearch extends StatefulWidget
    with ShalomDataBuilders<AlbumGifSearchData> {
  static String operation$Name() => 'AlbumGifSearch';

  final shalom_core.ExecutionPolicyInput executionPolicy;
  final shalom_core.RetryDelay retryDelay;
  final Duration? autoRefetch;

  final AlbumGifSearchVariables variables;
  const $AlbumGifSearch({
    super.key,
    required this.variables,
    this.executionPolicy = .cacheFirst,
    this.retryDelay = const .inherit(),
    this.autoRefetch,
  });

  Widget buildLoading(BuildContext context);
  Widget buildError(BuildContext context, Object error);
  Widget buildData(BuildContext context, AlbumGifSearchData data);

  @override
  State<$AlbumGifSearch> createState() => _$AlbumGifSearchState();
}

class _$AlbumGifSearchState extends State<$AlbumGifSearch>
    with ShalomObservingState<AlbumGifSearchData, $AlbumGifSearch> {
  // The variables that [_data] and [_error] were received for.
  AlbumGifSearchVariables? _variables$;
  AlbumGifSearchData? _data;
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
  void didUpdateWidget(covariant $AlbumGifSearch oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.executionPolicy != oldWidget.executionPolicy ||
        widget.retryDelay != oldWidget.retryDelay ||
        widget.autoRefetch != oldWidget.autoRefetch ||
        widget.variables != oldWidget.variables) {
      resubscribe();
    }
  }

  @override
  Stream<shalom_core.GraphQLResponse<AlbumGifSearchData>> observe(
    shalom_core.ShalomRuntimeClient client,
  ) => AlbumGifSearchObservable(
    variables: widget.variables,

    executionPolicy: widget.executionPolicy,
    retryDelay: widget.retryDelay,
    autoRefetch: widget.autoRefetch,
  ).observe(client);

  @override
  void onResponse(shalom_core.GraphQLResponse<AlbumGifSearchData> response) {
    setState(() {
      switch (response) {
        case shalom_core.GraphQLData(data: final data):
          _data = data;
          _error = null;
        case final shalom_core.GraphQLFailure failure:
          if (_variables$ != widget.variables) _data = null;
          _error = failure;
      }
      _variables$ = widget.variables;
    });
  }

  @override
  Widget build(BuildContext context) => widget.buildState(
    context,
    ShalomDataState.held(
      data: _data,
      failure: _error,
      fromPrevious: _variables$ != widget.variables,
    ),
  );
}
