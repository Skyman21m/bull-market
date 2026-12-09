import 'dart:async';

import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show OrdinalSortKey;
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:robosats/robosats.dart';

import '../../generated/l10n/p2p_localizations.dart';
import '../domain/found_order.dart';
import '../domain/map_tiles.dart';
import '../presentation/coordinator_text.dart';
import '../presentation/found_order_cubit.dart';
import '../presentation/p2p_formats.dart';
import '../presentation/p2p_failure_l10n.dart';
import '../presentation/trade_l10n.dart';
import 'location_map_dialog.dart';
import 'trade/successful_panel.dart';
import 'trade/trade_first_read_wait.dart';
import 'trade/trade_order_details.dart';
import 'widgets/big_button.dart';
import 'widgets/order_detail_row.dart';
import 'widgets/testnet_banner.dart';
import 'widgets/two_line_alert.dart';

/// The read-only sheet of the order of a robot found again (#354, decided on 2026-12-02 on mock-ups), titled « Order #N »: while its read runs, « Your robot is reading the order from … », then the order's host; a failure says why with « Retry » before the host, so that on a small phone with a large text neither is pushed below the fold, where the lazy list would not even build them for a screen reader (functional review of PR 356, R7); then, for a finished order, its end in the words the app has for it, the trade summary when the coordinator gives one, and the order's details (`TradeOrderDetails`), from the top.
///
/// An order in progress (the second pull request of #354, variant C decided on 2026-12-02): the reference's label of its status, word for word, its time left under it (counted down each second from the read, no request), the red alert « View only » with its explanation folded behind « Show details », then the summary when given and the details, which never read an invoice (`TradeOrderDetails.readsInvoices`).
///
/// Since #354's PR A (decided on 2026-12-03), a read that took the trade over ([FoundOrderTakenOver]: an order in progress that the robot takes, bound with no other place) closes the sheet at once, which gives the trade back to the Garage to open its trade screen; the sheet itself draws its wait meanwhile.
///
/// It offers no action: no payment, no invoice, no QR code, no cancel, no confirmation, no message, no way to the trade screen; nothing in it is a button but « Retry » after a read that did not show the order, the back arrow, the alert's « Show details », the copy of the trade summary, as on the trade screen, and, as there, the map button of a face-to-face order's place, which opens its map read-only (#262). The order's host is not a link here: its dialog would read the coordinator again.
/// A cancelled order shows the coordinator's message alone, since the coordinator describes it no more.
class FoundOrderScreen extends StatefulWidget {
  /// The list of the sheet, for the tests.
  static const list = ValueKey('found-order-list');

  /// The alert « View only » of an order in progress, its toggle and its explanation (#354).
  static const viewOnlyAlert = ValueKey('found-order-view-only');
  static const viewOnlyToggle = ValueKey('found-order-view-only-toggle');
  static const viewOnlyDetail = ValueKey('found-order-view-only-detail');

  /// The time left under the state of an order in progress (#354).
  static const timeLeft = ValueKey('found-order-time-left');

  /// The coordinator of the robot's binding, as the Garage showed it: named while the order is read, and on its host row when nothing else is shown. The read itself goes to the coordinator of the binding, never to this one.
  final Coordinator coordinator;
  final int orderId;

  /// The network of the robot, whose testnet is said by the app's banner.
  final RobosatsNetwork network;
  final DateTime Function() now;

  /// Opens the tiles of the read-only map of the order's place (#262), once its « Show tiles » is on and acknowledged; `null`, no map button, the place as numbers only.
  final MapTileSession Function()? openTiles;

  const FoundOrderScreen({
    super.key,
    required this.coordinator,
    required this.orderId,
    required this.network,
    required this.now,
    this.openTiles,
  });

  @override
  State<FoundOrderScreen> createState() => _FoundOrderScreenState();
}

class _FoundOrderScreenState extends State<FoundOrderScreen> {
  /// The map of the order's place (#262) and its « Show tiles », for the sheet's life, as on the trade screen: the lazy list may build the details anew.
  late final OrderPlaceMap? _placeMap = switch (widget.openTiles) {
    final open? => OrderPlaceMap(open),
    null => null,
  };

  Coordinator get coordinator => widget.coordinator;
  int get orderId => widget.orderId;
  DateTime Function() get now => widget.now;

  @override
  Widget build(BuildContext context) {
    final network = widget.network;
    final colors = context.bull;
    final l10n = P2pLocalizations.of(context);
    final name = CoordinatorText.of(
      coordinator.longAlias,
      maxCodePoints: CoordinatorText.name,
    );
    return Material(
      color: colors.background,
      child: SafeArea(
        bottom: false,
        child: Column(
          children: [
            if (network == RobosatsNetwork.testnet) const TestnetBanner(),
            const Gap(BullSpacing.xs),
            BullTopBar(
              title: l10n.p2pFoundOrderTitle('$orderId'),
              onBack: () {
                if (context.canPop()) context.pop();
              },
            ),
            Expanded(
              child: BlocBuilder<FoundOrderCubit, FoundOrderState>(
                // An order in progress is drawn again each second, so that its time left counts down from the read's `expires_at`, with no request (#354).
                builder: (context, state) => _EverySecond(
                  ticks: switch (state) {
                    FoundOrderReadDone(
                      read: FoundOrderShown(view: FoundOrderInProgress()),
                    ) =>
                      true,
                    _ => false,
                  },
                  builder: (context) => ListView(
                    key: FoundOrderScreen.list,
                    padding: const EdgeInsets.all(BullSpacing.md),
                    children: switch (state) {
                      FoundOrderReading() => [
                        // The wait first, the host after it: on a small phone with a large text the host would push the wait below the fold (functional review of PR 356, R7).
                        TradeFirstReadWait(coordinator: name),
                        OrderHostRow(
                          coordinator: coordinator,
                          orderId: orderId,
                        ),
                      ],
                      FoundOrderReadDone(:final read) => _of(
                        context,
                        read,
                        name: name,
                        mayRetry: state.mayRetry,
                      ),
                    },
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _of(
    BuildContext context,
    FoundOrderRead read, {
    required String name,
    required bool mayRetry,
  }) {
    final l10n = P2pLocalizations.of(context);
    final host = OrderHostRow(coordinator: coordinator, orderId: orderId);
    return switch (read) {
      FoundOrderShown(view: final FoundOrderAtEnd view) => [
        _Head(
          title: switch ((view.end, view.wonDispute)) {
            (FoundEnd.succeeded, _) => l10n.p2pTradeTitleFinished,
            (FoundEnd.expired, _) => l10n.p2pOrderExpired,
            (_, true) => l10n.p2pTradeTitleDisputeWon,
            (_, _) => l10n.p2pTradeTitleDisputeLost,
          },
          finished: view.end == FoundEnd.succeeded,
          below: view.end == FoundEnd.expired
              ? view.order.expiryReason?.toText(context)
              : null,
        ),
        ..._orderOf(view.order),
      ],
      // An order in progress (#354, variant C decided on 2026-12-02): the reference's label of its status, its time left under it, the alert « View only » with its explanation folded, then the summary and the details; no action, nothing of an invoice.
      FoundOrderShown(view: final FoundOrderInProgress view) => [
        _Head(
          title:
              view.order.status.toLabel(context) ?? l10n.p2pTradeTitleUnknown,
          timeLeft: view.hasTimeLeft ? view.order.expiresAt : null,
          now: now(),
        ),
        TwoLineAlert(
          label: l10n.p2pFoundOrderViewOnly,
          line: l10n.p2pFoundOrderViewOnlyLine,
          detail: l10n.p2pFoundOrderViewOnlyDetail,
          red: true,
          alertKey: FoundOrderScreen.viewOnlyAlert,
          toggleKey: FoundOrderScreen.viewOnlyToggle,
          detailKey: FoundOrderScreen.viewOnlyDetail,
          // An opened detail stays open through a scroll of the lazy list (functional review of PR 358, R2).
          keptOpen: true,
        ),
        const Gap(BullSpacing.md),
        ..._orderOf(view.order),
      ],
      FoundOrderShown(view: FoundOrderCancelled()) => [
        _Message(l10n.p2pOrderCancelled),
        host,
      ],
      // Taken over (#354, PR A): the sheet gives way to the trade screen at once, its wait drawn until then.
      FoundOrderTakenOver() => [TradeFirstReadWait(coordinator: name), host],
      FoundOrderNotParticipant() ||
      FoundOrderNotRead(
        failure: OrderNotAvailable() || OrderNotPublic() || OrderNotFound(),
      ) => [_Message(l10n.p2pOrderNotAvailable), host],
      FoundOrderNotRead(:final failure) => [
        _Failure(
          failure.toRobotText(context, coordinator: name),
          mayRetry: mayRetry,
        ),
        host,
      ],
      FoundOrderRefused(:final failure) => [
        _Failure(
          failure.toRobotText(context, coordinator: name),
          mayRetry: mayRetry,
        ),
        host,
      ],
    };
  }

  /// The summary when the coordinator gives one at 13, 14 or 15, where the reference shows it (`TradeBox/Prompts/Successful.tsx`), never at another status whatever the answer carries (security review of PR 358, C1); then the order's details.
  List<Widget> _orderOf(CoordinatorOrder order) => [
    if (order.summary case final summary?
        when const {
          CoordinatorOrderStatus.sendingSats,
          CoordinatorOrderStatus.successful,
          CoordinatorOrderStatus.routingFailed,
        }.contains(order.status)) ...[
      TradeSummaryCard(
        summary: summary,
        order: order,
        coordinator: coordinator.longAlias,
      ),
      const Gap(BullSpacing.md),
    ],
    TradeOrderDetails(
      order: order,
      now: now(),
      readsInvoices: false,
      placeMap: _placeMap,
    ),
  ];
}

/// The order's state, as the trade screen draws a contract's title: « Trade finished! » between two bolts in the success colour, any other in the primary colour, then [below] (an expiry's reason), and the rule under it.
class _Head extends StatelessWidget {
  final String title;
  final bool finished;
  final String? below;

  /// When the order's step expires, said under the title as « Expires in … » (an order in progress, #354); `null` for none.
  final DateTime? timeLeft;
  final DateTime? now;

  const _Head({
    required this.title,
    this.finished = false,
    this.below,
    this.timeLeft,
    this.now,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final below = this.below;
    // Read in this order, whatever the geometry: the state, then what is under it (the time left, a full-width line that starts at the left edge, came first by the geometric order, functional review of PR 358, C5).
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            sortKey: const OrdinalSortKey(0),
            container: true,
            header: true,
            liveRegion: true,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (finished) ...[
                  ExcludeSemantics(
                    child: Icon(Icons.bolt, color: colors.warning),
                  ),
                  const Gap(BullSpacing.xs),
                ],
                Flexible(
                  child: Text(
                    title,
                    textAlign: TextAlign.center,
                    style: text.headlineLarge?.copyWith(
                      color: finished ? colors.success : colors.primary,
                    ),
                  ),
                ),
                if (finished) ...[
                  const Gap(BullSpacing.xs),
                  ExcludeSemantics(
                    child: Icon(Icons.bolt, color: colors.warning),
                  ),
                ],
              ],
            ),
          ),
          if (below != null) ...[
            const Gap(BullSpacing.xs),
            Semantics(
              sortKey: const OrdinalSortKey(1),
              container: true,
              child: Text(
                below,
                textAlign: TextAlign.center,
                style: text.bodyMedium?.copyWith(color: colors.text),
              ),
            ),
          ],
          if ((timeLeft, now) case (final expires?, final at?)) ...[
            const Gap(BullSpacing.xs),
            Semantics(
              sortKey: const OrdinalSortKey(2),
              container: true,
              child: _TimeLeft(left: expires.difference(at)),
            ),
          ],
          Divider(height: BullSpacing.lg, color: colors.outlineVariant),
        ],
      ),
    );
  }
}

/// « Expires in 0h 01m 41s », in bold under the state of an order in progress (variant C of the mock-ups, #354): the existing words of the order details, the label and the time one space apart; « The order has expired » alone once the time is up (functional review of PR 358, R1), never a negative time. In no live region: a screen reader is not told each second.
class _TimeLeft extends StatelessWidget {
  final Duration left;

  const _TimeLeft({required this.left});

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final l10n = P2pLocalizations.of(context);
    return Text(
      left > Duration.zero
          ? '${l10n.p2pOrderExpiresIn} ${P2pFormats.of(context).countdown(left)}'
          : l10n.p2pOrderExpired,
      key: FoundOrderScreen.timeLeft,
      textAlign: TextAlign.center,
      style: Theme.of(context).textTheme.bodyLarge?.copyWith(
        color: colors.text,
        fontWeight: FontWeight.bold,
      ),
    );
  }
}

/// Draws [builder] again each second while [ticks], with no request: the time left of an order in progress counts down from the read (#354).
class _EverySecond extends StatefulWidget {
  final bool ticks;
  final WidgetBuilder builder;

  const _EverySecond({required this.ticks, required this.builder});

  @override
  State<_EverySecond> createState() => _EverySecondState();
}

class _EverySecondState extends State<_EverySecond> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _follow();
  }

  @override
  void didUpdateWidget(_EverySecond oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.ticks != widget.ticks) _follow();
  }

  void _follow() {
    _timer?.cancel();
    _timer = widget.ticks
        ? Timer.periodic(const Duration(seconds: 1), (_) {
            if (mounted) setState(() {});
          })
        : null;
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

/// A message alone, as the trade screen says a cancelled order: the coordinator describes nothing more.
class _Message extends StatelessWidget {
  final String text;

  const _Message(this.text);

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: BullSpacing.lg),
    child: Semantics(
      container: true,
      liveRegion: true,
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: Theme.of(
          context,
        ).textTheme.headlineMedium?.copyWith(color: context.bull.secondary),
      ),
    ),
  );
}

/// Why the order could not be read, and « Retry » when another read may help.
class _Failure extends StatelessWidget {
  final String message;
  final bool mayRetry;

  const _Failure(this.message, {required this.mayRetry});

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    return Padding(
      padding: const EdgeInsets.only(top: BullSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            liveRegion: true,
            child: Text(
              message,
              textAlign: TextAlign.center,
              style: Theme.of(
                context,
              ).textTheme.bodyMedium?.copyWith(color: colors.error),
            ),
          ),
          if (mayRetry) ...[
            const Gap(BullSpacing.sm),
            BigButton(
              label: P2pLocalizations.of(context).p2pCommonRetry,
              iconData: Icons.refresh,
              iconFirst: true,
              onPressed: context.read<FoundOrderCubit>().retry,
              outlined: true,
              bgColor: colors.transparent,
              textColor: colors.primary,
              borderColor: colors.primary,
            ),
          ],
        ],
      ),
    );
  }
}
