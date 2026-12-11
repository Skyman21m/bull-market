import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'native.dart';

/// The two sizes the official app draws an avatar at, in pixels: `small` in its chat, its trade summary and its chart's bubble, `large` in its book, its order page and its Garage.
enum RobohashSize {
  small(80),
  large(256);

  const RobohashSize(this.pixels);

  /// The side of the square image.
  final int pixels;
}

/// Why an avatar was not drawn.
enum RobohashFailure {
  /// The hash id is not 64 lowercase hexadecimal characters.
  invalidHashId,

  /// The crate refused the size, the format or a pointer; [Robohash] never sends what it refuses.
  invalidArgument,

  /// The crate failed to draw, or a panic was caught before it could cross into Dart.
  renderFailed,
}

/// Thrown by [Robohash] when an avatar cannot be drawn.
@immutable
final class RobohashException implements Exception {
  const RobohashException(this.failure);

  final RobohashFailure failure;

  @override
  String toString() => 'RobohashException(${failure.name})';
}

/// The avatar of a robot, from its hash id, drawn by the `robohash` crate of RoboSats/robo-identities (6ef2059) compiled into this package.
///
/// The hash id is the one the official app draws from: the coordinator's `maker_hash_id` or `taker_hash_id` for a peer, `sha256(sha256(token))` in hexadecimal for one's own robot.
/// Each call is synchronous and takes a few tens of milliseconds: call it away from the UI isolate.
abstract final class Robohash {
  static final RegExp _hashId = RegExp(r'^[0-9a-f]{64}$');

  /// Whether [hashId] is 64 lowercase hexadecimal characters, the only input drawn.
  static bool isValidHashId(String hashId) => _hashId.hasMatch(hashId);

  /// The avatar as a PNG image, byte for byte the one the official app shows.
  static Uint8List png(String hashId, RobohashSize size) =>
      _render(hashId, size, NativeFormat.png);

  /// The avatar's pixels, `size.pixels` rows of `size.pixels` RGBA pixels, 4 bytes each; any other length from the crate is a [RobohashFailure.renderFailed].
  static Uint8List rgba(String hashId, RobohashSize size) =>
      _render(hashId, size, NativeFormat.rgba);

  static Uint8List _render(String hashId, RobohashSize size, int format) {
    if (!isValidHashId(hashId)) {
      throw const RobohashException(RobohashFailure.invalidHashId);
    }
    return fromNative(
      renderNative(hashId.codeUnits, size.pixels, format),
      size,
      format,
    );
  }

  /// What the crate's [result] for a drawing at [size] in [format] gives: its bytes, or the [RobohashException] it means.
  ///
  /// RGBA pixels that are not `size × size × 4` bytes are a failed drawing, never handed on: an image built from them would be read past their end.
  @visibleForTesting
  static Uint8List fromNative(
    ({NativeStatus status, Uint8List? bytes}) result,
    RobohashSize size,
    int format,
  ) => switch (result) {
    (status: NativeStatus.ok, bytes: final Uint8List bytes)
        when format != NativeFormat.rgba ||
            bytes.length == size.pixels * size.pixels * 4 =>
      bytes,
    (status: NativeStatus.invalidHashId, bytes: _) =>
      throw const RobohashException(RobohashFailure.invalidHashId),
    (
      status:
          NativeStatus.invalidSize ||
          NativeStatus.invalidFormat ||
          NativeStatus.invalidArgument,
      bytes: _,
    ) =>
      throw const RobohashException(RobohashFailure.invalidArgument),
    _ => throw const RobohashException(RobohashFailure.renderFailed),
  };
}
