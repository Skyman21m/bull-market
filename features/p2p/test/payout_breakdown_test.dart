import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/public/p2p_wallet_port.dart';
import 'package:p2p/src/domain/trade/trade_terms.dart';
import 'package:p2p/src/domain/trade/wallet_rate_check.dart';
import 'package:p2p/src/domain/usecases/trade/check_payout_rate_usecase.dart';
import 'package:p2p/src/presentation/p2p_formats.dart';
import 'package:p2p/src/presentation/payout_rate_cubit.dart';
import 'package:p2p/src/ui/trade/payout_rate_line.dart';
import 'package:p2p/src/ui/widgets/trade_dialog_body.dart';
import 'package:p2p/src/domain/trade/payout_breakdown.dart';
import 'package:p2p/src/domain/trade/trade_payout.dart';
import 'package:p2p/src/domain/trade/trade_warning.dart';
import 'package:p2p/src/domain/trade/trade_watch.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/ui/trade/payout_breakdown_view.dart';
import 'package:p2p/src/ui/widgets/amount_row.dart';
import 'package:p2p/src/ui/widgets/detail_toggle.dart';
import 'package:p2p/src/ui/widgets/price_check_lines.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';

import 'support/harness.dart';
import 'support/maker_orders.dart';
import 'support/trade_orders.dart';
import 'support/trade_screens.dart';

/// The breakdown of the buyer's payout (#228), from the state machine's own statuses of a take answered as the reference answers a buyer (`test/support/trade_orders.dart`: `satoshis_now` the order's `last_satoshis`, `trade_satoshis` and `invoice_amount` the trade's sats less the taker fee, `api/views.py:324`, `:345-371`, `api/logics.py:650-669`): every line, the sums to the sat whatever the sats and the budget, and each line that is missing.
void main() {
  final record = TradeScreenStatuses.record;
  late TradeScreenStatuses statuses;
  late TradeSeen six;

  setUpAll(() async {
    statuses = await TradeScreenStatuses.make();
    six = await statuses.waitingForBoth();
  });

  PayoutAsk askOf(TradeSeen seen) => switch (PayoutAsk.of(record, seen)) {
    Ok(:final value) => value,
    Err(:final failure) => throw StateError('$failure'),
  };

  PayoutBreakdown breakdownOf(
    TradeSeen seen, {
    RoutingBudgetPpm budget = RoutingBudgetPpm.referenceDefault,
    ({Sats amount, Sats received})? wallet,
  }) =>
      PayoutBreakdown.of(askOf(seen), budget: budget, wallet: wallet) ??
      (throw StateError('no breakdown'));

  Sats sats(int value) => Sats.fromInt(value);

  test(
    'every line at 6: given, the coordinator\'s fee, the routing budget, the invoice, then the swap service\'s fee and what is received',
    () {
      // 106,900 sats fixed at the take; the taker fee of 0.175 % is 187 sats (`round(187.075)`); 1,000 ppm of 106,713 is 106.713, truncated by the coordinator to an invoice of 106,606.
      expect(six.status.warnings, isEmpty);
      final breakdown = breakdownOf(
        six,
        wallet: (amount: sats(106606), received: sats(106400)),
      );
      expect(breakdown.given, sats(106713));
      expect(breakdown.coordinatorFee, sats(187));
      expect(breakdown.routingBudget, sats(107));
      expect(breakdown.invoice, sats(106606));
      expect(breakdown.swap?.fee, sats(206));
      expect(breakdown.swap?.received, sats(106400));
      expect(breakdown.toString(), 'PayoutBreakdown');
    },
  );

  test('the same at 8, and at 15 once the failed invoice expired', () async {
    final eight = await statuses.waitingForPayout();
    expect(breakdownOf(eight), breakdownOf(six));
    final fifteen = await statuses.read(eight, orderJson(15));
    expect(breakdownOf(fifteen).invoice, sats(106606));
  });

  test(
    'the sums fall to the sat for every sats fixed at the take and every budget, with the reference\'s own roundings',
    () async {
      final bond = await statuses.bondStep();
      for (var last = 104800; last <= 109000; last += 137) {
        final seen = await statuses.read(bond, orderJson(6, last: last));
        expect(seen.status.warnings, isEmpty, reason: '$last');
        for (final ppm in const [0, 1, 999, 1000, 5000, 10000, 33333, 99998]) {
          final budget = RoutingBudgetPpm.of(ppm) ?? fail('$ppm');
          final given = payoutOf(last);
          // The invoice as the reference computes it: `Math.floor(trade − trade × ppm / 10⁶)` (`Forms/LightningPayout.tsx:110-113`), `int(…)` at the coordinator (`api/logics.py:869-872`).
          final invoice = (given - given * (ppm / 1000000)).floor();
          final received = invoice - 1 - (last % 300);
          final breakdown = breakdownOf(
            seen,
            budget: budget,
            wallet: (amount: sats(invoice), received: sats(received)),
          );
          final fee = breakdown.coordinatorFee ?? fail('no fee');
          final routing = breakdown.routingBudget ?? fail('no budget');
          final swap = breakdown.swap ?? fail('no swap');
          expect(breakdown.given, sats(given), reason: '$last $ppm');
          expect(breakdown.invoice, sats(invoice), reason: '$last $ppm');
          expect(breakdown.given.value + fee.value, BigInt.from(last));
          expect(fee, sats(feeOf(last)), reason: '$last');
          expect(
            breakdown.given.value - routing.value,
            breakdown.invoice?.value,
          );
          expect(swap.received.value + swap.fee.value, BigInt.from(invoice));
          expect(swap.received, sats(received));
        }
      }
    },
  );

  test(
    'a half of a sat in the fee: the coordinator\'s own rounding, never another, in the line',
    () async {
      // 106,000 × 0.175 % is 185.5: the figures the coordinator gives decide, the line is their difference.
      final seen = await statuses.read(
        await statuses.bondStep(),
        orderJson(6, last: 106000),
      );
      expect(seen.status.warnings, isEmpty);
      final breakdown = breakdownOf(seen);
      final given = seen.order?.tradeSatoshis ?? fail('no trade_satoshis');
      expect(breakdown.given, given);
      expect(
        breakdown.coordinatorFee?.value,
        BigInt.from(106000) - given.value,
      );
    },
  );

  group('a line missing', () {
    test(
      'no invoice made by this wallet: the lines stop at « Your invoice »',
      () {
        final breakdown = breakdownOf(six);
        expect(breakdown.invoice, sats(106606));
        expect(breakdown.swap, isNull);
      },
    );

    test(
      'an invoice of this wallet for another amount (the budget changed since): no swap lines, never figures of another invoice',
      () {
        final breakdown = breakdownOf(
          six,
          budget: RoutingBudgetPpm.of(0) ?? fail('0'),
          wallet: (amount: sats(106606), received: sats(106400)),
        );
        expect(breakdown.invoice, sats(106713));
        expect(breakdown.routingBudget, sats(0));
        expect(breakdown.swap, isNull);
      },
    );

    test('figures of a wallet that do not hold together: no swap lines', () {
      for (final received in [0, 106607]) {
        expect(
          breakdownOf(
            six,
            wallet: (amount: sats(106606), received: sats(received)),
          ).swap,
          isNull,
          reason: '$received',
        );
      }
    });
  });

  group('amounts that do not agree: no breakdown at all, the alert alone', () {
    Future<void> none(
      Map<String, Object?> changes,
      bool Function(TradeWarning) raised,
    ) async {
      final seen = await statuses.read(
        await statuses.bondStep(),
        orderJson(6, changes: changes),
      );
      expect(seen.status.warnings.any(raised), isTrue);
      expect(PayoutBreakdown.amountsDisagree(seen.status), isTrue);
      final ask = askOf(seen);
      expect(
        PayoutBreakdown.of(ask, budget: RoutingBudgetPpm.referenceDefault),
        isNull,
      );
    }

    test(
      'the payout\'s amount other than the trade\'s',
      () => none({
        'invoice_amount': 100000,
      }, (warning) => warning is PayoutAmountMismatch),
    );

    test(
      'a fee above the one announced (the coordinator gives less than the trade less its fee)',
      () => none({
        'trade_satoshis': 100000,
        'invoice_amount': 100000,
      }, (warning) => warning is TakerFeeAboveAnnounced),
    );

    test(
      'a fee below zero (more given than the trade\'s sats)',
      () => none({
        'trade_satoshis': 107000,
        'invoice_amount': 107000,
      }, (warning) => warning is TakerFeeAboveAnnounced),
    );

    test(
      'no `satoshis_now`: no fee can be said, and the price\'s warning',
      () => none({
        'satoshis_now': null,
      }, (warning) => warning is TradePriceOutsideOrder),
    );
  });

  test(
    'the lean figures (#250): the fees and what is received are the sats paid less one another, to the sat, with or without this wallet\'s invoice',
    () {
      final made = breakdownOf(
        six,
        wallet: (amount: sats(106606), received: sats(106400)),
      );
      expect(made.fees, sats(313));
      expect(made.received, sats(106400));
      expect(
        made.given.value - (made.fees?.value ?? BigInt.zero),
        made.received?.value,
      );
      expect(
        made.fees?.value,
        (made.routingBudget?.value ?? BigInt.zero) +
            (made.swap?.fee.value ?? BigInt.zero),
      );
      final pasted = breakdownOf(six);
      expect(pasted.fees, sats(107));
      expect(pasted.received, sats(106606));
    },
  );

  test(
    'a small gap, within the threshold both ways: the only gap beside which « A small gap is normal » is said (functional review of #268, C1)',
    () {
      for (final (hundredths, small) in [
        (34, true),
        (-25, true),
        (1000, true),
        (-1000, true),
        (1001, false),
        (-1001, false),
        (-1277, false),
        (-2584, false),
      ]) {
        expect(
          PriceCheckLines.smallGap(BigInt.from(hundredths)),
          small,
          reason: '$hundredths',
        );
      }
    },
  );

  group('the check drawn (#250)', () {
    PayoutCheck compared(int given, {bool warns = false}) =>
        PayoutCheckCompared(
          given: Sats.fromInt(given),
          expected: Sats.fromInt(107000),
          price: '100 EUR at 91,711 EUR/BTC, premium included',
          gap: warns ? '-15.83%' : '-0.27%',
          warns: warns,
          threshold: '10%',
          small: !warns,
        );

    Future<void> draw(
      WidgetTester tester,
      PayoutCheck? check, {
      bool detail = false,
    }) => tester.pumpWidget(
      harness(
        SingleChildScrollView(
          child: Column(
            children: [
              PayoutBreakdownView(
                breakdown: breakdownOf(six),
                check: PayoutBreakdownView.drawnOf(breakdownOf(six), check),
              ),
              if (detail)
                PayoutBreakdownDetail(
                  breakdown: breakdownOf(six),
                  check: PayoutBreakdownView.drawnOf(breakdownOf(six), check),
                ),
            ],
          ),
        ),
      ),
    );

    testWidgets(
      'for the very sats paid: the gap line, and in the detail what Bull Wallet expected; for other sats (a figure that changed since the rule compared): neither, never a comparison of another figure',
      (tester) async {
        await draw(tester, compared(106713), detail: true);
        expect(find.byKey(PayoutCheckLines.gapRow), findsOneWidget);
        expect(find.text('Gap to the Bull price (indicative)'), findsOneWidget);
        expect(find.text('-0.27%'), findsOneWidget);
        expect(find.byKey(PayoutBreakdownDetail.valueRow), findsOneWidget);
        expect(
          find.text(
            'A small gap is normal: the coordinator has its own price source.',
          ),
          findsOneWidget,
        );
        await draw(tester, compared(106714), detail: true);
        expect(find.byKey(PayoutCheckLines.gapRow), findsNothing);
        expect(find.byKey(PayoutBreakdownDetail.valueRow), findsNothing);
        expect(find.byKey(PayoutBreakdownDetail.explanation), findsNothing);
        expect(find.byKey(PayoutBreakdownView.givenRow), findsOneWidget);
        await draw(tester, null, detail: true);
        expect(find.byKey(PayoutBreakdownDetail.valueRow), findsNothing);
        expect(find.text('Paid by the coordinator'), findsOneWidget);
        expect(find.text('Routing fees'), findsOneWidget);
        expect(find.text('You will receive'), findsOneWidget);
        expect(find.text('Your invoice'), findsOneWidget);
      },
    );

    testWidgets(
      'a gap within the threshold on the side that does not warn but large (+12.00%): the gap line, never « A small gap is normal » (functional review of #268, C1)',
      (tester) async {
        await draw(
          tester,
          PayoutCheckCompared(
            given: Sats.fromInt(106713),
            expected: Sats.fromInt(95000),
            price: '100 EUR at 91,711 EUR/BTC, premium included',
            gap: '+12.33%',
            warns: false,
            threshold: '10%',
            small: false,
          ),
          detail: true,
        );
        expect(find.byKey(PayoutCheckLines.gapRow), findsOneWidget);
        expect(find.byKey(PayoutBreakdownDetail.valueRow), findsOneWidget);
        expect(find.textContaining('A small gap is normal'), findsNothing);
      },
    );

    testWidgets(
      'the red alert: its bold line in the gap\'s place, without « (indicative) », the two figures under it each named by whom it comes from, the figure paid in red; never « A small gap is normal » beside it',
      (tester) async {
        await draw(tester, compared(106713, warns: true), detail: true);
        expect(find.byKey(PayoutCheckLines.gapRow), findsNothing);
        expect(find.textContaining('(indicative)'), findsNothing);
        expect(find.text('Gap against you'), findsOneWidget);
        expect(find.text('-15.83%'), findsOneWidget);
        expect(
          find.text(
            'Bull Wallet expected 107,000 sats, the coordinator pays 106,713.',
          ),
          findsOneWidget,
        );
        expect(find.textContaining('A small gap is normal'), findsNothing);
        expect(
          find.text(
            'Bull Wallet redoes the calculation with its own price, premium included, and warns you beyond a 10% gap. Check the order before going on.',
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      '#267, review of PR 436 (C1): a text scaled as Android 14 and later scale it at the setting ×1.3, 1.2999999523 times each size (the platform\'s float): the red alert\'s two lines right under the breakdown\'s title, the amounts still beside their labels, as at an exact ×1.3; at ×1 in the gap\'s place under « You will receive »',
      (tester) async {
        tester.view
          ..physicalSize = const Size(320, 2400) * 3
          ..devicePixelRatio = 3;
        addTearDown(tester.view.reset);
        // `scaleFontSize(1)` from Android 14: the first step of the system's table at ×1.3, 8 sp drawn at 10.4, both in float (`TypedValue.applyDimension`), divided by 8.
        final android = Float32List.fromList([10.4])[0] / 8;
        expect(android, 1.2999999523162842);
        expect(android, lessThan(AmountRow.stackedFrom));
        // The next float, a hair above ×1.3 the other way.
        final above = android + 1 / (1 << 23);
        expect(above, 1.3000000715255737);
        expect(above, greaterThan(AmountRow.stackedFrom));
        final title = find.text('Breakdown, in sats');
        final alert = find.byKey(PriceCheckLines.alertRow);
        final figures = find.byKey(PriceCheckLines.alertFigures);
        final given = find.byKey(PayoutBreakdownView.givenRow);
        final received = find.byKey(PayoutBreakdownView.receivedRow);
        Future<void> drawAt(double scale) => tester.pumpWidget(
          harness(
            MediaQuery(
              data: MediaQueryData(
                size: const Size(320, 2400),
                textScaler: TextScaler.linear(scale),
              ),
              child: SingleChildScrollView(
                child: PayoutBreakdownView(
                  breakdown: breakdownOf(six),
                  check: compared(106713, warns: true),
                ),
              ),
            ),
          ),
        );
        await drawAt(1.3);
        final beside = tester.getRect(given).height;
        for (final scale in [android, 1.3, above]) {
          await drawAt(scale);
          final at =
              '×$scale: title ${tester.getRect(title)}, alert ${tester.getRect(alert)}, figures ${tester.getRect(figures)}, given ${tester.getRect(given)}';
          expect(tester.takeException(), isNull, reason: at);
          expect(
            tester.getRect(alert).top - tester.getRect(title).bottom,
            inInclusiveRange(0, 8),
            reason: at,
          );
          expect(
            tester.getRect(figures).top,
            greaterThanOrEqualTo(tester.getRect(alert).bottom),
            reason: at,
          );
          expect(
            tester.getRect(given).top,
            greaterThanOrEqualTo(tester.getRect(figures).bottom),
            reason: at,
          );
          expect(
            tester.getRect(given).height,
            moreOrLessEquals(beside, epsilon: 0.5),
            reason: '$at: the amount beside its label',
          );
        }
        await drawAt(1.5);
        expect(
          tester.getRect(given).height,
          greaterThan(beside + 8),
          reason: 'past ×1.3 the amount goes under its label',
        );
        await drawAt(1);
        expect(
          tester.getRect(alert).top,
          greaterThanOrEqualTo(tester.getRect(received).bottom),
        );
      },
    );

    testWidgets(
      'follow-ups of the review of PR 436 (D1): « Voir le détail » at a text a hair over ×1, as a platform computing in float may give it (as Android 14 gives 1.2999999523 at ×1.3), is drawn as at ×1, as wide as its own words; from ×1.01 it holds the width of « Masquer le détail »',
      (tester) async {
        // The next float over 1 in the platform's float: a raw `> 1` (the strict threshold tips on that side) reads it as an enlarged text.
        const over = 1 + 1 / (1 << 23);
        expect(over, 1.0000001192092896);
        Future<double> widthAt(double scale) async {
          await tester.pumpWidget(
            harness(
              MediaQuery(
                data: MediaQueryData(
                  size: const Size(390, 844),
                  textScaler: TextScaler.linear(scale),
                ),
                child: Center(
                  child: DetailToggle(open: false, onPressed: () {}),
                ),
              ),
              locale: const Locale('fr'),
            ),
          );
          expect(find.text('Voir le détail'), findsOneWidget);
          return tester.getSize(find.byType(TextButton)).width;
        }

        final normal = await widthAt(1);
        expect(
          await widthAt(over),
          moreOrLessEquals(normal, epsilon: 0.01),
          reason: 'drawn as at ×1',
        );
        // Enlarged: the label holds the room of the longer of its two words, three letters more.
        expect(await widthAt(1.01), greaterThan(normal + 20));
      },
    );

    testWidgets(
      'a narrow phone with a large text, in English and in French: nothing cut',
      (tester) async {
        tester.view
          ..physicalSize = const Size(320, 2400) * 3
          ..devicePixelRatio = 3;
        addTearDown(tester.view.reset);
        final breakdown = breakdownOf(
          six,
          wallet: (amount: sats(106606), received: sats(106400)),
        );
        for (final check in [
          compared(106713, warns: true),
          compared(106713),
          PayoutCheckUnverified(Sats.fromInt(106713)),
          PayoutCheckNotPriced(Sats.fromInt(106713)),
          // #237: the orange alert since the order was made, and the records not read.
          PayoutCheckNotPriced(
            Sats.fromInt(106713),
            against: (gap: '10,72 %', currency: 'GBP'),
          ),
          PayoutCheckTermsUnread(Sats.fromInt(106713)),
        ]) {
          for (final (locale, scale) in [
            for (final locale in const [Locale('en'), Locale('fr')])
              for (final scale in const [1.0, 2.0, 3.0]) (locale, scale),
          ]) {
            await tester.pumpWidget(
              harness(
                MediaQuery(
                  data: MediaQueryData(
                    size: const Size(320, 2400),
                    textScaler: TextScaler.linear(scale),
                  ),
                  child: SingleChildScrollView(
                    child: Column(
                      children: [
                        PayoutBreakdownView(
                          breakdown: breakdown,
                          check: check,
                          onRetry: () {},
                        ),
                        DetailToggle(open: true, onPressed: () {}),
                        PayoutBreakdownDetail(
                          breakdown: breakdown,
                          check: check,
                          onCopy: () {},
                        ),
                        // Alone above the form, its explanation under it (#250, #237).
                        PayoutCheckLines(
                          check: check,
                          onRetry: () {},
                          explained: true,
                        ),
                      ],
                    ),
                  ),
                ),
                locale: locale,
              ),
            );
            expect(
              tester.takeException(),
              isNull,
              reason: '$check $locale $scale',
            );
          }
        }
      },
    );
  });

  testWidgets(
    '#237 at 9 and in « Confirm … sent », a narrow phone with a large text, in English and in French: « Amount not checked » of records not read, and the orange alert since the order was made, nothing cut',
    (tester) async {
      tester.view
        ..physicalSize = const Size(320, 2400) * 3
        ..devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final maker = switch (madeTerms().side) {
        MadeSide(:final maker) => maker,
      };
      final notPriced = WalletRateCheck.ofMakerPayout(
        maker,
        amount: FiatAmount.tryCreate(100) ?? (throw StateError('100')),
        received: Sats.fromInt(178526),
        wallet: const P2pWalletRateNotPriced(),
      );
      const step = PayoutRateStep(0, fiatSent: true);
      for (final state in <PayoutRateState>[
        const PayoutRateTermsUnread(step),
        PayoutRateChecked(
          step,
          notPriced,
          basis: const PayoutRateToldNow(),
          against: BigInt.from(1072),
        ),
      ]) {
        for (final (locale, scale) in [
          for (final locale in const [Locale('en'), Locale('fr')])
            for (final scale in const [1.0, 2.0, 3.0]) (locale, scale),
        ]) {
          await tester.pumpWidget(
            harness(
              MediaQuery(
                data: MediaQueryData(
                  size: const Size(320, 2400),
                  textScaler: TextScaler.linear(scale),
                ),
                child: Builder(
                  builder: (context) => SingleChildScrollView(
                    child: Column(
                      children: [
                        PayoutRateLines(
                          state: state,
                          coordinator: 'Temple of Sats',
                          amount: '100',
                          onRetry: () {},
                        ),
                        TradeDialogBody(
                          title: 'Confirm 100 EUR sent',
                          text: 'Confirm that you sent 100 EUR.',
                          backLabel: 'Go back',
                          onBack: () {},
                          goLabel: 'Confirm',
                          onGo: () {},
                          lines: PayoutRateLines.linesOf(
                            context,
                            state,
                            coordinator: 'Temple of Sats',
                            amount: '100',
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              locale: locale,
            ),
          );
          expect(
            tester.takeException(),
            isNull,
            reason: '$state $locale $scale',
          );
        }
      }
    },
  );

  testWidgets(
    '#283, #285: at 15 where no payout panel draws the breakdown (a composition the app does not use, the rule\'s cubit and the panel\'s being registered together), the rule\'s lines say the alert of fewer sats than at 6 or 8 with its figures, its explanation and that nothing presses, never the neutral comparison beside it; nothing kept, the orange « Not compared with the first invoice » (or the line of an invoice never given here), its explanation and that nothing presses, never the neutral comparison either; with the panel, none of it here',
    (tester) async {
      final maker = switch (madeTerms().side) {
        MadeSide(:final maker) => maker,
      };
      // 100 EUR at a premium of 2 % and the Bull wallet's 91,711.15 EUR/BTC: about 106,900 sats expected, 106,713 within the threshold.
      final within = WalletRateCheck.ofMakerPayout(
        maker,
        amount: FiatAmount.tryCreate(100) ?? (throw StateError('100')),
        received: Sats.fromInt(106713),
        wallet: P2pWalletRateRead(91711.15),
      );
      expect(within, isA<WalletRateCompared>());
      expect((within as WalletRateCompared).warns, isFalse);
      const step = PayoutRateStep(0, fiatSent: false);
      final fewer = PayoutRateChecked(
        step,
        within,
        basis: PayoutRateBelowFirst(Sats.fromInt(110000)),
      );
      final unknown = PayoutRateChecked(
        step,
        within,
        basis: const PayoutRateFirstUnknown(),
      );
      final notSeen = PayoutRateChecked(
        step,
        within,
        basis: const PayoutRateFirstNotSeen(),
      );
      for (final locale in const [Locale('en'), Locale('fr')]) {
        late List<TradeDialogLine> fewerLines;
        late List<TradeDialogLine> unknownLines;
        late List<TradeDialogLine> notSeenLines;
        late List<TradeDialogLine> inPanel;
        late P2pLocalizations l10n;
        late P2pFormats formats;
        await tester.pumpWidget(
          harness(
            Builder(
              builder: (context) {
                l10n = P2pLocalizations.of(context);
                formats = P2pFormats.of(context);
                List<TradeDialogLine> linesOf(
                  PayoutRateState state, {
                  bool inBreakdown = false,
                }) => PayoutRateLines.linesOf(
                  context,
                  state,
                  coordinator: 'Temple of Sats',
                  amount: '100',
                  comparisonInBreakdown: inBreakdown,
                );
                fewerLines = linesOf(fewer);
                unknownLines = linesOf(unknown);
                notSeenLines = linesOf(notSeen);
                inPanel = [
                  ...linesOf(fewer, inBreakdown: true),
                  ...linesOf(unknown, inBreakdown: true),
                  ...linesOf(notSeen, inBreakdown: true),
                ];
                return Column(
                  children: [
                    PayoutRateLines(
                      state: fewer,
                      coordinator: 'Temple of Sats',
                      amount: '100',
                    ),
                  ],
                );
              },
            ),
            locale: locale,
          ),
        );
        expect(fewerLines, [
          (text: l10n.p2pPayoutFirstFewer, tone: TradeDialogTone.alert),
          (
            text: l10n.p2pPayoutFirstFewerFigures(
              formats.bigSats(BigInt.from(110000)),
              formats.bigSats(BigInt.from(106713)),
            ),
            tone: TradeDialogTone.alertFigures,
          ),
          (
            text: l10n.p2pPayoutFirstFewerDetail,
            tone: TradeDialogTone.alertFigures,
          ),
          (text: l10n.p2pPayoutFirstNoRush, tone: TradeDialogTone.alertFigures),
        ], reason: '$locale');
        expect(find.text(l10n.p2pPayoutFirstFewer), findsOneWidget);
        expect(find.text(l10n.p2pPayoutFirstFewerDetail), findsOneWidget);
        expect(find.text(l10n.p2pPayoutFirstNoRush), findsOneWidget);
        // Nothing kept: the orange alert, its explanation and that nothing presses, there being no detail here; no neutral comparison beside it (#285).
        expect(unknownLines, [
          (text: l10n.p2pPayoutFirstUnknown, tone: TradeDialogTone.warning),
          (
            text: l10n.p2pPayoutFirstUnknownDetail,
            tone: TradeDialogTone.warningLine,
          ),
          (text: l10n.p2pPayoutFirstNoRush, tone: TradeDialogTone.warningLine),
        ], reason: '$locale');
        expect(notSeenLines, [
          (text: l10n.p2pPayoutFirstUnknown, tone: TradeDialogTone.warning),
          (
            text: l10n.p2pPayoutFirstNotSeenDetail,
            tone: TradeDialogTone.warningLine,
          ),
          (
            text: l10n.p2pPayoutFirstUnknownDetail,
            tone: TradeDialogTone.warningLine,
          ),
          (text: l10n.p2pPayoutFirstNoRush, tone: TradeDialogTone.warningLine),
        ], reason: '$locale');
        // Where the panel's breakdown draws the check, nothing of it here.
        expect(inPanel, isEmpty, reason: '$locale');
      }
    },
  );

  group('#281: at 15, the new invoice against the one asked at 6 or 8', () {
    final first = Sats.fromInt(199950);
    PayoutCheck compared({
      required PayoutFirstInvoice first,
      bool warns = false,
    }) => PayoutCheckCompared(
      given: Sats.fromInt(106713),
      expected: Sats.fromInt(107000),
      price: '100 EUR at 91,711 EUR/BTC, premium included',
      gap: warns ? '-15.83%' : '-0.27%',
      warns: warns,
      threshold: '10%',
      small: !warns,
      first: first,
    );

    test(
      'fewer sats is an alert of its own, whatever the price says; nothing kept is one too since #285 (an orange alert), never an alert of the price',
      () {
        expect(compared(first: PayoutFirstFewer(first)).alert, isTrue);
        expect(compared(first: const PayoutFirstUnknown()).alert, isTrue);
        expect(compared(first: const PayoutFirstNotSeen()).alert, isTrue);
        expect(compared(first: const PayoutFirstUnknown()).priceAlert, isFalse);
        expect(
          PayoutCheckNotPriced(
            Sats.fromInt(106713),
            first: PayoutFirstFewer(first),
          ).alert,
          isTrue,
        );
        expect(
          compared(first: PayoutFirstFewer(first)),
          isNot(compared(first: PayoutFirstFewer(Sats.fromInt(199951)))),
        );
      },
    );

    Future<void> draw(
      WidgetTester tester,
      PayoutCheck check,
    ) => tester.pumpWidget(
      harness(
        SingleChildScrollView(
          child: Column(
            children: [
              PayoutBreakdownView(breakdown: breakdownOf(six), check: check),
              PayoutBreakdownDetail(breakdown: breakdownOf(six), check: check),
            ],
          ),
        ),
      ),
    );

    testWidgets(
      'fewer sats, the gap within the threshold: the red alert in two lines, the figure paid in red, no gap « (indicative) », never « A small gap is normal »; its explanation in the detail',
      (tester) async {
        await draw(tester, compared(first: PayoutFirstFewer(first)));
        expect(find.text('Fewer sats than the first invoice'), findsOneWidget);
        expect(
          find.text(
            'First asked: 199,950 sats, the coordinator now pays 106,713.',
          ),
          findsOneWidget,
        );
        expect(find.byKey(PayoutCheckLines.gapRow), findsNothing);
        expect(find.textContaining('(indicative)'), findsNothing);
        expect(find.textContaining('A small gap is normal'), findsNothing);
        expect(find.byKey(PayoutCheckLines.fewerExplanation), findsOneWidget);
        expect(
          tester
              .widget<AmountRow>(find.byKey(PayoutBreakdownView.givenRow))
              .tone,
          AmountRowTone.alert,
        );
      },
    );

    testWidgets(
      'fewer sats and the Bull wallet\'s red alert: both drawn, both explanations in the detail',
      (tester) async {
        await draw(
          tester,
          compared(first: PayoutFirstFewer(first), warns: true),
        );
        expect(find.text('Gap against you'), findsOneWidget);
        expect(find.text('Fewer sats than the first invoice'), findsOneWidget);
        expect(find.byKey(PayoutBreakdownDetail.explanation), findsOneWidget);
        expect(find.byKey(PayoutCheckLines.fewerExplanation), findsOneWidget);
      },
    );

    testWidgets(
      'nothing kept: « Not compared with the first invoice » as an orange alert in the gap\'s place (#285), no gap « (indicative) », never « A small gap is normal », the decided explanation and that nothing presses in the detail',
      (tester) async {
        await draw(tester, compared(first: const PayoutFirstUnknown()));
        expect(find.byKey(PayoutCheckLines.gapRow), findsNothing);
        expect(find.textContaining('(indicative)'), findsNothing);
        final row = tester.widget<AmountRow>(
          find.byKey(PayoutCheckLines.unknownLine),
        );
        expect(row.label, 'Not compared with the first invoice');
        expect(row.tone, AmountRowTone.warning);
        expect(row.icon, Icons.warning_amber_rounded);
        expect(find.textContaining('A small gap is normal'), findsNothing);
        expect(find.byKey(PayoutCheckLines.unknownExplanation), findsOneWidget);
        expect(
          find.text(
            'If this amount is smaller than the one of your first invoice, contact the coordinator before giving this one.',
          ),
          findsOneWidget,
        );
        expect(
          find.text('No rush: at this step the order does not expire.'),
          findsOneWidget,
        );
        expect(find.byKey(PayoutCheckLines.fewerRow), findsNothing);
        expect(find.byKey(PayoutCheckLines.notSeenLine), findsNothing);
        expect(
          tester
              .widget<AmountRow>(find.byKey(PayoutBreakdownView.givenRow))
              .tone,
          AmountRowTone.plain,
        );
      },
    );

    testWidgets(
      'a narrow phone (320 points) with a text at ×1, ×2 and ×3, in English and in French: every line of 15, alone above the form too, nothing cut',
      (tester) async {
        tester.view
          ..physicalSize = const Size(320, 2400) * 3
          ..devicePixelRatio = 3;
        addTearDown(tester.view.reset);
        final breakdown = breakdownOf(
          six,
          wallet: (amount: sats(106606), received: sats(106400)),
        );
        final fewer = PayoutFirstFewer(first);
        for (final check in [
          compared(first: fewer),
          compared(first: fewer, warns: true),
          compared(first: const PayoutFirstUnknown()),
          compared(first: const PayoutFirstUnknown(), warns: true),
          compared(first: const PayoutFirstNotSeen()),
          PayoutCheckFirstOnly(Sats.fromInt(106713), first: fewer),
          PayoutCheckFirstOnly(
            Sats.fromInt(106713),
            first: const PayoutFirstNotSeen(),
          ),
          PayoutCheckUnverified(Sats.fromInt(106713), first: fewer),
          PayoutCheckNotPriced(
            Sats.fromInt(106713),
            against: (gap: '10,72 %', currency: 'GBP'),
            first: fewer,
          ),
        ]) {
          for (final locale in const [Locale('en'), Locale('fr')]) {
            for (final scale in const [1.0, 2.0, 3.0]) {
              await tester.pumpWidget(
                harness(
                  MediaQuery(
                    data: MediaQueryData(
                      size: const Size(320, 2400),
                      textScaler: TextScaler.linear(scale),
                    ),
                    child: SingleChildScrollView(
                      child: Column(
                        children: [
                          PayoutBreakdownView(
                            breakdown: breakdown,
                            check: check,
                            onRetry: () {},
                          ),
                          DetailToggle(open: true, onPressed: () {}),
                          PayoutBreakdownDetail(
                            breakdown: breakdown,
                            check: check,
                            onCopy: () {},
                          ),
                          PayoutCheckLines(
                            check: check,
                            onRetry: () {},
                            explained: true,
                          ),
                        ],
                      ),
                    ),
                  ),
                  locale: locale,
                ),
              );
              expect(
                tester.takeException(),
                isNull,
                reason: '$check $locale $scale',
              );
            }
          }
        }
      },
    );
  });
  group(
    '#285: at 15, the first invoice not known, not seen, or beside another alert',
    () {
      final first = Sats.fromInt(199950);
      final given = Sats.fromInt(106713);

      Future<void> draw(WidgetTester tester, PayoutCheck check) =>
          tester.pumpWidget(
            harness(
              SingleChildScrollView(
                child: Column(
                  children: [
                    PayoutBreakdownView(
                      breakdown: breakdownOf(six),
                      check: check,
                    ),
                    PayoutBreakdownDetail(
                      breakdown: breakdownOf(six),
                      check: check,
                    ),
                  ],
                ),
              ),
            ),
          );

      testWidgets(
        'the invoice never given here: the same orange line as the first case (decided on 2026-12-10), its own sentence before the explanation of the first case and « No rush » in the detail; the figure paid not in red',
        (tester) async {
          await draw(
            tester,
            PayoutCheckCompared(
              given: given,
              expected: Sats.fromInt(107000),
              price: '100 EUR at 91,711 EUR/BTC, premium included',
              gap: '-0.27%',
              warns: false,
              threshold: '10%',
              small: true,
              first: const PayoutFirstNotSeen(),
            ),
          );
          final row = tester.widget<AmountRow>(
            find.byKey(PayoutCheckLines.notSeenLine),
          );
          expect(row.label, 'Not compared with the first invoice');
          expect(row.tone, AmountRowTone.warning);
          expect(find.byKey(PayoutCheckLines.unknownLine), findsNothing);
          expect(find.byKey(PayoutCheckLines.gapRow), findsNothing);
          expect(
            find.text('The app did not see this contract\'s first invoice.'),
            findsOneWidget,
          );
          expect(
            find.byKey(PayoutCheckLines.unknownExplanation),
            findsOneWidget,
          );
          expect(
            tester
                .getTopLeft(find.byKey(PayoutCheckLines.notSeenExplanation))
                .dy,
            lessThan(
              tester
                  .getTopLeft(find.byKey(PayoutCheckLines.unknownExplanation))
                  .dy,
            ),
          );
          expect(find.byKey(PayoutCheckLines.noRush), findsOneWidget);
          expect(find.textContaining('A small gap is normal'), findsNothing);
          expect(
            tester
                .widget<AmountRow>(find.byKey(PayoutBreakdownView.givenRow))
                .tone,
            AmountRowTone.plain,
          );
        },
      );

      testWidgets(
        'only the comparison with the first invoice (no price compared): its lines, no line of the Bull wallet\'s price, no paragraph of it in the detail; an alert, never one of the price',
        (tester) async {
          final check = PayoutCheckFirstOnly(
            given,
            first: PayoutFirstFewer(first),
          );
          expect(check.alert, isTrue);
          expect(check.priceAlert, isFalse);
          expect(check.fewer, isTrue);
          await draw(tester, check);
          expect(find.byKey(PayoutCheckLines.fewerRow), findsOneWidget);
          expect(find.byKey(PayoutCheckLines.fewerFigures), findsOneWidget);
          expect(find.byKey(PayoutCheckLines.gapRow), findsNothing);
          expect(find.byKey(PayoutCheckLines.alertRow), findsNothing);
          expect(find.byKey(PayoutCheckLines.unverifiedRow), findsNothing);
          expect(find.byKey(PayoutBreakdownDetail.explanation), findsNothing);
          expect(find.byKey(PayoutBreakdownDetail.valueRow), findsNothing);
          expect(find.byKey(PayoutCheckLines.fewerExplanation), findsOneWidget);
          expect(find.byKey(PayoutCheckLines.noRush), findsOneWidget);
          expect(
            tester
                .widget<AmountRow>(find.byKey(PayoutBreakdownView.givenRow))
                .tone,
            AmountRowTone.alert,
          );
          await tester.pumpWidget(
            harness(
              PayoutCheckLines(
                check: PayoutCheckFirstOnly(
                  given,
                  first: const PayoutFirstUnknown(),
                ),
                explained: true,
              ),
            ),
          );
          expect(
            tester
                .widget<AmountRow>(find.byKey(PayoutCheckLines.unknownLine))
                .tone,
            AmountRowTone.warning,
          );
          expect(
            find.byKey(PayoutCheckLines.unknownExplanation),
            findsOneWidget,
          );
          expect(find.byKey(PayoutCheckLines.noRush), findsOneWidget);
        },
      );

      testWidgets(
        'while the price is read again at 15, the check shown before it stays drawn: the red alert of the Bull wallet\'s price with fewer sats, never the comparison with the first invoice alone (functional review of #285, C6)',
        (tester) async {
          final maker = switch (madeTerms().side) {
            MadeSide(:final maker) => maker,
          };
          final paid = Sats.fromInt(90000);
          final warns = WalletRateCheck.ofMakerPayout(
            maker,
            amount: FiatAmount.tryCreate(100) ?? (throw StateError('100')),
            received: paid,
            wallet: P2pWalletRateRead(91711.15),
          );
          expect((warns as WalletRateCompared).warns, isTrue);
          const fifteen = PayoutRateStep(0, fiatSent: false);
          late PayoutCheck? check;
          await tester.pumpWidget(
            harness(
              Builder(
                builder: (context) {
                  check = PayoutRateLines.checkOf(
                    context,
                    PayoutRateReading(
                      fifteen,
                      last: PayoutRateChecked(
                        fifteen,
                        warns,
                        basis: PayoutRateBelowFirst(first),
                      ),
                      againstFirst: PayoutRateFirstCheck(
                        paid,
                        PayoutRateBelowFirst(first),
                      ),
                    ),
                    amount: '100',
                  );
                  return const SizedBox.shrink();
                },
              ),
            ),
          );
          expect(check, isA<PayoutCheckCompared>());
          expect(check?.priceAlert, isTrue);
          expect(check?.first, PayoutFirstFewer(first));
        },
      );

      testWidgets(
        'the rule\'s states give the breakdown the comparison with the first invoice alone at 15 while the price is read and beside the state machine\'s alert, never at 9; the rule\'s lines say it where no breakdown does, and not where one does',
        (tester) async {
          const fifteen = PayoutRateStep(0, fiatSent: false);
          const nine = PayoutRateStep(0, fiatSent: true);
          final fewer = PayoutRateFirstCheck(
            given,
            PayoutRateBelowFirst(first),
          );
          final unknown = PayoutRateFirstCheck(
            given,
            const PayoutRateFirstUnknown(),
          );
          late P2pLocalizations l10n;
          late PayoutCheck? reading;
          late PayoutCheck? disagree;
          late PayoutCheck? unknownReading;
          late PayoutCheck? atNine;
          late PayoutCheck? plainReading;
          late List<TradeDialogLine> loose;
          late List<TradeDialogLine> inPanel;
          late List<TradeDialogLine> readingLines;
          await tester.pumpWidget(
            harness(
              Builder(
                builder: (context) {
                  l10n = P2pLocalizations.of(context);
                  PayoutCheck? checkOf(PayoutRateState state) =>
                      PayoutRateLines.checkOf(context, state, amount: '100');
                  reading = checkOf(
                    PayoutRateReading(fifteen, againstFirst: fewer),
                  );
                  disagree = checkOf(
                    PayoutRateAmountsDisagree(fifteen, againstFirst: fewer),
                  );
                  unknownReading = checkOf(
                    PayoutRateReading(fifteen, againstFirst: unknown),
                  );
                  atNine = checkOf(
                    PayoutRateAmountsDisagree(nine, againstFirst: fewer),
                  );
                  plainReading = checkOf(const PayoutRateReading(fifteen));
                  List<TradeDialogLine> linesOf(
                    PayoutRateState state, {
                    bool inBreakdown = false,
                  }) => PayoutRateLines.linesOf(
                    context,
                    state,
                    coordinator: 'Temple of Sats',
                    amount: '100',
                    comparisonInBreakdown: inBreakdown,
                  );
                  loose = linesOf(
                    PayoutRateAmountsDisagree(fifteen, againstFirst: fewer),
                  );
                  inPanel = linesOf(
                    PayoutRateAmountsDisagree(fifteen, againstFirst: fewer),
                    inBreakdown: true,
                  );
                  readingLines = linesOf(
                    PayoutRateReading(fifteen, againstFirst: unknown),
                  );
                  return const SizedBox.shrink();
                },
              ),
            ),
          );
          expect(
            reading,
            PayoutCheckFirstOnly(given, first: PayoutFirstFewer(first)),
          );
          expect(
            disagree,
            PayoutCheckFirstOnly(given, first: PayoutFirstFewer(first)),
          );
          expect(
            unknownReading,
            PayoutCheckFirstOnly(given, first: const PayoutFirstUnknown()),
          );
          expect(atNine, isNull);
          expect(plainReading, isNull);
          expect(loose.map((line) => line.text), [
            l10n.p2pPayoutFirstFewer,
            l10n.p2pPayoutFirstFewerFigures('199,950', '106,713'),
            l10n.p2pPayoutFirstFewerDetail,
            l10n.p2pPayoutFirstNoRush,
          ]);
          expect(inPanel, isEmpty);
          expect(readingLines.map((line) => line.text), [
            l10n.p2pPayoutFirstUnknown,
            l10n.p2pPayoutFirstUnknownDetail,
            l10n.p2pPayoutFirstNoRush,
            l10n.p2pPayoutRateReading,
          ]);
        },
      );
    },
  );

  group('#267: a read refused for invalid figures', () {
    test(
      'said only after a read refused as malformed (a field missing, of the wrong type or out of range), never after a read that did not arrive, nor once a read told something again',
      () {
        TradeWatchStatus watch(int failed, Failure? failure) =>
            TradeWatchStatus(
              record,
              six,
              failedReads: failed,
              lastReadFailure: failure,
              takePending: false,
            );
        expect(
          watch(
            1,
            const CoordinatorResponseMalformed('trade_satoshis'),
          ).lastReadInvalid,
          isTrue,
        );
        expect(
          watch(
            4,
            const CoordinatorResponseMalformed('satoshis_now'),
          ).lastReadInvalid,
          isTrue,
        );
        expect(watch(1, const CoordinatorTimedOut()).lastReadInvalid, isFalse);
        expect(watch(1, const CoordinatorNotJson()).lastReadInvalid, isFalse);
        expect(watch(1, null).lastReadInvalid, isFalse);
        expect(
          watch(
            0,
            const CoordinatorResponseMalformed('trade_satoshis'),
          ).lastReadInvalid,
          isFalse,
        );
      },
    );
  });

  group('#267: an order taken here whose terms read are not those taken', () {
    test(
      'no breakdown, as an order made here whose amounts do not agree; the terms back, the breakdown back; an order made here with the same read keeps its breakdown (its own path: the amount moved)',
      () async {
        final changed = await statuses.read(
          six,
          orderJson(6, changes: const {'premium': '5.00'}),
        );
        expect(changed.status.has<TradeTermsChanged>(), isTrue);
        expect(PayoutBreakdown.amountsDisagree(changed.status), isFalse);
        expect(PayoutBreakdown.takeDisagrees(changed.status), isTrue);
        expect(record.origin, TradeOrigin.takenHere);
        expect(
          PayoutBreakdown.of(
            askOf(changed),
            budget: RoutingBudgetPpm.referenceDefault,
          ),
          isNull,
        );
        final back = await statuses.read(changed, orderJson(6));
        expect(back.status.has<TradeTermsChanged>(), isFalse);
        expect(breakdownOf(back).given, sats(106713));
        final made = TradeRecord(
          robot: record.robot,
          coordinatorAlias: record.coordinatorAlias,
          coordinatorOnion: record.coordinatorOnion,
          orderId: record.orderId,
          role: record.role,
          origin: TradeOrigin.madeHere,
          takenAt: record.takenAt,
          confirmedAt: record.confirmedAt,
          closedAt: record.closedAt,
        );
        final ask = switch (PayoutAsk.of(made, changed)) {
          Ok(:final value) => value,
          Err(:final failure) => throw StateError('$failure'),
        };
        expect(
          PayoutBreakdown.of(ask, budget: RoutingBudgetPpm.referenceDefault),
          isNotNull,
        );
      },
    );
  });
}
