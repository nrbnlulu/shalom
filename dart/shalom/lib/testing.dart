/// Development and testing utilities for the Shalom GraphQL client in pure Dart
/// (non-Flutter) environments.
library;

export 'src/native_lib_resolver.dart'
    if (dart.library.js_interop) 'src/native_lib_resolver_web.dart'
    show resolveNativeLibPath;
