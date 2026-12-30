// ignore_for_file: constant_identifier_names, non_constant_identifier_names, unused_import, camel_case_types, unnecessary_this, unnecessary_non_null_assertion, depend_on_referenced_packages, empty_statements, annotate_overrides, no_leading_underscores_for_local_identifiers, unnecessary_cast, camel_case_extensions

// Re-export all generated types so importers only need this file.
export 'SitesList.shalom.dart';

import 'package:flutter/widgets.dart';
import 'package:shalom/shalom.dart' as shalom_core;
import 'package:shalom_flutter/shalom_flutter.dart';
import 'SitesList.shalom.dart';

abstract class $SitesList extends StatefulWidget
    with ShalomConnectionBuilders<SitesListData> {
  static String operation$Name() => 'SitesList';

  final shalom_core.ExecutionPolicyInput executionPolicy;
  final shalom_core.RetryDelay retryDelay;
  final Duration? autoRefetch;

  final SitesListVariables variables;
  const $SitesList({
    super.key,
    required this.variables,
    this.executionPolicy = .cacheFirst,
    this.retryDelay = const .inherit(),
    this.autoRefetch,
  });

  Widget buildLoading(BuildContext context);
  Widget buildError(BuildContext context, Object error);

  /// [data] holds every loaded page. [paging] tells whether more pages
  /// exist and loads the next one into [data].
  Widget buildData(
    BuildContext context,
    SitesListData data,
    shalom_core.ConnectionPaging paging,
  );

  @override
  State<$SitesList> createState() => _$SitesListState();
}

class _$SitesListState extends State<$SitesList>
    with ShalomObservingState<SitesListData, $SitesList> {
  // The variables that [_data] and [_error] were received for.
  SitesListVariables? _variables$;
  SitesListData? _data;
  shalom_core.GraphQLFailure? _error;
  shalom_core.ShalomRuntimeClient? _client$;
  bool _loadingNextPage$ = false;
  Object? _nextPageError$;
  int _nextPageRequest$ = 0;

  // A new subscription can observe another list.
  void _observing$(shalom_core.ShalomRuntimeClient client) {
    _client$ = client;
    _nextPageRequest$++;
    _loadingNextPage$ = false;
    _nextPageError$ = null;
  }

  void _loadNextPage$() {
    final client = _client$;
    if (client == null || _loadingNextPage$ || !mounted) return;
    // While new variables load, the rows on screen belong to the previous
    // ones and the request would be made for the new ones.
    if (_variables$ != widget.variables) return;
    final request = ++_nextPageRequest$;
    setState(() {
      _loadingNextPage$ = true;
      _nextPageError$ = null;
    });
    void done(Object? error) {
      // Ignore a page requested for a list that is no longer observed.
      if (!mounted || request != _nextPageRequest$) return;
      setState(() {
        _loadingNextPage$ = false;
        _nextPageError$ = error;
      });
    }

    SitesListObservable(variables: widget.variables)
        .fetchNextPage(client)
        .then(
          (response) =>
              done(response is shalom_core.GraphQLData ? null : response),
          onError: (Object error) => done(error),
        );
  }

  @override
  void reassemble() {
    super.reassemble();
    setState(() {
      _data = null;
      _error = null;
    });
  }

  @override
  void didUpdateWidget(covariant $SitesList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.executionPolicy != oldWidget.executionPolicy ||
        widget.retryDelay != oldWidget.retryDelay ||
        widget.autoRefetch != oldWidget.autoRefetch ||
        widget.variables != oldWidget.variables) {
      resubscribe();
    }
  }

  @override
  Stream<shalom_core.GraphQLResponse<SitesListData>> observe(
    shalom_core.ShalomRuntimeClient client,
  ) {
    _observing$(client);
    return SitesListObservable(
      variables: widget.variables,

      executionPolicy: widget.executionPolicy,
      retryDelay: widget.retryDelay,
      autoRefetch: widget.autoRefetch,
    ).observe(client);
  }

  @override
  void onResponse(shalom_core.GraphQLResponse<SitesListData> response) {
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
    shalom_core.ConnectionPaging(
      hasNextPage:
          _variables$ == widget.variables &&
          _data?.sitesConnection.pageInfo.hasNextPage == true,
      isLoadingNextPage: _loadingNextPage$,
      nextPageError: _nextPageError$,
      loadNextPage: _loadNextPage$,
    ),
  );
}
