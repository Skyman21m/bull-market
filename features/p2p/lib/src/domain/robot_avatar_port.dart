import 'dart:typed_data';

/// The two resolutions the official client draws a robot's avatar at (`robohash.worker.ts:8`, `RoboidentitiesAndroidClient/index.ts:32,38`), whatever size it shows it at.
enum RobotAvatarResolution {
  /// 80 pixels: its chat, its trade summary and its depth chart's bubble.
  small(80),

  /// 256 pixels: its book, its order page and its Garage.
  large(256);

  const RobotAvatarResolution(this.pixels);

  /// The side of the square image, in pixels.
  final int pixels;
}

/// Draws the avatar of a robot as the official client draws it (#22), away from the UI isolate: tests replace it.
///
/// The app's adapter is the `robohash` crate of RoboSats/robo-identities compiled into `package:robohash`; the avatar is drawn from the robot's hash id alone, public, never from its token.
abstract interface class RobotAvatarPort {
  /// The RGBA pixels of the avatar of the robot whose hash id is [hashId], [resolution] square, 4 bytes a pixel, row after row.
  ///
  /// `null` when it cannot be drawn: [hashId] is not 64 lowercase hexadecimal characters, or the drawing failed; the screens then keep the provisional avatar.
  Future<Uint8List?> draw(String hashId, RobotAvatarResolution resolution);
}
