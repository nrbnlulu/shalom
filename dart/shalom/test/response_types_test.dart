import 'package:shalom/shalom.dart';
import 'package:test/test.dart';

// These switches have no default case, so they stop compiling if a response
// class is added or stops being a failure.

String _threeWay<T>(GraphQLResponse<T> response) => switch (response) {
  GraphQLData(:final data) => 'data $data',
  GraphQLError(:final errors) => 'graphql ${errors.length}',
  LinkExceptionResponse(:final errors) => 'link ${errors.length}',
};

String _dataOrFailure<T>(GraphQLResponse<T> response) {
  switch (response) {
    case GraphQLData(:final data):
      return 'data $data';
    case final GraphQLFailure failure:
      return _failure(failure);
  }
}

String _failure(GraphQLFailure failure) => switch (failure) {
  GraphQLError(:final errors) => 'graphql ${errors.length}',
  LinkExceptionResponse(:final errors) => 'link ${errors.length}',
};

void main() {
  const responses = <GraphQLResponse<int>>[
    GraphQLData(data: 1),
    GraphQLError(
      errors: [
        {'message': 'denied'},
      ],
    ),
    LinkExceptionResponse([FormatException('bad')]),
  ];

  test('a response is data or one of the two failures', () {
    expect(responses.map(_threeWay), ['data 1', 'graphql 1', 'link 1']);
    expect(responses.map(_dataOrFailure), ['data 1', 'graphql 1', 'link 1']);
  });

  test('only the two failed responses are failures', () {
    expect(responses.map((response) => response is GraphQLFailure), [
      false,
      true,
      true,
    ]);
  });
}
