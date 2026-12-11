import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

/// The files of the robohash crate of RoboSats/robo-identities at 6ef2059980d9002b56dbe25db9dfe55f24166861 that the crate of `native/` keeps byte for byte: the 56 robot parts and the 21 backgrounds, WebP in base64.
const _upstream = {
  'native/src/robot_parts.rs':
      '13d08409593a44abeaa525f80dfa1896c75655475f87e61978971bf71b986403',
  'native/src/backgrounds.rs':
      '7d7b0c6cbc834684cc33e97b3eed169b0a45164e896e2d1df32fff0c17dafa87',
};

void main() {
  test('the parts and backgrounds are the original files, unchanged', () {
    for (final MapEntry(key: path, value: digest) in _upstream.entries) {
      expect(
        sha256.convert(File(path).readAsBytesSync()).toString(),
        digest,
        reason: path,
      );
    }
  });

  test('the image crate is the version of the official librobohash.so, locked', () {
    final manifest = File('native/Cargo.toml').readAsStringSync();
    expect(
      manifest,
      contains(
        'image = { version = "=0.24.9", default-features = false, features = ["webp", "png"] }',
      ),
    );
    final lock = File('native/Cargo.lock').readAsStringSync();
    expect(
      lock,
      contains(
        'name = "image"\nversion = "0.24.9"\nsource = "registry+https://github.com/rust-lang/crates.io-index"\nchecksum = "5690139d2f55868e080017335e4b94cb7414274c74f1669c84fb5feba2c9f69d"',
      ),
    );
    // Neither ring nor JNI: SHA-512 is sha2's.
    expect(lock, isNot(contains('name = "ring"')));
    expect(lock, isNot(contains('name = "jni"')));
  });

  test('the licences of the files taken from robo-identities are kept', () {
    expect(
      File('native/LICENSE-robohash').readAsStringSync(),
      contains('Copyright (c) 2022 kyco'),
    );
    expect(
      File('native/LICENSE-robo-identities').readAsStringSync(),
      contains('Copyright (c) 2023 Reckless_Satoshi'),
    );
    final lib = File('native/src/lib.rs').readAsStringSync();
    expect(lib, contains('Copyright (c) 2022 kyco'));
    expect(lib, contains('Copyright (c) 2023 Reckless_Satoshi'));
  });
}
