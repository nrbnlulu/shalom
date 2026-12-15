import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_io.dart';

import 'rust/frb_generated.dart';
import 'opaque_cache.dart';
import 'opaque_cache_io.dart';

ExternalLibrary openNativeLibrary(String path) => ExternalLibrary.open(path);

Future<OpaqueCacheLibrary> initializeRuntimeLibrary(String? path) async {
  final library = path == null
      ? await loadExternalLibrary(RustLib.kDefaultExternalLibraryLoaderConfig)
      : openNativeLibrary(path);
  await RustLib.init(externalLibrary: library);
  return OpaqueCacheLibrary(
    (runtime, grace) =>
        NativeCacheBridge(library.ffiDynamicLibrary, runtime, grace),
  );
}
