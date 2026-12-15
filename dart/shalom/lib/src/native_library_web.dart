import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_web.dart';

import 'opaque_cache.dart';
import 'opaque_cache_web.dart';
import 'rust/frb_generated.dart';

Future<OpaqueCacheLibrary> initializeRuntimeLibrary(String? path) async {
  if (path != null) openNativeLibrary(path);
  await RustLib.init();
  return OpaqueCacheLibrary(WebCacheBridge.new);
}

ExternalLibrary openNativeLibrary(String path) => throw UnsupportedError(
  'nativeLibPath is only supported on native platforms',
);
