import 'package:hooks/hooks.dart';
import 'package:native_toolchain_rust/native_toolchain_rust.dart';

/// Compiles the crate of `native/` from source for the target of the build, as bdk_dart's hook does (bitcoindevkit/bdk-dart at db0ec38).
///
/// `--locked`: the crates are exactly those of `native/Cargo.lock`. The 16 KiB page alignment of Android is in `native/build.rs`.
Future<void> main(List<String> args) async {
  await build(args, (input, output) async {
    await RustBuilder(
      assetName: 'src/native.dart',
      extraCargoBuildArgs: ['--locked'],
    ).run(input: input, output: output);
  });
}
