import 'dart:ui' as ui;

import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';

import '../../domain/robot_avatar_port.dart';
import 'robot_avatar_images.dart';
import 'seed_hash.dart';

/// The avatar of a robot, the official client's (#22): drawn from its hash id by the `robohash` crate of RoboSats, at the [resolution] the official client uses on the same screen, and shown in a disc as it shows it.
///
/// Until it is drawn, and when it cannot be (a seed that is not a hash id, a failure, or no [RobotAvatarScope] above), the provisional avatar stands in its place: a robot drawn from the same seed, recognisable from one screen to the next, whose colours are those of the theme.
/// A coordinator has an avatar of its own, `CoordinatorAvatar`.
class RobotAvatar extends StatefulWidget {
  /// The robot's hash id: the coordinator's for a peer, the robot identity's for one's own.
  final String seed;
  final double size;

  /// The official client's resolution on this screen: [RobotAvatarResolution.large] in its book, its order page and its Garage, [RobotAvatarResolution.small] in its chat, its trade summary and its chart's bubble.
  final RobotAvatarResolution resolution;

  /// Whether the robot looks the other way, as the official client mirrors it in its book, its chart's bubble, its chat and its trade summary's maker (a `scaleX(-1)` of `RobotAvatar/index.tsx` or of its default class `flippedSmallAvatar`), and not on its order page, where the two cancel out, nor in its Garage.
  final bool mirrored;
  final String? semanticLabel;

  const RobotAvatar({
    super.key,
    required this.seed,
    required this.resolution,
    this.size = 40,
    this.mirrored = false,
    this.semanticLabel,
  });

  @override
  State<RobotAvatar> createState() => _RobotAvatarState();
}

class _RobotAvatarState extends State<RobotAvatar> {
  RobotAvatarImages? _images;
  ui.Image? _image;
  VoidCallback? _withdraw;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final images = RobotAvatarScope.of(context);
    if (!identical(images, _images)) {
      _images = images;
      _ask();
    }
  }

  @override
  void didUpdateWidget(RobotAvatar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.seed != widget.seed ||
        oldWidget.resolution != widget.resolution) {
      _ask();
    }
  }

  @override
  void dispose() {
    _withdraw?.call();
    super.dispose();
  }

  /// Shows the image of the seed when it is in memory, and asks for it otherwise.
  void _ask() {
    _withdraw?.call();
    _withdraw = null;
    final images = _images;
    _image = images?.cached(widget.seed, widget.resolution);
    if (images == null || _image != null) return;
    final seed = widget.seed;
    final resolution = widget.resolution;
    _withdraw = images.request(seed, resolution, (image) {
      _withdraw = null;
      if (!mounted || image == null) return;
      if (widget.seed != seed || widget.resolution != resolution) return;
      setState(() => _image = image);
    });
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    return Semantics(
      label: widget.semanticLabel,
      image: widget.semanticLabel != null,
      child: SizedBox.square(
        dimension: widget.size,
        child: image != null
            ? ClipOval(
                child: Transform.flip(
                  flipX: widget.mirrored,
                  child: RawImage(
                    image: image,
                    width: widget.size,
                    height: widget.size,
                    fit: BoxFit.cover,
                    filterQuality: FilterQuality.medium,
                  ),
                ),
              )
            : _ProvisionalRobot(seed: widget.seed),
      ),
    );
  }
}

/// The provisional avatar, drawn from the seed with the colours of the theme: the robots differ by colour, head, eyes, antennas and mouth.
class _ProvisionalRobot extends StatelessWidget {
  final String seed;

  const _ProvisionalRobot({required this.seed});

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final palette = [
      colors.info,
      colors.success,
      colors.tertiary,
      colors.primary,
      colors.bitcoinOrange,
      colors.secondary,
      colors.onSurfaceVariant,
    ];
    final hash = seedHash(seed);
    final body = hash % palette.length;
    // The background never takes the colour of the body.
    final background =
        (body + 1 + (hash >> 3) % (palette.length - 1)) % palette.length;
    return CustomPaint(
      painter: _RobotPainter(
        background: Color.alphaBlend(
          palette[background].withValues(alpha: 0.28),
          colors.surface,
        ),
        body: palette[body],
        features: colors.background,
        antenna: colors.bitcoinOrange,
        roundHead: (hash >> 6) & 1 == 1,
        squareEyes: (hash >> 7) & 1 == 1,
        twoAntennas: (hash >> 8) & 1 == 1,
        grilleMouth: (hash >> 9) & 1 == 1,
        eyeOffset: 0.32 + ((hash >> 10) % 6) / 100,
      ),
    );
  }
}

class _RobotPainter extends CustomPainter {
  final Color background;
  final Color body;
  final Color features;
  final Color antenna;
  final bool roundHead;
  final bool squareEyes;
  final bool twoAntennas;
  final bool grilleMouth;
  final double eyeOffset;

  const _RobotPainter({
    required this.background,
    required this.body,
    required this.features,
    required this.antenna,
    required this.roundHead,
    required this.squareEyes,
    required this.twoAntennas,
    required this.grilleMouth,
    required this.eyeOffset,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width;
    final center = Offset(s / 2, s / 2);
    canvas
      ..save()
      ..clipPath(
        Path()..addOval(Rect.fromCircle(center: center, radius: s / 2)),
      )
      ..drawRect(Offset.zero & size, Paint()..color = background);
    final bodyPaint = Paint()..color = body;
    final antennaPaint = Paint()..color = antenna;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(0.24 * s, 0.30 * s, 0.52 * s, 0.46 * s),
        Radius.circular((roundHead ? 0.18 : 0.04) * s),
      ),
      bodyPaint,
    );
    for (final x in twoAntennas ? [0.34, 0.62] : [0.46]) {
      canvas
        ..drawRect(
          Rect.fromLTWH(x * s, 0.16 * s, 0.06 * s, 0.14 * s),
          bodyPaint,
        )
        ..drawCircle(Offset((x + 0.03) * s, 0.14 * s), 0.05 * s, antennaPaint);
    }
    final featurePaint = Paint()..color = features;
    for (final x in [eyeOffset, 1 - eyeOffset]) {
      if (squareEyes) {
        canvas.drawRect(
          Rect.fromCenter(
            center: Offset(x * s, 0.48 * s),
            width: 0.11 * s,
            height: 0.11 * s,
          ),
          featurePaint,
        );
      } else {
        canvas.drawCircle(Offset(x * s, 0.48 * s), 0.06 * s, featurePaint);
      }
    }
    if (grilleMouth) {
      for (final x in [0.38, 0.47, 0.56]) {
        canvas.drawRect(
          Rect.fromLTWH(x * s, 0.60 * s, 0.06 * s, 0.08 * s),
          featurePaint,
        );
      }
    } else {
      canvas.drawRect(
        Rect.fromLTWH(0.36 * s, 0.62 * s, 0.28 * s, 0.05 * s),
        featurePaint,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_RobotPainter old) =>
      old.background != background ||
      old.body != body ||
      old.features != features ||
      old.antenna != antenna ||
      old.roundHead != roundHead ||
      old.squareEyes != squareEyes ||
      old.twoAntennas != twoAntennas ||
      old.grilleMouth != grilleMouth ||
      old.eyeOffset != eyeOffset;
}
