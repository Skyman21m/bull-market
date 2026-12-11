import 'dart:async';

import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:robosats/robosats.dart';

import '../../generated/l10n/p2p_localizations.dart';
import '../domain/shown_text.dart';
import '../domain/taker_estimate.dart';
import '../domain/trade/make_price_check.dart';
import '../domain/trade/take_changes.dart';
import '../domain/trade/taken_price_check.dart';
import '../domain/trade/trade_take.dart';
import '../domain/trade/trade_tolerances.dart';
import '../presentation/coordinator_text.dart';
import '../presentation/p2p_formats.dart';
import '../presentation/take_order_cubit.dart';
import 'widgets/detail_toggle.dart';
import 'widgets/moved_tap_guard.dart';
import 'widgets/order_detail_row.dart';
import 'widgets/price_check_lines.dart';
import 'widgets/trade_button.dart';
import 'widgets/word_fit_text.dart';

/// What the user reads before a take, when there is something to read (#319, decided on 2026-11-28, on mock-ups: form « C »): a dialog over the order page, in the shape of the reference's « Order description » (`components/Dialogs/OrderDescription.tsx` at commit ff1998c, opened by `OrderDetails/TakeButton.tsx:138-144` only when the order has a description), which shows only what is new, then « Continue » and « Go back ».
///
/// « Continue » above « Go back », which is at the very bottom (security review of #319, C4). In this order: the comparison with the Bull wallet's price (#249: the red alert in two lines with its figures, « Price not checked » with « Retry », « Price not usable » without it, in red (#270, Q9), or the grey « not quoted » line; the explanation of an alert folded behind « Show details »), then « The order changed. » with each term changed, its old value struck through and its new one in the warning colour ([TakeChange]), then the maker's description, neutral, in a frame of its own so that it is never read as a line of the app, an old description struck through in « The order changed. » in its frame too (#270, Q10). Its title is the reference's « Order description » when the description is alone, « Before taking the order » otherwise; the description alone is the reference's dialog, its words only.
///
/// « Continue » pops `true`; « Go back », a tap outside or a system back pops `false` (the page then abandons the read). « Continue » waits while « Retry » reads the Bull wallet's price, and a tap on it is ignored for a moment just after the dialog appears, a line moved it, or a new comparison came ([MovedTapGuard]): a line can still come after it opens, the answer of « Retry ». The dialog follows the take's state while it is open, and closes as gone back should the read it was opened on no longer be the one ready.
class TakeReadDialog extends StatelessWidget {
  /// The read the dialog was opened on.
  final PreparedTake prepared;

  /// The order as the page showed it, and the taker fee the page counted its sats with (0 while it is not known, as the reference counts it): the old values of a change found at the first read.
  final PublicOrder order;
  final double takerFee;
  final DateTime Function() now;

  /// Where « Take Order » stood on the screen when it was pressed, `null` when it was not laid out: « Continue » never takes a tap that touched down there ([continueTakes], security review of #319, C4).
  final Rect? takeOrderAt;

  /// Where the steps of the take stood on the screen when the dialog opened, in place of « Take Order » (#330), `null` when they were not laid out: « Continue » does not take a tap that touched down there either, while it keeps a way out ([continueTakes]).
  final Rect? stepsAt;

  const TakeReadDialog({
    super.key,
    required this.prepared,
    required this.order,
    required this.takerFee,
    required this.now,
    this.takeOrderAt,
    this.stepsAt,
  });

  /// The smallest height of a target the app's buttons give, the band of « Continue » left outside where « Take Order » stood for the rule to hold ([continueTakes]).
  static const double minTarget = kMinInteractiveDimension;

  /// The smallest height the content keeps above « Continue » and « Go back » while they stay in view: two of the app's targets, room for a few lines at a large text. Under it, as in a landscape view with a large text, the buttons scroll with the content (#328).
  static const double minContent = 2 * minTarget;

  /// Whether « Continue », at [button] on the screen, takes a press while the fingers on it touched down at [downs] (none for a press with no touch: a screen reader's action, a key), « Take Order » having stood at [takeOrderAt] when it was pressed and the steps of the take at [stepsAt] when the dialog opened (security review of #319, C4; #330).
  ///
  /// The rule is a place, never a time: a tap is not taken while any finger on « Continue » touched down in the place kept, whatever the size of the screen and of the text, the language and the rhythm of the taps, since a finger that taps again where it pressed « Take Order » while the order is read has read nothing of the dialog; a second finger put elsewhere on « Continue » does not lift it (#328). A press with no touch, from a screen reader or a key, is always taken: it is aimed at « Continue » itself.
  /// The place kept (#330): the steps stand in place of « Take Order » from its press, taller than it, and the page scrolls under the finger to show them; the finger stays where it pressed « Take Order ». The place is the smallest rectangle that holds both [takeOrderAt] and [stepsAt]; where it would leave « Continue » no way out, [takeOrderAt] alone, the place of the finger; where that too would leave none, no place, as before. Either one alone when the other is `null`.
  /// No dead end: a place is kept only while « Continue » keeps, outside it, a band of at least [minTarget] by [minTarget] that runs across it: above or under that place across its whole width, or beside it across its whole height (#328: measured, never assumed); otherwise the rule does not hold at all in this dialog, and the place of the buttons (« Go back » at the very bottom) and the guard of « Continue » are what protect.
  static bool continueTakes({
    required Rect button,
    required Rect? takeOrderAt,
    Rect? stepsAt,
    required Iterable<Offset> downs,
  }) {
    final places = [
      if ((takeOrderAt, stepsAt) case (final pressed?, final steps?))
        pressed.expandToInclude(steps),
      ?(takeOrderAt ?? stepsAt),
    ];
    for (final place in places) {
      if (leavesWayOut(button: button, place: place)) {
        return !downs.any(place.contains);
      }
    }
    return true;
  }

  /// Whether « Continue », at [button], keeps outside [place] a band of at least [minTarget] by [minTarget] that runs across it, or stands outside it ([continueTakes]).
  static bool leavesWayOut({required Rect button, required Rect place}) {
    if (!button.overlaps(place)) return true;
    // The bands of « Continue » left free outside the place: above and under it across the button's whole width, beside it across its whole height.
    double band(double free, double whole) => free.clamp(0.0, whole);
    final above = band(place.top - button.top, button.height);
    final under = band(button.bottom - place.bottom, button.height);
    final left = band(place.left - button.left, button.width);
    final right = band(button.right - place.right, button.width);
    bool usable(double across, double along) =>
        across >= minTarget && along >= minTarget;
    return usable(above, button.width) ||
        usable(under, button.width) ||
        usable(left, button.height) ||
        usable(right, button.height);
  }

  /// « Continue ».
  static const continueButton = ValueKey('take-read-continue');

  /// The comparison's lines, when there are any.
  static const priceAlert = ValueKey('take-price-alert');

  /// « Show details » / « Hide details » of the alert's explanation, just under its lines (#270).
  static const priceDetailToggle = ValueKey('take-price-detail-toggle');

  /// « The order changed. » and its rows.
  static const changeBlock = ValueKey('take-read-changes');

  /// How far below the top of the screen the dialog starts, the same whatever the screen's height, so that a change of the view (a rotation, the keyboard) does not move it under the finger.
  static const double _top = BullSpacing.xxxl + BullSpacing.xl;

  /// Shows the dialog for [prepared] over [context], whose [TakeOrderCubit] it follows; whether the user pressed « Continue ».
  ///
  /// The look of `BullDialog`, a little wider (the mock-ups' « C »), and held at the top of the screen rather than centred, so that what opens in it (« Show details ») grows downwards: the link and the alert above it stay under the finger, and only « Go back » and « Continue » move, « Continue » ignoring a tap for a moment then ([MovedTapGuard]).
  static Future<bool> show(
    BuildContext context, {
    required PreparedTake prepared,
    required PublicOrder order,
    required double takerFee,
    required DateTime Function() now,
    Rect? takeOrderAt,
    Rect? stepsAt,
  }) async {
    final cubit = context.read<TakeOrderCubit>();
    final colors = context.bull;
    return await showDialog<bool>(
          context: context,
          barrierColor: colors.surface.withAlpha(100),
          // A tap beside the dialog is « Go back », once the dialog has been shown for a moment ([_InertAtFirst]).
          barrierDismissible: false,
          builder: (_) => _InertAtFirst(
            child: Dialog(
              alignment: Alignment.topCenter,
              insetPadding: const EdgeInsets.fromLTRB(
                BullSpacing.md,
                _top,
                BullSpacing.md,
                BullSpacing.lg,
              ),
              backgroundColor: colors.background,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
                side: BorderSide(color: colors.secondaryFixedDim),
              ),
              child: Padding(
                padding: const EdgeInsets.all(BullSpacing.md),
                child: BlocProvider.value(
                  value: cubit,
                  child: TakeReadDialog(
                    prepared: prepared,
                    order: order,
                    takerFee: takerFee,
                    now: now,
                    takeOrderAt: takeOrderAt,
                    stepsAt: stepsAt,
                  ),
                ),
              ),
            ),
          ),
        ) ??
        false;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = P2pLocalizations.of(context);
    final colors = context.bull;
    final styles = Theme.of(context).textTheme;
    final state = context.watch<TakeOrderCubit>().state;
    if (state is! TakeReady || !identical(state.prepared, prepared)) {
      // The read is no longer the one ready: closed as gone back, nothing sent from here.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted && ModalRoute.of(context)?.isCurrent == true) {
          Navigator.of(context).pop(false);
        }
      });
      return const SizedBox.shrink();
    }
    final shown = state.priceShown;
    final description = state.description;
    // The description alone: the reference's dialog, its title and its words only.
    final alone =
        description != null &&
        shown == TakenPriceShown.nothing &&
        !state.changed;
    final reading = state.price is TakePriceReading;
    final check = state.price.shownCheck;
    final parts = <Widget>[
      // Nothing left to say once « Retry » brought a price within the threshold, the dialog opened for « Price not checked » alone: the gap to the Bull price, the line the lean cards show (#250), and « Continue » still waited for (review of #319, C2).
      if (shown == TakenPriceShown.nothing &&
          !state.changed &&
          description == null &&
          check is MakePriceCompared)
        PriceCheckLines.gap(P2pFormats.of(context).gap(check.gapHundredths)),
      if (shown != TakenPriceShown.nothing)
        _TakePriceLines(
          key: priceAlert,
          shown: shown,
          check: state.price.shownCheck,
          currency: prepared.terms.currency.code,
          retrying: reading,
        ),
      if (state.changed)
        _Changes(
          key: changeBlock,
          prepared: prepared,
          changes: state.changes,
          order: order,
          takerFee: takerFee,
          now: now(),
        ),
      if (description != null)
        alone
            // The maker's words in their frame, under the reference's title (#270, Q10).
            ? MakerTextFrame(
                child: Text(
                  CoordinatorText.of(
                    description,
                    maxCodePoints: CoordinatorText.paragraph,
                  ),
                  style: styles.bodyLarge?.copyWith(color: colors.text),
                ),
              )
            : OrderDescriptionRow(description),
    ];
    // The content scrolls; « Go back » and « Continue » stay under it, always in view, as the reference's `DialogActions` (review of #319, C1), while the content keeps [minContent]; under that (a landscape view with a large text) the buttons scroll with the content, which can then be read (#328).
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        primary: false,
        child: _ContentOverActions(
          viewport: constraints.maxHeight,
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Semantics(
                  container: true,
                  header: true,
                  child: WordFitText(
                    alone ? l10n.p2pOrderDescription : l10n.p2pTakeBeforeTitle,
                    style: styles.headlineLarge?.copyWith(color: colors.text),
                  ),
                ),
                for (final part in parts) ...[const Gap(BullSpacing.md), part],
              ],
            ),
          ),
          actions: _actions(context, state, reading),
        ),
      ),
    );
  }

  /// « Continue » then « Go back », under the content.
  Widget _actions(BuildContext context, TakeReady state, bool reading) {
    final l10n = P2pLocalizations.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Gap(BullSpacing.lg),
        // « Continue » above, « Go back » at the very bottom: on a short screen with a large text the bottom of the dialog stands where « Take Order » stood, and a tap repeated there while the order was read lands on the button that gives up, never on the one that accepts what it did not read (security review of #319, C4).
        // A new guard for each comparison shown: an alert that « Retry » brings starts the delay even where it moves nothing.
        KeyedSubtree(
          key: ObjectKey(state.price),
          child: _AwayFrom(
            takeOrderAt: takeOrderAt,
            stepsAt: stepsAt,
            builder: (context, away) => MovedTapGuard(
              key: continueButton,
              // A button of money: a return from a window of the system starts the delay too (#299).
              armsOnResume: true,
              builder: (context, guard) => TradeButton(
                label: l10n.p2pCommonContinue,
                busy: reading,
                onPressed: guard(away(() => Navigator.of(context).pop(true))),
              ),
            ),
          ),
        ),
        const Gap(BullSpacing.sm),
        TradeButton(
          label: l10n.p2pCommonGoBack,
          outlined: true,
          onPressed: () => Navigator.of(context).pop(false),
        ),
      ],
    );
  }
}

/// « Continue » kept from a tap while a finger on it touched down where « Take Order » was pressed or the steps stood ([TakeReadDialog.continueTakes]): every touch on the button is read as it lands, one per pointer, before the button sees its tap, and forgotten once it ends (#328); a press with no touch (a screen reader's action, a key) has none, and is taken.
class _AwayFrom extends StatefulWidget {
  final Rect? takeOrderAt;
  final Rect? stepsAt;
  final Widget Function(
    BuildContext context,
    VoidCallback? Function(VoidCallback? onPressed) away,
  )
  builder;

  const _AwayFrom({
    required this.takeOrderAt,
    required this.stepsAt,
    required this.builder,
  });

  @override
  State<_AwayFrom> createState() => _AwayFromState();
}

class _AwayFromState extends State<_AwayFrom> {
  /// Where each finger on the button touched down, by pointer, while it is down: the finger whose end gives the tap included (#328).
  final Map<int, Offset> _downs = {};

  VoidCallback? _away(VoidCallback? onPressed) => onPressed == null
      ? null
      : () {
          final box = context.findRenderObject();
          if (box is RenderBox && box.attached && box.hasSize) {
            final button = box.localToGlobal(Offset.zero) & box.size;
            if (!TakeReadDialog.continueTakes(
              button: button,
              takeOrderAt: widget.takeOrderAt,
              stepsAt: widget.stepsAt,
              downs: _downs.values,
            )) {
              return;
            }
          }
          onPressed();
        };

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: (event) => _downs[event.pointer] = event.position,
    // The tap is decided after every listener has seen its end: the touch is forgotten once that is done, so that a later press with no touch is not taken for it.
    onPointerUp: (event) =>
        scheduleMicrotask(() => _downs.remove(event.pointer)),
    onPointerCancel: (event) => _downs.remove(event.pointer),
    child: widget.builder(context, _away),
  );
}

/// The dialog's barrier, inert for [MovedTapGuard.afterMove] once the dialog is shown, then « Go back » at a tap (review of #319, R6): a tap repeated as the dialog appears, aimed at « Take Order » under it, would otherwise close it and throw away a read the user waited for. « Go back » and a system back are unchanged.
class _InertAtFirst extends StatefulWidget {
  final Widget child;

  const _InertAtFirst({required this.child});

  @override
  State<_InertAtFirst> createState() => _InertAtFirstState();
}

class _InertAtFirstState extends State<_InertAtFirst> {
  late final Timer _inert;

  @override
  void initState() {
    super.initState();
    _inert = Timer(MovedTapGuard.afterMove, () {});
  }

  @override
  void dispose() {
    _inert.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      Positioned.fill(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          onTap: () {
            if (_inert.isActive) return;
            Navigator.of(context).pop(false);
          },
        ),
      ),
      widget.child,
    ],
  );
}

/// [content] above [actions] in the dialog's height, [viewport] (#328): [actions] stay in view under [content], which is held to the height they leave, while that height is at least [TakeReadDialog.minContent] ([content] scrolls in it, review of #319, C1); under it, [content] takes its whole height and the two scroll together in the scroll view around them, so that the content can be read and the buttons reached in a landscape view with a large text.
///
/// One tree whatever the height: what is open in the content, and the guard of « Continue », are kept when the view changes.
class _ContentOverActions extends MultiChildRenderObjectWidget {
  final double viewport;

  _ContentOverActions({
    required this.viewport,
    required Widget content,
    required Widget actions,
  }) : super(children: [content, actions]);

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderContentOverActions(viewport);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderContentOverActions renderObject,
  ) => renderObject.viewport = viewport;
}

class _ContentOverActionsData extends ContainerBoxParentData<RenderBox> {}

class _RenderContentOverActions extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _ContentOverActionsData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _ContentOverActionsData> {
  double _viewport;

  _RenderContentOverActions(this._viewport);

  set viewport(double value) {
    if (value == _viewport) return;
    _viewport = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _ContentOverActionsData) {
      child.parentData = _ContentOverActionsData();
    }
  }

  /// Its two children, the content then the actions, `null` while it has not both.
  (RenderBox, RenderBox)? get _children => switch (firstChild) {
    final content? => switch (childAfter(content)) {
      final actions? => (content, actions),
      null => null,
    },
    null => null,
  };

  @override
  void performLayout() {
    final children = _children;
    if (children == null) {
      size = constraints.smallest;
      return;
    }
    final (content, actions) = children;
    final across = BoxConstraints.tightFor(width: constraints.maxWidth);
    actions.layout(across, parentUsesSize: true);
    // The height the actions leave the content in view; under [TakeReadDialog.minContent] the content takes its whole height, and the actions follow it.
    final room = _viewport - actions.size.height;
    content.layout(
      room >= TakeReadDialog.minContent
          ? across.copyWith(maxHeight: room)
          : across,
      parentUsesSize: true,
    );
    (content.parentData as _ContentOverActionsData).offset = Offset.zero;
    (actions.parentData as _ContentOverActionsData).offset = Offset(
      0,
      content.size.height,
    );
    size = constraints.constrain(
      Size(constraints.maxWidth, content.size.height + actions.size.height),
    );
  }

  @override
  double computeMinIntrinsicWidth(double height) =>
      _widest((child) => child.getMinIntrinsicWidth(double.infinity));

  @override
  double computeMaxIntrinsicWidth(double height) =>
      _widest((child) => child.getMaxIntrinsicWidth(double.infinity));

  @override
  double computeMinIntrinsicHeight(double width) =>
      _stacked((child) => child.getMinIntrinsicHeight(width));

  @override
  double computeMaxIntrinsicHeight(double width) =>
      _stacked((child) => child.getMaxIntrinsicHeight(width));

  /// The widest of the children.
  double _widest(double Function(RenderBox child) of) {
    var widest = 0.0;
    var child = firstChild;
    while (child != null) {
      final width = of(child);
      if (width > widest) widest = width;
      child = childAfter(child);
    }
    return widest;
  }

  /// The children's heights added, one under the other.
  double _stacked(double Function(RenderBox child) of) {
    var total = 0.0;
    var child = firstChild;
    while (child != null) {
      total += of(child);
      child = childAfter(child);
    }
    return total;
  }

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}

/// « The order changed. », in bold, then a row for each term changed: its label, its old value struck through, an arrow, its new value in the warning colour and bold, as the order page marked a changed row (#119).
class _Changes extends StatelessWidget {
  final PreparedTake prepared;
  final List<TakeChange> changes;
  final PublicOrder order;
  final double takerFee;
  final DateTime now;

  const _Changes({
    super.key,
    required this.prepared,
    required this.changes,
    required this.order,
    required this.takerFee,
    required this.now,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = P2pLocalizations.of(context);
    final colors = context.bull;
    final styles = Theme.of(context).textTheme;
    return Semantics(
      container: true,
      liveRegion: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          WordFitText(
            l10n.p2pTakeOrderChangedRead,
            style: styles.bodyMedium?.copyWith(
              color: colors.text,
              fontWeight: FontWeight.bold,
            ),
          ),
          for (final change in changes) _rowOf(context, change),
        ],
      ),
    );
  }

  Widget _rowOf(BuildContext context, TakeChange change) {
    final l10n = P2pLocalizations.of(context);
    final formats = P2pFormats.of(context);
    final read = prepared.order;
    final bitcoin = order.currency.isBitcoin;
    String amountOf(OrderAmount amount) => bitcoin
        ? l10n.p2pAmountSats(formats.btcAmountInSats(amount))
        : '${formats.orderAmount(amount)} ${order.currency.code}';
    String countdownTo(DateTime at) {
      final left = at.difference(now);
      return left.isNegative ? l10n.p2pOrderExpired : formats.countdown(left);
    }

    String? estimateOfRead(PreparedTake of) =>
        switch (of.order.type == OrderType.buy
        ? TakerEstimate.ofTradeAsSeller(of.order, takerFee: of.terms.takerFee)
        : TakerEstimate.ofTrade(of.order, takerFee: of.terms.takerFee)) {
          final estimate? => formats.estimate(estimate),
          null => null,
        };
    // The sats sentence of the order page, its value the read's.
    final satsSentence = OrderSentence.split(
      order.type == OrderType.sell
          ? l10n.p2pOrderYouReceiveSats(OrderSentence.mark)
          : l10n.p2pOrderYouSendLightning(OrderSentence.mark),
      estimateOfRead(prepared) ?? '-',
    );
    String methodsOf(PaymentMethods methods) =>
        CoordinatorText.of(methods.text, maxCodePoints: CoordinatorText.line);
    final (String label, String? before, String? after) = switch (change) {
      TakeChange(term: TakeTerm.premium) => (
        l10n.p2pBookColumnPremium,
        formats.premium(switch (change) {
          TakeChangedFromShown(:final shown) => shown.premium,
          TakeChangedFromRead(:final previous) => previous.terms.premium,
        }),
        formats.premium(prepared.terms.premium),
      ),
      TakeChange(term: TakeTerm.sats) => (
        satsSentence.label,
        switch (change) {
              TakeChangedFromShown(:final shown) => switch (TakerEstimate.of(
                shown,
                takerFee: takerFee,
              )) {
                final estimate? => formats.estimate(estimate),
                null => null,
              },
              TakeChangedFromRead(:final previous) => estimateOfRead(previous),
            } ??
            '-',
        satsSentence.value,
      ),
      // The methods as they are compared, their text cleaned as every text of the maker is shown, never summed up: two lists that differ never read the same (review of #319, C1).
      TakeChange(term: TakeTerm.paymentMethods) => (
        bitcoin ? l10n.p2pOrderSwapDestination : l10n.p2pOrderAcceptedMethods,
        methodsOf(switch (change) {
          TakeChangedFromShown(:final shown) => shown.paymentMethods,
          TakeChangedFromRead(:final previous) => previous.order.paymentMethods,
        }),
        methodsOf(read.paymentMethods),
      ),
      TakeChange(term: TakeTerm.amount) => (
        read.amount is RangeOrderAmount
            ? l10n.p2pOrderAmountRange
            : l10n.p2pBookColumnAmount,
        amountOf(switch (change) {
          TakeChangedFromShown(:final shown) => shown.amount,
          TakeChangedFromRead(:final previous) => previous.order.amount,
        }),
        amountOf(read.amount),
      ),
      TakeChange(term: TakeTerm.explicitSatoshis) => (
        l10n.p2pOrderAmountOfSatoshis,
        switch (switch (change) {
          TakeChangedFromShown(:final shown) => shown.explicitSatoshis,
          TakeChangedFromRead(:final previous) =>
            previous.terms.explicitSatoshis,
        }) {
          final sats? => formats.sats(sats.value.toInt()),
          null => '-',
        },
        switch (prepared.terms.explicitSatoshis) {
          final sats? => formats.sats(sats.value.toInt()),
          null => '-',
        },
      ),
      TakeChange(term: TakeTerm.expiry) => (
        l10n.p2pOrderExpiresIn,
        countdownTo(switch (change) {
          TakeChangedFromShown(:final shown) => shown.expiresAt,
          TakeChangedFromRead(:final previous) => previous.order.expiresAt,
        }),
        countdownTo(read.expiresAt),
      ),
      TakeChange(term: TakeTerm.takerFee) => (
        l10n.p2pOrderFeeTakerTooltip,
        formats.fee(switch (change) {
          TakeChangedFromShown() => takerFee,
          TakeChangedFromRead(:final previous) => previous.terms.takerFee,
        }),
        formats.fee(prepared.terms.takerFee),
      ),
      // The old description struck through, changed or taken away; the new one is drawn under the changes, under its own label (review of #319, R2, N1).
      TakeChange(term: TakeTerm.description) => (
        l10n.p2pOrderDescription,
        switch (change) {
          // One that drew nothing was none (#323).
          TakeChangedFromRead(:final previous) => switch (ShownText.shownOrNone(
            previous.description,
          )) {
            final words? => CoordinatorText.of(
              words,
              maxCodePoints: CoordinatorText.paragraph,
            ),
            null => null,
          },
          TakeChangedFromShown() => null,
        },
        null,
      ),
    };
    // A description given where there was none: no row with nothing in it, the new one drawn under the changes is enough (review of #319, N1).
    if (before == null && after == null) return const SizedBox.shrink();
    return _ChangeRow(
      label: label,
      before: before,
      after: after,
      // The old description is the maker's words too: in their frame, as everywhere else (#270, Q10, functional review of PR 415, C5).
      makerWords: change.term == TakeTerm.description,
    );
  }
}

/// One term changed: its label, its old value struck through, an arrow, its new value marked; the values wrap under the label at a large text size.
class _ChangeRow extends StatelessWidget {
  static Widget _framedIf(bool framed, Widget words) =>
      framed ? MakerTextFrame(child: words) : words;

  final String label;

  /// The old value, struck through; `null` for none (a description given).
  final String? before;

  /// The new value, marked; `null` when it is drawn elsewhere (a description, under the changes).
  final String? after;

  /// Whether the values are the maker's own words (a description): the old one, struck through, then drawn in their frame ([MakerTextFrame], #270, Q10).
  final bool makerWords;

  const _ChangeRow({
    required this.label,
    required this.before,
    required this.after,
    this.makerWords = false,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final styles = Theme.of(context).textTheme;
    final l10n = P2pLocalizations.of(context);
    const figures = [FontFeature.tabularFigures()];
    final before = this.before;
    final after = this.after;
    return MergeSemantics(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: BullSpacing.xxs),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Text(
                label,
                style: styles.bodyMedium?.copyWith(color: colors.textMuted),
              ),
            ),
            const Gap(BullSpacing.xs),
            // The values take the rest of the row, aligned to its end, as the mock-up lays them (functional review of #319, R2).
            Expanded(
              flex: 2,
              child: Wrap(
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: BullSpacing.xxs,
                children: [
                  if (before != null)
                    _framedIf(
                      makerWords,
                      Text(
                        before,
                        style: styles.bodyMedium?.copyWith(
                          color: colors.textMuted,
                          decoration: TextDecoration.lineThrough,
                          decorationColor: colors.textMuted,
                          fontFeatures: figures,
                        ),
                      ),
                    ),
                  if (before != null && after != null)
                    ExcludeSemantics(
                      child: Icon(
                        Icons.arrow_forward,
                        size: 16,
                        color: colors.textMuted,
                      ),
                    ),
                  if (after != null)
                    Text(
                      after,
                      semanticsLabel: l10n.p2pOrderNewValue(after),
                      style: styles.bodyMedium?.copyWith(
                        color: colors.warning,
                        fontWeight: FontWeight.w700,
                        fontFeatures: figures,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The comparison of the read's price with the Bull wallet's, when it says something ([TakenPriceShown] other than nothing), in the lines of #250 ([PriceCheckLines]) with the order page's own bold lines; never a reassuring line.
///
/// The alert's lines are drawn without a tap: the bold line and the two prices of the red alert, the bold line with « Retry » and its second line of « Price not checked », the bold line and the second line of « Price not usable », with no « Retry » (#270, Q9). Its explanation is behind « Show details » just under them, opening under the link (the owner's decision of 2026-11-25, #270); the grey « not quoted » line has none, and no link. A new alert arrives folded, and the detail never opens by itself.
class _TakePriceLines extends StatefulWidget {
  final TakenPriceShown shown;
  final MakePriceCheck? check;
  final String currency;

  /// Whether « Retry » is shown but not offered: the price read again.
  final bool retrying;

  const _TakePriceLines({
    super.key,
    required this.shown,
    required this.check,
    required this.currency,
    required this.retrying,
  });

  @override
  State<_TakePriceLines> createState() => _TakePriceLinesState();
}

class _TakePriceLinesState extends State<_TakePriceLines> {
  /// Whether the alert's explanation is shown; folded at first.
  var _open = false;

  @override
  void didUpdateWidget(covariant _TakePriceLines old) {
    super.didUpdateWidget(old);
    // A new alert arrives folded: another line, or a new comparison (« Retry » answered). The same comparison, still drawn while « Retry » reads again, keeps its detail as the user left it.
    if (old.shown != widget.shown || !identical(old.check, widget.check)) {
      _open = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = P2pLocalizations.of(context);
    final formats = P2pFormats.of(context);
    final colors = context.bull;
    final check = widget.check;
    final shown = widget.shown;
    final (Widget lines, String? explanation, Color tone) = switch (shown) {
      TakenPriceShown.against ||
      TakenPriceShown.farBelow when check is MakePriceCompared => (
        PriceCheckLines.against(
          formats.gap(check.gapHundredths),
          label: shown == TakenPriceShown.farBelow
              ? l10n.p2pTakePriceFarBelow
              : l10n.p2pTakePriceAgainst,
          // « USD/BTC » never cut at its slash (follow-ups of #270).
          figures: P2pFormats.rateUnitWhole(
            l10n.p2pTakePriceFigures(
              formats.orderRate(check.walletPrice),
              widget.currency,
              formats.orderRate(check.coordinatorPrice),
            ),
          ),
        ),
        l10n.p2pTakePriceDetail(
          formats.threshold(TradeTolerances.walletRateGap),
        ),
        colors.error,
      ),
      TakenPriceShown.unverified => (
        PriceCheckLines.unverified(
          label: l10n.p2pTakePriceUnverified,
          retrying: widget.retrying,
          onRetry: () => unawaited(context.read<TakeOrderCubit>().retryPrice()),
        ),
        l10n.p2pTakePriceUnverifiedDetail,
        colors.warning,
      ),
      // The coordinator's price gives no figure: its own words, no « Retry », which would read nothing new, and the red of « Price against you », the strongest alert of the dialog (#270, Q9; its words and its colour decided on 2026-12-11).
      TakenPriceShown.unusable => (
        PriceCheckLines.unusable(
          label: l10n.p2pTakePriceUnusable,
          line: l10n.p2pTakePriceUnusableLine,
        ),
        l10n.p2pTakePriceUnusableDetail,
        colors.error,
      ),
      TakenPriceShown.notPriced => (
        const PriceCheckLines.notPriced(),
        null,
        colors.textMuted,
      ),
      TakenPriceShown.against ||
      TakenPriceShown.farBelow ||
      TakenPriceShown.nothing => (
        const SizedBox.shrink(),
        null,
        colors.textMuted,
      ),
    };
    if (explanation == null) return lines;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        lines,
        // One node for a screen reader, the button with its state: « Show details » folded, « Hide details » open.
        MergeSemantics(
          child: Semantics(
            expanded: _open,
            child: DetailToggle(
              key: TakeReadDialog.priceDetailToggle,
              centred: false,
              open: _open,
              onPressed: () => setState(() => _open = !_open),
            ),
          ),
        ),
        if (_open)
          Semantics(
            container: true,
            child: Padding(
              padding: const EdgeInsets.only(bottom: BullSpacing.xxs / 2),
              child: WordFitText(
                explanation,
                key: PriceCheckLines.explanationLine,
                style: Theme.of(
                  context,
                ).textTheme.bodyMedium?.copyWith(color: tone),
              ),
            ),
          ),
      ],
    );
  }
}
