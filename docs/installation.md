# Installation

Shalom ships a Rust-based CLI for code generation and Dart packages for
runtime support. This guide covers the minimal setup for a Flutter app using
Shalom's declarative annotation API.

## Prerequisites

- Rust toolchain (for the CLI)
- Flutter SDK (Shalom's declarative widgets are Flutter-only)

## Install the CLI

```bash
cargo install --git https://github.com/nrbnlulu/shalom.git --branch main shalom_dart_codegen
```

The command installs the `shalom` binary on your PATH.

## Add Dart dependencies

```yaml
dependencies:
  shalom: ^0.1.11
  shalom_flutter: ^0.1.0
  shalom_annotations: ^0.1.0
```

Or add them via the Flutter CLI:

```bash
flutter pub add shalom shalom_flutter shalom_annotations
```

- `package:shalom` exposes `ShalomRuntimeClient`, links (`HttpLink`,
  `WebSocketLink`), response types, and cache helpers.
- `package:shalom_flutter` exposes `ShalomProvider`/`ShalomScope`, generated
  widget base classes, fragment scopes, and the debug panel.
- `package:shalom_annotations` provides `@Query`, `@Mutation`,
  `@Subscription`, and `@Fragment`, which the codegen scans for.

## Opaque cache on native and web

After `await ShalomRuntimeClient.initFlutterRustBridge()`, create the client
normally: `ShalomRuntimeClient.create(schemaSdl: schema, link: link)`. All
clients use the same Rust normalizer and retain Dart values. On native,
Dart supplies synchronous FFI callbacks. In browsers, the Wasm module calls
Dart through JavaScript interop and retains boxed references to Dart leaves;
command-local IDs are cleared after each call. There is no codec-based cache
fallback, feature flag or patched SDK. Use matching Dart bindings and native
or web artifacts.

Rust owns normalized records, entity keys and observer dependencies. Scalar
values retained from Dart live on their original isolate. Mutable JSON custom
scalars are snapshotted before retention. Equivalent watchers share immutable
projections. Network links hand the cache decoded Dart maps: HTTP adapters
can return the decoded envelope directly or a string for the link to decode;
WebSocket data frames are decoded in Dart while Rust tracks protocol state.

For source builds of an unreleased revision, build from the repository root.
The workspace Cargo patches select the matching local Rust crates. Publishing
a standalone Dart package requires publishing its matching Rust crate versions
first; the registry build cannot use workspace-only patches. Native binaries
and browser modules must match the Dart package's cache ABI.

## Web setup

Shalom's Rust runtime runs as WebAssembly in the browser. Use Flutter's
default JavaScript web build or `flutter build web --wasm`.

Build the browser module from the Shalom source revision matching your Dart
package. From the Shalom repository root, with [Task](https://taskfile.dev/)
installed, run:

```bash
rustup target add wasm32-unknown-unknown
cargo install wasm-bindgen-cli --locked --version 0.2.118 -j 2
task build:web OUTPUT=/path/to/your_app/web/pkg
```

Serve `pkg/shalom_ffi.js` and `pkg/shalom_ffi_bg.wasm` relative to the app's
base URL, with the `.wasm` file served as `application/wasm`. Flutter copies
`web/pkg` into the site when you run `flutter build web`. For a standalone
Dart app, place `pkg` alongside your deployed HTML entry point.

Call `await ShalomRuntimeClient.initFlutterRustBridge()` before creating the
client. Use a browser-compatible transport (such as `package:http` for HTTP or
Shalom's `WebSocketPackageTransport` for WebSockets). Cross-origin GraphQL
endpoints must allow requests from your app's origin.

## Project layout

The codegen scans your Dart/Flutter source tree for classes annotated with
`@Query` / `@Mutation` / `@Subscription` / `@Fragment`. You still need a
GraphQL schema file `schema.graphql` for validation and type generation. A common layout is:

```text
my_flutter_app/
├── lib/
│   ├── graphql/
│   │   └── schema.graphql      # GraphQL schema
│   ├── albums_page.dart        # @Query widget
│   ├── album_widget.dart       # @Fragment widget
│   └── __graphql__/            # Generated code (auto-created)
├── shalom.yml                  # Optional config (custom scalars, etc.)
└── pubspec.yaml
```

Generated files are written next to their source files under a `__graphql__`
directory (for example `lib/__graphql__/albums_page.widget.shalom.dart`).
Do not edit files under `__graphql__` directly.

!!! note "optional `shalom.yml`"
    The `shalom.yml` configuration is optional unless you need [custom scalars](custom-scalars.md) mappings or custom output options.

## CLI usage

Generate code once:

```bash
shalom generate --path .
```

Watch for changes and re-generate on save:

```bash
shalom watch --path .
```

Both commands scan `.graphql` schema files and annotated `.dart` files under
the given path (skipping generated `__graphql__` directories).
