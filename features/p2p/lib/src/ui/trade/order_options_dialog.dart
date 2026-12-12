import 'dart:async';

import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../../generated/l10n/p2p_localizations.dart';
import '../../domain/trade/trade_watch.dart';
import '../../presentation/trade_l10n.dart';
import '../widgets/closes_with_panel.dart';
import '../widgets/trade_button.dart';
import '../widgets/word_fit_text.dart';

/// What the user chose in « Order options ».
enum OrderOption { dispute, collaborativeCancel }

/// What « Order options » offers for the status [seen]: given anew by the chat step's panel at each status it shows while the dialog is open (#404), as the reference sets its buttons again at each update of the order (`Prompts/Chat.tsx:98-149`, commit babf62e).
@immutable
final class OrderOptionsOffer {
  /// The status shown, which a choice goes with.
  final TradeSeen seen;

  /// Whether « Collaborative Cancel » may be pressed: at 9, before « fiat sent ».
  final bool collaborativeCancel;

  /// When « Open Dispute » becomes possible, or `null` when the status shown does not offer it.
  final DateTime? disputeOpensAt;

  const OrderOptionsOffer({
    required this.seen,
    required this.collaborativeCancel,
    required this.disputeOpensAt,
  });

  @override
  bool operator ==(Object other) =>
      other is OrderOptionsOffer &&
      identical(other.seen, seen) &&
      other.collaborativeCancel == collaborativeCancel &&
      other.disputeOpensAt == disputeOpensAt;

  @override
  int get hashCode =>
      Object.hash(identityHashCode(seen), collaborativeCancel, disputeOpensAt);
}

/// A choice in « Order options », and the status it was made at: the one the dialog's offer holds when its button is pressed (#404), at most one frame ahead of what it draws. In that frame a button may still be drawn on for a status that no longer offers it; its action is then refused for the newer status (« Collaborative Cancel » at 10 by `CancelTradeUsecase`, « Open Dispute » by its own checks or its fresh read), nothing sent, which is safer than the status drawn, whose cancel would leave for the coordinator to refuse (1020).
typedef OrderOptionChosen = ({OrderOption option, TradeSeen seen});

/// « Order options », the dialog behind « … » of the chat step (`TradeBox/Prompts/Chat.tsx:254-353`, commit ff1998c), with its buttons in the reference's order: « Audit Chat », « Export », « Open Dispute », « Collaborative Cancel ».
///
/// « Audit Chat » and « Export » are the chat's (#93, `ChatAuditButton`, `ChatExportButton`), given by the screen over the trade page's `ChatCubit`; `null`, and nothing is drawn for them, where the feature holds no robot.
/// « Open Dispute » is off until 18 hours before the chat's end ([OrderOptionsOffer.disputeOpensAt]), with the reference's « To open a dispute you need to wait {{hours}}h {{minutes}}m » counting down under it, so that it is never offered when the coordinator would refuse it (1054); it is not drawn when the status shown does not offer it.
/// « Collaborative Cancel » is off once the fiat is sent; under it, always, the reference's « Orders can't be cancelled if fiat has been sent. », which its tooltip says on a touch at 9 as at 10.
/// Both follow [offer] while the dialog is open (#404): a read from 9 to 10 turns « Collaborative Cancel » off, one from 10 back to 9 on again, and a chat's end moved by the coordinator moves « Open Dispute »'s time, as the reference's do; nothing is sent by that.
class OrderOptionsDialog extends StatefulWidget {
  /// « Audit Chat » and « Export » (#93), first, as the reference places them; `null` where the feature holds no robot.
  final Widget? auditChat;
  final Widget? export;

  /// What the dialog offers, for the status the chat step shows now.
  final ValueListenable<OrderOptionsOffer> offer;

  /// The screen's clock, for the countdown.
  final DateTime Function() now;

  const OrderOptionsDialog({
    super.key,
    required this.offer,
    required this.now,
    this.auditChat,
    this.export,
  });

  /// What the user chose, with the status the dialog showed when its button was pressed, or `null` when the dialog was closed.
  ///
  /// It closes, as dismissed, when [closeWhen] completes: when the chat step that opened it is gone, as the reference's goes with its prompt (#163).
  static Future<OrderOptionChosen?> show(
    BuildContext context, {
    required ValueListenable<OrderOptionsOffer> offer,
    required DateTime Function() now,
    required Future<void> closeWhen,
    Widget? auditChat,
    Widget? export,
  }) => BullDialog.show<OrderOptionChosen>(
    context: context,
    builder: (_) => ClosesWithPanel(
      until: closeWhen,
      child: OrderOptionsDialog(
        offer: offer,
        now: now,
        auditChat: auditChat,
        export: export,
      ),
    ),
  );

  @override
  State<OrderOptionsDialog> createState() => _OrderOptionsDialogState();
}

class _OrderOptionsDialogState extends State<OrderOptionsDialog> {
  late DateTime _now = widget.now();
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    widget.offer.addListener(_offerChanged);
    _tick();
  }

  @override
  void didUpdateWidget(OrderOptionsDialog old) {
    super.didUpdateWidget(old);
    if (identical(old.offer, widget.offer)) return;
    old.offer.removeListener(_offerChanged);
    widget.offer.addListener(_offerChanged);
    _tick();
  }

  @override
  void dispose() {
    widget.offer.removeListener(_offerChanged);
    _ticker?.cancel();
    super.dispose();
  }

  /// The status shown changed: the buttons drawn again for it, the countdown moving when « Open Dispute » is drawn.
  void _offerChanged() {
    if (!mounted) return;
    _tick();
    setState(() => _now = widget.now());
  }

  /// The countdown moves every second, as the screen's clock does, while « Open Dispute » is drawn.
  void _tick() {
    if (widget.offer.value.disputeOpensAt == null) {
      _ticker?.cancel();
      _ticker = null;
      return;
    }
    _ticker ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _now = widget.now());
    });
  }

  /// Closes the dialog with [option], for the status its offer holds now: at most one frame ahead of what it draws ([OrderOptionChosen]).
  void _choose(OrderOption option) => Navigator.of(
    context,
  ).pop<OrderOptionChosen>((option: option, seen: widget.offer.value.seen));

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final styles = Theme.of(context).textTheme;
    final l10n = P2pLocalizations.of(context);
    final offer = widget.offer.value;
    final opensAt = offer.disputeOpensAt;
    final disputeOpen = opensAt != null && !_now.isBefore(opensAt);
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            container: true,
            header: true,
            child: WordFitText(
              l10n.p2pEndOrderOptions,
              style: styles.headlineLarge?.copyWith(color: colors.text),
            ),
          ),
          for (final place in [widget.auditChat, widget.export])
            if (place != null) ...[const Gap(BullSpacing.md), place],
          if (opensAt != null) ...[
            const Gap(BullSpacing.md),
            TradeButton(
              label: l10n.p2pEndOpenDispute,
              icon: Icons.balance,
              outlined: true,
              color: colors.warning,
              onPressed: disputeOpen
                  ? () => _choose(OrderOption.dispute)
                  : null,
            ),
            if (!disputeOpen) ...[
              const Gap(BullSpacing.xs),
              WordFitText(
                disputeWait(l10n, opensAt.difference(_now)),
                textAlign: TextAlign.center,
                style: styles.bodySmall?.copyWith(color: colors.textMuted),
              ),
            ],
          ],
          const Gap(BullSpacing.md),
          TradeButton(
            label: l10n.p2pEndCollabCancel,
            icon: Icons.handshake_outlined,
            // Outlined in the colour of « Cancel »: a filled button in that colour would hide its own label.
            outlined: true,
            color: colors.secondary,
            onPressed: offer.collaborativeCancel
                ? () => _choose(OrderOption.collaborativeCancel)
                : null,
          ),
          // The reference's tooltip of « Collaborative Cancel », which it shows on a touch at 9 as at 10: a line here, under the button.
          ...[
            const Gap(BullSpacing.xs),
            WordFitText(
              l10n.p2pEndCollabAfterFiat,
              textAlign: TextAlign.center,
              style: styles.bodySmall?.copyWith(color: colors.textMuted),
            ),
          ],
        ],
      ),
    );
  }
}
