import 'dart:async';
import 'dart:convert' show jsonDecode;

import '../rust/api/runtime.dart' as rs_runtime;
import '../shalom_core_base.dart'
    show
        GraphQLData,
        GraphQLError,
        GraphQLResponse,
        HeadersType,
        JsonObject,
        LinkExceptionResponse,
        Request,
        RequestMeta,
        ShalomJsonValueAccess,
        shalomJsonValue,
        ShalomTransportException;

/// The representation of a GraphQL response emitted by a transport link.
sealed class GraphQLLinkPayload {
  const GraphQLLinkPayload();

  GraphQLResponse<JsonObject> toJsonResponse() => switch (this) {
    RawGraphQLLinkPayload(:final json) => _decodeRawResponse(
      json,
      (value) => value,
    ),
    DartGraphQLLinkPayload(:final data, :final errors, :final extensions) =>
      GraphQLData(data: data, errors: errors, extensions: extensions),
    ParsedGraphQLLinkPayload(:final response) => _decodeTypedResponse(
      response,
      (value) => value,
    ),
  };
}

/// Already parsed Dart response data. The owner can normalize this graph
/// directly, without encoding it as transport bytes or recursive FRB values.
final class DartGraphQLLinkPayload extends ParsedGraphQLLinkPayload {
  final JsonObject data;
  final List<JsonObject>? errors;
  final JsonObject? extensions;
  const DartGraphQLLinkPayload({
    required this.data,
    this.errors,
    this.extensions,
  }) : super._dartData();
  @override
  rs_runtime.GraphQlResponseInput get response =>
      rs_runtime.GraphQlResponseInput.data(
        data: shalomJsonValue(data),
        errors: errors?.map(shalomJsonValue).toList(),
        extensions: extensions == null ? null : shalomJsonValue(extensions),
      );
}

/// A raw GraphQL-over-HTTP response body.
final class RawGraphQLLinkPayload extends GraphQLLinkPayload {
  final String json;
  const RawGraphQLLinkPayload({required this.json});
}

/// A response parsed by Rust's WebSocket protocol state machine.
final class ParsedGraphQLLinkPayload extends GraphQLLinkPayload {
  final rs_runtime.GraphQlResponseInput? _response;
  final rs_runtime.BufferedGraphQlResponse? bufferedResponse;

  const ParsedGraphQLLinkPayload({
    required rs_runtime.GraphQlResponseInput this._response,
  }) : bufferedResponse = null;

  const ParsedGraphQLLinkPayload._dartData()
    : _response = null,
      bufferedResponse = null;

  const ParsedGraphQLLinkPayload.buffered({
    required rs_runtime.BufferedGraphQlResponse response,
  }) : _response = null,
       bufferedResponse = response;

  /// Inspect the parsed payload. Buffered responses are copied to Dart on demand.
  /// Inspect before handing the payload to the runtime, which consumes the buffer.
  rs_runtime.GraphQlResponseInput get response =>
      _response ?? bufferedResponse!.materialize();
}

abstract class GraphQLLink {
  Stream<GraphQLResponse<GraphQLLinkPayload>> request({
    required Request request,
    HeadersType? headers,
  });
}

class ShalomClient {
  final GraphQLLink link;
  const ShalomClient({required this.link});

  Stream<GraphQLResponse<T>> request<T>({
    required RequestMeta<T> meta,
    HeadersType? headers,
  }) {
    final controller = StreamController<GraphQLResponse<T>>();
    StreamSubscription<GraphQLResponse<GraphQLLinkPayload>>? linkSubscription;

    controller.onListen = () {
      linkSubscription = link
          .request(request: meta.request, headers: headers)
          .listen(
            (response) {
              if (controller.isClosed) return;

              switch (response) {
                case GraphQLData(:final data):
                  controller.add(switch (data) {
                    DartGraphQLLinkPayload(:final data) => GraphQLData(
                      data: meta.parseFn(data),
                      errors: response.errors,
                      extensions: response.extensions,
                    ),
                    RawGraphQLLinkPayload(:final json) => _decodeRawResponse(
                      json,
                      meta.parseFn,
                    ),
                    ParsedGraphQLLinkPayload(:final response) =>
                      _decodeTypedResponse(response, meta.parseFn),
                  });
                case GraphQLError(:final errors, :final extensions):
                  controller.add(
                    GraphQLError(errors: errors, extensions: extensions),
                  );
                case LinkExceptionResponse(:final errors):
                  controller.add(LinkExceptionResponse(errors));
              }
            },
            onError: (error) {
              if (!controller.isClosed) {
                controller.addError(error);
              }
            },
            onDone: () {
              if (!controller.isClosed) {
                controller.close();
              }
            },
          );
    };

    controller.onCancel = () {
      linkSubscription?.cancel();
    };

    return controller.stream;
  }

  Future<GraphQLResponse<T>> requestAsync<T>({
    required RequestMeta<T> meta,
    HeadersType? headers,
  }) async {
    await for (final res in link.request(
      request: meta.request,
      headers: headers,
    )) {
      switch (res) {
        case GraphQLData(:final data):
          return switch (data) {
            DartGraphQLLinkPayload(:final data) => GraphQLData(
              data: meta.parseFn(data),
              errors: res.errors,
              extensions: res.extensions,
            ),
            RawGraphQLLinkPayload(:final json) => _decodeRawResponse(
              json,
              meta.parseFn,
            ),
            ParsedGraphQLLinkPayload(:final response) => _decodeTypedResponse(
              response,
              meta.parseFn,
            ),
          };
        case GraphQLError(:final errors, :final extensions):
          return GraphQLError(errors: errors, extensions: extensions);
        case LinkExceptionResponse(:final errors):
          return LinkExceptionResponse(errors);
      }
    }
    throw Exception("Stream closed without emitting a response");
  }
}

GraphQLResponse<T> _decodeTypedResponse<T>(
  rs_runtime.GraphQlResponseInput response,
  T Function(JsonObject) decoder,
) => switch (response) {
  rs_runtime.GraphQlResponseInput_Data(
    :final data,
    :final errors,
    :final extensions,
  ) =>
    GraphQLData(
      data: decoder(data.toJsonValue() as JsonObject),
      errors: errors
          ?.map((error) => error.toJsonValue() as JsonObject)
          .toList(growable: false),
      extensions: extensions?.toJsonValue() as JsonObject?,
    ),
  rs_runtime.GraphQlResponseInput_Error(:final errors, :final extensions) =>
    GraphQLError(
      errors: errors
          .map((error) => error.toJsonValue() as JsonObject)
          .toList(growable: false),
      extensions: extensions?.toJsonValue() as JsonObject?,
    ),
  rs_runtime.GraphQlResponseInput_TransportError(
    :final message,
    :final code,
    :final details,
  ) =>
    LinkExceptionResponse([
      ShalomTransportException(
        message: message,
        code: code,
        details: details?.toJsonValue() as JsonObject?,
      ),
    ]),
};

GraphQLResponse<T> _decodeRawResponse<T>(
  String raw,
  T Function(JsonObject) decoder,
) {
  return _decodeEnvelope(jsonDecode(raw), (data, _, _) => decoder(data));
}

/// Decode once at the transport edge. A JSON-aware HTTP adapter may supply
/// its already decoded object instead of serializing it back to text.
GraphQLResponse<GraphQLLinkPayload> decodedLinkResponse(Object? body) =>
    _decodeEnvelope(
      body is String ? jsonDecode(body) : body,
      (data, errors, extensions) => DartGraphQLLinkPayload(
        data: data,
        errors: errors,
        extensions: extensions,
      ),
    );

GraphQLResponse<T> _decodeEnvelope<T>(
  Object? response,
  T Function(JsonObject, List<JsonObject>?, JsonObject?) decoder,
) {
  if (response is! Map<String, dynamic>) {
    throw const FormatException('GraphQL response must be a JSON object');
  }
  final rawErrors = response['errors'];
  if (rawErrors != null &&
      (rawErrors is! List || rawErrors.any((value) => value is! JsonObject))) {
    throw const FormatException('GraphQL errors must be a list of objects');
  }
  final errors = (rawErrors as List?)?.cast<JsonObject>();
  final extensions = response['extensions'];
  if (extensions != null && extensions is! JsonObject) {
    throw const FormatException('GraphQL extensions must be an object');
  }
  final data = response['data'];
  if (data is JsonObject) {
    return GraphQLData(
      data: decoder(data, errors, extensions as JsonObject?),
      errors: errors,
      extensions: extensions,
    );
  }
  if (errors != null) {
    return GraphQLError(errors: errors, extensions: extensions);
  }
  throw const FormatException('GraphQL response must include data or errors');
}
