import 'dart:async';
import 'dart:ui' show FlutterView;

import 'package:flutter/gestures.dart' show HitTestResult;
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// What [MovedTapGuard] gives its builder: [onTap] wrapped so that a tap is ignored while the guarded widget has just moved; `null` stays `null`.
typedef GuardedTap = VoidCallback? Function(VoidCallback? onTap);

/// A guard for a button whose tap matters (« Pay », « Continue » before a take, since #283 the « Confirm » of the buyer's dialog « Confirm … sent », the declaration that the fiat was sent, since #293 the « Confirm » of the seller's dialog « Confirm … received », which releases the escrow, and since #298 the button that goes on of the dialogs a second tap on the button that opened them can reach as they open (« Confirm Cancel » at 6 and 7, which loses the bond, « Confirm cancellation », « Ask for Cancel » or « Accept Cancelation », « Renew anyway »), and since #301 « Agree and open dispute »; the payout's « Submit », « Generate Invoice », the chat step's « Confirm … sent », « Take Order » and « Create order » have no guard of a move, the first three because the user's own gestures move them just before their natural tap (review of #283, C2), while all but « Generate Invoice » are guarded at a return to the foreground only ([armsOnMove] `false` with [armsOnResume]): the chat step's « Confirm … sent » and « Take Order » since #299's follow-ups, « Create order » and the payout's « Submit » since #421): when the layout moves it (something above it or around it grows, shrinks, appears or goes, as an alert of the screen that comes or goes, or « Retry » that brings its answer), a tap on it is ignored for [afterMove], since it was aimed at what stood there a moment before (« Show details », « Go back »; security review of #268, C1 and C2). It is no lock: the button stays drawn and enabled, nothing is refused or announced, and the next tap after the delay goes through; each new move starts the delay again.
///
/// Its place is measured after every frame on the screen with the scroll offsets of every [Scrollable] around it added back, so that scrolling (by the user, between tabs, or by the screen bringing the button into view) does not set it off, while a move of the layout does. Android's stretch at the end of a scroll (`StretchingOverscrollIndicator`) is no scroll: it moves the content under the button for real while the scroll offset stays at its end, so that a fling that hits the end of a list sets it off (« Pay » ignores taps for about a second after a fling that hits the page's end, and a seller's dialog taller than the screen, flung to its end, ignores « Confirm » for about 0.6 s; functional review of #296, C1 and R1), which is the safe side: the stretch does move « Go back » and « Confirm », stacked 8 points apart. When it appears (the confirmation opened, the dialog opened, the card built anew as when the tab « Contract » is shown again), its first measure starts the delay too ([armsWhenShown]): a tap on a button that appeared less than [afterMove] ago is ignored, since a tap meant for a button just shown, whose amounts are still to read, is no ordinary gesture, while a second tap at the same place, aimed at what stood there (« Pay with this wallet » where « Pay » is brought into view), is (security review of #291, B1). A button that something drawn over it hid from the finger (a dialog's barrier, a sheet, a page pushed over its screen, on whatever navigator) and that a tap reaches again is shown again, and starts the delay too, whether it was built, moved or left in place meanwhile: the tap that closed what covered it may come twice, the second aimed at what stood there (#294). Its delay is a [Timer], so that tests advance it with `tester.pump(duration)`.
///
/// Its place on the screen alone is measured too, for the one move the first measure does not see, where the scroll offset changes with the layout by as much: the page scrolled to its end whose content under the button shrinks (« Hide details » under « Pay », a line under the card that goes) or whose viewport grows (the keyboard or a system bar that goes, a rotation) is brought back to its new end by the layout, so that everything above moves down on the screen and nothing moves in the content (#267, #288). A move on the screen sets it off when the scrolls told since the last measure do not explain it: a scroll, whether by a finger, a fling, an animation or a jump (`ensureVisible` when the confirmation opens), tells the position's listeners, each of which moves the button on the screen by as much against the scroll, and a bring back by the layout (`ScrollPosition.correctPixels`) tells nobody, so that a jump in the very frame the page is brought back, which moves it by the sum of both, sets it off too (#419); while a finger holds the page, or a scroll runs, nothing is compared on the screen.
class MovedTapGuard extends StatefulWidget {
  final Widget Function(BuildContext context, GuardedTap guard) builder;

  /// Whether its first measure starts the delay, a tap on the button just shown being ignored (security review of #291, B1), and whether a tap that reaches it again after something drawn over it hid it starts the delay too (#294). Every guard of the app arms so since #319: « Continue » of the page before a take, which did not (a tap repeated after the robot's read could reach it at 320 × 640, text ×3, and send the take for a key of the wallet's words), is gone, and « Continue » of the dialog before the take arms when shown.
  final bool armsWhenShown;

  /// Whether a return of the app to the foreground (from `inactive` or `hidden` to `resumed`: the notification shade, a permission dialog or the app switcher closed over it) starts the delay too, a tap on the button in the [afterMove] that follow being ignored: Flutter filters no tap at that return, so that a double tap that closes a system window could land its second tap on the button, aimed at what stood there (#299). For the buttons of money only, decided on 2026-12-10 and, for the follow-ups of its review, on 2026-12-11 (a button that sends the take or the make, confirms a step of the trade or loses the bond): « Pay » (bond, escrow), « Take Order », « Create order » of the create form (since #421: its one tap sends the make with a key of the wallet's words or for a renewal; guarded whatever the press turns out to open, and while the same button reads « Submit »), the buyer's « Submit » of the payout (since #421), « Continue » of the dialog before a take, « Done » of « Store your garage key », the buyer's « Confirm » of « Confirm … sent », the seller's « Confirm » of « Confirm … received », « Agree and open dispute » and « Confirm Cancel » at 6 and 7; every other guard keeps a tap at once after such a return (#291), and « Confirm » of the dialog that undoes « fiat sent », which undoes a step rather than confirming one and is enabled only after 60 s, is left outside the rule (#421).
  final bool armsOnResume;

  /// Whether the layout is watched at all: a move, the button's first showing ([armsWhenShown]) and its showing again from under what covered it start the delay. `false` for a button that had no such guard before #299 and is guarded at a return to the foreground only ([armsOnResume]): « Take Order », and the buyer's « Confirm » of « Confirm … sent » without its lines (review of #299's first pull request, C1 and C3), « Create order » and the buyer's « Submit » of the payout, whose guard of a move the review of #283 (C2) refused (#421); nothing is then measured after each frame.
  final bool armsOnMove;

  const MovedTapGuard({
    super.key,
    required this.builder,
    this.armsWhenShown = true,
    this.armsOnResume = false,
    this.armsOnMove = true,
  });

  /// How long a tap is ignored after a move: long enough for a tap aimed at what was there before the move, short enough that a second tap, aimed at the button now in view, pays.
  static const afterMove = Duration(milliseconds: 700);

  @override
  State<MovedTapGuard> createState() => _MovedTapGuardState();
}

class _MovedTapGuardState extends State<MovedTapGuard> {
  /// The place of the guarded widget in the scrolled content at the last measure made; `null` before its first measure.
  Offset? _place;

  /// The place of the guarded widget on the screen at the last measure made; `null` before its first measure.
  Offset? _onScreen;
  Timer? _moved;

  /// The scroll positions around the guarded widget, each with its listener: each tells its listeners when it scrolls.
  Map<ScrollPosition, VoidCallback> _positions = const {};

  /// The scroll offset of each position around as the last measure or the last scroll it told left it: a change since that no listener heard is the layout's (`ScrollPosition.correctPixels`, #419).
  final Map<ScrollPosition, double> _pixels = {};

  /// The move on the screen that the scrolls told since the last measure explain, the content moving against each scroll by as much: what is left of a move on the screen beyond it is the layout's (#419).
  var _told = Offset.zero;

  /// Whether a position around scrolled after this frame's layout and before this frame's measure (from another callback after the frame, as `ensureVisible` when the confirmation opens): the screen shows that scroll only at the next frame, so this measure would add the new scroll offset to the place on the screen before it; it is skipped, the next one recording.
  var _stale = false;

  /// The time stamp of the frame of the last measure, to tell a scroll after the layout that came before this frame's measure from one that came after it.
  Duration? _measuredAt;

  /// Whether a tap reached the guarded widget at the last measure that could tell (part of it in view): `false` while something drawn over it takes that tap, `null` before such a measure (#294).
  bool? _reachable;

  /// The view the guarded widget is drawn in, where a tap is tried.
  FlutterView? _view;

  /// Told of the app's return to the foreground, while [MovedTapGuard.armsOnResume] (#299).
  AppLifecycleListener? _lifecycle;

  @override
  void initState() {
    super.initState();
    _watch();
    _followLifecycle();
  }

  @override
  void didUpdateWidget(MovedTapGuard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.armsOnResume != widget.armsOnResume) _followLifecycle();
  }

  /// Listens to the app's lifecycle while [MovedTapGuard.armsOnResume], and no longer otherwise. `onResume` is the step from `inactive` to `resumed`: the binding fills in the steps the engine skips before it tells the listeners (`ServicesBinding._generateStateTransitions`, so that from `hidden` the step to `inactive` comes first), and the listener only asserts that each step it is told follows the last, so that every return to the foreground goes through `onResume`. A test that hands the states to its binding itself (`handleAppLifecycleStateChanged`) skips that filling in, and must go through each step.
  void _followLifecycle() {
    _lifecycle?.dispose();
    _lifecycle = widget.armsOnResume
        ? AppLifecycleListener(onResume: _arm)
        : null;
  }

  /// Starts the delay: a tap in the [MovedTapGuard.afterMove] that follow is ignored.
  void _arm() {
    _moved?.cancel();
    _moved = Timer(MovedTapGuard.afterMove, () {});
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Listened to from the first frame: a scroll after that frame's layout, before the first measure, makes that measure stale.
    _listenTo(_positionsNow());
    _view = View.maybeOf(context);
  }

  @override
  void dispose() {
    _lifecycle?.dispose();
    _moved?.cancel();
    _listenTo(const []);
    super.dispose();
  }

  /// [position] scrolled: its scroll is added to [_told].
  void _onScroll(ScrollPosition position) {
    final scheduler = SchedulerBinding.instance;
    if (scheduler.schedulerPhase == SchedulerPhase.postFrameCallbacks &&
        _measuredAt != scheduler.currentSystemFrameTimeStamp) {
      // This frame's layout is on the screen and its measure, now skipped, not made: a move of that layout no scroll told (the page brought back to its end by the keyboard that closes) is seen now, before this scroll is added, or never (#419).
      if (!_stale) _checkBeforeScroll();
      _stale = true;
    }
    if (!position.hasPixels) return;
    final pixels = position.pixels;
    if (_pixels[position] case final last?) {
      _told -= _alongAxis(position.axisDirection, pixels - last);
    }
    _pixels[position] = pixels;
  }

  /// Sets the guard off when the place on the screen this frame's layout gives is not the one of the last measure moved by the scrolls told since (#419).
  void _checkBeforeScroll() {
    final last = _onScreen;
    if (!widget.armsOnMove ||
        last == null ||
        _positions.keys.any((position) => position.isScrollingNotifier.value)) {
      return;
    }
    final onScreen = _onScreenNow();
    if (onScreen != null && _movedOnScreen(onScreen, last)) _arm();
  }

  /// Whether the guarded widget, at [onScreen] on the screen, moved from [last] by more than the scrolls told since explain.
  bool _movedOnScreen(Offset onScreen, Offset last) =>
      (onScreen - last - _told).distance > 0.5;

  /// Measures the place after each frame while mounted. A post-frame callback schedules no frame: nothing runs while the screen is still.
  void _watch() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!widget.armsOnMove) {
        // Nothing measured: should the layout be watched again, its next measure is a first one.
        _place = null;
        _onScreen = null;
        _reachable = null;
        _told = Offset.zero;
        _watch();
        return;
      }
      final positions = _positionsNow();
      _listenTo(positions);
      if (_stale) {
        // The scroll marked the layout dirty: the next frame comes, and its measure is compared with the last one.
        _stale = false;
      } else {
        _measure(positions);
        _measuredAt = SchedulerBinding.instance.currentSystemFrameTimeStamp;
      }
      _watch();
    });
  }

  /// Compares the places with those of the last measure, sets the guard off when one moved, and records them.
  void _measure(List<ScrollPosition> positions) {
    final scrolling = positions.any(
      (position) => position.isScrollingNotifier.value,
    );
    final onScreen = _onScreenNow();
    final place = _placeNow(onScreen, positions);
    if (onScreen == null || place == null) return;
    final last = _place;
    final lastOnScreen = _onScreen;
    final movedInContent = last != null && (place - last).distance > 0.5;
    // The page brought back by the layout (#288), whether or not a scroll told since moved it too (#419).
    final movedOnScreen =
        !scrolling &&
        lastOnScreen != null &&
        _movedOnScreen(onScreen, lastOnScreen);
    // Shown again: what was drawn over it no longer takes a tap there (#294). The tap is tried after every frame, a jump since the last measure included, whose layout this frame already shows, so that a jump in the very frame a dialog starts to close does not hide the uncovering for one more frame (#299). While a position around scrolls, only a tap that reaches the button is kept: a scrolling list may ignore the taps on its content (a finger, a fling, an animation; `Scrollable`), which is no cover, so that a tap that does not reach it then says nothing; but a scroll does not always ignore them (the settling after a jump, as a page view brought back to its page, or a bounce past an edge, take taps), so that a tap that reaches it always means it is shown (security review of #299, C1).
    final probe = _reachableNow(positions);
    final reachable = scrolling && probe != true ? null : probe;
    final uncovered = _reachable == false && reachable == true;
    if (reachable != null) _reachable = reachable;
    // Just appeared: the delay starts at its first measure (security review of #291, B1).
    if (((last == null || uncovered) && widget.armsWhenShown) ||
        movedInContent ||
        movedOnScreen) {
      _arm();
    }
    _place = place;
    _onScreen = onScreen;
    _told = Offset.zero;
    for (final position in positions) {
      if (position.hasPixels) _pixels[position] = position.pixels;
    }
  }

  /// Whether a tap at the middle of the guarded widget's part in view (on the screen and inside every [Scrollable] of [positions] around it) reaches it: `false` when something drawn over it takes that tap (a dialog's barrier, a sheet, a page pushed over its screen, on this navigator or another), `null` when no part of it is in view. A widget scrolled out of view and back is never taken for one covered, so that scrolling it away and back does not set the guard off.
  bool? _reachableNow(List<ScrollPosition> positions) {
    final box = context.findRenderObject();
    final view = _view;
    if (box is! RenderBox || !box.attached || !box.hasSize || view == null) {
      return null;
    }
    Rect onScreen(RenderBox of) => MatrixUtils.transformRect(
      of.getTransformTo(null),
      Offset.zero & of.size,
    );
    var shown = onScreen(
      box,
    ).intersect(Offset.zero & (view.physicalSize / view.devicePixelRatio));
    for (final position in positions) {
      final viewport = position.context.notificationContext?.findRenderObject();
      if (viewport is RenderBox && viewport.attached && viewport.hasSize) {
        shown = shown.intersect(onScreen(viewport));
      }
    }
    if (shown.isEmpty) return null;
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(result, shown.center, view.viewId);
    return result.path.any((entry) => identical(entry.target, box));
  }

  /// The positions of every [Scrollable] around the guarded widget, from the nearest.
  List<ScrollPosition> _positionsNow() => [
    for (
      var scrollable = Scrollable.maybeOf(context);
      scrollable != null;
      scrollable = Scrollable.maybeOf(scrollable.context)
    )
      scrollable.position,
  ];

  /// Listens to [positions], and no longer to those around before that are gone.
  void _listenTo(List<ScrollPosition> positions) {
    final listened = <ScrollPosition, VoidCallback>{};
    for (final MapEntry(key: position, value: listener) in _positions.entries) {
      if (positions.contains(position)) {
        listened[position] = listener;
      } else {
        position.removeListener(listener);
        _pixels.remove(position);
      }
    }
    for (final position in positions) {
      if (listened.containsKey(position)) continue;
      void listener() => _onScroll(position);
      position.addListener(listener);
      listened[position] = listener;
      if (position.hasPixels) _pixels[position] = position.pixels;
    }
    _positions = listened;
  }

  /// What a scroll offset of [scrolled] along [direction] adds back to a place on the screen: scrolling by d moves the content by d against the axis direction, so that a scroll told moves the guarded widget on the screen by minus this.
  static Offset _alongAxis(AxisDirection direction, double scrolled) =>
      switch (direction) {
        AxisDirection.down => Offset(0, scrolled),
        AxisDirection.up => Offset(0, -scrolled),
        AxisDirection.right => Offset(scrolled, 0),
        AxisDirection.left => Offset(-scrolled, 0),
      };

  /// The guarded widget's top left on the screen.
  Offset? _onScreenNow() {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero);
  }

  /// The guarded widget's top left on the screen ([onScreen]), with the scroll offset of every position of [positions] added back along its axis: a scroll (of the page, between tabs, of a nested list, or the screen bringing the button into view) leaves it unchanged, and a move of the layout changes it, whatever the structure of the page; a move the scroll offset follows by as much (content under the widget that shrinks at the page's end) leaves it unchanged too, the place on the screen seeing it (#267, #288).
  Offset? _placeNow(Offset? onScreen, List<ScrollPosition> positions) {
    if (onScreen == null) return null;
    var place = onScreen;
    for (final position in positions) {
      place += _alongAxis(
        position.axisDirection,
        position.hasPixels ? position.pixels : 0.0,
      );
    }
    return place;
  }

  VoidCallback? _guard(VoidCallback? onTap) => onTap == null
      ? null
      : () {
          // Just moved: the tap was aimed at what stood here before. Ignored, said nowhere; the button stays enabled.
          if (_moved?.isActive ?? false) return;
          onTap();
        };

  @override
  Widget build(BuildContext context) => widget.builder(context, _guard);
}
