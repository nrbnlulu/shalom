import 'rust/api/runtime.dart';
import 'retained_cache_api.dart';
import 'shalom_core_base.dart';

class NativeJsonCache {
  JsonObject consume(BufferedGraphQlResponse response) =>
      throw UnsupportedError('Native JSON requires a patched Dart VM');
  bool get supportsRetained => false;
  RetainedCacheApi openRetained(
    RuntimeHandle runtime, {
    Duration retentionGrace = Duration.zero,
  }) => throw UnsupportedError('Native JSON requires a patched Dart VM');
  static NativeJsonCache? tryOpen(String path) => null;

  JsonObject? read(RuntimeHandle handle, String name, JsonObject? variables) =>
      throw UnsupportedError('Native JSON requires a patched Dart VM');

  void write(
    RuntimeHandle handle,
    String name,
    JsonObject data,
    JsonObject? variables,
  ) => throw UnsupportedError('Native JSON requires a patched Dart VM');
}
