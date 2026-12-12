import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';
import 'package:primitives/primitives.dart';

import '../../../generated/l10n/p2p_localizations.dart';
import '../../domain/trade/trade_tolerances.dart';
import '../../domain/trade/trade_watch.dart';
import '../../domain/trade/wallet_rate_check.dart';
import '../../domain/usecases/trade/check_payout_rate_usecase.dart';
import '../../presentation/p2p_formats.dart';
import '../../presentation/payout_rate_cubit.dart';
import '../widgets/price_check_lines.dart';
import '../widgets/trade_dialog_body.dart';
import 'payout_breakdown_view.dart';

/// The lines of the owner's payment rule on a maker buyer's side (#182, design note § 3.3), before « Submit » of the payout, before the chat step and in « Confirm … sent »: the comparison with the Bull wallet's price (information), the red warning beyond [TradeTolerances.walletRateGap] fewer sats (nothing blocked), one line without a figure for a currency the Bull wallet does not price (and, for an order made here, the orange alert of a gap against the buyer since it was made, #237), « rate not checked » with « Retry » for a price that could not be read, « rate not checked » for a read that gives no sats, and « Amount not checked » with « Retry » for the trade's records that could not be read (#237): never nothing without saying it.
class PayoutRateLines extends StatelessWidget {
  final PayoutRateState state;
  final String coordinator;

  /// The contract's amount, written ([amountOf]).
  final String amount;

  /// « Retry » after a price that could not be read; `null` shows none.
  final VoidCallback? onRetry;

  /// Whether the payout panel's breakdown says the rule's check at 6 and 8 (#228, #250): its gap line, its alert in two lines and its detail ([PayoutCheck], [checkOf]); nothing of that check is then said here, no banner above the breakdown.
  final bool comparisonInBreakdown;

  const PayoutRateLines({
    super.key,
    required this.state,
    required this.coordinator,
    required this.amount,
    this.onRetry,
    this.comparisonInBreakdown = false,
  });

  /// The check of [state] as the payout panel's breakdown draws it (#228, #250), with [amount] the contract's amount written ([amountOf]): only at 6, 8 and 15, for a comparison with the Bull wallet's price, a price that could not be read, a currency the Bull wallet does not price (with the alert of a gap against the buyer since the order was made, #237) or the trade's records that could not be read (#237), and while the price is read again the check shown before ([PayoutRateReading.last], #267); `null` otherwise (a first read, amounts that do not agree, a comparison within the threshold beside an alert, `PayoutRateAlertAlone`, the chat step).
  static PayoutCheck? checkOf(
    BuildContext context,
    PayoutRateState? state, {
    required String amount,
  }) {
    final l10n = P2pLocalizations.of(context);
    final formats = P2pFormats.of(context);
    return switch (state) {
      // While the price is read again, the check shown before it stays drawn (#267), its « Retry » shown but not offered.
      PayoutRateReading(:final last?) => switch (checkOf(
        context,
        last,
        amount: amount,
      )) {
        PayoutCheckUnverified(:final given, :final first) =>
          PayoutCheckUnverified(given, first: first, reading: true),
        final drawn => drawn,
      },
      // At 15, the alert against the first invoice needs no price: drawn while it is read (#285).
      PayoutRateReading(:final step, :final againstFirst?)
          when !step.fiatSent =>
        firstOnlyOf(againstFirst),
      // At 15, beside the state machine's alert, or beside « rate not checked » for a contract whose amount is missing: the two sums kept (#285).
      PayoutRateAmountsDisagree(:final step, :final againstFirst?) ||
      PayoutRateSatsMissing(:final step, :final againstFirst?)
          when !step.fiatSent =>
        firstOnlyOf(againstFirst),
      PayoutRateTermsUnread(:final step, :final given?) when !step.fiatSent =>
        PayoutCheckTermsUnread(given),
      PayoutRateChecked(:final step, :final check, :final basis, :final against)
          when !step.fiatSent && atPayout(basis) =>
        switch (check) {
          WalletRateCompared() => PayoutCheckCompared(
            given: check.asked,
            expected: check.expected,
            price: l10n.p2pPayoutBreakdownPrice(
              amount,
              check.currency.code,
              formats.orderRate(check.price),
            ),
            gap: formats.gap(check.gapHundredths),
            warns: check.warns,
            threshold: formats.threshold(TradeTolerances.walletRateGap),
            small: PriceCheckLines.smallGap(check.gapHundredths),
            first: firstOf(basis),
          ),
          WalletRateUnverified() => PayoutCheckUnverified(
            check.asked,
            first: firstOf(basis),
          ),
          WalletRateNotPriced() => PayoutCheckNotPriced(
            check.asked,
            against: against == null
                ? null
                : (
                    gap: formats.gapSize(against),
                    currency: check.currency.code,
                  ),
            first: firstOf(basis),
          ),
        },
      _ => null,
    };
  }

  /// Whether [basis] is that of the payout's step (6, 8, 15): the invoice the payout panel asks now, at 15 also against the invoice of 6 or 8 (#281, #285).
  static bool atPayout(PayoutRateBasis basis) => switch (basis) {
    PayoutRateAskedNow() ||
    PayoutRateBelowFirst() ||
    PayoutRateFirstUnknown() ||
    PayoutRateFirstNotSeen() => true,
    _ => false,
  };

  /// What [basis] says at 15 against the invoice of 6 or 8 (#281, #285), as the breakdown draws it; `null` at 6 and 8, and at 15 for as many sats or more.
  static PayoutFirstInvoice? firstOf(PayoutRateBasis basis) => switch (basis) {
    PayoutRateBelowFirst(:final first) => PayoutFirstFewer(first),
    PayoutRateFirstUnknown() => const PayoutFirstUnknown(),
    PayoutRateFirstNotSeen() => const PayoutFirstNotSeen(),
    _ => null,
  };

  /// The alert of [check] against the first invoice alone, with no comparison with the Bull wallet's price (#285): while that price is read, or beside the state machine's alert.
  static PayoutCheck? firstOnlyOf(PayoutRateFirstCheck check) =>
      switch (firstOf(check.basis)) {
        final first? => PayoutCheckFirstOnly(check.asked, first: first),
        null => null,
      };

  /// The lines of an alert of 15 against the first invoice ([basis], of the sats [asked] now), where no breakdown draws it: its bold line, at fewer sats its figures, then its explanation and that nothing presses, there being no detail here (#281, #285).
  static List<TradeDialogLine> againstFirstLines(
    BuildContext context,
    PayoutRateBasis basis,
    Sats asked,
  ) {
    final l10n = P2pLocalizations.of(context);
    final formats = P2pFormats.of(context);
    return switch (basis) {
      PayoutRateBelowFirst(:final first) => [
        (text: l10n.p2pPayoutFirstFewer, tone: TradeDialogTone.alert),
        (
          text: l10n.p2pPayoutFirstFewerFigures(
            formats.bigSats(first.value),
            formats.bigSats(asked.value),
          ),
          tone: TradeDialogTone.alertFigures,
        ),
        (
          text: l10n.p2pPayoutFirstFewerDetail,
          tone: TradeDialogTone.alertFigures,
        ),
        (text: l10n.p2pPayoutFirstNoRush, tone: TradeDialogTone.alertFigures),
      ],
      // One title for both, « never given here » said in the explanation only (#285, decided on 2026-12-10).
      PayoutRateFirstUnknown() || PayoutRateFirstNotSeen() => [
        (text: l10n.p2pPayoutFirstUnknown, tone: TradeDialogTone.warning),
        if (basis is PayoutRateFirstNotSeen)
          (
            text: l10n.p2pPayoutFirstNotSeenDetail,
            tone: TradeDialogTone.warningLine,
          ),
        (
          text: l10n.p2pPayoutFirstUnknownDetail,
          tone: TradeDialogTone.warningLine,
        ),
        (text: l10n.p2pPayoutFirstNoRush, tone: TradeDialogTone.warningLine),
      ],
      _ => const [],
    };
  }

  /// The words of [state], each with its tone, for the panel as for the dialog of « Confirm … sent »; empty where the rule says nothing. With [comparisonInBreakdown], the rule's check at 6 and 8 is left to the payout panel's breakdown (#228, #250): its comparison, its alert, « rate not checked » and a currency not priced are said there, not here.
  static List<TradeDialogLine> linesOf(
    BuildContext context,
    PayoutRateState state, {
    required String coordinator,
    required String amount,
    bool comparisonInBreakdown = false,
  }) {
    final l10n = P2pLocalizations.of(context);
    final formats = P2pFormats.of(context);
    return switch (state) {
      PayoutRateNone() => const [],
      // The lines of the check shown before the read, kept in their place while the price is read again (#267), then the read said under them.
      PayoutRateReading(:final last, :final againstFirst) => [
        if (last != null)
          ...linesOf(
            context,
            last,
            coordinator: coordinator,
            amount: amount,
            comparisonInBreakdown: comparisonInBreakdown,
          )
        // At 15 the alert against the first invoice, which needs no price, where no breakdown says it (#285).
        else if (againstFirst != null && !comparisonInBreakdown)
          ...againstFirstLines(context, againstFirst.basis, againstFirst.asked),
        (text: l10n.p2pPayoutRateReading, tone: TradeDialogTone.plain),
      ],
      PayoutRateSatsMissing(:final notSeen, :final againstFirst) => [
        // At 9, a contract seen late whose invoice was never seen here: said first, in the alert colour, whatever the coordinator's figures say (third security pass of #182, R13, #207).
        if (notSeen)
          (text: l10n.p2pPayoutRateNotSeen, tone: TradeDialogTone.alert),
        // At 15, a contract whose amount is missing, where no breakdown's panel says it: fewer sats than the first invoice, said first as the red alert is elsewhere (#285).
        if (againstFirst != null && !comparisonInBreakdown)
          ...againstFirstLines(context, againstFirst.basis, againstFirst.asked),
        (
          text: l10n.p2pPayoutRateSatsMissing(coordinator),
          tone: TradeDialogTone.warning,
        ),
      ],
      // The state machine's warning says it alone: no comparison beside amounts that do not agree (security review of #182, C1 bis); for a contract seen late whose invoice was never seen here, its alert beside it (R13, #207).
      // Within the threshold beside an alert of the state machine: the alert alone (C1 of the functional review of #249).
      PayoutRateAlertAlone() => const [],
      PayoutRateAmountsDisagree(:final notSeen, :final againstFirst) => [
        if (notSeen)
          (text: l10n.p2pPayoutRateNotSeen, tone: TradeDialogTone.alert),
        // At 15 beside the state machine's alert, where no breakdown's panel says it: the two sums kept (#285).
        if (againstFirst != null && !comparisonInBreakdown)
          ...againstFirstLines(context, againstFirst.basis, againstFirst.asked),
      ],
      // At 6, 8 and 15 the payout panel says it ([checkOf]), in its breakdown or alone above its form, where it is drawn.
      PayoutRateTermsUnread(:final step, given: _?)
          when comparisonInBreakdown && !step.fiatSent =>
        const [],
      // The trade's records could not be read: nothing compared, said rather than nothing (#237), with its explanation, there being no detail here.
      PayoutRateTermsUnread() => [
        (
          text: l10n.p2pPayoutBreakdownUnverified,
          tone: TradeDialogTone.warning,
        ),
        (
          text: l10n.p2pPayoutRateTermsUnreadLine,
          tone: TradeDialogTone.warningLine,
        ),
        (
          text: l10n.p2pPayoutRateTermsUnreadDetail,
          tone: TradeDialogTone.warningLine,
        ),
      ],
      PayoutRateChecked(:final check, :final basis, :final against) => [
        // At 9, a coordinator's figure that moved since the invoice it asked: said first, in the alert colour (security review of #182, C2).
        if (basis case PayoutRateTold(:final told, :final asked))
          (
            text: l10n.p2pPayoutRateToldMoved(
              coordinator,
              formats.bigSats(told.value),
              formats.bigSats(asked.value),
            ),
            tone: TradeDialogTone.alert,
          ),
        // At 9, a contract seen late whose invoice was never seen here: said first, in the alert colour (second security review of #182, R9).
        if (basis is PayoutRateNotSeen)
          (text: l10n.p2pPayoutRateNotSeen, tone: TradeDialogTone.alert),
        // At 15, fewer sats than at 6 or 8 for the contract (#281), where no breakdown says it: the red alert's two lines, its explanation and that nothing presses, there being no detail here.
        if (basis is PayoutRateBelowFirst && !comparisonInBreakdown)
          ...againstFirstLines(context, basis, check.asked),
        // At 6, 8 and 15 the payout panel's breakdown says it, where it is drawn (#250, #281).
        if (!(comparisonInBreakdown && atPayout(basis)))
          ...switch (check) {
            WalletRateCompared(:final price, :final expected, :final gapHundredths) => [
              // At 9, the invoice this app kept compared alone (`PayoutRateAskedOnly`) arises only beside the state machine's alert (a read refused, the coordinator's figures missing or not agreeing): its neutral line is not said beside that alert, on the screen as in « Confirm … sent »; its red alert still is, and the line comes back with the coordinator's figures once the alert goes (#228, the ticket's comment; R4 of the security review of #219). At 15 beside fewer sats than at 6 or 8, not said either (#281).
              if (basis is! PayoutRateAskedOnly && !basis.alertsAgainstFirst)
                (
                  text: l10n.p2pPayoutRateWallet(
                    formats.orderRate(price),
                    check.currency.code,
                    amount,
                    formats.bigSats(expected.value),
                    formats.bigSats(check.asked.value),
                    formats.gap(gapHundredths),
                  ),
                  tone: TradeDialogTone.plain,
                ),
              // At 9 with nothing kept (most often a restart between 8 and 9, a normal case): the figure compared is the coordinator's of now, said plainly, the user asked to compare it with the invoice (functional review of #182, U3, #207).
              if (basis is PayoutRateToldNow)
                (
                  text: l10n.p2pPayoutRateToldNow(coordinator),
                  tone: TradeDialogTone.plain,
                ),
              // The red alert in the owner's two lines (validated on 2026-11-24, #250): what happens and the gap, then the two figures, each named by whom it comes from; then the validated explanation, which the breakdown keeps in its detail.
              if (check.warns) ...[
                (
                  text: l10n.p2pPayoutRateAgainst(formats.gap(gapHundredths)),
                  tone: TradeDialogTone.alert,
                ),
                (
                  text: l10n.p2pPayoutBreakdownAgainstFigures(
                    formats.bigSats(expected.value),
                    formats.bigSats(check.asked.value),
                  ),
                  tone: TradeDialogTone.alertFigures,
                ),
                // Its explanation, the threshold and what to do, under it: no detail holds it here, at 9 and in « Confirm … sent », the last moment before the money is sent (security review of #250, R4).
                (
                  text: l10n.p2pPayoutBreakdownAgainstDetail(
                    formats.threshold(TradeTolerances.walletRateGap),
                  ),
                  tone: TradeDialogTone.alertFigures,
                ),
              ],
            ],
            WalletRateNotPriced() => [
              (
                text: l10n.p2pPayoutRateNotPriced(
                  check.currency.code,
                  coordinator,
                ),
                tone: TradeDialogTone.warning,
              ),
              // An order made here whose contract moved against the buyer beyond the owner's threshold since it was made (#237): the orange alert, then its explanation, there being no detail at 9 nor in « Confirm … sent ».
              if (against != null) ...[
                (
                  text: l10n.p2pRateAgainstSinceMade(formats.gapSize(against)),
                  tone: TradeDialogTone.warning,
                ),
                (
                  text: l10n.p2pRateAgainstSinceMadeDetail(check.currency.code),
                  tone: TradeDialogTone.warningLine,
                ),
              ],
            ],
            WalletRateUnverified() => [
              (
                text: l10n.p2pPayoutRateUnverified(check.currency.code),
                tone: TradeDialogTone.warning,
              ),
            ],
          },
        // At 15 with nothing kept of 6 or 8 (#281), where no breakdown says it: the orange alert, with its explanation and that nothing presses, there being no detail here (#285).
        if ((basis is PayoutRateFirstUnknown ||
                basis is PayoutRateFirstNotSeen) &&
            !comparisonInBreakdown)
          ...againstFirstLines(context, basis, check.asked),
      ],
    };
  }

  /// The contract's amount as the rule's line writes it: the one the rule compares, as asked here ([TradeSeen.contractAmount]: a range's amount kept with the contract, or the terms' fixed amount), never the read's alone (#183, its security review C4); the order's own only where nothing was asked here ([TradeSeen.asked] unknown), as before; nothing while the amount read does not agree, when no line names it.
  static String amountOf(BuildContext context, TradeSeen seen) {
    final formats = P2pFormats.of(context);
    if (seen.contractAmount case final amount?) return formats.amount(amount);
    final order = seen.order;
    if (order == null || seen.asked != null || seen.contractAmountMoved) {
      return '';
    }
    final taken = order.takenAmount;
    return taken == null
        ? formats.orderAmount(order.amount)
        : formats.amount(taken);
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final l10n = P2pLocalizations.of(context);
    final lines = linesOf(
      context,
      state,
      coordinator: coordinator,
      amount: amount,
      comparisonInBreakdown: comparisonInBreakdown,
    );
    if (lines.isEmpty) return const SizedBox.shrink();
    final retry = switch (state) {
      PayoutRateChecked(check: WalletRateUnverified()) ||
      PayoutRateTermsUnread() => true,
      // Kept in its place while the price is read again, not offered (#267); where the breakdown draws it, there.
      PayoutRateReading(
        last: PayoutRateChecked(check: WalletRateUnverified(), :final basis),
      ) =>
        !(comparisonInBreakdown && atPayout(basis)),
      _ => false,
    };
    final onRetry = state is PayoutRateReading ? null : this.onRetry;
    final retryShown = this.onRetry != null;
    return Semantics(
      container: true,
      liveRegion: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (i, line) in lines.indexed) ...[
            if (i > 0) const Gap(BullSpacing.xs),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // The figures' line of an alert under its bold line, without an icon of its own.
                ExcludeSemantics(
                  child:
                      line.tone == TradeDialogTone.alertFigures ||
                          line.tone == TradeDialogTone.warningLine
                      ? const SizedBox(width: 18)
                      : Icon(
                          line.tone == TradeDialogTone.plain
                              ? Icons.info_outline
                              : Icons.warning_amber_rounded,
                          size: 18,
                          color: _colourOf(context, line.tone),
                        ),
                ),
                const Gap(BullSpacing.xs),
                Expanded(
                  child: Text(
                    line.text,
                    style: text.bodyMedium?.copyWith(
                      color: _colourOf(context, line.tone),
                      fontWeight: switch (line.tone) {
                        TradeDialogTone.warning ||
                        TradeDialogTone.alert => FontWeight.bold,
                        TradeDialogTone.plain ||
                        TradeDialogTone.alertFigures ||
                        TradeDialogTone.warningLine => null,
                      },
                    ),
                  ),
                ),
              ],
            ),
          ],
          if (retry && retryShown)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: onRetry,
                child: Text(
                  l10n.p2pCommonRetry,
                  style: text.labelLarge?.copyWith(
                    color: onRetry == null ? colors.textMuted : colors.primary,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  static Color _colourOf(BuildContext context, TradeDialogTone tone) =>
      switch (tone) {
        TradeDialogTone.plain => context.bull.text,
        TradeDialogTone.warning ||
        TradeDialogTone.warningLine => context.bull.warning,
        TradeDialogTone.alert ||
        TradeDialogTone.alertFigures => context.bull.error,
      };
}
