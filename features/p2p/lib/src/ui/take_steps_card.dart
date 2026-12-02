import 'dart:async';

import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../generated/l10n/p2p_localizations.dart';
import '../domain/trade/trade_take.dart';
import '../presentation/take_order_cubit.dart';
import '../presentation/trade_l10n.dart';

/// Where a take stands in the four rows of [TakeStepsCard] (#330): the order checked with the coordinator, the robot built, the order read by the robot (the price compared with the Bull wallet's meanwhile, which has no row of its own), the take sent.
///
/// A row is done, runs, or is to come: the rows before [done] are done, [running] runs, the others are to come; never more than one row runs, and a row that runs is never also done.
@immutable
final class TakeStepRows {
  /// The four rows, in their order.
  static const steps = [
    TakeStep.checkingOrder,
    TakeStep.creatingRobot,
    TakeStep.readingOrder,
    TakeStep.sendingTake,
  ];

  /// The row that runs, `null` when none does (the read waits for the user).
  final int? running;

  /// How many rows, from the first, are done.
  final int done;

  /// Whether the third row runs as the confirmation's read again of the order (« Your robot is reading the order again »), rather than the first read.
  final bool readAgain;

  /// Whether the step that runs has run for a while: « Still waiting for … » under the rows.
  final bool slow;

  /// Whether the order is read again because the confirmation found it changed: « The order changed. » above the rows.
  final bool changed;

  const TakeStepRows._({
    required this.running,
    required this.done,
    this.readAgain = false,
    this.slow = false,
    this.changed = false,
  });

  /// The rows of [state], `null` when no take runs ([TakeIdle]: « Take Order » is shown).
  ///
  /// - While the order is read ([TakePreparing]), the row of its step runs, those before it are done: a robot kept from a read given up (#324) builds nothing, its row to come until the order is read, then done, the robot being there.
  /// - While the read waits for the user ([TakeReady]: the dialog before the take, « Store your garage key »), the first three rows are done and none runs; while « Retry » reads the Bull wallet's price again ([TakePriceReading]), the third row, during which the price is compared, runs again, its first line, those before it done (#338).
  /// - While the take is confirmed ([TakeConfirming]), the third row runs again while the robot reads the order again, said so, then the fourth while the take is sent.
  /// - Once the take is sent ([TakeSent] with its read), the fourth row runs until the trade's screen is shown, as « Take Order » stayed busy then.
  /// - An open trade of the order found on this device ([TakeSent] without a read, `TakeOrderAlreadyTraded`): no take is sent, its trade is opened; the rows [before] stay as they were shown, none running (#330, functional review of PR 336, R6).
  static TakeStepRows? of(TakeOrderState state, {TakeStepRows? before}) =>
      switch (state) {
        TakeIdle() => null,
        TakePreparing(:final step, :final slow, :final changed) => _at(
          step ?? TakeStep.checkingOrder,
          slow: slow,
          changed: changed,
        ),
        TakeReady(price: TakePriceReading()) => _at(
          TakeStep.readingOrder,
          slow: false,
          changed: false,
        ),
        TakeReady() => const TakeStepRows._(running: null, done: 3),
        TakeConfirming(:final step, :final slow) => _at(
          step ?? TakeStep.readingOrderAgain,
          slow: slow,
          changed: false,
        ),
        TakeSent(prepared: null) => TakeStepRows._(
          running: null,
          done: before?.done ?? 0,
        ),
        TakeSent() => const TakeStepRows._(running: 3, done: 3),
      };

  static TakeStepRows _at(
    TakeStep step, {
    required bool slow,
    required bool changed,
  }) {
    final row = switch (step) {
      TakeStep.checkingOrder => 0,
      TakeStep.creatingRobot => 1,
      TakeStep.readingOrder || TakeStep.readingOrderAgain => 2,
      TakeStep.sendingTake => 3,
    };
    return TakeStepRows._(
      running: row,
      done: row,
      readAgain: step == TakeStep.readingOrderAgain,
      slow: slow,
      changed: changed,
    );
  }

  /// What row [index] shows.
  TakeStepMark markOf(int index) => index == running
      ? TakeStepMark.running
      : index < done
      ? TakeStepMark.done
      : TakeStepMark.toCome;

  @override
  bool operator ==(Object other) =>
      other is TakeStepRows &&
      other.running == running &&
      other.done == done &&
      other.readAgain == readAgain &&
      other.slow == slow &&
      other.changed == changed;

  @override
  int get hashCode => Object.hash(running, done, readAgain, slow, changed);

  @override
  String toString() =>
      'TakeStepRows(running: $running, done: $done, readAgain: $readAgain, slow: $slow, changed: $changed)';
}

/// What a row of [TakeStepsCard] shows.
enum TakeStepMark {
  /// A tick, the text muted.
  done,

  /// A spinner, the text bold: read out when it starts.
  running,

  /// An empty circle, the text dimmed.
  toCome,
}

/// The steps of a take while it runs, in place of « Take Order » (#330, decided on 2026-12-01, on mock-ups: the list of the steps): a tick for each step done, a spinner on the step that runs, the steps to come dimmed; « The order changed. » above them while the order is read again for that reason, « Still waiting for … » under them after 30 s. No new text: the steps' own lines, as the wait said them under « Take Order » before; nothing to press, no way to give up but leaving the page, as before.
///
/// The page scrolls by itself to show the card when it appears, at once, its end at the bottom of the view, then the step that runs at the top should the card be taller than the view (a large text on a small phone); and again at each change of the card (a step, a line added) while the user has not scrolled the page since it appeared. Never against the user: once the user scrolled the page, the card is left where the user put it. At once, without an animation: a finger that taps again, as a finger on a page that scrolls does, would stop it half way.
///
/// A screen reader hears what it heard of the wait before: « Take Order » in progress, and the step that runs, each read out when it starts; a step done or to come is never said to run.
class TakeStepsCard extends StatefulWidget {
  final TakeStepRows rows;

  /// The coordinator's name, as the steps' lines say it.
  final String coordinator;

  const TakeStepsCard({
    super.key,
    required this.rows,
    required this.coordinator,
  });

  /// The row of [index], from 0.
  static ValueKey<String> rowKey(int index) => ValueKey('take-step-row-$index');

  /// Whether the card that [key] holds is shown and the page still follows it: the user has not scrolled the page since it appeared.
  static bool follows(GlobalKey key) => switch (key.currentState) {
    final _TakeStepsCardState card => card._follow,
    _ => false,
  };

  /// Where the row that runs stands on the screen now, in the card that [key] holds: `null` when none runs, when it is not laid out, or when the card is kept alive out of the page's view (#337).
  static Rect? runningAt(GlobalKey key) => switch (key.currentState) {
    final _TakeStepsCardState card => switch (card._runningKey.currentContext
        ?.findRenderObject()) {
      final RenderBox box when box.attached && box.hasSize =>
        switch (box.localToGlobal(Offset.zero) & box.size) {
          final rect when rect.isFinite => rect,
          _ => null,
        },
      _ => null,
    },
    _ => null,
  };

  @override
  State<TakeStepsCard> createState() => _TakeStepsCardState();
}

class _TakeStepsCardState extends State<TakeStepsCard> {
  /// The row that runs, brought into view should the card be taller than the view.
  final _runningKey = GlobalKey();

  /// The page that scrolls the card, listened to from the card's first frame.
  ScrollPosition? _page;

  /// Whether the page still follows the card: until the user scrolls it.
  bool _follow = true;

  @override
  void initState() {
    super.initState();
    // Shown at the press of « Take Order », where the user is: brought into view.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _page = Scrollable.maybeOf(context)?.position?..addListener(_moved);
      _reveal();
    });
  }

  @override
  void didUpdateWidget(TakeStepsCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.rows != oldWidget.rows) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
    }
  }

  @override
  void dispose() {
    _page?.removeListener(_moved);
    super.dispose();
  }

  /// The page moved: by the user's own scroll, the card is no longer followed; by the app (a reveal, the view resized), it still is.
  void _moved() {
    if (_page?.userScrollDirection case final direction?
        when direction != ScrollDirection.idle) {
      _follow = false;
    }
  }

  /// The card's end brought to the bottom of the view, if it is below it, then the row that runs to the top, if it is above it; at once, never once the user scrolled.
  void _reveal() {
    if (!mounted || !_follow) return;
    unawaited(
      Scrollable.ensureVisible(
        context,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      ),
    );
    if (_runningKey.currentContext case final running?) {
      unawaited(
        Scrollable.ensureVisible(
          running,
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final styles = Theme.of(context).textTheme;
    final l10n = P2pLocalizations.of(context);
    final rows = widget.rows;
    return Container(
      padding: const EdgeInsets.all(BullSpacing.md),
      decoration: BoxDecoration(
        color: colors.surfaceContainer,
        borderRadius: BorderRadius.circular(BullRadius.xxs),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          // The confirmation found the order changed: read again, said at once.
          if (rows.changed) ...[
            _Said(
              l10n.p2pTakeOrderChangedRead,
              style: styles.bodyMedium?.copyWith(color: colors.text),
            ),
            const Gap(BullSpacing.md),
          ],
          for (final (index, step) in TakeStepRows.steps.indexed) ...[
            if (index > 0) const Gap(BullSpacing.sm),
            _Row(
              key: TakeStepsCard.rowKey(index),
              runningKey: _runningKey,
              mark: rows.markOf(index),
              text:
                  (index == 2 &&
                              rows.readAgain &&
                              rows.markOf(index) == TakeStepMark.running
                          ? TakeStep.readingOrderAgain
                          : step)
                      .toText(context, coordinator: widget.coordinator),
            ),
          ],
          if (rows.slow) ...[
            const Gap(BullSpacing.md),
            _Said(
              l10n.p2pRobotStillWaiting(widget.coordinator),
              style: styles.bodyMedium?.copyWith(color: colors.textMuted),
            ),
          ],
        ],
      ),
    );
  }
}

/// A row of the card: its mark, then its step's line, which wraps at any text size.
class _Row extends StatelessWidget {
  final TakeStepMark mark;
  final String text;

  /// Given to the row while it runs, for the page to bring it into view.
  final GlobalKey runningKey;

  const _Row({
    super.key,
    required this.mark,
    required this.text,
    required this.runningKey,
  });

  /// The side of a row's mark.
  static const double _mark = 20;

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final l10n = P2pLocalizations.of(context);
    final running = mark == TakeStepMark.running;
    final Widget lead = switch (mark) {
      TakeStepMark.done => Icon(
        Icons.check_circle,
        size: _mark,
        color: colors.primary,
      ),
      // What a screen reader says of the take while it runs: « Take Order », in progress, as the bar under the button said it.
      TakeStepMark.running => Semantics(
        container: true,
        liveRegion: true,
        child: Padding(
          padding: const EdgeInsets.all(2),
          child: SizedBox.square(
            dimension: _mark - 4,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: colors.primary,
              backgroundColor: colors.primary.withAlpha(60),
              semanticsLabel: l10n.p2pTakeOrder,
            ),
          ),
        ),
      ),
      TakeStepMark.toCome => Icon(
        Icons.radio_button_unchecked,
        size: _mark,
        color: colors.textMuted.withAlpha(110),
      ),
    };
    return Row(
      key: running ? runningKey : null,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: SizedBox(width: _mark, child: lead),
        ),
        const Gap(BullSpacing.sm),
        Expanded(
          // The line of the step that runs is read out when it starts; a step done or to come is a line among others, never said to run.
          child: Semantics(
            container: true,
            liveRegion: running,
            child: Text(
              text,
              style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                color: switch (mark) {
                  TakeStepMark.running => colors.text,
                  TakeStepMark.done => colors.textMuted,
                  TakeStepMark.toCome => colors.textMuted.withAlpha(120),
                },
                fontWeight: running ? FontWeight.w600 : null,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// A line of the card besides the steps, read out when it appears.
class _Said extends StatelessWidget {
  final String text;
  final TextStyle? style;

  const _Said(this.text, {required this.style});

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    liveRegion: true,
    child: Text(text, style: style),
  );
}
