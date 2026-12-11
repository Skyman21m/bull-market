import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:robohash/robohash.dart';
import 'package:test/test.dart';

/// The vectors of `test/fixtures/`, written by the ORIGINAL robohash crate of RoboSats/robo-identities at 6ef2059 (`tool/vectors`):
/// `cargo run --release --locked --manifest-path tool/vectors/Cargo.toml -- test/fixtures` writes them, `-- --check test/fixtures` tells whether they are what it writes.
const _vectorsSha256 =
    'e5e27f40f13dfbcadcd7224f6ffa934cc84f88d34cbfdb6ce896350847054328';

/// The whole PNG images the tool keeps: the first two hash ids of its 1000, at both sizes.
const _fullImages = {
  'full-0-80.png': (
    '07a32fa57665d25dac2770d0aab2181c4c1971339f4fe9cd6617685be24f07a5',
    RobohashSize.small,
  ),
  'full-0-256.png': (
    '07a32fa57665d25dac2770d0aab2181c4c1971339f4fe9cd6617685be24f07a5',
    RobohashSize.large,
  ),
  'full-1-80.png': (
    'cdf883d1cad3a44235ef3af9b93285e7a867739f9da820d20932b026dc784b0c',
    RobohashSize.small,
  ),
  'full-1-256.png': (
    'cdf883d1cad3a44235ef3af9b93285e7a867739f9da820d20932b026dc784b0c',
    RobohashSize.large,
  ),
};

void main() {
  final file = File('test/fixtures/vectors.txt');
  final vectors = [
    for (final line in file.readAsLinesSync())
      if (!line.startsWith('#')) line.split(' '),
  ];

  test('the vectors are the ones the original crate wrote', () {
    expect(sha256.convert(file.readAsBytesSync()).toString(), _vectorsSha256);
    // Edge cases, coverage of every part, background and hue asked, then 1000 drawn from a counter; two sizes each.
    expect(vectors.length, greaterThan(2 * 1000));
    for (final fields in vectors) {
      expect(fields, hasLength(4));
      expect(Robohash.isValidHashId(fields[0]), isTrue);
      expect(fields[1], anyOf('80', '256'));
    }
  });

  test(
    'every vector: the same pixels and the same PNG bytes as the original',
    () {
      var checked = 0;
      for (final [hashId, size, rgbaSha256, pngSha256] in vectors) {
        final resolution = size == '80'
            ? RobohashSize.small
            : RobohashSize.large;
        final rgba = Robohash.rgba(hashId, resolution);
        expect(rgba, hasLength(resolution.pixels * resolution.pixels * 4));
        expect(
          sha256.convert(rgba).toString(),
          rgbaSha256,
          reason: 'pixels of $hashId at $size',
        );
        expect(
          sha256.convert(Robohash.png(hashId, resolution)).toString(),
          pngSha256,
          reason: 'PNG of $hashId at $size',
        );
        checked++;
      }
      expect(checked, vectors.length);
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test('whole images: byte for byte the original PNG', () {
    for (final MapEntry(key: name, value: (hashId, size))
        in _fullImages.entries) {
      expect(
        Robohash.png(hashId, size),
        File('test/fixtures/$name').readAsBytesSync(),
        reason: name,
      );
    }
  });
}
