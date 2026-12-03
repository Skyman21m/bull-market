import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:robosats/robosats.dart';

import '../../generated/l10n/p2p_localizations.dart';
import '../domain/found_order.dart';
import '../presentation/coordinator_text.dart';
import '../presentation/found_order_cubit.dart';
import '../presentation/p2p_failure_l10n.dart';
import '../presentation/trade_l10n.dart';
import 'trade/successful_panel.dart';
import 'trade/trade_first_read_wait.dart';
import 'trade/trade_order_details.dart';
import 'widgets/order_detail_row.dart';
import 'widgets/testnet_banner.dart';

/// The read-only sheet of the order of a robot found again (#354, decided on 2026-12-02 on mock-ups), titled « Order #N »: while its read runs, « Your robot is reading the order from … », then the order's host; a failure says why with « Retry » before the host, so that on a small phone with a large text neither is pushed below the fold, where the lazy list would not even build them for a screen reader (functional review of PR 356, R7); then the order's state in the words the app has for it, the trade summary when the coordinator gives one, and the order's details (`TradeOrderDetails`), from the top.
///
/// It offers no action: no payment, no invoice, no QR code, no amount to pay, no cancel, no confirmation, no message, no way to the trade screen; nothing in it is a button but « Retry » after a read that did not show the order, the back arrow, and the copy of the trade summary, as on the trade screen. The order's host is not a link here: its dialog would read the coordinator again.
/// A cancelled order shows the coordinator's message alone, since the coordinator describes it no more; a status a last order never has shows the reference's default title alone, nothing of the order.
class FoundOrderScreen extends StatelessWidget {
  /// The list of the sheet, for the tests.
  static const list = ValueKey('found-order-list');

  /// The coordinator of the robot's binding, as the Garage showed it: named while the order is read, and on its host row when nothing else is shown. The read itself goes to the coordinator of the binding, never to this one.
  final Coordinator coordinator;
  final int orderId;

  /// The network of the robot, whose testnet is said by the app's banner.
  final RobosatsNetwork network;
  final DateTime Function() now;

  const FoundOrderScreen({
    super.key,
    required this.coordinator,
    required this.orderId,
    required this.network,
    required this.now,
  });

  @override
  Widget build(BuildContext context) {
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
                builder: (context, state) => ListView(
                  key: list,
                  padding: const EdgeInsets.all(BullSpacing.md),
                  children: switch (state) {
                    FoundOrderReading() => [
                      // The wait first, the host after it: on a small phone with a large text the host would push the wait below the fold (functional review of PR 356, R7).
                      TradeFirstReadWait(coordinator: name),
                      OrderHostRow(coordinator: coordinator, orderId: orderId),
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
      FoundOrderShown(view: FoundOrderPaying(:final order)) => [
        _Head(title: l10n.p2pTradeTitleSendingSats),
        ..._orderOf(order),
      ],
      FoundOrderShown(view: FoundOrderPayoutFailed(:final order)) => [
        _Head(title: l10n.p2pTradeTitleRoutingFailed),
        ..._orderOf(order),
      ],
      FoundOrderShown(view: FoundOrderCancelled()) => [
        _Message(l10n.p2pOrderCancelled),
        host,
      ],
      FoundOrderShown(view: FoundOrderStatusUnknown()) => [
        _Message(l10n.p2pTradeTitleUnknown),
        host,
      ],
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

  /// The summary when the coordinator gives one, then the order's details.
  List<Widget> _orderOf(CoordinatorOrder order) => [
    if (order.summary case final summary?) ...[
      TradeSummaryCard(
        summary: summary,
        order: order,
        coordinator: coordinator.longAlias,
      ),
      const Gap(BullSpacing.md),
    ],
    TradeOrderDetails(order: order, now: now()),
  ];
}

/// The order's state, as the trade screen draws a contract's title: « Trade finished! » between two bolts in the success colour, any other in the primary colour, then [below] (an expiry's reason), and the rule under it.
class _Head extends StatelessWidget {
  final String title;
  final bool finished;
  final String? below;

  const _Head({required this.title, this.finished = false, this.below});

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final below = this.below;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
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
          Text(
            below,
            textAlign: TextAlign.center,
            style: text.bodyMedium?.copyWith(color: colors.text),
          ),
        ],
        Divider(height: BullSpacing.lg, color: colors.outlineVariant),
      ],
    );
  }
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
            BullButton.big(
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
