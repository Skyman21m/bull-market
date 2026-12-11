import 'dart:isolate';
import 'dart:typed_data';

import 'package:robohash/robohash.dart';

import '../domain/robot_avatar_port.dart';

/// Draws the avatars with `package:robohash`, each in a short-lived isolate of its own (`Isolate.run`), so that the UI isolate never does the tens of milliseconds a drawing takes.
///
/// Only the hash id, public, is copied to the isolate, and only the pixels come back.
/// A refusal of the crate (`RobohashException`) and an isolate that cannot be started are `null`, the provisional avatar staying in place; an [Error] (a native library missing for an ABI, say) is not caught here: it reaches `RobotAvatarImages`, which ends the drawing with the provisional avatar and writes it once in the log (a declared exception of rule 11 of AGENTS.md).
final class IsolateRobotAvatars implements RobotAvatarPort {
  const IsolateRobotAvatars();

  @override
  Future<Uint8List?> draw(
    String hashId,
    RobotAvatarResolution resolution,
  ) async {
    if (!Robohash.isValidHashId(hashId)) return null;
    final size = switch (resolution) {
      RobotAvatarResolution.small => RobohashSize.small,
      RobotAvatarResolution.large => RobohashSize.large,
    };
    try {
      return await Isolate.run(_work(hashId, size), debugName: 'robot avatar');
    } on RobohashException {
      return null;
    } on IsolateSpawnException {
      return null;
    }
  }

  /// The closure sent to the isolate, made here so that it holds nothing but its two arguments.
  static Uint8List Function() _work(String hashId, RobohashSize size) =>
      () => Robohash.rgba(hashId, size);
}
