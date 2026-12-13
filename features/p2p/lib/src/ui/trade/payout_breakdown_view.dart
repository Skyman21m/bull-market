import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';
import 'package:primitives/primitives.dart';

import '../../../generated/l10n/p2p_localizations.dart';
import '../../domain/trade/payout_breakdown.dart';
import '../../presentation/p2p_formats.dart';
import '../widgets/amount_row.dart';
import '../widgets/detail_toggle.dart';
import '../widgets/price_check_lines.dart';
import '../widgets/text_scale.dart';
import '../widgets/word_fit_text.dart';

/// What the owner's payment rule said at the payout step (6 and 8, and since #237 15) of the sats [given] by the coordinator (#182, #249), as the breakdown draws it (#228, #250): a comparison with the Bull wallet's price ([PayoutCheckCompared]), a price that could not be read ([PayoutCheckUnverified]), a currency the Bull wallet does not price ([PayoutCheckNotPriced], with the alert of #237 for an order made here) or the trade's records that could not be read ([PayoutCheckTermsUnread], #237).
///
/// The trade screen, which holds the rule, builds it from the rule's state (`PayoutRateLines.checkOf`); the payout panel only draws it. Never for a price read for the first time (read again, the check shown before stays, #267), amounts that do not agree, a comparison within the threshold beside an alert of the screen (`PayoutRateAlertAlone`: the alert speaks alone), the chat step, nor a figure of the creation's price (#234).
@immutable
sealed class PayoutCheck {
  /// The sats the rule compared: the payout panel draws the check in the breakdown only for the very sats the breakdown shows as paid ([PayoutBreakdownView.drawnOf]).
  final Sats given;

  /// At 15 only, what the rule said of [given] against the invoice asked at 6 or 8 for the same contract (#281): fewer sats ([PayoutFirstFewer], a red alert of its own) or nothing kept to compare with ([PayoutFirstUnknown], [PayoutFirstNotSeen], orange alerts of their own since #285); `null` at 6 and 8, and at 15 for as many sats or more.
  final PayoutFirstInvoice? first;

  const PayoutCheck(this.given, {this.first});

  /// Whether the comparison with the Bull wallet's price is itself an alert (red beyond the threshold, orange for a price not read, the orange alert since the order was made).
  bool get priceAlert;

  /// Whether at 15 the sats are fewer than at 6 or 8 for the same contract (#281).
  bool get fewer => first is PayoutFirstFewer;

  /// Whether it is an alert ([priceAlert], or at 15 any line against the first invoice, #285): drawn above the panel's form when no breakdown can draw it, never left out ([PayoutCheckLines]).
  bool get alert => priceAlert || first != null;
}

/// What the rule said at 15 (the payout failed, a new invoice asked) of the sats now asked against the invoice asked at 6 or 8 for the same contract (#281; design note `docs/design/phase-3-making-an-order.md` § 3.3 bis, point 4): in the reference both are the same sum, to the sat.
@immutable
sealed class PayoutFirstInvoice {
  const PayoutFirstInvoice();
}

/// Fewer sats than [first], the largest the payout panel asked at 6 or 8 for the contract, as this run of the app kept it: a red alert in two lines, its explanation in the detail; beside it no line that reassures (« A small gap is normal », the gap « (indicative) »).
final class PayoutFirstFewer extends PayoutFirstInvoice {
  final Sats first;

  const PayoutFirstFewer(this.first);

  @override
  bool operator ==(Object other) =>
      other is PayoutFirstFewer && other.first == first;

  @override
  int get hashCode => Object.hash(PayoutFirstFewer, first);
}

/// Nothing kept of the invoice asked at 6 or 8 for the contract, its payout given from this device (the app started again since, or the trade screen not shown then) or not known: « Not compared with the first invoice », an orange alert in the gap's place, its explanation in the detail (decided on 2026-12-10, #285); beside it no line that reassures, and never « A small gap is normal ».
final class PayoutFirstUnknown extends PayoutFirstInvoice {
  const PayoutFirstUnknown();

  @override
  bool operator ==(Object other) => other is PayoutFirstUnknown;

  @override
  int get hashCode => 9;
}

/// Nothing kept of the invoice asked at 6 or 8 for the contract, and no payout of this contract given from this device (#285): « Not compared: this contract's first invoice was not given from Bull Market », an orange alert in the gap's place, the explanation of [PayoutFirstUnknown] in the detail.
final class PayoutFirstNotSeen extends PayoutFirstInvoice {
  const PayoutFirstNotSeen();

  @override
  bool operator ==(Object other) => other is PayoutFirstNotSeen;

  @override
  int get hashCode => 11;
}

/// The comparison with the Bull wallet's price: [expected] the sats the contract's amount is worth at it with the order's premium, rounded down; [price] its line (the amount, the price and the premium, written by the trade screen); [gap] the gap of [given] from it, written with its sign; [warns] beyond the owner's threshold ([threshold], written), the red alert; [small] whether the gap is within the threshold both ways (`PriceCheckLines.smallGap`), the only case where « A small gap is normal » is said.
final class PayoutCheckCompared extends PayoutCheck {
  final Sats expected;
  final String price;
  final String gap;
  final bool warns;
  final String threshold;
  final bool small;

  const PayoutCheckCompared({
    required Sats given,
    required this.expected,
    required this.price,
    required this.gap,
    required this.warns,
    required this.threshold,
    required this.small,
    PayoutFirstInvoice? first,
  }) : super(given, first: first);

  @override
  bool get priceAlert => warns;

  @override
  bool operator ==(Object other) =>
      other is PayoutCheckCompared &&
      other.given == given &&
      other.expected == expected &&
      other.price == price &&
      other.gap == gap &&
      other.warns == warns &&
      other.threshold == threshold &&
      other.small == small &&
      other.first == first;

  @override
  int get hashCode =>
      Object.hash(given, expected, price, gap, warns, threshold, small, first);
}

/// The Bull wallet's price could not be read: « Amount not checked », in orange, with « Retry »; [reading] while the price is read again (#267), « Retry » shown but not offered.
final class PayoutCheckUnverified extends PayoutCheck {
  final bool reading;

  const PayoutCheckUnverified(super.given, {super.first, this.reading = false});

  @override
  bool get priceAlert => true;

  @override
  bool operator ==(Object other) =>
      other is PayoutCheckUnverified &&
      other.given == given &&
      other.first == first &&
      other.reading == reading;

  @override
  int get hashCode => Object.hash(PayoutCheckUnverified, given, first, reading);
}

/// The Bull wallet does not price the order's currency: the grey « not quoted » line (the owner's decision of 2026-11-24, #250, #249); for an order made here whose contract's sats are more than the owner's threshold against the buyer since the order was made, [against] the gap written without its sign and the currency's code, the orange alert under it and its explanation in the detail (the owner's decision of 2026-11-20, #237); never for an order taken here.
final class PayoutCheckNotPriced extends PayoutCheck {
  final ({String gap, String currency})? against;

  const PayoutCheckNotPriced(super.given, {this.against, super.first});

  @override
  bool get priceAlert => against != null;

  @override
  bool operator ==(Object other) =>
      other is PayoutCheckNotPriced &&
      other.given == given &&
      other.against == against &&
      other.first == first;

  @override
  int get hashCode => Object.hash(PayoutCheckNotPriced, given, against, first);
}

/// At 15, only the alert against the first invoice ([first]), with no comparison with the Bull wallet's price (#285): while that price is read (the comparison with the first invoice needs none), or beside the state machine's alert (amounts that do not agree, terms changed for a taker), where the breakdown is not drawn and the alert goes above the form.
final class PayoutCheckFirstOnly extends PayoutCheck {
  const PayoutCheckFirstOnly(
    super.given, {
    required PayoutFirstInvoice super.first,
  });

  @override
  bool get priceAlert => false;

  @override
  bool operator ==(Object other) =>
      other is PayoutCheckFirstOnly &&
      other.given == given &&
      other.first == first;

  @override
  int get hashCode => Object.hash(PayoutCheckFirstOnly, given, first);
}

/// This device's records of the trade could not be read, so nothing was compared (#237): « Amount not checked », in orange, with « Retry », and its own second line, the Bull wallet's price having never been asked.
final class PayoutCheckTermsUnread extends PayoutCheck {
  const PayoutCheckTermsUnread(super.given);

  @override
  bool get priceAlert => true;

  @override
  bool operator ==(Object other) =>
      other is PayoutCheckTermsUnread && other.given == given;

  @override
  int get hashCode => Object.hash(PayoutCheckTermsUnread, given);
}

/// The lean breakdown of the payout's sats, on arrival (#228; layout and words validated by the owner on 2026-11-24, #250): « Breakdown, in sats », the sats paid by the coordinator, the fees taken from them and, in bold, what the user will receive, then the gap to the Bull price ([PayoutCheckLines]). Under them, « Show details » opens the detail ([PayoutBreakdownDetail]) in the card, as the validated mock-up draws it (the owner's decision of 2026-11-24); what is under the card moves down.
///
/// On the Lightning tab ([lightning]) with an invoice: « Routing and swap fees » once this wallet made the invoice ([PayoutBreakdown.swap]), « Routing fees » before or for an invoice pasted from another wallet; « You will receive » their difference with the sats paid ([PayoutBreakdown.received]), so the lines add up by construction. On the Onchain tab, the sats paid and the gap only: the reference's table under the tabs says the swap's fees and the final amount.
///
/// Amounts aligned to the right in tabular figures, the total in bold under a rule; a label wraps rather than being cut, and under a large text the amount goes under its label, and from ×1.3 an alert's lines go right under the title (#267). The project's own: the reference shows no breakdown.
class PayoutBreakdownView extends StatelessWidget {
  final PayoutBreakdown breakdown;
  final PayoutCheck? check;
  final bool lightning;

  /// Whether nothing is compared at this step (15, a new invoice after a failed payout, on a page without the owner's rule, a composition the app does not use: since #237 the rule runs at 15 wherever it is on the page): a discreet line under the title says so, so that the breakdown does not look checked (security review of #228, C2).
  final bool notCompared;

  /// « Retry » of « Amount not checked »; `null` draws none.
  final VoidCallback? onRetry;

  /// Whether the detail is open; [onToggleDetail] opens or closes it, `null` draws no « Show details » and no detail.
  final bool detailOpen;
  final VoidCallback? onToggleDetail;

  /// Copies the invoice's amount, in the detail; `null` draws no copy.
  final VoidCallback? onCopy;

  /// Whether the amount was just copied: the icon then shows it.
  final bool copied;

  const PayoutBreakdownView({
    super.key,
    required this.breakdown,
    this.check,
    this.lightning = true,
    this.notCompared = false,
    this.onRetry,
    this.detailOpen = false,
    this.onToggleDetail,
    this.onCopy,
    this.copied = false,
  });

  /// The keys of « Show details » and of the detail, for the tests.
  static const detailToggle = ValueKey('payout-detail-toggle');
  static const detail = ValueKey('payout-detail');

  /// The keys of the rows, for the tests.
  static const notComparedLine = ValueKey('payout-breakdown-not-compared');
  static const givenRow = ValueKey('payout-breakdown-given');
  static const feesRow = ValueKey('payout-breakdown-fees');
  static const receivedRow = ValueKey('payout-breakdown-received');

  /// [check] when it is for the very sats [breakdown] shows as paid; `null` otherwise: a figure that changed since the rule compared is compared again by the rule, never drawn against an older comparison.
  static PayoutCheck? drawnOf(PayoutBreakdown? breakdown, PayoutCheck? check) =>
      breakdown != null && check != null && check.given == breakdown.given
      ? check
      : null;

  @override
  Widget build(BuildContext context) {
    final l10n = P2pLocalizations.of(context);
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final formats = P2pFormats.of(context);
    String sats(Sats sats) => formats.bigSats(sats.value);
    String less(Sats sats) => formats.bigSats(-sats.value);
    final drawn = drawnOf(breakdown, check);
    // The figure at fault: beyond the Bull wallet's threshold, or at 15 fewer sats than at 6 or 8 (#281).
    final warns =
        (drawn is PayoutCheckCompared && drawn.warns) ||
        (drawn?.fewer ?? false);
    final fees = breakdown.fees;
    final received = breakdown.received;
    final lines = drawn == null
        ? null
        : PayoutCheckLines(check: drawn, onRetry: onRetry);
    // With a large text the amounts go under their labels and take twice the room: an alert's lines go right under the title, where they are read first; measured on 320 × 568 points in the app's font, they fell 300 to 560 points lower under the three rows of figures at ×2 and ×3 (#267). From ×1.3 too, where the amounts still stand beside their labels: measured at the step's opening on 320 × 568 points, the French alert's bold line under the figures ran past the bottom of the screen (from 539 to 595 points), right under the title it ends at 467 (#267). The scale is the rounded one of `textScaleOf`: Android 14 and later give 1.2999999523 at their ×1.3, which a raw comparison would leave under the figures (review of PR 436, C1). At the usual sizes, the validated mock-up: in the gap's place.
    final alertFirst =
        (drawn?.alert ?? false) &&
        textScaleOf(context) >= AmountRow.stackedFrom;
    return AmountCard(
      children: [
        WordFitText(
          l10n.p2pPayoutBreakdownTitle,
          style: text.labelMedium?.copyWith(color: colors.textMuted),
        ),
        if (alertFirst) ?lines,
        if (notCompared && drawn == null)
          WordFitText(
            l10n.p2pPayoutBreakdownNotCompared,
            key: notComparedLine,
            style: text.bodySmall?.copyWith(color: colors.textMuted),
          ),
        const Gap(BullSpacing.xxs),
        // Beyond the rule's threshold the figure at fault in the alert colour, beside the gap's alert (the owner's choice of 2026-11-20, #250).
        AmountRow(
          key: givenRow,
          label: l10n.p2pPayoutBreakdownGiven,
          amount: sats(breakdown.given),
          tone: warns ? AmountRowTone.alert : AmountRowTone.plain,
        ),
        if (lightning && fees != null && received != null) ...[
          AmountRow(
            key: feesRow,
            label: breakdown.swap == null
                ? l10n.p2pPayoutBreakdownRoutingFees
                : l10n.p2pPayoutBreakdownFees,
            amount: less(fees),
          ),
          Divider(
            height: BullSpacing.xs,
            thickness: 1,
            color: colors.outlineVariant,
          ),
          AmountRow(
            key: receivedRow,
            label: l10n.p2pPayoutBreakdownReceived,
            amount: sats(received),
            tone: AmountRowTone.total,
          ),
        ],
        if (!alertFirst) ?lines,
        // In the card, under the gap's line (or the alert's two lines, or « not quoted »), as the validated mock-up draws it (the owner's decision of 2026-11-24).
        if (onToggleDetail case final toggle?) ...[
          DetailToggle(key: detailToggle, open: detailOpen, onPressed: toggle),
          if (detailOpen)
            PayoutBreakdownDetail(
              key: detail,
              breakdown: breakdown,
              check: drawn,
              lightning: lightning,
              onCopy: onCopy,
              copied: copied,
            ),
        ],
      ],
    );
  }
}

/// What the rule said of the sats paid, in the breakdown or, when no breakdown can draw it, alone above the payout panel's form (an alert is never left out), drawn by [PriceCheckLines]: the gap to the Bull price as information; beyond the threshold the red alert in two lines, its bold line in the gap's place and the two figures under it (« the coordinator pays »); « Amount not checked » in orange with « Retry » and its second line; the grey « not quoted » line. Always visible without a tap; the explanations are in the detail ([PayoutBreakdownDetail]).
class PayoutCheckLines extends StatelessWidget {
  final PayoutCheck check;
  final VoidCallback? onRetry;

  /// Whether the alert's explanation is said under its two lines: where the check is drawn alone above the form, with no breakdown and so no detail to hold it (#250), once its own « Show details » opened it (#285).
  final bool explained;

  /// Whether only the lines against the invoice of 6 or 8 are drawn, not the comparison with the Bull wallet's price: above the form, for a comparison within the threshold of other sats than the breakdown's, which is never drawn there (#283).
  final bool firstOnly;

  const PayoutCheckLines({
    super.key,
    required this.check,
    this.onRetry,
    this.explained = false,
    this.firstOnly = false,
  });

  static const explanation = PriceCheckLines.explanationLine;

  static const gapRow = PriceCheckLines.gapRow;
  static const alertRow = PriceCheckLines.alertRow;
  static const alertFigures = PriceCheckLines.alertFigures;
  static const unverifiedRow = PriceCheckLines.unverifiedRow;
  static const unverifiedLine = PriceCheckLines.unverifiedLine;
  static const notPricedRow = PriceCheckLines.notPricedRow;

  /// The keys of the lines of 15 against the invoice of 6 or 8 (#281), for the tests.
  static const fewerRow = ValueKey('payout-first-fewer');
  static const fewerFigures = ValueKey('payout-first-fewer-figures');
  static const fewerExplanation = ValueKey('payout-first-fewer-explanation');
  static const unknownLine = ValueKey('payout-first-unknown');
  static const unknownExplanation = ValueKey(
    'payout-first-unknown-explanation',
  );

  /// The keys of the line of an invoice never given from this device, of its explanation and of « No rush » (#285), for the tests.
  static const notSeenLine = ValueKey('payout-first-not-seen');
  static const notSeenExplanation = ValueKey(
    'payout-first-not-seen-explanation',
  );
  static const noRush = ValueKey('payout-first-no-rush');

  /// Whether [check], drawn with [firstOnly], has an explanation to say when [explained]: what « Show details » opens where the check is drawn alone above the form (#285, the owner's rule of 2026-11-25: an alert's explanation is never shown at once).
  static bool explains(PayoutCheck check, {bool firstOnly = false}) =>
      check.first != null ||
      (!firstOnly &&
          switch (check) {
            PayoutCheckCompared(:final warns) => warns,
            PayoutCheckUnverified() || PayoutCheckTermsUnread() => true,
            PayoutCheckNotPriced(:final against) => against != null,
            PayoutCheckFirstOnly() => false,
          });

  @override
  Widget build(BuildContext context) {
    final price = firstOnly ? null : _priceLines(context);
    final first = _firstLines(context);
    if (first == null) return price ?? const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [?price, first],
    );
  }

  /// At 15, the lines against the invoice of 6 or 8 (#281): fewer sats, the red alert in two lines; nothing kept, the orange alert in one line (#285); where no detail holds it, the explanation and that nothing presses under them; `null` otherwise.
  Widget? _firstLines(BuildContext context) {
    final l10n = P2pLocalizations.of(context);
    final formats = P2pFormats.of(context);
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    Widget line(Key key, String words, Color color) => Padding(
      padding: const EdgeInsets.only(bottom: BullSpacing.xxs / 2),
      child: WordFitText(
        words,
        key: key,
        style: text.bodyMedium?.copyWith(color: color),
      ),
    );
    return switch (check.first) {
      PayoutFirstFewer(:final first) => Semantics(
        container: true,
        liveRegion: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AmountRow(
              key: fewerRow,
              label: l10n.p2pPayoutFirstFewer,
              tone: AmountRowTone.alert,
              icon: Icons.warning_amber_rounded,
            ),
            line(
              fewerFigures,
              l10n.p2pPayoutFirstFewerFigures(
                formats.bigSats(first.value),
                formats.bigSats(check.given.value),
              ),
              colors.error,
            ),
            if (explained) ...[
              line(
                fewerExplanation,
                l10n.p2pPayoutFirstFewerDetail,
                colors.error,
              ),
              line(noRush, l10n.p2pPayoutFirstNoRush, colors.error),
            ],
          ],
        ),
      ),
      // Not compared with the first invoice: an orange alert, as « Amount not checked », its explanation behind « Show details » (decided on 2026-12-10, #285).
      PayoutFirstUnknown() || PayoutFirstNotSeen() => Semantics(
        container: true,
        liveRegion: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // One title for both, « never given here » said in the explanation only (#285, decided on 2026-12-10).
            AmountRow(
              key: check.first is PayoutFirstNotSeen
                  ? notSeenLine
                  : unknownLine,
              label: l10n.p2pPayoutFirstUnknown,
              tone: AmountRowTone.warning,
              icon: Icons.warning_amber_rounded,
            ),
            if (explained) ...[
              if (check.first is PayoutFirstNotSeen)
                line(
                  notSeenExplanation,
                  l10n.p2pPayoutFirstNotSeenDetail,
                  colors.warning,
                ),
              line(
                unknownExplanation,
                l10n.p2pPayoutFirstUnknownDetail,
                colors.warning,
              ),
              line(noRush, l10n.p2pPayoutFirstNoRush, colors.warning),
            ],
          ],
        ),
      ),
      null => null,
    };
  }

  /// The lines of the comparison with the Bull wallet's price; `null` for a gap within the threshold beside an alert against the first invoice (fewer sats than at 6 or 8, #281, or not compared with it, #285), a line « (indicative) » that would reassure beside it, and where no price was compared ([PayoutCheckFirstOnly]).
  Widget? _priceLines(BuildContext context) {
    final l10n = P2pLocalizations.of(context);
    final formats = P2pFormats.of(context);
    return switch (check) {
      PayoutCheckFirstOnly() => null,
      PayoutCheckCompared(:final warns) when !warns && check.first != null =>
        null,
      PayoutCheckCompared(:final warns, :final gap) when !warns =>
        PriceCheckLines.gap(gap),
      PayoutCheckCompared(
        :final gap,
        :final expected,
        :final given,
        :final threshold,
      ) =>
        PriceCheckLines.against(
          gap,
          figures: l10n.p2pPayoutBreakdownAgainstFigures(
            formats.bigSats(expected.value),
            formats.bigSats(given.value),
          ),
          explanation: explained
              ? l10n.p2pPayoutBreakdownAgainstDetail(threshold)
              : null,
        ),
      PayoutCheckUnverified(:final reading) => PriceCheckLines.unverified(
        onRetry: onRetry,
        retrying: reading,
        explanation: explained ? l10n.p2pPayoutBreakdownUnverifiedDetail : null,
      ),
      PayoutCheckTermsUnread() => PriceCheckLines.unverified(
        onRetry: onRetry,
        line: l10n.p2pPayoutRateTermsUnreadLine,
        explanation: explained ? l10n.p2pPayoutRateTermsUnreadDetail : null,
      ),
      PayoutCheckNotPriced(:final against) => PriceCheckLines.notPriced(
        against: switch (against) {
          (:final gap, currency: _) => l10n.p2pRateAgainstSinceMade(gap),
          null => null,
        },
        explanation: switch (against) {
          (gap: _, :final currency) when explained =>
            l10n.p2pRateAgainstSinceMadeDetail(currency),
          _ => null,
        },
      ),
    };
  }
}

/// The breakdown's detail, opened by « Show details » inside the breakdown's card, under the gap's line (the validated mock-up of the payout screen, the owner's decision of 2026-11-24, #250), in this order: what Bull Wallet expected and its price's line, the coordinator's fee already deducted, on the Lightning tab the routing fees, « Your invoice » with the copy of its amount (the reference's copy beside « Submit invoice for … sats », `Forms/LightningPayout.tsx:556-577`) and the swap service's fee, then one paragraph: « A small gap is normal… » beside a gap within the threshold both ways only, never beside an alert; the red alert's explanation; « Amount not checked »'s.
class PayoutBreakdownDetail extends StatelessWidget {
  final PayoutBreakdown breakdown;

  /// The rule's check as the summary draws it ([PayoutBreakdownView.drawnOf]).
  final PayoutCheck? check;
  final bool lightning;

  /// Copies the invoice's amount; `null` draws no copy.
  final VoidCallback? onCopy;

  /// Whether the amount was just copied: the icon then shows it.
  final bool copied;

  const PayoutBreakdownDetail({
    super.key,
    required this.breakdown,
    this.check,
    this.lightning = true,
    this.onCopy,
    this.copied = false,
  });

  static const valueRow = ValueKey('payout-breakdown-value');
  static const priceLine = ValueKey('payout-breakdown-price');
  static const feeRow = ValueKey('payout-breakdown-coordinator-fee');
  static const budgetRow = ValueKey('payout-breakdown-routing-budget');
  static const invoiceRow = ValueKey('payout-breakdown-invoice');
  static const swapRow = ValueKey('payout-breakdown-swap-fee');
  static const explanation = ValueKey('payout-breakdown-explanation');

  @override
  Widget build(BuildContext context) {
    final l10n = P2pLocalizations.of(context);
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final formats = P2pFormats.of(context);
    String sats(Sats sats) => formats.bigSats(sats.value);
    String less(Sats sats) => formats.bigSats(-sats.value);
    final check = this.check;
    final fee = breakdown.coordinatorFee;
    final budget = breakdown.routingBudget;
    final invoice = breakdown.invoice;
    final swap = breakdown.swap;
    final paragraph = switch (check) {
      // Within the threshold both ways only (functional review of #268, C1); never at 15 when the sum is not known to be that of 6 or 8, fewer or not kept (#281).
      PayoutCheckCompared(warns: false, small: false) => null,
      PayoutCheckCompared(warns: false, first: PayoutFirstInvoice()) => null,
      PayoutCheckCompared(warns: false) => (
        l10n.p2pPayoutBreakdownSmallGap,
        colors.text,
      ),
      PayoutCheckCompared(:final threshold) => (
        l10n.p2pPayoutBreakdownAgainstDetail(threshold),
        colors.error,
      ),
      PayoutCheckUnverified() => (
        l10n.p2pPayoutBreakdownUnverifiedDetail,
        colors.warning,
      ),
      PayoutCheckTermsUnread() => (
        l10n.p2pPayoutRateTermsUnreadDetail,
        colors.warning,
      ),
      // The orange alert of #237: its explanation, the owner's words.
      PayoutCheckNotPriced(against: (gap: _, :final currency)) => (
        l10n.p2pRateAgainstSinceMadeDetail(currency),
        colors.warning,
      ),
      PayoutCheckNotPriced() || PayoutCheckFirstOnly() || null => null,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (check case PayoutCheckCompared(:final expected, :final price)) ...[
          AmountRow(
            key: valueRow,
            label: l10n.p2pPayoutBreakdownValue,
            amount: sats(expected),
          ),
          AmountRow(key: priceLine, label: price, tone: AmountRowTone.detail),
        ],
        if (fee != null)
          AmountRow(
            key: feeRow,
            label: l10n.p2pPayoutBreakdownCoordinatorFee,
            amount: sats(fee),
          ),
        if (lightning && budget != null && invoice != null) ...[
          AmountRow(
            key: budgetRow,
            label: l10n.p2pPayoutBreakdownRoutingBudget,
            amount: less(budget),
          ),
          AmountRow(
            key: invoiceRow,
            label: l10n.p2pPayoutBreakdownInvoice,
            amount: sats(invoice),
            trailing: switch (onCopy) {
              final onCopy? => IconButton(
                tooltip: copied
                    ? l10n.p2pCommonCopied
                    : l10n.p2pPayoutCopyAmount,
                onPressed: onCopy,
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  copied ? Icons.check : Icons.content_copy,
                  size: 18,
                  color: colors.primary,
                ),
              ),
              null => null,
            },
          ),
          if (swap != null)
            AmountRow(
              key: swapRow,
              label: l10n.p2pPayoutBreakdownSwapFee,
              amount: less(swap.fee),
            ),
        ],
        if (paragraph case (final line, final color)) ...[
          const Gap(BullSpacing.xs),
          WordFitText(
            line,
            key: explanation,
            style: text.bodyMedium?.copyWith(color: color),
          ),
        ],
        // At 15, the explanation of the lines against the invoice of 6 or 8, after the Bull wallet's (#281), then that nothing presses (#285: an order at 15 does not expire in the reference): an alert never silences another.
        ...switch (check?.first) {
          PayoutFirstFewer() => [
            const Gap(BullSpacing.xs),
            WordFitText(
              l10n.p2pPayoutFirstFewerDetail,
              key: PayoutCheckLines.fewerExplanation,
              style: text.bodyMedium?.copyWith(color: colors.error),
            ),
            WordFitText(
              l10n.p2pPayoutFirstNoRush,
              key: PayoutCheckLines.noRush,
              style: text.bodyMedium?.copyWith(color: colors.error),
            ),
          ],
          PayoutFirstUnknown() || PayoutFirstNotSeen() => [
            const Gap(BullSpacing.xs),
            if (check?.first is PayoutFirstNotSeen)
              WordFitText(
                l10n.p2pPayoutFirstNotSeenDetail,
                key: PayoutCheckLines.notSeenExplanation,
                style: text.bodyMedium?.copyWith(color: colors.warning),
              ),
            WordFitText(
              l10n.p2pPayoutFirstUnknownDetail,
              key: PayoutCheckLines.unknownExplanation,
              style: text.bodyMedium?.copyWith(color: colors.warning),
            ),
            WordFitText(
              l10n.p2pPayoutFirstNoRush,
              key: PayoutCheckLines.noRush,
              style: text.bodyMedium?.copyWith(color: colors.warning),
            ),
          ],
          null => const <Widget>[],
        },
      ],
    );
  }
}
