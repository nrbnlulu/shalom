import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_web.dart';

import 'native_json_web.dart';
import 'rust/frb_generated.dart';

Future<NativeJsonCache?> initializeRuntimeLibrary(String? path) async {
  if (path != null) openNativeLibrary(path);
  await RustLib.init();
  return null;
}

ExternalLibrary openNativeLibrary(String path) => throw UnsupportedError(
  'nativeLibPath is only supported on native platforms',
);
