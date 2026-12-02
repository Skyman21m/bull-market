import 'dart:async';

import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';

import '../../generated/l10n/p2p_localizations.dart';
import '../domain/trade/active_trade.dart';
import '../domain/trade_record.dart';
import '../presentation/active_trades_cubit.dart';
import '../presentation/coordinator_text.dart';
import '../presentation/p2p_formats.dart';
import 'widgets/word_fit_text.dart';

/// The red card above the book while a trade taken on this device waits for its bond (#346, decided on 2026-12-02 on mock-ups): a take sent while its page was left opens no trade screen, and the bond's minutes run with nothing else to say so than « Order » in the middle of the tab.
///
/// Its title is the trade screen's at the bond, « Lock {amountSats} Sats to TAKE order », with the amount that screen writes ([takerBondOf]: the coordinator's figure of the status this run of the app stored, in memory only); without it, as after a restart of the app (the database keeps no amount of a bond), « Taker bond » (`p2pBookBondWaitingTitle`), never an estimate. Beside it, the time left, counted and written as the trade screen's « Order » tab counts it down, from the deadline the trade's stored trail holds; above it when it no longer fits beside, the time being what presses. Under them, « Active order #N · {coordinator} », and a chevron; a tap opens the trade ([onOpen]), as « Order » opens it.
/// The tab gives it at most half the room under its entries: with a large text on a small phone, its content scrolls inside its frame, a scroll bar showing it.
/// It shows the trade whose bond waits ([ActiveTradesListed.bondWaiting]) and goes, nothing asked of any coordinator, once its countdown would read zero (under a second left, `ActiveTrade.takerBondLeftAt`), or once the trade's records say the bond is no longer waited for (a read of the trade screen stored: the bond locked, the order gone); nothing at all when no trade waits.
class BondWaitingCard extends StatefulWidget {
  final ActiveTradesListed activeTrades;
  final DateTime Function() now;
  final ValueChanged<TradeRecord> onOpen;

  /// The bond of a trade waiting for it, as its trade screen's title writes it, when this run of the app holds it (`ActiveTradesCubit.takerBondOf`); `null` for none.
  final Sats? Function(ActiveTrade trade)? takerBondOf;

  /// The card, when it is shown.
  static const cardKey = ValueKey('p2p-bond-waiting-card');

  /// The size of the timer before the title; the lines under the title start where the title does.
  static const _iconSize = 20.0;

  const BondWaitingCard({
    super.key,
    required this.activeTrades,
    required this.now,
    required this.onOpen,
    this.takerBondOf,
  });

  @override
  State<BondWaitingCard> createState() => _BondWaitingCardState();
}

class _BondWaitingCardState extends State<BondWaitingCard> {
  late DateTime _now;

  /// Moves the countdown on every second, as the trade screen's, only while a bond waits.
  Timer? _ticker;

  /// The scroll of the card's content inside its frame, which its scroll bar shows.
  final _scroll = ScrollController();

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
    _scroll.dispose();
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
    final formats = P2pFormats.of(context);
    // The trade screen's title at the bond, with its amount as that screen writes it (`TradeContract.titleSats`, `formats.sats`), when this run holds it.
    final bond = widget.takerBondOf?.call(trade);
    final title = bond == null
        ? l10n.p2pBookBondWaitingTitle
        : l10n.p2pTradeTitleLockBond(formats.sats(bond.value.toInt()));
    // One unbroken line, as the trade screen's: its spaces non-breaking, so that a large text shrinks it to the line rather than breaking it over several (`WordFitText`).
    final countdown = formats.countdown(left).replaceAll(' ', '\u00a0');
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
            // Its content scrolls inside its frame when the room the tab gives it is too small, with a large text on a small phone; the bar says so.
            child: Scrollbar(
              controller: _scroll,
              thumbVisibility: true,
              child: SingleChildScrollView(
                controller: _scroll,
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
                                  // The time left on the right of the title, as on the mock-up, while it takes at most half the line; above it with a large text, where it would leave the title no room: the time is what presses, seen first when the card scrolls.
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
                                        time,
                                        WordFitText(title, style: strong),
                                      ],
                                    );
                                  }
                                  return Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Expanded(
                                        child: WordFitText(
                                          title,
                                          style: strong,
                                        ),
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
      ),
    );
  }
}
