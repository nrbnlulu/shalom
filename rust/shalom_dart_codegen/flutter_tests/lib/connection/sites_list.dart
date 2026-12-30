import 'package:flutter/widgets.dart';
import 'package:shalom/shalom.dart' show ConnectionPaging;
import 'package:shalom_annotations/shalom_annotations.dart';
import '__graphql__/SitesList.widget.shalom.dart';

@Query(r'''
($filter: String, $first: Int!, $after: String) {
  sitesConnection(filter: $filter, first: $first, after: $after) @connection {
    totalCount
    pageInfo { hasNextPage endCursor }
    edges { cursor node { id name } }
  }
}
''')
class SitesList extends $SitesList {
  const SitesList({super.key, required super.variables, super.autoRefetch});

  @override
  Widget buildLoading(BuildContext context) => const Text('loading');

  @override
  Widget buildError(BuildContext context, Object error) => const Text('error');

  @override
  Widget buildData(
    BuildContext context,
    SitesListData data,
    ConnectionPaging paging,
  ) {
    final footer = paging.isLoadingNextPage
        ? 'loading more'
        : paging.nextPageError != null
        ? 'failed, tap to retry'
        : paging.hasNextPage
        ? 'load more'
        : 'end';
    return Column(
      children: [
        Text(
          'rows: ${data.sitesConnection.edges.map((e) => e.node.name).join(',')}',
        ),
        GestureDetector(onTap: paging.loadNextPage, child: Text(footer)),
      ],
    );
  }
}
