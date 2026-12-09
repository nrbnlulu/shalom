import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_io.dart';

import 'rust/frb_generated.dart';
import 'native_json.dart';

ExternalLibrary openNativeLibrary(String path) => ExternalLibrary.open(path);

Future<NativeJsonCache?> initializeRuntimeLibrary(String? path) async {
  final library = path == null
      ? await loadExternalLibrary(RustLib.kDefaultExternalLibraryLoaderConfig)
      : openNativeLibrary(path);
  await RustLib.init(externalLibrary: library);
  return NativeJsonCache.fromLibrary(library.ffiDynamicLibrary);
}
