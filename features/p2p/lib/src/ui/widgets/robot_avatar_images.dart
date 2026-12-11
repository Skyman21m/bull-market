import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bull_logger/bull_logger.dart';
import 'package:flutter/widgets.dart';

import '../../domain/robot_avatar_port.dart';

typedef _Key = ({String hashId, RobotAvatarResolution resolution});

/// The avatars of the robots, drawn by a [RobotAvatarPort] and kept in memory by hash id and resolution (#22).
///
/// A drawing is asked once for any number of avatars showing it; at most [concurrency] drawings run at a time, the others wait in the order asked, and one no avatar shows any more is dropped before it starts.
/// The [capacity] images drawn last stay in memory, so that a robot seen again shows at once; one dropped from memory is left to the garbage collector, an avatar still showing it keeping it alive.
/// Pixels that are not `side × side × 4` bytes are never handed to the engine, and whatever the port or the decoding throws, an [Error] included (a native library missing for an ABI), ends the drawing with `null`: the avatars keep the provisional robot, and the first such failure writes one line in the log, with the failure's type only, never the hash id (review of #22, a declared exception of rule 11 of AGENTS.md, so that an optional drawing never floods the log with unhandled errors).
final class RobotAvatarImages {
  final RobotAvatarPort _port;
  final int capacity;
  final int concurrency;

  RobotAvatarImages(this._port, {this.capacity = 128, this.concurrency = 2})
    : assert(capacity > 0 && concurrency > 0);

  static final RegExp _hashId = RegExp(r'^[0-9a-f]{64}$');

  /// The images drawn, the one used last at the end.
  final LinkedHashMap<_Key, ui.Image> _images = LinkedHashMap();

  /// The drawings asked and not ended, each with the avatars waiting for it.
  final Map<_Key, Set<void Function(ui.Image?)>> _waiting = {};

  /// The drawings asked and not started, in the order asked.
  final Queue<_Key> _queue = Queue();

  int _running = 0;

  /// Whether a drawing has failed already: only the first failure is written in the log.
  bool _failureLogged = false;

  /// Whether [seed] is a hash id, the only seed drawn: 64 lowercase hexadecimal characters.
  static bool isHashId(String seed) => _hashId.hasMatch(seed);

  /// The image of [hashId] at [resolution] when it is in memory.
  ui.Image? cached(String hashId, RobotAvatarResolution resolution) {
    final key = (hashId: hashId, resolution: resolution);
    final image = _images.remove(key);
    if (image != null) _images[key] = image;
    return image;
  }

  /// Asks for the image of [hashId] at [resolution]: [onDrawn] is called once, with the image, or with `null` when it cannot be drawn, unless the function returned is called first, which withdraws the request.
  ///
  /// A seed that is not a hash id is never drawn: [onDrawn] is not called.
  VoidCallback request(
    String hashId,
    RobotAvatarResolution resolution,
    void Function(ui.Image?) onDrawn,
  ) {
    if (!isHashId(hashId)) return () {};
    final key = (hashId: hashId, resolution: resolution);
    final listeners = _waiting[key];
    if (listeners == null) {
      _waiting[key] = {onDrawn};
      _drawings++;
      _queue.add(key);
      _pump();
    } else {
      listeners.add(onDrawn);
    }
    return () => _withdraw(key, onDrawn);
  }

  /// Whether a drawing is waiting or running.
  bool get isDrawing => _waiting.isNotEmpty;

  /// The drawings waiting or running, of every [RobotAvatarImages].
  static int _drawings = 0;

  /// Whether a drawing is waiting or running anywhere: the captures, which show the avatars drawn, let the real time pass until none is.
  @visibleForTesting
  static bool get anyDrawing => _drawings > 0;

  void _withdraw(_Key key, void Function(ui.Image?) onDrawn) {
    final listeners = _waiting[key];
    if (listeners == null || !listeners.remove(onDrawn)) return;
    if (listeners.isEmpty && _queue.remove(key)) {
      _waiting.remove(key);
      _drawings--;
    }
  }

  void _pump() {
    while (_running < concurrency && _queue.isNotEmpty) {
      unawaited(_draw(_queue.removeFirst()));
    }
  }

  Future<void> _draw(_Key key) async {
    _running++;
    ui.Image? image;
    try {
      final pixels = await _port.draw(key.hashId, key.resolution);
      if (pixels != null) {
        image = await _decode(pixels, key.resolution.pixels);
        if (image != null) {
          _images[key] = image;
          while (_images.length > capacity) {
            _images.remove(_images.keys.first);
          }
        }
      }
    } on Object catch (failure) {
      // The declared exception of the class's doc comment, an [Error] included: a drawing is optional, the provisional robot stays.
      if (!_failureLogged) {
        _failureLogged = true;
        log.warning(
          'P2P robot avatar: not drawn (${failure.runtimeType}), the provisional robot stays',
        );
      }
    } finally {
      _running--;
      final listeners = _waiting.remove(key) ?? const {};
      _drawings--;
      for (final onDrawn in listeners) {
        onDrawn(image);
      }
      _pump();
    }
  }

  /// [pixels] RGBA, [side] square, as an image; `null` when they are not `side × side × 4` bytes, which the engine is never given.
  static Future<ui.Image?> _decode(Uint8List pixels, int side) async {
    if (pixels.length != side * side * 4) return null;
    final buffer = await ui.ImmutableBuffer.fromUint8List(pixels);
    final descriptor = ui.ImageDescriptor.raw(
      buffer,
      width: side,
      height: side,
      pixelFormat: ui.PixelFormat.rgba8888,
    );
    final codec = await descriptor.instantiateCodec();
    try {
      return (await codec.getNextFrame()).image;
    } finally {
      codec.dispose();
      descriptor.dispose();
      buffer.dispose();
    }
  }
}

/// Lends the pages of the P2P tab their [RobotAvatarImages]: without it, as in a test that builds a screen alone, every avatar is the provisional one.
///
/// A bottom sheet or a dialog is a route of its own, built away from the page that opens it: one that shows an avatar is wrapped in the page's scope where it is opened, as the map's list of a group is (`MapChartView`).
class RobotAvatarScope extends InheritedWidget {
  final RobotAvatarImages images;

  const RobotAvatarScope({
    super.key,
    required this.images,
    required super.child,
  });

  static RobotAvatarImages? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<RobotAvatarScope>()?.images;

  @override
  bool updateShouldNotify(RobotAvatarScope oldWidget) =>
      images != oldWidget.images;
}
