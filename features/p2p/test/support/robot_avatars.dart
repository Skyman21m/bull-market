import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/src/domain/robot_avatar_port.dart';
import 'package:p2p/src/ui/widgets/robot_avatar.dart';
import 'package:p2p/src/ui/widgets/robot_avatar_images.dart';

/// A port that draws every robot at once as plain pixels, and records the hash ids it is asked (#22): a test that gives it to `setUpP2pForTesting` sees which robots its screens draw, through the routes' scope.
final class RecordingAvatars implements RobotAvatarPort {
  final List<(String, RobotAvatarResolution)> asked = [];

  @override
  Future<Uint8List?> draw(
    String hashId,
    RobotAvatarResolution resolution,
  ) async {
    asked.add((hashId, resolution));
    final length = resolution.pixels * resolution.pixels * 4;
    return Uint8List(length)..fillRange(0, length, 0xff);
  }
}

/// Lets the drawings of [images] and their decoding end, the real time passing (the decoding is the engine's) and the test's microtasks run in turn, then shows them.
Future<void> avatarsDrawn(WidgetTester tester, RobotAvatarImages images) async {
  for (var i = 0; i < 200 && images.isDrawing; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump();
  }
  expect(images.isDrawing, isFalse, reason: 'the drawings did not end');
  await tester.pump();
}

/// The [RobotAvatarImages] lent to the avatar [avatar] finds, `null` when no scope stands above it.
RobotAvatarImages? lentTo(WidgetTester tester, Finder avatar) =>
    tester.element(avatar).findAncestorWidgetOfExactType<RobotAvatarScope>()?.images;

/// The seeds of the avatars under [within], in the tree's order.
List<String> seedsUnder(WidgetTester tester, Finder within) => [
  for (final avatar in tester.widgetList<RobotAvatar>(
    find.descendant(of: within, matching: find.byType(RobotAvatar)),
  ))
    avatar.seed,
];
