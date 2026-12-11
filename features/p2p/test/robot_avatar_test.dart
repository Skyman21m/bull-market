import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/src/domain/robot_avatar_port.dart';
import 'package:p2p/src/ui/widgets/robot_avatar.dart';
import 'package:p2p/src/ui/widgets/robot_avatar_images.dart';

import 'support/harness.dart';

const _a = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
const _b = 'fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210';
const _c = '00000000000000000000000000000000000000000000000000000000000000ff';

/// A port that records what it is asked, and answers each drawing when the test says, with plain pixels or with nothing.
final class _RecordingPort implements RobotAvatarPort {
  final List<(String, RobotAvatarResolution)> asked = [];
  final Map<(String, RobotAvatarResolution), Completer<Uint8List?>> _answers =
      {};

  /// Whether a drawing answers at once, or waits for [answer].
  final bool waits;

  /// What a drawing answers at once: pixels, or `null` (a drawing that failed).
  final bool draws;

  _RecordingPort({this.waits = false, this.draws = true});

  static Uint8List pixels(RobotAvatarResolution resolution) =>
      Uint8List(resolution.pixels * resolution.pixels * 4)
        ..fillRange(0, resolution.pixels * resolution.pixels * 4, 0xff);

  @override
  Future<Uint8List?> draw(String hashId, RobotAvatarResolution resolution) {
    asked.add((hashId, resolution));
    if (!waits) {
      return Future.value(draws ? pixels(resolution) : null);
    }
    return (_answers[(hashId, resolution)] = Completer()).future;
  }

  void answer(String hashId, RobotAvatarResolution resolution) =>
      _answers[(hashId, resolution)]!.complete(pixels(resolution));
}

/// A port whose drawing gives [length] bytes, whatever the resolution asked.
final class _LengthPort implements RobotAvatarPort {
  final int Function(RobotAvatarResolution resolution) length;

  const _LengthPort(this.length);

  @override
  Future<Uint8List?> draw(
    String hashId,
    RobotAvatarResolution resolution,
  ) async =>
      Uint8List(length(resolution))..fillRange(0, length(resolution), 0xff);
}

/// A port whose drawing throws [error], as `@Native` does when the crate's library is missing for an ABI.
final class _ThrowingPort implements RobotAvatarPort {
  final List<String> asked = [];
  final Object Function() error;

  _ThrowingPort(this.error);

  @override
  Future<Uint8List?> draw(
    String hashId,
    RobotAvatarResolution resolution,
  ) async {
    asked.add(hashId);
    throw error();
  }
}

Widget _avatars(
  RobotAvatarImages images,
  List<String> seeds, {
  RobotAvatarResolution resolution = RobotAvatarResolution.large,
  bool mirrored = false,
}) => harness(
  RobotAvatarScope(
    images: images,
    child: Column(
      children: [
        for (final (i, seed) in seeds.indexed)
          RobotAvatar(
            key: ValueKey(i),
            seed: seed,
            resolution: resolution,
            mirrored: mirrored,
          ),
      ],
    ),
  ),
);

/// Lets the drawings and their decoding end, the real time passing (the decoding is the engine's) and the test's microtasks run in turn, then shows them.
Future<void> _drawn(WidgetTester tester, RobotAvatarImages images) async {
  for (var i = 0; i < 200 && images.isDrawing; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump();
  }
  expect(images.isDrawing, isFalse, reason: 'the drawings did not end');
  await tester.pump();
}

/// Lets the real time pass, and the test's microtasks run, until [done].
Future<void> _until(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 200 && !done(); i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump();
  }
  expect(done(), isTrue);
}

void main() {
  group('RobotAvatar', () {
    testWidgets('without the scope, the provisional robot only', (
      tester,
    ) async {
      await tester.pumpWidget(
        harness(
          const RobotAvatar(seed: _a, resolution: RobotAvatarResolution.large),
        ),
      );

      expect(find.byType(RawImage), findsNothing);
      expect(
        find.descendant(
          of: find.byType(RobotAvatar),
          matching: find.byType(CustomPaint),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
      'the provisional robot while it is drawn, then the image, in a disc',
      (tester) async {
        final port = _RecordingPort();
        final images = RobotAvatarImages(port);
        await tester.pumpWidget(_avatars(images, [_a]));

        expect(find.byType(RawImage), findsNothing);
        await _drawn(tester, images);

        final raw = tester.widget<RawImage>(find.byType(RawImage));
        expect(raw.image!.width, 256);
        expect(
          find.ancestor(
            of: find.byType(RawImage),
            matching: find.byType(ClipOval),
          ),
          findsOneWidget,
        );
        expect(port.asked, [(_a, RobotAvatarResolution.large)]);
      },
    );

    testWidgets('at the resolution asked', (tester) async {
      final port = _RecordingPort();
      final images = RobotAvatarImages(port);
      await tester.pumpWidget(
        _avatars(images, [_a], resolution: RobotAvatarResolution.small),
      );
      await _drawn(tester, images);

      expect(port.asked, [(_a, RobotAvatarResolution.small)]);
      expect(tester.widget<RawImage>(find.byType(RawImage)).image!.width, 80);
    });

    testWidgets('mirrored when asked, as the official client mirrors it', (
      tester,
    ) async {
      final images = RobotAvatarImages(_RecordingPort());
      await tester.pumpWidget(_avatars(images, [_a, _b]));
      await _drawn(tester, images);
      expect(
        tester
            .widgetList<Transform>(
              find.ancestor(
                of: find.byType(RawImage),
                matching: find.byType(Transform),
              ),
            )
            .map((t) => t.transform.storage[0]),
        everyElement(1.0),
      );

      final mirrored = RobotAvatarImages(_RecordingPort());
      await tester.pumpWidget(_avatars(mirrored, [_a], mirrored: true));
      await _drawn(tester, mirrored);
      expect(
        tester
            .widget<Transform>(
              find.ancestor(
                of: find.byType(RawImage),
                matching: find.byType(Transform),
              ),
            )
            .transform
            .storage[0],
        -1.0,
      );
    });

    testWidgets('a drawing that fails leaves the provisional robot', (
      tester,
    ) async {
      final port = _RecordingPort(draws: false);
      final images = RobotAvatarImages(port);
      await tester.pumpWidget(_avatars(images, [_a]));
      await _drawn(tester, images);

      expect(port.asked, hasLength(1));
      expect(find.byType(RawImage), findsNothing);
      expect(
        find.descendant(
          of: find.byType(RobotAvatar),
          matching: find.byType(CustomPaint),
        ),
        findsOneWidget,
      );
    });

    for (final (label, length) in [
      ('one byte short', (int side) => side * side * 4 - 1),
      ('one byte too many', (int side) => side * side * 4 + 1),
      ('empty', (int side) => 0),
      (
        'the other resolution\'s',
        (int side) => side == 256 ? 80 * 80 * 4 : 256 * 256 * 4,
      ),
    ]) {
      testWidgets(
        'pixels of the wrong length ($label) are never decoded: the provisional robot stays',
        (tester) async {
          final images = RobotAvatarImages(
            _LengthPort((resolution) => length(resolution.pixels)),
          );
          await tester.pumpWidget(
            _avatars(images, [_a], resolution: RobotAvatarResolution.large),
          );
          await _drawn(tester, images);

          expect(find.byType(RawImage), findsNothing);
          expect(images.cached(_a, RobotAvatarResolution.large), isNull);
          expect(
            find.descendant(
              of: find.byType(RobotAvatar),
              matching: find.byType(CustomPaint),
            ),
            findsOneWidget,
          );
        },
      );
    }

    for (final (label, error) in [
      (
        'an Error (a native library missing)',
        () => ArgumentError('Couldn\'t resolve native function'),
      ),
      (
        'an exception the port did not turn into null',
        () => const FormatException('x'),
      ),
    ]) {
      testWidgets(
        '$label of the port: the provisional robot stays, one line in the log, without the hash id',
        (tester) async {
          final printed = <String>[];
          final original = debugPrint;
          debugPrint = (message, {wrapWidth}) => printed.add(message ?? '');
          try {
            final port = _ThrowingPort(error);
            final images = RobotAvatarImages(port);
            await tester.pumpWidget(_avatars(images, [_a, _b, _c]));
            await _drawn(tester, images);
            // Asked again, it fails again, and says nothing more.
            await tester.pumpWidget(const SizedBox());
            await tester.pumpWidget(_avatars(images, [_a]));
            await _drawn(tester, images);

            expect(port.asked, [_a, _b, _c, _a]);
            expect(find.byType(RawImage), findsNothing);
            expect(
              find.descendant(
                of: find.byType(RobotAvatar),
                matching: find.byType(CustomPaint),
              ),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);
            final lines = printed
                .where((line) => line.contains('P2P robot avatar'))
                .toList();
            expect(lines, hasLength(1));
            for (final seed in [_a, _b, _c]) {
              expect(printed.join('\n'), isNot(contains(seed)));
            }
          } finally {
            debugPrint = original;
          }
        },
      );
    }

    testWidgets('a seed that is not a hash id is never drawn', (tester) async {
      final port = _RecordingPort();
      final images = RobotAvatarImages(port);
      await tester.pumpWidget(
        _avatars(images, ['ObliquePlush348', _a.toUpperCase(), '${_a}0']),
      );
      await _drawn(tester, images);

      expect(port.asked, isEmpty);
      expect(find.byType(RawImage), findsNothing);
    });

    testWidgets(
      'one drawing for every avatar of a robot, and at once from memory after',
      (tester) async {
        final port = _RecordingPort();
        final images = RobotAvatarImages(port);
        await tester.pumpWidget(_avatars(images, [_a, _a, _b]));
        await _drawn(tester, images);
        expect(port.asked, [
          (_a, RobotAvatarResolution.large),
          (_b, RobotAvatarResolution.large),
        ]);
        expect(find.byType(RawImage), findsNWidgets(3));

        // Another screen showing the same robot: drawn from memory in its first frame, nothing asked.
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(_avatars(images, [_b]));
        expect(find.byType(RawImage), findsOneWidget);
        expect(port.asked, hasLength(2));
      },
    );

    testWidgets('another seed shows its own robot', (tester) async {
      final port = _RecordingPort();
      final images = RobotAvatarImages(port);
      await tester.pumpWidget(_avatars(images, [_a]));
      await _drawn(tester, images);
      final first = tester.widget<RawImage>(find.byType(RawImage)).image;

      await tester.pumpWidget(_avatars(images, [_b]));
      // The provisional robot of the new seed until it is drawn, never the image of the old one.
      expect(find.byType(RawImage), findsNothing);
      await _drawn(tester, images);
      final second = tester.widget<RawImage>(find.byType(RawImage)).image;
      expect(identical(first, second), isFalse);
      expect(port.asked.map((a) => a.$1), [_a, _b]);
    });
  });

  group('RobotAvatarImages', () {
    testWidgets('draws at most `concurrency` at a time, in the order asked', (
      tester,
    ) async {
      final port = _RecordingPort(waits: true);
      final images = RobotAvatarImages(port, concurrency: 1);
      await tester.pumpWidget(_avatars(images, [_a, _b, _c]));
      expect(port.asked.map((a) => a.$1), [_a]);

      port.answer(_a, RobotAvatarResolution.large);
      await _until(tester, () => port.asked.length == 2);
      expect(port.asked.map((a) => a.$1), [_a, _b]);
      expect(find.byType(RawImage), findsOneWidget);
      port.answer(_b, RobotAvatarResolution.large);
      await _until(tester, () => port.asked.length == 3);
      port.answer(_c, RobotAvatarResolution.large);
      await _drawn(tester, images);
      expect(find.byType(RawImage), findsNWidgets(3));
    });

    testWidgets('a drawing no avatar waits for any more is dropped', (
      tester,
    ) async {
      final port = _RecordingPort(waits: true);
      final images = RobotAvatarImages(port, concurrency: 1);
      await tester.pumpWidget(_avatars(images, [_a, _b]));
      expect(port.asked.map((a) => a.$1), [_a]);

      // The screen is left: the drawing of _b, not started, is withdrawn; the one of _a, running, ends and is kept.
      await tester.pumpWidget(const SizedBox());
      port.answer(_a, RobotAvatarResolution.large);
      await _until(tester, () => !images.isDrawing);
      expect(port.asked.map((a) => a.$1), [_a]);
      expect(images.cached(_a, RobotAvatarResolution.large), isNotNull);
      expect(images.cached(_b, RobotAvatarResolution.large), isNull);
    });

    testWidgets('keeps the `capacity` images used last', (tester) async {
      final port = _RecordingPort();
      final images = RobotAvatarImages(port, capacity: 2);
      await tester.pumpWidget(_avatars(images, [_a, _b]));
      await _drawn(tester, images);
      // _a used again: _b is now the oldest, and goes when _c comes.
      expect(images.cached(_a, RobotAvatarResolution.large), isNotNull);
      await tester.pumpWidget(_avatars(images, [_c]));
      await _drawn(tester, images);

      expect(images.cached(_c, RobotAvatarResolution.large), isNotNull);
      expect(images.cached(_a, RobotAvatarResolution.large), isNotNull);
      expect(images.cached(_b, RobotAvatarResolution.large), isNull);
      // The two resolutions of a robot are two images.
      expect(images.cached(_a, RobotAvatarResolution.small), isNull);
    });

    test('draws nothing when nothing is asked', () {
      expect(RobotAvatarImages(_RecordingPort()).isDrawing, isFalse);
    });
  });
}
