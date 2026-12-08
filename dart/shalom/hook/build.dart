import 'package:hooks/hooks.dart';
import 'package:native_toolchain_rust/native_toolchain_rust.dart';

void main(List<String> args) async {
  await build(args, (input, output) async {
    await RustBuilder(
      assetName: 'shalom_ffi',
      cratePath: 'rust',
      features: [
        if (input.userDefines['retained_dart_json'] == true)
          'retained-dart-json',
      ],
    ).run(input: input, output: output);
  });
}
