import 'dart:async';

import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';
import 'package:robosats/robosats.dart';

import '../../generated/l10n/p2p_localizations.dart';
import '../domain/trade_record.dart';
import '../presentation/active_trades_cubit.dart';
import '../presentation/coordinator_text.dart';
import '../presentation/p2p_formats.dart';
import 'widgets/word_fit_text.dart';

/// The red card above the book while a trade taken on this device waits for its bond (#346, decided on 2026-12-02 on mock-ups): a take sent while its page was left opens no trade screen, and the bond's minutes run with nothing else to say so than « Order » in the middle of the tab.
///
/// Its title is the taker's bond (« Taker bond », the reference's words): the amount of the bond is not on the device, which keeps no invoice and reads none for the card, and the trade screen itself shows it only once its first read comes. On its right, the time left, counted and written as the trade screen's « Order » tab counts it down, from the deadline the trade's stored trail holds. Under them, « Active order #N · {coordinator} », and a chevron; a tap opens the trade ([onOpen]), as « Order » opens it.
/// The tab gives it at most half the room under its entries: with a large text on a small phone, its content scrolls inside its frame.
/// It shows the trade whose bond waits ([ActiveTradesListed.bondWaiting]) and goes, nothing asked of any coordinator, once its countdown would read zero (under a second left, `ActiveTrade.takerBondLeftAt`), or once the trade's records say the bond is no longer waited for (a read of the trade screen stored: the bond locked, the order gone); nothing at all when no trade waits.
class BondWaitingCard extends StatefulWidget {
  final ActiveTradesListed activeTrades;
  final DateTime Function() now;
  final ValueChanged<TradeRecord> onOpen;

  /// The card, when it is shown.
  static const cardKey = ValueKey('p2p-bond-waiting-card');

  /// The size of the timer before the title; the lines under the title start where the title does.
  static const _iconSize = 20.0;

  const BondWaitingCard({
    super.key,
    required this.activeTrades,
    required this.now,
    required this.onOpen,
  });

  @override
  State<BondWaitingCard> createState() => _BondWaitingCardState();
}

class _BondWaitingCardState extends State<BondWaitingCard> {
  late DateTime _now;

  /// Moves the countdown on every second, as the trade screen's, only while a bond waits.
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _now = widget.now();
    _tick();
  }

  @override
  void didUpdateWidget(BondWaitingCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    _now = widget.now();
    _tick();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  /// The ticker running while a bond waits, stopped once none does.
  void _tick() {
    final waits = widget.activeTrades.bondWaiting(_now) != null;
    if (waits && _ticker == null) {
      _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        setState(() => _now = widget.now());
        _tick();
      });
    } else if (!waits) {
      _ticker?.cancel();
      _ticker = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final trade = widget.activeTrades.bondWaiting(_now);
    final left = trade?.takerBondLeftAt(_now);
    if (trade == null || left == null) return const SizedBox.shrink();
    final record = trade.record;
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final l10n = P2pLocalizations.of(context);
    final coordinator = Federation.robosats.byAlias(record.coordinatorAlias);
    final name = CoordinatorText.of(
      coordinator?.longAlias ?? record.coordinatorAlias,
      maxCodePoints: CoordinatorText.name,
    );
    final title = l10n.p2pTakerBond;
    final countdown = P2pFormats.of(context).countdown(left);
    final where = l10n.p2pBookBondWaitingOrder(
      l10n.p2pRobotActiveOrder('${record.orderId}'),
      name,
    );
    final strong = text.bodyMedium?.copyWith(
      color: colors.error,
      fontWeight: FontWeight.w700,
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        BullSpacing.md,
        BullSpacing.sm,
        BullSpacing.md,
        0,
      ),
      // One button for a screen reader: its title, the time left, then the order.
      child: MergeSemantics(
        child: Semantics(
          button: true,
          child: Material(
            key: BondWaitingCard.cardKey,
            color: colors.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(BullRadius.xxs),
              side: BorderSide(color: colors.error),
            ),
            clipBehavior: Clip.antiAlias,
            // Its content scrolls inside its frame when the room the tab gives it is too small, with a large text on a small phone.
            child: SingleChildScrollView(
              child: InkWell(
                onTap: () => widget.onOpen(record),
                child: Padding(
                  padding: const EdgeInsets.all(BullSpacing.sm),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.timer_outlined,
                        color: colors.error,
                        size: BondWaitingCard._iconSize,
                      ),
                      const Gap(BullSpacing.xs),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            LayoutBuilder(
                              builder: (context, constraints) {
                                // The time left on the right of the title, as on the mock-up, while it takes at most half the line; under it with a large text, where it would leave the title no room.
                                final clock = WordFitText.measure(
                                  context,
                                  countdown,
                                  style: strong,
                                  maxWidth: double.infinity,
                                ).size.width;
                                final time = WordFitText(
                                  countdown,
                                  style: strong?.copyWith(
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                );
                                if (clock + BullSpacing.xs >
                                    constraints.maxWidth / 2) {
                                  return Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      WordFitText(title, style: strong),
                                      time,
                                    ],
                                  );
                                }
                                return Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Expanded(
                                      child: WordFitText(title, style: strong),
                                    ),
                                    const Gap(BullSpacing.xs),
                                    time,
                                  ],
                                );
                              },
                            ),
                            const Gap(BullSpacing.xxs),
                            Row(
                              children: [
                                Expanded(
                                  child: WordFitText(
                                    where,
                                    style: text.bodyMedium?.copyWith(
                                      color: colors.textMuted,
                                    ),
                                  ),
                                ),
                                Icon(Icons.chevron_right, color: colors.text),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
