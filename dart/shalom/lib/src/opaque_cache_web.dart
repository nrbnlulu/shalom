import 'rust/api/runtime.dart';
import 'opaque_cache_api.dart';

class OpaqueCacheLibrary {
  OpaqueCacheApi openCache(
    RuntimeHandle runtime, {
    Duration retentionGrace = Duration.zero,
  }) => throw UnsupportedError('Opaque cache requires native Dart');
}
