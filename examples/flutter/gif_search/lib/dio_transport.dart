import 'package:dio/dio.dart' as dio;
import 'package:shalom/shalom.dart';

class DioTransport extends ShalomHttpTransport {
  final dio.Dio dioClient;

  DioTransport(this.dioClient);

  @override
  Future<Object?> request({
    required HttpMethod method,
    required String url,
    required JsonObject data,
    HeadersType? headers,
    JsonObject? extra,
  }) async {
    dio.Response<Object?> response;

    final headersMap = headers != null
        ? Map.fromEntries(headers.map((e) => MapEntry(e.$1, e.$2)))
        : null;

    if (method == HttpMethod.GET) {
      response = await dioClient.get<Object?>(
        url,
        data: data,
        options: dio.Options(
          headers: headersMap,
          responseType: dio.ResponseType.json,
        ),
      );
    } else {
      response = await dioClient.post<Object?>(
        url,
        data: data,
        options: dio.Options(
          headers: headersMap,
          responseType: dio.ResponseType.json,
        ),
      );
    }

    return response.data;
  }
}
