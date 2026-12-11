import 'dart:typed_data';

import 'package:robohash/robohash.dart';
import 'package:robohash/src/native.dart';
import 'package:test/test.dart';

const _valid =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

void main() {
  group('the Dart side refuses', () {
    for (final (label, hashId) in [
      ('empty', ''),
      ('63 characters', _valid.substring(1)),
      ('65 characters', '${_valid}0'),
      ('upper case', _valid.toUpperCase()),
      ('a letter past f', '${_valid.substring(1)}g'),
      ('a space', ' ${_valid.substring(1)}'),
      ('a line feed', '${_valid.substring(1)}\n'),
      ('a non-ASCII character', '${_valid.substring(1)}é'),
      ('a ";" and a size, as the official JNI call reads', '$_valid;256'),
    ]) {
      test(label, () {
        expect(Robohash.isValidHashId(hashId), isFalse);
        for (final size in RobohashSize.values) {
          expect(
            () => Robohash.png(hashId, size),
            throwsA(
              isA<RobohashException>().having(
                (e) => e.failure,
                'failure',
                RobohashFailure.invalidHashId,
              ),
            ),
          );
          expect(
            () => Robohash.rgba(hashId, size),
            throwsA(isA<RobohashException>()),
          );
        }
      });
    }
  });

  group('the crate refuses on its own what the Dart side never sends', () {
    ({NativeStatus status, bool hasBytes}) call(
      List<int> hashId, {
      int size = 80,
      int format = NativeFormat.rgba,
    }) {
      final result = renderNative(hashId, size, format);
      return (status: result.status, hasBytes: result.bytes != null);
    }

    test('a hash id of another length, empty included', () {
      expect(call([]), (status: NativeStatus.invalidHashId, hasBytes: false));
      expect(call(_valid.substring(1).codeUnits), (
        status: NativeStatus.invalidHashId,
        hasBytes: false,
      ));
      expect(call('${_valid}0'.codeUnits), (
        status: NativeStatus.invalidHashId,
        hasBytes: false,
      ));
    });

    test('a hash id with a byte that is not lowercase hexadecimal', () {
      for (final byte in [
        0x00,
        0x20,
        0x2f,
        0x3a,
        0x41,
        0x46,
        0x60,
        0x67,
        0xc3,
        0xff,
      ]) {
        final bytes = [..._valid.codeUnits]..[17] = byte;
        expect(call(bytes), (
          status: NativeStatus.invalidHashId,
          hasBytes: false,
        ), reason: 'byte $byte');
      }
    });

    test('a size other than 80 and 256', () {
      for (final size in [0, 1, 79, 81, 128, 255, 257, 512, 0xffffffff]) {
        expect(call(_valid.codeUnits, size: size), (
          status: NativeStatus.invalidSize,
          hasBytes: false,
        ), reason: 'size $size');
      }
    });

    test('a format other than RGBA and PNG', () {
      for (final format in [2, 3, 0xffffffff]) {
        expect(call(_valid.codeUnits, format: format), (
          status: NativeStatus.invalidFormat,
          hasBytes: false,
        ), reason: 'format $format');
      }
    });

    test('and draws what is valid', () {
      expect(call(_valid.codeUnits), (status: NativeStatus.ok, hasBytes: true));
      expect(
        renderNative(_valid.codeUnits, 256, NativeFormat.rgba).bytes,
        hasLength(256 * 256 * 4),
      );
    });
  });

  test(
    'RGBA pixels of another length than size × size × 4 are a failed drawing, never handed on',
    () {
      for (final size in RobohashSize.values) {
        final whole = size.pixels * size.pixels * 4;
        for (final length in [0, 4, whole - 1, whole + 1, whole * 2]) {
          expect(
            () => Robohash.fromNative(
              (status: NativeStatus.ok, bytes: Uint8List(length)),
              size,
              NativeFormat.rgba,
            ),
            throwsA(
              isA<RobohashException>().having(
                (e) => e.failure,
                'failure',
                RobohashFailure.renderFailed,
              ),
            ),
            reason: '${size.name}, $length bytes',
          );
        }
        expect(
          Robohash.fromNative(
            (status: NativeStatus.ok, bytes: Uint8List(whole)),
            size,
            NativeFormat.rgba,
          ),
          hasLength(whole),
        );
        // A PNG's length is its own: only RGBA pixels have a length to check.
        expect(
          Robohash.fromNative(
            (status: NativeStatus.ok, bytes: Uint8List(8)),
            size,
            NativeFormat.png,
          ),
          hasLength(8),
        );
      }
    },
  );

  test('an unknown status of the crate is a failure, never a success', () {
    expect(NativeStatus.of(-1), NativeStatus.unknown);
    expect(NativeStatus.of(7), NativeStatus.unknown);
    expect(NativeStatus.of(1 << 30), NativeStatus.unknown);
    expect(NativeStatus.of(0), NativeStatus.ok);
    expect(NativeStatus.of(6), NativeStatus.panicked);
  });
}
