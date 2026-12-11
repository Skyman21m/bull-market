import 'dart:async';

import 'package:bull_ui/testing.dart' show testBullTheme;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/trade/bolt11.dart';
import 'package:p2p/src/domain/trade/payout_breakdown.dart';
import 'package:p2p/src/domain/trade/trade_answer.dart';
import 'package:p2p/src/domain/trade/trade_cancel.dart';
import 'package:p2p/src/domain/trade/trade_payout.dart';
import 'package:p2p/src/domain/trade/trade_payout_outcome.dart';
import 'package:p2p/src/domain/trade/payout_trace.dart';
import 'package:p2p/src/domain/trade/trade_status.dart';
import 'package:p2p/src/domain/trade/trade_terms.dart';
import 'package:p2p/src/domain/trade/trade_tolerances.dart';
import 'package:p2p/src/domain/trade/trade_warning.dart';
import 'package:p2p/src/domain/trade/trade_watch.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/domain/usecases/fetch_coordinator_info_usecase.dart';
import 'package:p2p/src/domain/usecases/find_public_order_usecase.dart';
import 'package:p2p/src/domain/usecases/trade/check_payout_rate_usecase.dart';
import 'package:p2p/src/p2p_router.dart';
import 'package:p2p/src/presentation/payout_cubit.dart';
import 'package:p2p/src/presentation/payout_rate_cubit.dart';
import 'package:p2p/src/presentation/public_wait.dart';
import 'package:p2p/src/presentation/trade_cubit.dart';
import 'package:p2p/src/presentation/trade_order_page_cubit.dart';
import 'package:p2p/src/presentation/trade_panel.dart';
import 'package:p2p/src/ui/trade/confirm_cancel_dialog.dart';
import 'package:p2p/src/ui/trade/confirm_fiat_sent_dialog.dart';
import 'package:p2p/src/ui/trade/payout_breakdown_view.dart';
import 'package:p2p/src/ui/trade/payout_panel.dart';
import 'package:p2p/src/ui/trade/rate_gap_line.dart';
import 'package:p2p/src/ui/trade/trade_order_details.dart';
import 'package:p2p/src/ui/trade/trade_screen.dart';
import 'package:p2p/src/ui/trade/wallet_payment_section.dart';
import 'package:p2p/src/ui/widgets/trade_button.dart';
import 'package:p2p/testing.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/fakes.dart'
    show FakeTransport, bookOrder, coordinator, parseOrders, testNow;
import 'support/captures.dart';
import 'support/harness.dart';
import 'support/make_form.dart' show infoAt;
import 'support/maker_orders.dart';
import 'support/trade_harness.dart' show tradeKey;
import 'support/trade_orders.dart';
import 'support/trade_screens.dart';

/// The trade screen of an order made here, buy side (#182): the reference's `TradeBox` for a maker (`TradeBox/index.tsx:359-457`, `Prompts/PublicWait.tsx`, `Prompts/Paused.tsx`, `Prompts/Expired.tsx`, `CancelButton.tsx`, `BondStatus.tsx:39`, `stepXofY.ts`), then the buyer's panels of phase 2 with a maker's variants (the gap before « Submit » and in « Confirm … sent », 17 and 18 by side, back in the book, a next contract), in the wallet's look.
///
/// Every status comes from the state machine, from the reference's answers to a maker (`support/maker_orders.dart`) read in sequence, never built by hand.

/// The order made here, as the repository gives it once confirmed.
final _record = TradeRecord(
  robot: RobotSlot(RobosatsNetwork.mainnet, switch (GarageKeyFingerprint.of(
    tradeKey,
  )) {
    Ok(:final value) => value,
    Err(:final failure) => throw StateError('$failure'),
  }, 0),
  coordinatorAlias: 'temple',
  coordinatorOnion:
      Federation.robosats.byAlias('temple')?.mainnet.onion ??
      (throw StateError('temple')),
  orderId: tradeOrderId,
  role: TradeRole.buyer,
  origin: TradeOrigin.madeHere,
  takenAt: madeAt,
  confirmedAt: madeAt,
  closedAt: null,
);

final _reader = Bolt11Reader(Bolt11TestDecoder([makerBondInvoice()]));

/// The statuses of the reference's answers [answers] read one after the other by the state machine, from the order's first read (`TradeStatus.afterMake`): an order's JSON, or an answer of another kind ([TradeAnswer]); the order's terms are [madeTerms]'s unless [terms] are given.
/// A payout given from this wallet (#204), for a status at 9 whose comparison is not to be silenced by its trace.
final _givenHere = PayoutFromThisWallet(PayoutTraceKind.invoice, tradeNow);

Future<List<TradeSeen>> _chain(
  List<Object> answers, {
  TradeTerms<MadeSide>? terms,
}) async {
  final made = terms ?? madeTerms();
  final seen = <TradeSeen>[];
  TradeStatus? status;
  for (final given in answers) {
    final order = given is Map<String, Object?> ? await readOrder(given) : null;
    final answer = order != null
        ? TradeOrderRead(order)
        : given is TradeAnswer
        ? given
        : throw StateError('$given');
    status = status == null
        ? TradeStatus.afterMake(
            answer,
            terms: made,
            now: tradeNow,
            reader: _reader,
          )
        : TradeStatus.from(
            previous: status,
            answer: answer,
            terms: made,
            now: tradeNow,
            reader: _reader,
          );
    // What was asked here, as the trade reader gives it (`TradeReader.askedOf`).
    seen.add(
      TradeSeen(
        status,
        order: order,
        stored: true,
        asked: switch (made.side) {
          MadeSide(:final maker) => maker.amount,
        },
      ),
    );
  }
  return seen;
}

/// The last status of [answers] read in sequence.
Future<TradeSeen> _at(List<Object> answers) async =>
    (await _chain(answers)).last;

/// A contract fixed for 101,000 sats where the creation's rate gave 106,900: a rate higher by 5.85 %, fewer sats for the maker buyer.
const _lowSats = 101000;

/// The bond paid with this wallet, held by the coordinator, as `BondPaymentPanel.bondOf` tells it (#207).
const _bondPaidHere = WalletBondState(
  sending: false,
  sent: true,
  bondPaid: WalletPaidHere.yes,
);

/// The project's lines under a bond (or collateral) returned (#207).
const _bondBack =
    'Your bond was paid with this wallet: once returned, it comes back through the swap service, less its fees, after a delay.';
const _escrowBack =
    'Your collateral was paid with this wallet: once returned, it comes back through the swap service, less its fees, after a delay.';
const _bothBack =
    'Your bond and collateral were paid with this wallet: once returned, they come back through the swap service, less its fees, after a delay.';
const _bondMaybeBack =
    'A bond paid with this wallet comes back through the swap service, less its fees, after a delay.';
const _eitherMaybeBack =
    'A bond or collateral paid with this wallet comes back through the swap service, less its fees, after a delay.';

/// What the screen asked of the trade's cubit.
final class _Asked {
  final List<(TradeSeen, BondLossAcknowledged?)> cancels = [];
  final List<TradeSeen> fiatSent = [];
}

/// Shows the trade screen of [_record] (or of [record]) at [seen], over a cubit whose watch the test feeds, with [book] for the figures of a public order; the cancel answers [cancel]; how the bond and the escrow were paid is [paid], as the wallet's port tells it (`BondPaymentPanel.bondOf`), none without it.
Future<(_Asked, StreamController<TradeWatchState>)> _show(
  WidgetTester tester,
  TradeSeen seen, {
  List<PublicOrder>? book,
  Locale locale = const Locale('en'),
  Future<Result<CancelOutcome, CancelRefusal>> Function(TradeSeen seen)? cancel,
  PayoutRateCubit? rate,
  ValueListenable<bool>? onScreen,
  TradeRecord? record,
  WalletBondState? paid,
}) async {
  final trading = record ?? _record;
  tester.view
    ..physicalSize = const Size(390, 1600) * 3
    ..devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  final watch = StreamController<TradeWatchState>.broadcast();
  addTearDown(watch.close);
  final asked = _Asked();
  final trade = TradeCubit(
    trading,
    (record, {signals = const Stream.empty(), onScreen = true}) {
      signals.listen((_) {});
      return watch.stream;
    },
    (record, seen, {bondLoss}) {
      asked.cancels.add((seen, bondLoss));
      return cancel?.call(seen) ?? Completer<Never>().future;
    },
    confirmFiatSent: (record, seen, {onProgress}) {
      asked.fiatSent.add(seen);
      return Completer<Never>().future;
    },
  )..start();
  addTearDown(trade.close);
  final reads = FakeTransport();
  final page = TradeOrderPageCubit(
    coordinator('temple'),
    RobosatsNetwork.mainnet,
    FetchCoordinatorInfoUsecase(CoordinatorClient(reads)).execute,
    FindPublicOrderUsecase(
      CoordinatorClient(reads, clock: () => testNow),
    ).execute,
  );
  addTearDown(page.close);
  await tester.pumpWidget(
    RepaintBoundary(
      key: captureFrame,
      child: MaterialApp(
        theme: testTheme,
        locale: locale,
        localizationsDelegates: P2pLocalizations.localizationsDelegates,
        supportedLocales: P2pLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: child ?? const SizedBox.shrink(),
        ),
        home: Scaffold(
          body: MultiBlocProvider(
            providers: [
              BlocProvider.value(value: trade),
              BlocProvider.value(value: page),
              if (rate != null) BlocProvider.value(value: rate),
            ],
            // Shown or hidden as a tab of the app hides it ([onScreen]).
            child: ValueListenableBuilder<bool>(
              valueListenable: onScreen ?? ValueNotifier(true),
              builder: (context, shown, child) =>
                  TickerMode(enabled: shown, child: child ?? const SizedBox()),
              // A screen of its own at each show, so that a tab chosen in a show before is not kept.
              child: TradeScreen(
                key: UniqueKey(),
                now: () => tradeNow,
                coordinatorDetails: (_) => throw StateError('not opened'),
                book: book,
                checksPayoutRate: rate != null,
                walletBond: paid == null ? null : (_) => paid,
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  watch.add(TradeScreenStatuses.watched(seen, of: trading));
  await tester.pump();
  await tester.pump();
  return (asked, watch);
}

/// The rule's cubit over [_record] and the terms of the tests (or [terms]), the Bull wallet's price being [wallet] at each read (each read added to [reads]), with a memory of its own unless [memory] is given.
PayoutRateCubit _rateCubit(
  P2pWalletBitcoinRate Function() wallet, {
  List<Object>? reads,
  DateTime Function()? now,
  PayoutRateMemory? memory,
  TradeTerms<MadeSide>? terms,
}) {
  final maker = switch ((terms ?? madeTerms()).side) {
    MadeSide(:final maker) => maker,
  };
  final cubit = PayoutRateCubit(
    _record,
    terms: (_) async => MakerPayoutTerms(maker),
    price: (_, _) async {
      final price = wallet();
      reads?.add(price);
      return price;
    },
    memory: memory ?? PayoutRateMemory(),
    now: now ?? () => tradeNow,
  );
  addTearDown(cubit.close);
  return cubit;
}

Future<void> _reveal(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
}

/// Every text shown: none names the project's internal name nor the swap engine.
void _noInternalNames(WidgetTester tester) {
  for (final text in tester.widgetList<Text>(find.byType(Text))) {
    expect(text.data ?? '', isNot(contains('Troc')));
    expect(text.data ?? '', isNot(contains('Boltz')));
  }
}

void main() {
  group('the panels\' model, by the reference\'s `statusToContract`', () {
    test(
      'the step « (x/5) » of a maker: 0 → 1, 1 and 2 → 2, 6 to 8 → 3, 9 → 4, 10 → 5, none elsewhere (`stepXofY.ts:15-26`)',
      () async {
        final seen = await _chain([
          makerOrderJson(0),
          makerOrderJson(1),
          makerOrderJson(2),
          makerOrderJson(1),
          makerOrderJson(6),
          makerOrderJson(8),
          makerOrderJson(9),
          makerOrderJson(10),
          makerOrderJson(13),
        ]);
        expect(
          [for (final s in seen) TradeContract(s, order: s.order).step],
          [
            (1, 5),
            (2, 5),
            (2, 5),
            (2, 5),
            (3, 5),
            (3, 5),
            (4, 5),
            (5, 5),
            null,
          ],
        );
        final expired = await _at([makerOrderJson(0), makerOrderJson(5)]);
        expect(TradeContract(expired, order: expired.order).step, isNull);
      },
    );

    test(
      'status 1: « Your order is public », the reference\'s prompt, the bond locked, « Cancel » at once; 2: paused, the same bond and cancel',
      () async {
        final public = await _at([makerOrderJson(0), makerOrderJson(1)]);
        final contract = TradeContract(public, order: public.order);
        expect(public.status, isA<MakerOrderPublic>());
        expect(contract.title, TradeTitle.orderPublic);
        expect(contract.prompt, TradePrompt.publicWait);
        expect(contract.bondLine, TradeBondLine.locked);
        expect(contract.cancel, TradeCancelOffer.immediate);
        expect(contract.maker, isTrue);
        final paused = await _at([
          makerOrderJson(0),
          makerOrderJson(1),
          makerOrderJson(2),
        ]);
        final pausedContract = TradeContract(paused, order: paused.order);
        expect(pausedContract.title, TradeTitle.orderPaused);
        expect(pausedContract.prompt, TradePrompt.paused);
        expect(pausedContract.bondLine, TradeBondLine.locked);
        expect(pausedContract.cancel, TradeCancelOffer.immediate);
      },
    );

    test(
      '« Public orders for … » counts every order of the currency, « Premium rank » the share of the same side below the premium (`Prompts/PublicWait.tsx:52-78`)',
      () async {
        final order = (await _at([makerOrderJson(0), makerOrderJson(1)])).order;
        if (order == null) throw StateError('no order');
        final book = await parseOrders([
          // The maker's own order, in the book: a buy order at 2 %.
          bookOrder(id: tradeOrderId, type: 0),
          bookOrder(id: 1, type: 0, premium: 1),
          bookOrder(id: 2, type: 0, premium: 1.5),
          bookOrder(id: 3, type: 0, premium: 3),
          // A sell order of the same currency: counted, not ranked.
          bookOrder(id: 4, type: 1, premium: -5),
          // Another currency: neither.
          bookOrder(id: 5, type: 0, currency: 1, premium: -9),
        ]);
        final standing = PublicWaitStanding.of(order, book: book);
        expect(standing.similarOrders, 5);
        // 2 of the 4 buy orders in EUR are below 2 %: 50 %.
        expect(standing.premiumRank, 50);
        // At most one such order: the reference's 0.5.
        expect(
          PublicWaitStanding.of(
            order,
            book: await parseOrders([bookOrder(id: tradeOrderId, type: 0)]),
          ).premiumRank,
          0.5,
        );
        expect(PublicWaitStanding.of(order, book: const []).similarOrders, 0);
        // 1 of 3 below: 33.33 %, floored to 33.
        expect(
          PublicWaitStanding.of(
            order,
            book: await parseOrders([
              bookOrder(id: 1, type: 0, premium: 1),
              bookOrder(id: 2, type: 0, premium: 2),
              bookOrder(id: 3, type: 0, premium: 4),
            ]),
          ).premiumRank,
          33,
        );
        // 2 of 3 below: 66.67 %, floored to 66, not rounded.
        expect(
          PublicWaitStanding.of(
            order,
            book: await parseOrders([
              bookOrder(id: 1, type: 0, premium: 1),
              bookOrder(id: 2, type: 0, premium: 1.5),
              bookOrder(id: 3, type: 0, premium: 4),
            ]),
          ).premiumRank,
          66,
        );
      },
    );

    test(
      'the gap in hundredths of a percent, rounded away from zero, exactly none at 0',
      () {
        expect(RateGapLine.hundredthsOf(0), BigInt.zero);
        expect(RateGapLine.hundredthsOf(5.8406), BigInt.from(585));
        expect(RateGapLine.hundredthsOf(-5.8406), BigInt.from(-585));
        expect(RateGapLine.hundredthsOf(2.5), BigInt.from(250));
        expect(RateGapLine.hundredthsOf(0.00001), BigInt.one);
      },
    );
  });

  group('the panels of a maker buyer', () {
    testWidgets(
      'status 1: « Your order is public (2/5) », the reference\'s lines, the figures of the book, « Your maker bond is locked », « Copy URL » and « Cancel »',
      (tester) async {
        final seen = await _at([makerOrderJson(0), makerOrderJson(1)]);
        await _show(
          tester,
          seen,
          book: await parseOrders([
            bookOrder(id: tradeOrderId, type: 0),
            bookOrder(id: 1, type: 0, premium: 1),
            bookOrder(id: 4, type: 1),
          ]),
          paid: _bondPaidHere,
        );
        expect(find.text('Your order is public (2/5)'), findsOneWidget);
        expect(
          find.text(
            'Be patient while robots check the book. This box will ring 🔊 once a robot takes your order, then you will have 3h 0m to reply. If you do not reply, you risk losing your bond.',
          ),
          findsOneWidget,
        );
        expect(
          find.text(
            'If the order expires untaken, your bond will return to you (no action needed).',
          ),
          findsOneWidget,
        );
        // The reference's box rings; this app does not: said under it.
        expect(
          find.text(
            'Bull Market does not ring yet: keep this screen open, or come back to it often.',
          ),
          findsOneWidget,
        );
        // The bond paid with this wallet comes back through the swap service: said under the reference's « will return to you » (#207: only when the payment records say so).
        expect(find.text(_bondBack), findsOneWidget);
        expect(find.text('3'), findsOneWidget);
        expect(find.text('Public orders for EUR'), findsOneWidget);
        expect(find.text('Premium rank 50%'), findsOneWidget);
        expect(
          find.text('Among public EUR orders (higher is cheaper)'),
          findsOneWidget,
        );
        expect(find.text('Your maker bond is locked'), findsOneWidget);
        expect(find.text('Your taker bond is locked'), findsNothing);
        await _reveal(tester, find.text('Copy URL'));
        expect(find.text('Copy URL'), findsOneWidget);
        expect(find.text('Cancel'), findsOneWidget);
        // A cubit given no pause offers no pause button (#184: `maker_pause_screen_test.dart` gives one).
        expect(find.byTooltip('Pause the public order'), findsNothing);
        _noInternalNames(tester);
      },
    );

    testWidgets('status 1 without a book received: the lines, no figure', (
      tester,
    ) async {
      final seen = await _at([makerOrderJson(0), makerOrderJson(1)]);
      await _show(tester, seen);
      expect(find.text('Your order is public (2/5)'), findsOneWidget);
      expect(find.text('Public orders for EUR'), findsNothing);
      expect(find.textContaining('Premium rank'), findsNothing);
    });

    testWidgets(
      'status 1 before the order\'s first read: « Bull Market does not ring yet » said too',
      (tester) async {
        final read = await _at([makerOrderJson(0), makerOrderJson(1)]);
        await _show(tester, TradeSeen(read.status, order: null, stored: true));
        expect(find.textContaining('Your order is public'), findsOneWidget);
        expect(
          find.text(
            'Bull Market does not ring yet: keep this screen open, or come back to it often.',
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'status 13, the buyer being paid: « Your maker bond is unlocked », and how a bond paid with this wallet comes back',
      (tester) async {
        final seen = await _at([
          makerOrderJson(0),
          makerOrderJson(1),
          makerOrderJson(6),
          makerOrderJson(8),
          makerOrderJson(9),
          makerOrderJson(10),
          makerOrderJson(13),
        ]);
        await _show(tester, seen, paid: _bondPaidHere);
        expect(find.text('Your maker bond is unlocked'), findsOneWidget);
        expect(find.text(_bondBack), findsOneWidget);
        // Paid with another wallet: no word of the swap service (functional review of #182, U2).
        await _show(tester, seen, paid: WalletBondState.none);
        expect(find.text('Your maker bond is unlocked'), findsOneWidget);
        expect(find.textContaining('swap service'), findsNothing);
      },
    );

    testWidgets(
      '« Cancel » at 1 cancels at once, with no dialog, for the status shown (`CancelButton.tsx:30`, `:79-80`)',
      (tester) async {
        final seen = await _at([makerOrderJson(0), makerOrderJson(1)]);
        final (asked, _) = await _show(
          tester,
          seen,
          cancel: (seen) async =>
              Ok(CancelDone(_record, seen, makerBondReturned: true)),
        );
        await _reveal(tester, find.text('Cancel'));
        await tester.tap(find.text('Cancel'));
        await tester.pump();
        expect(find.text('Cancel the order?'), findsNothing);
        expect(find.byType(ConfirmCancelDialog), findsNothing);
        expect(asked.cancels, hasLength(1));
        expect(asked.cancels.single.$1.status, same(seen.status));
        expect(asked.cancels.single.$2, isNull);
        await tester.pump(const Duration(seconds: 31));
      },
    );

    testWidgets(
      'a cancel answered with the order unchanged keeps the panel: the screen judges by the status it reads, never by the outcome, and says nothing of a bond returned',
      (tester) async {
        final seen = await _at([makerOrderJson(0), makerOrderJson(1)]);
        final (_, watch) = await _show(
          tester,
          seen,
          cancel: (seen) async =>
              Ok(CancelDone(_record, seen, makerBondReturned: true)),
        );
        await _reveal(tester, find.text('Cancel'));
        await tester.tap(find.text('Cancel'));
        await tester.pump();
        await tester.pump();
        watch.add(TradeScreenStatuses.watched(seen, of: _record));
        await tester.pump();
        expect(find.text('Your order is public (2/5)'), findsOneWidget);
        expect(find.textContaining('returned'), findsNothing);
        expect(find.textContaining('Nothing was taken'), findsNothing);
      },
    );

    testWidgets(
      'cancelled at 1: « This order has been cancelled », alone, and never « nothing was taken »',
      (tester) async {
        final seen = await _at([
          makerOrderJson(0),
          makerOrderJson(1),
          const TradeOrderCancelled(),
        ]);
        expect(seen.status, isA<Cancelled>());
        await _show(tester, seen);
        expect(find.text('This order has been cancelled'), findsOneWidget);
        expect(find.textContaining('Nothing was taken'), findsNothing);
        expect(find.textContaining('returned'), findsNothing);
      },
    );

    testWidgets(
      'status 2: « Your order is paused (2/5) », the reference\'s text, and no « Unpause Order » from a cubit given no pause (#184)',
      (tester) async {
        final seen = await _at([
          makerOrderJson(0),
          makerOrderJson(1),
          makerOrderJson(2),
        ]);
        await _show(tester, seen);
        expect(find.text('Your order is paused (2/5)'), findsOneWidget);
        expect(
          find.text(
            'Your public order has been paused. At the moment it cannot be seen or taken by other robots. You can choose to unpause it at any time.',
          ),
          findsOneWidget,
        );
        expect(find.text('Unpause Order'), findsNothing);
        expect(find.textContaining('later version'), findsNothing);
        expect(find.text('Your maker bond is locked'), findsOneWidget);
      },
    );

    testWidgets(
      'status 5 from 1: « The order has expired », its reason « Expired not taken », no step, no bond line, no cancel',
      (tester) async {
        final seen = await _at([
          makerOrderJson(0),
          makerOrderJson(1),
          makerOrderJson(5),
        ]);
        await _show(tester, seen);
        expect(find.text('The order has expired'), findsOneWidget);
        expect(find.text('Expired not taken'), findsOneWidget);
        expect(find.textContaining('bond is'), findsNothing);
        expect(find.text('Cancel'), findsNothing);
      },
    );

    testWidgets('status 5 from 0: the reason « Maker bond not locked »', (
      tester,
    ) async {
      final seen = await _at([
        makerOrderJson(0),
        makerOrderJson(
          5,
          changes: {
            'expiry_reason': 1,
            'expiry_message': 'Maker bond not locked',
          },
        ),
      ]);
      await _show(tester, seen);
      expect(find.text('The order has expired'), findsOneWidget);
      expect(find.text('Maker bond not locked'), findsOneWidget);
    });

    testWidgets(
      'status 6, taken: « Submit payout info (3/5) », the maker\'s bond line, the gap before « Submit » in the warning colour, « Cancel » with the bond at risk',
      (tester) async {
        final seen = await _at([
          makerOrderJson(0),
          makerOrderJson(1),
          makerOrderJson(6, last: _lowSats),
        ]);
        final status = seen.status;
        expect(status, isA<WaitingForBoth>());
        final gap = (status as WaitingForBoth).rateGap;
        expect(gap?.effectFor(TradeRole.buyer), RateGapEffect.unfavourable);
        final (asked, _) = await _show(tester, seen);
        expect(find.textContaining('(3/5)'), findsOneWidget);
        expect(find.text('Your maker bond is locked'), findsOneWidget);
        expect(
          find.text(
            'Temple of Sats fixed 101,000 sats for 100 EUR when your order was taken: a rate of 99,010 EUR/BTC, +5.85% from the rate when you made it (93,545).',
          ),
          findsOneWidget,
        );
        final line = tester.widget<RateGapLine>(find.byType(RateGapLine));
        expect(line.role, TradeRole.buyer);
        await _reveal(tester, find.text('Cancel'));
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(find.byType(ConfirmCancelDialog), findsOneWidget);
        expect(asked.cancels, isEmpty);
      },
    );

    testWidgets(
      'a range taken for 120 EUR, then shown taken for 60 within the same contract: the change said, no gap beside it (#183, functional review C5)',
      (tester) async {
        final terms = madeTerms(range: true);
        final chain = await _chain([
          makerOrderJson(0, range: true),
          makerOrderJson(1, range: true),
          makerOrderJson(6, range: true, last: _lowSats),
          makerOrderJson(6, range: true, last: _lowSats, taken: 60),
        ], terms: terms);
        final kept = chain[2];
        expect(kept.contractAmountMoved, isFalse);
        await _show(tester, kept);
        // Before the change, the gap of the contract kept, 120 EUR.
        expect(find.textContaining('sats for 120 EUR'), findsOneWidget);
        final seen = chain.last;
        expect(seen.status, isA<WaitingForBoth>());
        expect(seen.status.has<TradeTermsChanged>(), isTrue);
        expect(seen.status.trail.takenAmount, 120);
        expect(seen.order?.takenAmount?.value, 60);
        expect(seen.contractAmountMoved, isTrue);
        await _show(tester, seen);
        expect(find.textContaining('sats for 120 EUR'), findsNothing);
        expect(find.textContaining('sats for 60 EUR'), findsNothing);
      },
    );

    testWidgets(
      'a gap in the maker buyer\'s favour is said in the text colour, never as a warning',
      (tester) async {
        final seen = await _at([
          makerOrderJson(0),
          makerOrderJson(1),
          makerOrderJson(6, last: 110000),
        ]);
        await _show(tester, seen);
        expect(find.textContaining('−2.82% from the rate'), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(RateGapLine),
            matching: find.byIcon(Icons.info_outline),
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets('status 7: « Your info looks good! (3/5) », « Cancel » at risk', (
      tester,
    ) async {
      final seen = await _at([
        makerOrderJson(0),
        makerOrderJson(1),
        makerOrderJson(6),
        makerOrderJson(7),
      ]);
      await _show(tester, seen);
      expect(find.textContaining('(3/5)'), findsOneWidget);
      // The reference's « bond back automatically » is a taker's case: what happens to a maker, under it.
      expect(
        find.text(
          'For an order you made: if the seller does not lock the collateral, your order goes back to the book and your bond stays locked.',
        ),
        findsOneWidget,
      );
      await _reveal(tester, find.text('Cancel'));
      expect(find.text('Cancel'), findsOneWidget);
      expect(find.text('Your maker bond is locked'), findsOneWidget);
    });

    testWidgets(
      'status 9: « (4/5) », and « Confirm … sent » says the gap in its dialog before « Confirm »',
      (tester) async {
        final seen = await _at([
          makerOrderJson(0),
          makerOrderJson(1),
          makerOrderJson(6, last: _lowSats),
          makerOrderJson(8, last: _lowSats),
          makerOrderJson(9, last: _lowSats),
        ]);
        expect(seen.status, isA<Chatting>());
        final (asked, _) = await _show(tester, seen);
        expect(find.textContaining('(4/5)'), findsOneWidget);
        final confirm = find.textContaining('Confirm 100 EUR sent');
        await _reveal(tester, confirm);
        await tester.tap(confirm);
        await tester.pumpAndSettle();
        expect(find.byType(ConfirmFiatSentDialog), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(ConfirmFiatSentDialog),
            matching: find.textContaining('+5.85% from the rate'),
          ),
          findsOneWidget,
        );
        expect(asked.fiatSent, isEmpty);
      },
    );

    testWidgets('status 10: « (5/5) »', (tester) async {
      final seen = await _at([
        makerOrderJson(0),
        makerOrderJson(1),
        makerOrderJson(6),
        makerOrderJson(8),
        makerOrderJson(9),
        makerOrderJson(10),
      ]);
      await _show(tester, seen);
      expect(find.textContaining('(5/5)'), findsOneWidget);
    });

    testWidgets(
      '17 is a maker\'s loss, 18 its win (`TradeBox/index.tsx:703-717`)',
      (tester) async {
        final before = [
          makerOrderJson(0),
          makerOrderJson(1),
          makerOrderJson(6),
          makerOrderJson(8),
          makerOrderJson(9),
          makerOrderJson(11),
          makerOrderJson(16),
        ];
        final lost = await _at([...before, makerOrderJson(17)]);
        expect(lost.status, isA<DisputeLost>());
        await _show(tester, lost);
        expect(find.text('You have lost the dispute'), findsOneWidget);
        expect(find.text('Your maker bond is settled'), findsOneWidget);
        final won = await _at([...before, makerOrderJson(18)]);
        expect(won.status, isA<DisputeWon>());
        await _show(tester, won);
        expect(find.text('You have won the dispute'), findsOneWidget);
      },
    );

    testWidgets(
      'back in the book after a taker\'s default: the order public again, its maker bond still locked; then a next contract taken by another robot, with its own gap',
      (tester) async {
        final chain = await _chain([
          makerOrderJson(0),
          makerOrderJson(1),
          makerOrderJson(6),
          makerOrderJson(1),
          makerOrderJson(6, taker: third, deadline: deadline1, last: _lowSats),
        ]);
        final back = chain[3];
        expect(back.status, isA<MakerOrderPublic>());
        expect((back.status as MakerOrderPublic).backInBook, isTrue);
        await _show(tester, back);
        expect(find.text('Your order is public (2/5)'), findsOneWidget);
        expect(find.text('Your maker bond is locked'), findsOneWidget);
        final next = chain[4];
        expect(next.status.trail.take, 1);
        expect(next.status.warnings, isEmpty);
        await _show(tester, next);
        expect(find.textContaining('(3/5)'), findsOneWidget);
        expect(find.textContaining('+5.85% from the rate'), findsOneWidget);
      },
    );

    testWidgets(
      'a next contract seen late: its own words, in the text colour, not « Unexpected change »',
      (tester) async {
        // Back in the book after contract 0, then read in the chat with another taker: the order was taken again unseen.
        final seen = await _at([
          makerOrderJson(0),
          makerOrderJson(1),
          makerOrderJson(6),
          makerOrderJson(1),
          makerOrderJson(9, taker: third),
        ]);
        expect(seen.status.has<ContractSeenLate>(), isTrue);
        // As the reader gives it: no payout of this contract from this device (schema 9, #204).
        await _show(tester, seen.withPayout(const PayoutNotGivenHere()));
        const lateLine =
            'Your order was taken again and this trade moved on without Bull Market seeing its steps, as when your Garage Key is used in another app. Check the trade in that app before acting here.';
        expect(find.text(lateLine), findsOneWidget);
        expect(
          find.text('Unexpected change on the coordinator\'s side.'),
          findsNothing,
        );
        // Information, in the text colour with the info icon, not an alert; the one alert is where the payout came from (#204).
        expect(
          find.descendant(
            of: find
                .ancestor(of: find.text(lateLine), matching: find.byType(Row))
                .first,
            matching: find.byIcon(Icons.info_outline),
          ),
          findsOneWidget,
        );
        expect(find.byIcon(Icons.warning_amber_rounded), findsOneWidget);
        expect(
          find.text(
            'This contract\'s payout invoice or address was not given from Bull Market: check where the sats will arrive.',
          ),
          findsOneWidget,
        );
        // Nothing to pay from this wallet at 9 and after, so nothing offered that the warning would refuse.
        expect(find.text('Pay with this wallet'), findsNothing);
      },
    );

    testWidgets(
      'the « Order » tab of a maker buyer: « You send via … » the fiat and « You receive … » the sats, with the maker fee (`OrderDetails/index.tsx:193-229`)',
      (tester) async {
        final seen = await _at([
          makerOrderJson(0),
          makerOrderJson(1),
          makerOrderJson(6),
        ]);
        await _show(tester, seen);
        await tester.tap(find.text('Order').last);
        await tester.pump();
        expect(find.text('You send via Revolut Instant SEPA'), findsOneWidget);
        expect(find.text('You receive Lightning'), findsNothing);
        expect(find.textContaining('You receive'), findsOneWidget);
        // The payout the coordinator gives (`invoice_amount`): the sats less the maker fee.
        expect(makerPayoutOf(makerSats), 106873);
        expect(
          find.textContaining('106,873', findRichText: true),
          findsWidgets,
        );
      },
    );

    testWidgets(
      'the « Order » tab before the sats are fixed: the reference\'s estimate with the maker fee, not the taker\'s (`OrderDetails/index.tsx:194-196`)',
      (tester) async {
        final seen = await _at([makerOrderJson(0), makerOrderJson(1)]);
        final order = seen.order;
        if (order == null) throw StateError('no order');
        // temple announces a maker fee of 0.025 % and a taker fee of 0.175 %.
        final info = await tester.runAsync(
          () => infoAt('temple', makerFee: 0.00025),
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: testTheme,
            localizationsDelegates: P2pLocalizations.localizationsDelegates,
            supportedLocales: P2pLocalizations.supportedLocales,
            home: Scaffold(
              body: ListView(
                children: [
                  TradeOrderDetails(order: order, now: tradeNow, info: info),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
        // 106,900 sats × (1 + 0.025 %) × (1 − 0.1 % of routing budget).
        expect(find.textContaining('106,820'), findsOneWidget);
        expect(find.textContaining('106,980'), findsNothing);
      },
    );

    testWidgets('the French texts of the maker\'s panels', (tester) async {
      final public = await _at([makerOrderJson(0), makerOrderJson(1)]);
      await _show(
        tester,
        public,
        locale: const Locale('fr'),
        book: await parseOrders([bookOrder(id: tradeOrderId, type: 0)]),
      );
      expect(find.text('Votre ordre est public (2/5)'), findsOneWidget);
      expect(
        find.text(
          'Si l’ordre expire sans être pris, votre caution vous sera rendue (aucune action nécessaire).',
        ),
        findsOneWidget,
      );
      expect(find.text('Ordres publics pour EUR'), findsOneWidget);
      expect(find.text('Classement de prime 0,5 %'), findsOneWidget);
      expect(
        find.text('Votre caution de créateur est bloquée'),
        findsOneWidget,
      );
      final taken = await _at([
        makerOrderJson(0),
        makerOrderJson(1),
        makerOrderJson(6, last: _lowSats),
      ]);
      await _show(tester, taken, locale: const Locale('fr'));
      expect(find.textContaining('a fixé 101'), findsOneWidget);
      expect(
        find.textContaining('par rapport au taux à sa création'),
        findsOneWidget,
      );
      _noInternalNames(tester);
    });
  });

  group(
    'the owner\'s payment rule on a maker buyer\'s side (#182, design note § 3.3)',
    () {
      /// The rule's cubit over the terms of the tests, the Bull wallet's price being [wallet] at each read, its reads counted in [reads].
      PayoutRateCubit rateOf(
        P2pWalletBitcoinRate Function() wallet, {
        List<Object>? reads,
        DateTime Function()? now,
      }) => _rateCubit(wallet, reads: reads, now: now);

      testWidgets(
        'a range\'s contract: the line names the amount taken, the one kept with the contract (#183, functional review C6)',
        (tester) async {
          final terms = madeTerms(range: true);
          final seen = (await _chain([
            makerOrderJson(0, range: true),
            makerOrderJson(1, range: true),
            makerOrderJson(6, range: true, last: 90000),
          ], terms: terms)).last;
          await _show(
            tester,
            seen,
            rate: _rateCubit(() => P2pWalletRateRead(91711.15), terms: terms),
          );
          await tester.pump();
          await tester.pump();
          expect(find.textContaining('120 EUR are worth'), findsOneWidget);
        },
      );

      testWidgets(
        '« Before letting you send … »: the amount kept with a range\'s contract; no figure once the order shows another, or none (security review of #183, C2, C3)',
        (tester) async {
          final terms = madeTerms(range: true);
          final start = [
            makerOrderJson(0, range: true),
            makerOrderJson(1, range: true),
            makerOrderJson(6, range: true, last: 90000),
          ];
          final kept = (await _chain(start, terms: terms)).last;
          await _show(tester, kept);
          expect(
            find.text(
              'Before letting you send 120 EUR, we want to make sure you are able to receive the BTC.',
            ),
            findsOneWidget,
          );
          const noFigure =
              'Before letting you send the fiat, we want to make sure you are able to receive the BTC.';
          for (final reread in [
            makerOrderJson(8, range: true, last: 90000, taken: 60),
            makerOrderJson(
              8,
              range: true,
              last: 90000,
              changes: {'amount': null},
            ),
            makerOrderJson(
              6,
              range: true,
              last: 90000,
              changes: {'amount': null},
            ),
          ]) {
            final seen = (await _chain([...start, reread], terms: terms)).last;
            expect(seen.status.has<TradeTermsChanged>(), isTrue);
            expect(seen.contractAmountMoved, isTrue);
            await _show(
              tester,
              seen,
              rate: _rateCubit(() => P2pWalletRateRead(91711.15), terms: terms),
            );
            await tester.pump();
            await tester.pump();
            expect(find.text(noFigure), findsOneWidget);
            for (final figure in ['60 EUR', '120 EUR', '200 EUR']) {
              expect(find.textContaining(figure), findsNothing, reason: figure);
            }
            // Neither a comparison nor a gap beside the alert.
            expect(find.textContaining('are worth'), findsNothing);
            expect(
              find.textContaining('from the rate when you made it'),
              findsNothing,
            );
          }
        },
      );

      for (final shown in ['1000.00000000', '10.00000000']) {
        testWidgets(
          'an order made here for 100 EUR read with ${shown.split('.').first} EUR at 6, 8 and 9: the alert alone, no comparison nor gap (security review of #183, C4, a defect of #182); since #410 (as the official client, decided on 2026-12-11 under the rule of 2026-12-03), « Confirm … sent » and its dialog say the coordinator\'s figure read, as the seller\'s « Confirm … received » since #405',
          (tester) async {
            final start = [
              makerOrderJson(0),
              makerOrderJson(1),
              makerOrderJson(6, last: 90000),
            ];
            final other = shown.startsWith('1000') ? '1,000 EUR' : '10 EUR';
            for (final (status, before) in [
              (6, <Map<String, Object?>>[]),
              (8, [makerOrderJson(8, last: 90000)]),
              (
                9,
                [
                  makerOrderJson(8, last: 90000),
                  makerOrderJson(9, last: 90000),
                ],
              ),
            ]) {
              final seen = (await _chain([
                ...start,
                ...before,
                makerOrderJson(status, last: 90000, changes: {'amount': shown}),
              ])).last;
              expect(
                seen.status.has<TradeTermsChanged>(),
                isTrue,
                reason: '$status',
              );
              expect(seen.contractAmountMoved, isTrue, reason: '$status');
              await _show(
                tester,
                seen,
                rate: _rateCubit(() => P2pWalletRateRead(91711.15)),
              );
              await tester.pump();
              await tester.pump();
              expect(
                find.textContaining('are worth'),
                findsNothing,
                reason: '$status',
              );
              expect(
                find.textContaining('from the rate when you made it'),
                findsNothing,
                reason: '$status',
              );
              if (status != 9) {
                expect(
                  find.text(
                    'Before letting you send the fiat, we want to make sure you are able to receive the BTC.',
                  ),
                  findsOneWidget,
                  reason: '$status',
                );
                expect(find.textContaining('send $other'), findsNothing);
                expect(find.textContaining('send 100 EUR'), findsNothing);
              } else {
                expect(
                  find.textContaining('Confirm 100 EUR sent'),
                  findsNothing,
                );
                final confirm = find.textContaining('Confirm $other sent');
                await _reveal(tester, confirm);
                await tester.tap(confirm);
                await tester.pumpAndSettle();
                final dialog = find.byType(ConfirmFiatSentDialog);
                expect(dialog, findsOneWidget);
                expect(
                  find.descendant(
                    of: dialog,
                    matching: find.textContaining('Confirm you sent $other?'),
                  ),
                  findsOneWidget,
                );
                for (final text in [
                  'are worth',
                  'from the rate when you made it',
                ]) {
                  expect(
                    find.descendant(
                      of: dialog,
                      matching: find.textContaining(text),
                    ),
                    findsNothing,
                    reason: text,
                  );
                }
              }
            }
          },
        );
      }

      testWidgets(
        'kept 100, read 99.9999995: the alert and the rule\'s silence together, at the very window where the order of the arguments of `sameFiat` matters (5·10⁻⁹ of the read is 4.99999998·10⁻⁷, of the kept 5·10⁻⁷, the gap 4.99999999·10⁻⁷; security review of #183, R5)',
        (tester) async {
          final terms = madeTerms(range: true);
          final seen = (await _chain([
            makerOrderJson(0, range: true),
            makerOrderJson(1, range: true),
            makerOrderJson(6, range: true, last: 90000, taken: 100),
            makerOrderJson(6, range: true, last: 90000, taken: 99.9999995),
          ], terms: terms)).last;
          // The state machine's comparison, the read first: another amount; the other way round it would be the same one.
          expect(TradeTolerances.sameFiat(99.9999995, 100), isFalse);
          expect(TradeTolerances.sameFiat(100, 99.9999995), isTrue);
          expect(seen.status.has<TradeTermsChanged>(), isTrue);
          expect(seen.contractAmountMoved, isTrue);
          await _show(
            tester,
            seen,
            rate: _rateCubit(() => P2pWalletRateRead(91711.15), terms: terms),
          );
          await tester.pump();
          await tester.pump();
          expect(find.textContaining('are worth'), findsNothing);
        },
      );

      test(
        'the rule compares nothing for an order made here for 100 EUR read with another fixed amount, at 6, 8 and 9 (security review of #183, C4)',
        () async {
          final terms = madeTerms();
          final maker = switch (terms.side) {
            MadeSide(:final maker) => maker,
          };
          final start = [
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 90000),
          ];
          for (final shown in ['1000.00000000', '10.00000000']) {
            for (final before in [
              <Map<String, Object?>>[],
              [makerOrderJson(8, last: 90000)],
              [makerOrderJson(8, last: 90000), makerOrderJson(9, last: 90000)],
            ]) {
              final status = before.isEmpty
                  ? 6
                  : before.length == 1
                  ? 8
                  : 9;
              final chain = await _chain([
                ...start,
                ...before,
                makerOrderJson(status, last: 90000, changes: {'amount': shown}),
              ]);
              final seen = chain.last;
              // Without what was asked carried by the read, the terms the rule holds say it too.
              final bare = TradeSeen(
                seen.status,
                order: seen.order,
                stored: true,
              );
              for (final asked in [null, Sats.fromInt(89978)]) {
                for (final read in [seen, bare]) {
                  final subject = CheckPayoutRateUsecase.subjectAt(
                    _record,
                    maker,
                    read,
                    asked: asked,
                  );
                  expect(
                    subject,
                    isA<PayoutRateMismatch>(),
                    reason: '$shown at $status, $asked',
                  );
                }
              }
            }
          }
        },
      );

      testWidgets(
        'a range\'s contract read with no amount at 9: the alert alone, no comparison nor gap (security review of #183, C3)',
        (tester) async {
          final terms = madeTerms(range: true);
          final seen = (await _chain([
            makerOrderJson(0, range: true),
            makerOrderJson(1, range: true),
            makerOrderJson(6, range: true, last: 90000),
            makerOrderJson(9, range: true, last: 90000),
            makerOrderJson(
              9,
              range: true,
              last: 90000,
              changes: {'amount': null},
            ),
          ], terms: terms)).last;
          expect(seen.contractAmountMoved, isTrue);
          await _show(
            tester,
            seen,
            rate: _rateCubit(() => P2pWalletRateRead(91711.15), terms: terms),
          );
          await tester.pump();
          await tester.pump();
          expect(find.textContaining('are worth'), findsNothing);
          expect(
            find.textContaining('from the rate when you made it'),
            findsNothing,
          );
        },
      );

      testWidgets(
        'a range\'s contract shown with another amount: the state machine\'s alert alone, no comparison (#183, functional review C5)',
        (tester) async {
          final terms = madeTerms(range: true);
          final seen = (await _chain([
            makerOrderJson(0, range: true),
            makerOrderJson(1, range: true),
            makerOrderJson(6, range: true, last: 90000),
            makerOrderJson(6, range: true, last: 150000, taken: 190),
          ], terms: terms)).last;
          await _show(
            tester,
            seen,
            rate: _rateCubit(() => P2pWalletRateRead(91711.15), terms: terms),
          );
          await tester.pump();
          await tester.pump();
          expect(find.textContaining('are worth'), findsNothing);
          expect(
            find.textContaining('from the rate when you made it'),
            findsNothing,
          );
        },
      );

      // At the creation's price the contract of 90,000 sats gives the buyer 89,978 sats, where 100 EUR are worth 106,899.996 at the Bull wallet's 91,711.15 EUR/BTC with +2 %: more than 10 % fewer.
      final atWallet = P2pWalletRateRead(91711.15);

      testWidgets(
        'at 6, more than 10 % fewer sats: the line and the red warning with both amounts before « Submit », read once',
        (tester) async {
          final reads = <Object>[];
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 90000),
          ]);
          await _show(tester, seen, rate: rateOf(() => atWallet, reads: reads));
          await tester.pump();
          await tester.pump();
          expect(
            find.textContaining(
              'At the Bull wallet\'s price, 91,711 EUR/BTC, with the order\'s premium, 100 EUR are worth 106,899 sats. You receive 89,978 sats: gap −15.83%.',
            ),
            findsOneWidget,
          );
          // The red alert in the owner's two lines (#250).
          expect(find.text('Gap against you −15.83%'), findsOneWidget);
          expect(
            find.text(
              'Bull Wallet redoes the calculation with its own price, premium included, and warns you beyond a 10% gap. Check the order before going on.',
            ),
            findsOneWidget,
          );
          expect(
            find.text(
              'Bull Wallet expected 106,899 sats, the coordinator pays 89,978.',
            ),
            findsOneWidget,
          );
          expect(reads, hasLength(1));
        },
      );

      testWidgets(
        'the screen shown again with a read 3 minutes old reads the price again; the watch\'s next read of the same status does not',
        (tester) async {
          var clock = tradeNow;
          final reads = <Object>[];
          final shown = ValueNotifier(true);
          addTearDown(shown.dispose);
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 90000),
          ]);
          final (_, watch) = await _show(
            tester,
            seen,
            rate: rateOf(() => atWallet, reads: reads, now: () => clock),
            onScreen: shown,
          );
          await tester.pump();
          expect(reads, hasLength(1));
          clock = clock.add(const Duration(minutes: 4));
          watch.add(TradeScreenStatuses.watched(seen, of: _record));
          await tester.pump();
          await tester.pump();
          expect(reads, hasLength(1));
          shown.value = false;
          await tester.pump();
          expect(reads, hasLength(1));
          shown.value = true;
          await tester.pump();
          await tester.pump();
          expect(reads, hasLength(2));
        },
      );

      testWidgets(
        'the security review\'s attack A: 6 honest, then 8 with a payout of half: compared again at 8 with the price read, in red',
        (tester) async {
          final reads = <Object>[];
          final chain = await _chain([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 106900),
            makerOrderJson(8, last: 50000),
          ]);
          final (_, watch) = await _show(
            tester,
            chain[2],
            rate: rateOf(() => atWallet, reads: reads),
          );
          await tester.pump();
          expect(
            find.textContaining('You receive 106,873 sats'),
            findsOneWidget,
          );
          expect(find.textContaining('the coordinator pays'), findsNothing);
          watch.add(TradeScreenStatuses.watched(chain[3], of: _record));
          await tester.pump();
          await tester.pump();
          expect(find.textContaining('You receive 106,873 sats'), findsNothing);
          expect(
            find.textContaining('You receive 49,988 sats'),
            findsOneWidget,
          );
          expect(find.textContaining('the coordinator pays'), findsOneWidget);
          // The price read at 6, less than 3 minutes old: not read again.
          expect(reads, hasLength(1));
        },
      );

      testWidgets(
        'the security review\'s attack D: at 6 an `invoice_amount` honest but an invoice asked of half: no comparison, the state machine\'s warning alone',
        (tester) async {
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 106900, changes: {'trade_satoshis': 49988}),
          ]);
          expect(seen.status.has<PayoutAmountMismatch>(), isTrue);
          await _show(tester, seen, rate: rateOf(() => atWallet));
          await tester.pump();
          expect(
            find.text('The amounts Temple of Sats gives do not add up.'),
            findsOneWidget,
          );
          expect(
            find.textContaining('At the Bull wallet\'s price'),
            findsNothing,
          );
          expect(
            find.textContaining('from the rate when you made it'),
            findsNothing,
          );
        },
      );

      testWidgets(
        'the security review\'s attack B: an invoice of half asked at 6 and 8, then 9 with `satoshis_now` back up: the smaller compared, both figures said, in red, in « Confirm … sent » too',
        (tester) async {
          final chain = await _chain([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 50000),
            makerOrderJson(8, last: 50000),
            makerOrderJson(9, last: 106900),
          ]);
          final (_, watch) = await _show(
            tester,
            chain[2],
            rate: rateOf(() => atWallet),
          );
          await tester.pump();
          watch
            ..add(TradeScreenStatuses.watched(chain[3], of: _record))
            ..add(TradeScreenStatuses.watched(chain[4], of: _record));
          await tester.pump();
          await tester.pump();
          expect(
            find.text(
              'Temple of Sats now gives 106,873 sats for this contract, but asked for an invoice of 49,988 sats before: Bull Market compares the smaller. Check the invoice you gave before going on.',
            ),
            findsOneWidget,
          );
          expect(
            tester
                .widget<Text>(
                  find.textContaining('but asked for an invoice of'),
                )
                .style
                ?.color,
            testBullTheme.error,
          );
          expect(
            find.textContaining('You receive 49,988 sats'),
            findsOneWidget,
          );
          expect(find.textContaining('the coordinator pays'), findsOneWidget);
          expect(
            find.textContaining('from the rate when you made it'),
            findsNothing,
          );
          final confirm = find.textContaining('Confirm 100 EUR sent');
          await _reveal(tester, confirm);
          await tester.tap(confirm);
          await tester.pumpAndSettle();
          expect(
            find.descendant(
              of: find.byType(ConfirmFiatSentDialog),
              matching: find.textContaining(
                'but asked for an invoice of 49,988',
              ),
            ),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: find.byType(ConfirmFiatSentDialog),
              matching: find.textContaining('the coordinator pays'),
            ),
            findsOneWidget,
          );
        },
      );

      testWidgets(
        'an invoice of half asked at 6, an honest one at 8, then 9 honest: the smallest invoice asked is kept, the smaller compared at 9',
        (tester) async {
          final chain = await _chain([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 50000),
            makerOrderJson(8, last: 106900),
            makerOrderJson(9, last: 106900),
          ]);
          final (_, watch) = await _show(
            tester,
            chain[2],
            rate: rateOf(() => atWallet),
          );
          await tester.pump();
          watch
            ..add(TradeScreenStatuses.watched(chain[3], of: _record))
            ..add(TradeScreenStatuses.watched(chain[4], of: _record));
          await tester.pump();
          await tester.pump();
          expect(
            find.textContaining('but asked for an invoice of 49,988 sats'),
            findsOneWidget,
          );
          expect(
            find.textContaining('You receive 49,988 sats'),
            findsOneWidget,
          );
        },
      );

      testWidgets(
        'captures of the figure moved at 9 and of nothing kept, in French and English (with P2P_CAPTURE_DIR)',
        skip: captureDirectory == null,
        (tester) async {
          await loadCaptureFonts();
          for (final locale in const [Locale('fr'), Locale('en')]) {
            final code = locale.languageCode;
            final chain = await tester.runAsync(
              () => _chain([
                makerOrderJson(0),
                makerOrderJson(1),
                makerOrderJson(6, last: 50000),
                makerOrderJson(8, last: 50000),
                makerOrderJson(9, last: 106900),
              ]),
            );
            if (chain == null) throw StateError('no chain');
            final (_, watch) = await _show(
              tester,
              chain[2],
              locale: locale,
              rate: rateOf(() => atWallet),
            );
            await tester.pump();
            watch
              ..add(TradeScreenStatuses.watched(chain[3], of: _record))
              ..add(TradeScreenStatuses.watched(chain[4], of: _record));
            await tester.pump();
            await tester.pump();
            await capture(tester, '$code-createur-9-chiffre-change');
            await _show(
              tester,
              chain[4],
              locale: locale,
              rate: rateOf(() => atWallet),
            );
            await tester.pump();
            await capture(tester, '$code-createur-9-rien-garde');
          }
        },
      );

      testWidgets(
        'the second security review\'s attack E4: an invoice of half kept, then 9 with figures that do not agree: the kept invoice compared anyway, its red warning beside the amounts\' warning, on the screen and in « Confirm … sent » too (R8); its neutral line never beside that alert (#228, the ticket\'s comment)',
        (tester) async {
          final chain = await _chain([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 50000),
            makerOrderJson(8, last: 50000),
            makerOrderJson(
              9,
              last: 106900,
              changes: {'trade_satoshis': 200000},
            ),
          ]);
          expect(chain[4].status.has<MakerFeeAboveAnnounced>(), isTrue);
          final (_, watch) = await _show(
            tester,
            chain[2],
            rate: rateOf(() => atWallet),
          );
          await tester.pump();
          watch
            ..add(TradeScreenStatuses.watched(chain[3], of: _record))
            ..add(TradeScreenStatuses.watched(chain[4], of: _record));
          await tester.pump();
          await tester.pump();
          expect(find.textContaining('do not add up'), findsOneWidget);
          // The kept invoice is still compared (R8): its red warning is an alert of its own; the neutral line that recalled it and its gap is not said beside the amounts' alert (#228).
          // Its red alert in the owner's two lines (#250): the gap, then the two figures, the kept sats as those the coordinator pays the contract.
          expect(find.text('Gap against you −53.24%'), findsOneWidget);
          expect(
            find.text(
              'Bull Wallet redoes the calculation with its own price, premium included, and warns you beyond a 10% gap. Check the order before going on.',
            ),
            findsOneWidget,
          );
          expect(
            find.text(
              'Bull Wallet expected 106,899 sats, the coordinator pays 49,988.',
            ),
            findsOneWidget,
          );
          expect(
            find.textContaining('At the Bull wallet\'s price'),
            findsNothing,
          );
          expect(find.textContaining('49,988 sats received'), findsNothing);
          final confirm = find.textContaining('Confirm 100 EUR sent');
          await _reveal(tester, confirm);
          await tester.tap(confirm);
          await tester.pumpAndSettle();
          Finder inDialog(String words) => find.descendant(
            of: find.byType(ConfirmFiatSentDialog),
            matching: find.textContaining(words),
          );
          expect(inDialog('do not add up'), findsOneWidget);
          expect(inDialog('Gap against you −53.24%'), findsOneWidget);
          // The kept sats compared alone: the explanation too (R4).
          expect(inDialog('warns you beyond a 10% gap'), findsOneWidget);
          expect(
            inDialog(
              'Bull Wallet expected 106,899 sats, the coordinator pays 49,988.',
            ),
            findsOneWidget,
          );
          expect(inDialog('At the Bull wallet\'s price'), findsNothing);
        },
      );

      for (final givenHere in [true, false]) {
        testWidgets(
          givenHere
              ? 'at 9, a kept invoice within the margin beside the amounts\' warning, the payout given from this wallet: the alert alone, on the screen and in « Confirm … sent »; once the coordinator\'s figures agree again, the line comes back, in the open dialog as on the screen (#228, the ticket\'s comment; R4 of the security review of #219)'
              : 'at 9, a kept invoice within the margin beside the amounts\' warning, the payout not seen given from this wallet: once the coordinator\'s figures agree again, the trace of the payout (#204) is still an alert, so the comparison stays silent beside it, in the open dialog as on the screen (#249)',
          (tester) async {
            TradeSeen given(TradeSeen seen) =>
                givenHere ? seen.withPayout(_givenHere) : seen;
            final chain = await _chain([
              makerOrderJson(0),
              makerOrderJson(1),
              makerOrderJson(6, last: 106900),
              makerOrderJson(8, last: 106900),
              makerOrderJson(
                9,
                last: 106900,
                changes: {'trade_satoshis': 200000},
              ),
            ]);
            final honest = await _chain([
              makerOrderJson(0),
              makerOrderJson(1),
              makerOrderJson(6, last: 106900),
              makerOrderJson(8, last: 106900),
              makerOrderJson(9, last: 106900),
            ]);
            expect(chain[4].status.has<MakerFeeAboveAnnounced>(), isTrue);
            expect(honest[4].status.warnings, isEmpty);
            final (_, watch) = await _show(
              tester,
              chain[2],
              rate: rateOf(() => atWallet),
            );
            await tester.pump();
            watch
              ..add(TradeScreenStatuses.watched(chain[3], of: _record))
              ..add(TradeScreenStatuses.watched(given(chain[4]), of: _record));
            await tester.pump();
            await tester.pump();
            expect(find.textContaining('do not add up'), findsOneWidget);
            expect(
              find.textContaining('At the Bull wallet\'s price'),
              findsNothing,
            );
            expect(find.textContaining('the coordinator pays'), findsNothing);
            final confirm = find.textContaining('Confirm 100 EUR sent');
            await _reveal(tester, confirm);
            await tester.tap(confirm);
            await tester.pumpAndSettle();
            Finder inDialog(String words) => find.descendant(
              of: find.byType(ConfirmFiatSentDialog),
              matching: find.textContaining(words),
            );
            expect(inDialog('do not add up'), findsOneWidget);
            expect(inDialog('At the Bull wallet\'s price'), findsNothing);
            watch.add(
              TradeScreenStatuses.watched(given(honest[4]), of: _record),
            );
            await tester.pump();
            await tester.pump();
            expect(inDialog('do not add up'), findsNothing);
            expect(find.textContaining('do not add up'), findsNothing);
            if (givenHere) {
              // The dialog follows the screen: the alert goes and the comparison comes back, in the dialog as on the screen.
              expect(inDialog('At the Bull wallet\'s price'), findsOneWidget);
              expect(
                find.textContaining('At the Bull wallet\'s price'),
                findsNWidgets(2),
              );
              // Within the threshold: no alert, so no explanation of one.
              expect(find.textContaining('warns you beyond'), findsNothing);
            } else {
              // The trace of a payout this page did not see given from this wallet (#204) is an alert of the screen: the comparison within the threshold stays silent beside it (`ShownAlerts`, #249).
              expect(inDialog('payout invoice or address'), findsOneWidget);
              expect(inDialog('At the Bull wallet\'s price'), findsNothing);
              expect(
                find.textContaining('payout invoice or address'),
                findsNWidgets(2),
              );
              expect(
                find.textContaining('At the Bull wallet\'s price'),
                findsNothing,
              );
            }
          },
        );
      }

      testWidgets(
        'at 9 with figures that do not agree and nothing kept: the warning alone on the screen, and in « Confirm … sent »',
        (tester) async {
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 50000),
            makerOrderJson(8, last: 50000),
            makerOrderJson(
              9,
              last: 106900,
              changes: {'trade_satoshis': 200000},
            ),
          ]);
          await _show(tester, seen, rate: rateOf(() => atWallet));
          await tester.pump();
          expect(
            find.textContaining('At the Bull wallet\'s price'),
            findsNothing,
          );
          final confirm = find.textContaining('Confirm 100 EUR sent');
          await _reveal(tester, confirm);
          await tester.tap(confirm);
          await tester.pumpAndSettle();
          expect(
            find.descendant(
              of: find.byType(ConfirmFiatSentDialog),
              matching: find.textContaining('do not add up'),
            ),
            findsOneWidget,
          );
        },
      );

      testWidgets(
        'the second security review\'s attack E3: an invoice of half given at 6, then 9 under another taker (a contract « seen late »): an alert that its invoice was never seen here, no word of a restart (R9)',
        (tester) async {
          final chain = await _chain([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 50000),
            makerOrderJson(7, last: 50000),
            makerOrderJson(9, taker: third, last: 106900),
          ]);
          expect(chain[4].status.has<ContractSeenLate>(), isTrue);
          final (_, watch) = await _show(
            tester,
            chain[2],
            rate: rateOf(() => atWallet),
          );
          await tester.pump();
          watch
            ..add(TradeScreenStatuses.watched(chain[3], of: _record))
            ..add(TradeScreenStatuses.watched(chain[4], of: _record));
          await tester.pump();
          await tester.pump();
          final alert = find.text(
            'Bull Market has not seen this contract\'s payout invoice: do not send the money before checking in the official app.',
          );
          expect(alert, findsOneWidget);
          expect(tester.widget<Text>(alert).style?.color, testBullTheme.error);
          expect(
            find.textContaining('once the app is restarted'),
            findsNothing,
          );
        },
      );

      testWidgets(
        'at 9 with nothing kept (the app started again between 8 and 9): the coordinator\'s figure of now, said as such',
        (tester) async {
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 50000),
            makerOrderJson(8, last: 50000),
            makerOrderJson(9, last: 106900),
          ]);
          // The payout given from this wallet: no trace of #204 beside the comparison (security review of #249, C2).
          await _show(
            tester,
            seen.withPayout(_givenHere),
            rate: rateOf(() => atWallet),
          );
          await tester.pump();
          // A normal case, said plainly: in the text colour, not bold, the user asked to compare it with the invoice (functional review of #182, U3, #207); a line of its own beside the comparison.
          final now = find.text(
            'The sats you receive shown above are those Temple of Sats gives now: Bull Market does not keep your invoice after a restart. Compare them yourself with your invoice\'s amount.',
          );
          expect(now, findsOneWidget);
          final style = tester.widget<Text>(now).style;
          expect(style?.color, testBullTheme.text);
          expect(style?.fontWeight, isNot(FontWeight.bold));
          expect(
            find.textContaining('At the Bull wallet\'s price'),
            findsOneWidget,
          );
        },
      );

      testWidgets(
        '« Confirm … sent » with a price 3 minutes old: read first; a line that changed stops the press and is shown, the second press opens the dialog with the line read',
        (tester) async {
          var clock = tradeNow;
          P2pWalletBitcoinRate rate = atWallet;
          final reads = <Object>[];
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 90000),
            makerOrderJson(8, last: 90000),
            makerOrderJson(9, last: 90000),
          ]);
          await _show(
            tester,
            seen,
            rate: rateOf(() => rate, reads: reads, now: () => clock),
          );
          await tester.pump();
          expect(reads, hasLength(1));
          clock = clock.add(const Duration(minutes: 3));
          rate = const P2pWalletRateNotPriced();
          final confirm = find.textContaining('Confirm 100 EUR sent');
          await _reveal(tester, confirm);
          await tester.tap(confirm);
          await tester.pumpAndSettle();
          expect(reads, hasLength(2));
          expect(find.byType(ConfirmFiatSentDialog), findsNothing);
          expect(find.textContaining('has no price for EUR'), findsOneWidget);
          await _reveal(tester, confirm);
          await tester.tap(confirm);
          await tester.pumpAndSettle();
          expect(reads, hasLength(2));
          expect(
            find.descendant(
              of: find.byType(ConfirmFiatSentDialog),
              matching: find.textContaining('has no price for EUR'),
            ),
            findsOneWidget,
          );
        },
      );

      testWidgets(
        'hidden, nothing is read, not even when the app comes back; shown again, the price is read',
        (tester) async {
          var clock = tradeNow;
          final reads = <Object>[];
          final shown = ValueNotifier(true);
          addTearDown(shown.dispose);
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 90000),
          ]);
          await _show(
            tester,
            seen,
            rate: rateOf(() => atWallet, reads: reads, now: () => clock),
            onScreen: shown,
          );
          await tester.pump();
          expect(reads, hasLength(1));
          shown.value = false;
          await tester.pump();
          clock = clock.add(const Duration(minutes: 4));
          // Through each step, as a phone goes: a button guarded at a return, as the buyer's « Submit » since #421, listens to the lifecycle, whose listener asserts that each step follows the last.
          for (final state in const [
            AppLifecycleState.inactive,
            AppLifecycleState.hidden,
            AppLifecycleState.paused,
          ]) {
            tester.binding.handleAppLifecycleStateChanged(state);
          }
          await tester.pump();
          for (final state in const [
            AppLifecycleState.hidden,
            AppLifecycleState.inactive,
            AppLifecycleState.resumed,
          ]) {
            tester.binding.handleAppLifecycleStateChanged(state);
          }
          await tester.pump();
          await tester.pump();
          expect(reads, hasLength(1));
          shown.value = true;
          await tester.pump();
          await tester.pump();
          expect(reads, hasLength(2));
        },
      );

      testWidgets('within 10 %: the line alone, no warning', (tester) async {
        final seen = await _at([
          makerOrderJson(0),
          makerOrderJson(1),
          makerOrderJson(6),
        ]);
        await _show(tester, seen, rate: rateOf(() => atWallet));
        await tester.pump();
        await tester.pump();
        expect(
          find.textContaining('At the Bull wallet\'s price'),
          findsOneWidget,
        );
        expect(find.textContaining('the coordinator pays'), findsNothing);
        // With a comparison at the Bull wallet's price, the gap from the creation's rate is not shown: one figure (decided after the functional review of #182).
        expect(
          find.textContaining('from the rate when you made it'),
          findsNothing,
        );
      });

      testWidgets(
        'a currency the Bull wallet does not price: one line, no figure, no « Retry », and no gap from the creation\'s rate beside it (#234)',
        (tester) async {
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6),
          ]);
          await _show(
            tester,
            seen,
            rate: rateOf(() => const P2pWalletRateNotPriced()),
          );
          await tester.pump();
          await tester.pump();
          expect(
            find.text(
              'The Bull wallet has no price for EUR: rate not checked. You are trusting Temple of Sats\'s price: check it yourself before going on.',
            ),
            findsOneWidget,
          );
          expect(find.text('Retry'), findsNothing);
          // Nothing checked: no gap from the creation's rate, the coordinator's own announcement, beside the alert (#234, the owner's decisions of 2026-11-17).
          expect(
            find.textContaining('from the rate when you made it'),
            findsNothing,
          );
        },
      );

      testWidgets(
        'while the Bull wallet\'s price is read: « Reading… », and no gap from the creation\'s rate beside it before anything is checked (#234)',
        (tester) async {
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6),
          ]);
          final read = Completer<P2pWalletBitcoinRate>();
          final cubit = PayoutRateCubit(
            _record,
            terms: (_) async => switch (madeTerms().side) {
              MadeSide(:final maker) => MakerPayoutTerms(maker),
            },
            price: (_, _) => read.future,
            memory: PayoutRateMemory(),
            now: () => tradeNow,
          );
          addTearDown(cubit.close);
          await _show(tester, seen, rate: cubit);
          await tester.pump();
          await tester.pump();
          expect(
            find.text('Reading the Bull wallet\'s price for comparison…'),
            findsOneWidget,
          );
          expect(
            find.textContaining('from the rate when you made it'),
            findsNothing,
          );
          read.complete(const P2pWalletRateUnavailable());
          await tester.pump();
          await tester.pump();
          expect(
            find.textContaining('from the rate when you made it'),
            findsNothing,
          );
        },
      );

      testWidgets(
        'a maker seller at 9, without the rule (no wallet\'s port): no gap from the creation\'s rate in the chat, never a seller\'s (functional review of #234, C1)',
        (tester) async {
          final seller = TradeRole.seller;
          final chain = await _chain([
            makerOrderJson(0, role: seller),
            makerOrderJson(1, role: seller),
            makerOrderJson(8, role: seller),
            makerOrderJson(9, role: seller),
          ], terms: madeTerms(role: seller));
          final seen = chain.last;
          expect(seen.status, isA<Chatting>());
          expect(switch (seen.status) {
            Chatting(:final rateGap) => rateGap,
            _ => null,
          }, isNotNull);
          await _show(
            tester,
            seen,
            record: TradeRecord(
              robot: _record.robot,
              coordinatorAlias: _record.coordinatorAlias,
              coordinatorOnion: _record.coordinatorOnion,
              orderId: _record.orderId,
              role: seller,
              origin: TradeOrigin.madeHere,
              takenAt: madeAt,
              confirmedAt: madeAt,
              closedAt: null,
            ),
          );
          await tester.pump();
          await tester.pump();
          expect(find.textContaining('Chat with the buyer'), findsOneWidget);
          expect(
            find.textContaining('from the rate when you made it'),
            findsNothing,
          );
        },
      );

      testWidgets(
        'the rule on this page that has not answered (its terms not read): still no gap from the creation\'s rate, the rule running (functional review of #234, R4)',
        (tester) async {
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6),
          ]);
          final cubit = PayoutRateCubit(
            _record,
            terms: (_) async => null,
            price: (_, _) async => atWallet,
            memory: PayoutRateMemory(),
            now: () => tradeNow,
          );
          addTearDown(cubit.close);
          await _show(tester, seen, rate: cubit);
          await tester.pump();
          await tester.pump();
          expect(cubit.state, isA<PayoutRateNone>());
          expect(
            find.textContaining('from the rate when you made it'),
            findsNothing,
          );
        },
      );

      testWidgets(
        'at 6 with a read that gives no sats to receive: « rate not checked » alone, no gap from the creation\'s rate beside it (#234)',
        (tester) async {
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(
              6,
              changes: {'trade_satoshis': null, 'invoice_amount': null},
            ),
          ]);
          expect(seen.order?.satoshisNow, isNotNull);
          await _show(tester, seen, rate: rateOf(() => atWallet));
          await tester.pump();
          await tester.pump();
          expect(find.textContaining('Rate not checked'), findsOneWidget);
          expect(
            find.textContaining('from the rate when you made it'),
            findsNothing,
          );
        },
      );

      testWidgets(
        'at 9 with a read that gives no sats: « rate not checked », never nothing',
        (tester) async {
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6),
            makerOrderJson(8),
            makerOrderJson(9, changes: {'satoshis_now': null}),
          ]);
          await _show(tester, seen, rate: rateOf(() => atWallet));
          await tester.pump();
          await tester.pump();
          expect(
            find.text(
              'Rate not checked: Temple of Sats gives no sats for this step of the trade. Check them yourself before going on.',
            ),
            findsOneWidget,
          );
        },
      );

      testWidgets(
        'at 9 without the rule (no wallet\'s port), the gap from the creation\'s rate against the buyer is in the warning colour in « Confirm … sent »',
        (tester) async {
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: _lowSats),
            makerOrderJson(8, last: _lowSats),
            makerOrderJson(9, last: _lowSats),
          ]);
          await _show(tester, seen);
          final confirm = find.textContaining('Confirm 100 EUR sent');
          await _reveal(tester, confirm);
          await tester.tap(confirm);
          await tester.pumpAndSettle();
          final gap = find.descendant(
            of: find.byType(ConfirmFiatSentDialog),
            matching: find.textContaining('+5.85% from the rate'),
          );
          expect(gap, findsOneWidget);
          expect(tester.widget<Text>(gap).style?.color, testBullTheme.warning);
        },
      );

      testWidgets(
        'a price that could not be read: « rate not checked », « Retry » reads it again',
        (tester) async {
          var wallet = const P2pWalletRateUnavailable() as P2pWalletBitcoinRate;
          final reads = <Object>[];
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 90000),
          ]);
          await _show(tester, seen, rate: rateOf(() => wallet, reads: reads));
          await tester.pump();
          await tester.pump();
          expect(
            find.text(
              'The Bull wallet\'s price of a bitcoin in EUR could not be read: rate not checked. You can try again, or go on without the check.',
            ),
            findsOneWidget,
          );
          wallet = atWallet;
          await _reveal(tester, find.text('Retry'));
          await tester.tap(find.text('Retry'));
          await tester.pump();
          await tester.pump();
          expect(reads, hasLength(2));
          expect(find.textContaining('the coordinator pays'), findsOneWidget);
        },
      );

      testWidgets(
        'at 9 in French, a phone of 320 points with the text at three times its size: the red alert\'s three lines on the screen and in « Confirm … sent », nothing overflows (security review of #250, R4)',
        (tester) async {
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 90000),
            makerOrderJson(8, last: 90000),
            makerOrderJson(9, last: 90000),
          ]);
          await _show(
            tester,
            seen,
            locale: const Locale('fr'),
            rate: rateOf(() => atWallet),
          );
          tester.view.physicalSize = const Size(320, 1600) * 3;
          tester.platformDispatcher.textScaleFactorTestValue = 3;
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          await tester.pump();
          await tester.pump();
          const explanation =
              'Bull Wallet refait le calcul avec son propre prix, prime comprise, et vous prévient au-delà de 10\u00a0% d’écart. Vérifiez l’ordre avant de continuer.';
          expect(
            find.textContaining('le coordinateur en verse'),
            findsOneWidget,
          );
          expect(find.text(explanation), findsOneWidget);
          expect(tester.takeException(), isNull);
          final confirm = find.textContaining('Confirmer l\'envoi de 100');
          await _reveal(tester, confirm);
          await tester.tap(confirm);
          await tester.pumpAndSettle();
          expect(
            find.descendant(
              of: find.byType(ConfirmFiatSentDialog),
              matching: find.text(explanation),
            ),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
          await tester.pump(const Duration(seconds: 31));
        },
      );

      testWidgets(
        'at 9, the red warning in « Confirm … sent », and « Confirm » still sends',
        (tester) async {
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 90000),
            makerOrderJson(8, last: 90000),
            makerOrderJson(9, last: 90000),
          ]);
          final (asked, _) = await _show(
            tester,
            seen,
            rate: rateOf(() => atWallet),
          );
          await tester.pump();
          await tester.pump();
          // Before the chat step too, with its « Retry » when it has one.
          expect(find.textContaining('the coordinator pays'), findsOneWidget);
          final confirm = find.textContaining('Confirm 100 EUR sent');
          await _reveal(tester, confirm);
          await tester.tap(confirm);
          await tester.pumpAndSettle();
          final warning = find.descendant(
            of: find.byType(ConfirmFiatSentDialog),
            matching: find.textContaining('the coordinator pays'),
          );
          expect(warning, findsOneWidget);
          expect(
            tester.widget<Text>(warning).style?.color,
            testBullTheme.error,
          );
          // The alert's explanation as its third line, on the screen and in the dialog, there being no detail at 9 (security review of #250, R4).
          const explanation =
              'Bull Wallet redoes the calculation with its own price, premium included, and warns you beyond a 10% gap. Check the order before going on.';
          expect(find.text(explanation), findsNWidgets(2));
          final explained = find.descendant(
            of: find.byType(ConfirmFiatSentDialog),
            matching: find.text(explanation),
          );
          expect(explained, findsOneWidget);
          expect(
            tester.widget<Text>(explained).style?.color,
            testBullTheme.error,
          );
          // The comparison shown: no gap from the creation's rate in the dialog either.
          expect(
            find.descendant(
              of: find.byType(ConfirmFiatSentDialog),
              matching: find.textContaining('from the rate when you made it'),
            ),
            findsNothing,
          );
          await tester.tap(
            find.descendant(
              of: find.byType(ConfirmFiatSentDialog),
              matching: find.text('Confirm'),
            ),
          );
          await tester.pump();
          expect(asked.fiatSent, hasLength(1));
          await tester.pump(const Duration(seconds: 31));
        },
      );

      testWidgets(
        'an order made here whose coordinator contradicted the trade: what to do',
        (tester) async {
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6),
            // Another taker under the same deadline: a breach.
            makerOrderJson(7, taker: third),
          ]);
          expect(seen.status.trail.breached, isTrue);
          await _show(tester, seen);
          expect(
            find.text(
              'To follow this order safely, open it in the official RoboSats app with your Garage Key, and contact Temple of Sats if something looks wrong.',
            ),
            findsOneWidget,
          );
        },
      );
    },
  );

  group(
    'the payout panel of a maker buyer, built as the route builds it (#182, functional review)',
    () {
      /// The trade page of [_record] as `P2pRouter.tradePage` builds it over the real composition with the wallet's port, the watch, the payout's sends and the rule's price played by the test; returns the payouts sent.
      Future<List<CheckedPayout>> page(
        WidgetTester tester,
        TradeSeen seen, {
        Locale locale = const Locale('en'),
        P2pWalletBitcoinRate Function()? wallet,
        DateTime Function()? clock,
        List<Object>? reads,
      }) async {
        tester.view
          ..physicalSize = const Size(390, 2400) * 3
          ..devicePixelRatio = 3;
        addTearDown(tester.view.reset);
        FakeSecureStoragePlatform().install();
        final locator = GetIt.asNewInstance();
        addTearDown(locator.reset);
        final tor = StreamController<P2pTorState>.broadcast();
        addTearDown(tor.close);
        setUpP2pForTesting(
          locator,
          transport: FakeTransport(),
          torStates: () => tor.stream,
          clock: () => tradeNow,
          garageKeys: Secrets(scratchDirectory: () async => '.').garageKeys(),
          wallet: FakeP2pWalletPort(Ok(Sats.fromInt(50000)))
            ..rate = P2pWalletRateRead(91711.15),
        );
        final watch = StreamController<TradeWatchState>.broadcast();
        addTearDown(watch.close);
        final sent = <CheckedPayout>[];
        final maker = switch (madeTerms().side) {
          MadeSide(:final maker) => maker,
        };
        final invoice = _payoutInvoice(seen);
        final reader = Bolt11Reader(Bolt11TestDecoder([invoice]));
        locator
          ..unregister<TradeCubit>()
          ..registerFactoryParam<TradeCubit, TradeRecord, void>(
            (record, _) => TradeCubit(record, (
              record, {
              signals = const Stream.empty(),
              onScreen = true,
            }) {
              signals.listen((_) {});
              return watch.stream;
            }, (record, seen, {bondLoss}) => Completer<Never>().future),
          )
          ..unregister<PayoutCubit>()
          ..registerFactoryParam<PayoutCubit, TradeRecord, void>(
            (record, _) => PayoutCubit(
              record,
              PayoutAsk.of,
              (record, seen, destination) =>
                  switch (PayoutAsk.of(record, seen)) {
                    Err(:final failure) => Err(failure),
                    Ok(:final value) => value.check(
                      destination,
                      now: tradeNow,
                      reader: reader,
                    ),
                  },
              (record, shown, {onProgress}) async {
                sent.add(shown);
                return Ok(PayoutGiven(record, seen));
              },
              (_) => () {},
              now: () => tradeNow,
            ),
          )
          ..unregister<PayoutRateCubit>()
          ..registerFactoryParam<PayoutRateCubit, TradeRecord, void>(
            (record, _) => PayoutRateCubit(
              record,
              terms: (_) async => MakerPayoutTerms(maker),
              price: (_, _) async {
                final price = wallet?.call() ?? P2pWalletRateRead(91711.15);
                reads?.add(price);
                return price;
              },
              memory: PayoutRateMemory(),
              now: clock ?? () => tradeNow,
            ),
          );
        await tester.pumpWidget(
          RepaintBoundary(
            key: captureFrame,
            child: MaterialApp(
              theme: testTheme,
              locale: locale,
              localizationsDelegates: P2pLocalizations.localizationsDelegates,
              supportedLocales: P2pLocalizations.supportedLocales,
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(disableAnimations: true),
                child: child ?? const SizedBox.shrink(),
              ),
              home: Scaffold(
                body: P2pRouter.tradePage(locator, P2pTradeRouteArgs(_record)),
              ),
            ),
          ),
        );
        await tester.pump();
        watch.add(TradeScreenStatuses.watched(seen, of: _record));
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        return sent;
      }

      for (final status in [6, 8]) {
        testWidgets(
          'at $status: « Generate Invoice » of the wallet and « Submit »; with the red warning shown, « Submit » stays on and sends',
          (tester) async {
            final seen = await _at([
              makerOrderJson(0),
              makerOrderJson(1),
              makerOrderJson(6, last: 90000),
              if (status == 8) makerOrderJson(8, last: 90000),
            ]);
            final sent = await page(tester, seen);
            expect(find.textContaining('the coordinator pays'), findsOneWidget);
            expect(find.text('Generate Invoice'), findsOneWidget);
            final submit = find.widgetWithText(TradeButton, 'Submit');
            expect(submit, findsOneWidget);
            await tester.enterText(
              find.byKey(PayoutPanel.invoiceField),
              _payoutInvoice(seen).text,
            );
            await tester.pump();
            expect(tester.widget<TradeButton>(submit).onPressed, isNotNull);
            await tester.ensureVisible(submit);
            await tester.pump();
            await tester.tap(submit);
            await tester.pump();
            await tester.pump();
            expect(sent, hasLength(1));
            // The red warning still there: nothing was stopped by it.
            expect(find.textContaining('the coordinator pays'), findsOneWidget);
            await tester.pump(const Duration(seconds: 31));
          },
        );
      }

      for (final status in [6, 8]) {
        testWidgets(
          'at $status, the coordinator reads the order of 100 EUR as 1,000 EUR: no breakdown, the terms\' alert alone, and the reference\'s « Submit invoice for … Sats » so that the amount to ask stays given (#228, functional review C3)',
          (tester) async {
            final seen = (await _chain([
              makerOrderJson(0),
              makerOrderJson(1),
              makerOrderJson(6, last: 90000),
              if (status == 8) makerOrderJson(8, last: 90000),
              makerOrderJson(
                status,
                last: 90000,
                changes: {'amount': '1000.00000000'},
              ),
            ])).last;
            expect(seen.contractAmountMoved, isTrue);
            expect(seen.status.has<TradeTermsChanged>(), isTrue);
            // Not one of the amount warnings: only the other amount of the contract hides the breakdown here.
            expect(PayoutBreakdown.amountsDisagree(seen.status), isFalse);
            await page(tester, seen);
            expect(
              find.textContaining('The terms of the order are not those'),
              findsWidgets,
            );
            expect(find.byType(PayoutBreakdownView), findsNothing);
            expect(find.textContaining('Submit invoice for'), findsOneWidget);
            expect(find.textContaining('are worth'), findsNothing);
            expect(
              find.textContaining('Paid by the coordinator'),
              findsNothing,
            );
            await tester.pump(const Duration(seconds: 31));
          },
        );
      }

      testWidgets(
        '« Submit » with a price 3 minutes old: read again first, « Submit » busy; a line that changed stops the press and is shown, a second press sends',
        (tester) async {
          var clock = tradeNow;
          P2pWalletBitcoinRate rate = P2pWalletRateRead(91711.15);
          final reads = <Object>[];
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 90000),
          ]);
          final sent = await page(
            tester,
            seen,
            wallet: () => rate,
            clock: () => clock,
            reads: reads,
          );
          expect(reads, hasLength(1));
          expect(find.textContaining('the coordinator pays'), findsOneWidget);
          await tester.enterText(
            find.byKey(PayoutPanel.invoiceField),
            _payoutInvoice(seen).text,
          );
          await tester.pump();
          clock = clock.add(const Duration(minutes: 3));
          rate = const P2pWalletRateNotPriced();
          final submit = find.widgetWithText(TradeButton, 'Submit');
          await tester.ensureVisible(submit);
          await tester.pump();
          await tester.tap(submit);
          await tester.pump();
          await tester.pump();
          expect(reads, hasLength(2));
          expect(sent, isEmpty);
          // The line that changed, in the breakdown: the grey « not quoted » line in place of the red alert (#250).
          expect(find.text('not quoted'), findsOneWidget);
          expect(find.textContaining('the coordinator pays'), findsNothing);
          expect(find.textContaining('has no price for EUR'), findsNothing);
          await tester.ensureVisible(submit);
          await tester.pump();
          await tester.tap(submit);
          await tester.pump();
          await tester.pump();
          expect(reads, hasLength(2));
          expect(sent, hasLength(1));
          await tester.pump(const Duration(seconds: 31));
        },
      );

      testWidgets(
        '« Submit » with a price 3 minutes old that says the same: read again, and sent at once',
        (tester) async {
          var clock = tradeNow;
          final reads = <Object>[];
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 90000),
          ]);
          final sent = await page(
            tester,
            seen,
            clock: () => clock,
            reads: reads,
          );
          await tester.enterText(
            find.byKey(PayoutPanel.invoiceField),
            _payoutInvoice(seen).text,
          );
          await tester.pump();
          clock = clock.add(const Duration(minutes: 3));
          final submit = find.widgetWithText(TradeButton, 'Submit');
          await tester.ensureVisible(submit);
          await tester.pump();
          await tester.tap(submit);
          await tester.pump();
          await tester.pump();
          expect(reads, hasLength(2));
          expect(sent, hasLength(1));
          await tester.pump(const Duration(seconds: 31));
        },
      );

      testWidgets(
        'captures of the payout panel at 6 and 8, the invoice submitted under the red warning (with P2P_CAPTURE_DIR)',
        skip: captureDirectory == null,
        (tester) async {
          await loadCaptureFonts();
          for (final locale in const [Locale('fr'), Locale('en')]) {
            for (final status in [6, 8]) {
              final seen = await tester.runAsync(
                () => _at([
                  makerOrderJson(0),
                  makerOrderJson(1),
                  makerOrderJson(6, last: 90000),
                  if (status == 8) makerOrderJson(8, last: 90000),
                ]),
              );
              if (seen == null) throw StateError('no status');
              // A new page, not the last one's state kept by the same tree.
              await tester.pumpWidget(const SizedBox.shrink());
              final sent = await page(tester, seen, locale: locale);
              await tester.enterText(
                find.byKey(PayoutPanel.invoiceField),
                _payoutInvoice(seen).text,
              );
              await tester.pump();
              final submit = find.widgetWithText(
                TradeButton,
                locale.languageCode == 'fr' ? 'Soumettre' : 'Submit',
              );
              expect(submit, findsOneWidget, reason: '$locale $status');
              expect(
                tester.widget<TradeButton>(submit).onPressed,
                isNotNull,
                reason: '$locale $status',
              );
              await tester.ensureVisible(submit);
              await tester.pump();
              await tester.tap(submit);
              await tester.pump();
              await tester.pump();
              expect(sent, hasLength(1), reason: '$locale $status');
              await capture(
                tester,
                '${locale.languageCode}-createur-$status-panneau-paiement',
              );
              await tester.pump(const Duration(seconds: 31));
            }
          }
        },
      );
    },
  );

  group(
    'the line of the swap service, by how the bond and the collateral were paid (#207, functional review of #182, U2)',
    () {
      Future<TradeSeen> makerAt(int status) => _at([
        makerOrderJson(0),
        makerOrderJson(1),
        if (status == 13) ...[
          makerOrderJson(6),
          makerOrderJson(8),
          makerOrderJson(9),
          makerOrderJson(10),
          makerOrderJson(13),
        ],
      ]);

      testWidgets(
        'a maker\'s 1: named when the bond was paid with this wallet, said as a condition when the records cannot tell, nothing when it was paid with another wallet or without the wallet\'s port',
        (tester) async {
          final seen = await makerAt(1);
          await _show(tester, seen, paid: _bondPaidHere);
          expect(find.text(_bondBack), findsOneWidget);
          await _show(tester, seen, paid: WalletBondState.none);
          expect(find.textContaining('swap service'), findsNothing);
          await _show(
            tester,
            seen,
            paid: const WalletBondState(
              sending: false,
              sent: true,
              bondPaid: WalletPaidHere.cannotTell,
            ),
          );
          expect(find.text(_bondMaybeBack), findsOneWidget);
          await _show(tester, seen);
          expect(find.textContaining('swap service'), findsNothing);
          // The reference's own line stays in every case.
          expect(
            find.text(
              'If the order expires untaken, your bond will return to you (no action needed).',
            ),
            findsOneWidget,
          );
        },
      );

      testWidgets(
        'a taker buyer\'s 7 and 13: named under « you will get your bond back automatically » and « Your taker bond is unlocked » when paid with this wallet, nothing otherwise',
        (tester) async {
          final statuses = await TradeScreenStatuses.make();
          final seven = await statuses.waitingForEscrow();
          final thirteen = await statuses.sendingSats();
          for (final seen in [seven, thirteen]) {
            await _show(
              tester,
              seen,
              record: TradeScreenStatuses.record,
              paid: _bondPaidHere,
            );
            expect(find.text(_bondBack), findsOneWidget);
            await _show(
              tester,
              seen,
              record: TradeScreenStatuses.record,
              paid: const WalletBondState(
                sending: false,
                sent: false,
                escrowPaid: WalletPaidHere.yes,
              ),
            );
            // A buyer pays no escrow: its line is never about one.
            expect(find.textContaining('swap service'), findsNothing);
          }
        },
      );

      testWidgets(
        'a taker seller\'s 8, under « you will get back the trade collateral and your bond »: the bond, the collateral or both by how each was paid, a condition when the records cannot tell, nothing when neither was paid with this wallet',
        (tester) async {
          final statuses = await TradeScreenStatuses.make(
            role: TradeRole.seller,
          );
          final eight = await statuses.waitingForPayout();
          final seller = TradeScreenStatuses.recordFor(TradeRole.seller);
          for (final (bond, escrow, line) in [
            (WalletPaidHere.yes, WalletPaidHere.yes, _bothBack),
            (WalletPaidHere.yes, WalletPaidHere.no, _bondBack),
            (WalletPaidHere.no, WalletPaidHere.yes, _escrowBack),
            (WalletPaidHere.no, WalletPaidHere.cannotTell, _eitherMaybeBack),
            (WalletPaidHere.yes, WalletPaidHere.cannotTell, _eitherMaybeBack),
            (WalletPaidHere.cannotTell, WalletPaidHere.yes, _eitherMaybeBack),
            (WalletPaidHere.cannotTell, WalletPaidHere.no, _bondMaybeBack),
            (WalletPaidHere.no, WalletPaidHere.no, null),
          ]) {
            await _show(
              tester,
              eight,
              record: seller,
              paid: WalletBondState(
                sending: false,
                sent: false,
                bondPaid: bond,
                escrowPaid: escrow,
              ),
            );
            expect(
              find.textContaining('If the buyer does not cooperate'),
              findsOneWidget,
              reason: '$bond $escrow',
            );
            if (line == null) {
              expect(
                find.textContaining('swap service'),
                findsNothing,
                reason: '$bond $escrow',
              );
            } else {
              expect(find.text(line), findsOneWidget, reason: '$bond $escrow');
              expect(
                find.textContaining('swap service'),
                findsOneWidget,
                reason: '$bond $escrow',
              );
            }
          }
        },
      );

      testWidgets('the French texts of the line', (tester) async {
        final statuses = await TradeScreenStatuses.make(role: TradeRole.seller);
        final eight = await statuses.waitingForPayout();
        final seller = TradeScreenStatuses.recordFor(TradeRole.seller);
        for (final (bond, escrow, line) in [
          (
            WalletPaidHere.yes,
            WalletPaidHere.yes,
            'Votre caution et votre garantie ont été payées avec ce portefeuille : une fois rendues, elles reviennent par le service de swap, moins ses frais, après un délai.',
          ),
          (
            WalletPaidHere.yes,
            WalletPaidHere.no,
            'Votre caution a été payée avec ce portefeuille : une fois rendue, elle revient par le service de swap, moins ses frais, après un délai.',
          ),
          (
            WalletPaidHere.no,
            WalletPaidHere.yes,
            'Votre garantie a été payée avec ce portefeuille : une fois rendue, elle revient par le service de swap, moins ses frais, après un délai.',
          ),
          (
            WalletPaidHere.no,
            WalletPaidHere.cannotTell,
            'Une caution ou une garantie payée avec ce portefeuille revient par le service de swap, moins ses frais, après un délai.',
          ),
          (
            WalletPaidHere.cannotTell,
            WalletPaidHere.no,
            'Une caution payée avec ce portefeuille revient par le service de swap, moins ses frais, après un délai.',
          ),
        ]) {
          await _show(
            tester,
            eight,
            record: seller,
            locale: const Locale('fr'),
            paid: WalletBondState(
              sending: false,
              sent: false,
              bondPaid: bond,
              escrowPaid: escrow,
            ),
          );
          expect(find.text(line), findsOneWidget, reason: '$bond $escrow');
        }
      });

      testWidgets(
        'captures of the line (with P2P_CAPTURE_DIR)',
        skip: captureDirectory == null,
        (tester) async {
          await loadCaptureFonts();
          final statuses = await tester.runAsync(
            () => TradeScreenStatuses.make(role: TradeRole.seller),
          );
          if (statuses == null) throw StateError('no statuses');
          final eight = await tester.runAsync(statuses.waitingForPayout);
          final public = await tester.runAsync(() => makerAt(1));
          if (eight == null || public == null) throw StateError('no status');
          for (final locale in const [Locale('fr'), Locale('en')]) {
            final code = locale.languageCode;
            await _show(tester, public, locale: locale, paid: _bondPaidHere);
            await capture(tester, '$code-swap-createur-1-paye-ici');
            await _show(
              tester,
              public,
              locale: locale,
              paid: WalletBondState.none,
            );
            await capture(tester, '$code-swap-createur-1-paye-ailleurs');
            await _show(
              tester,
              eight,
              locale: locale,
              record: TradeScreenStatuses.recordFor(TradeRole.seller),
              paid: const WalletBondState(
                sending: false,
                sent: true,
                escrowSent: true,
                bondPaid: WalletPaidHere.yes,
                escrowPaid: WalletPaidHere.yes,
              ),
            );
            await capture(tester, '$code-swap-vendeur-8-les-deux');
            await _show(
              tester,
              eight,
              locale: locale,
              record: TradeScreenStatuses.recordFor(TradeRole.seller),
              paid: const WalletBondState(
                sending: false,
                sent: false,
                escrowPaid: WalletPaidHere.cannotTell,
              ),
            );
            await capture(tester, '$code-swap-vendeur-8-illisible');
          }
        },
      );
    },
  );

  group('the payout rule at 9, after the reviews of #182 (#207)', () {
    final atWallet = P2pWalletRateRead(91711.15);

    testWidgets(
      'the one sat of a half\'s rounding (functional review T03): 30,000 sats and a maker fee of 0.0015 × 0.1 give 29,996 asked at 6 and 8 and 29,995 at 9, no red line of two figures; two sats apart, the red line',
      (tester) async {
        // The double the reference's floats give for 0.0015 × 0.1, 0.00015000000000000001: `MakerTerms.payoutAt` computes 29,995 exactly where the coordinator's floats gave 29,996 (functional review of #182, third pass).
        final terms = madeTerms(fee: 0.0015 * 0.1);
        final maker = switch (terms.side) {
          MadeSide(:final maker) => maker,
        };
        expect(maker.payoutAt(Sats.fromInt(30000)), Sats.fromInt(29995));
        for (final (invoice, moved) in [(29996, false), (29997, true)]) {
          Map<String, Object?> asked(int status) => makerOrderJson(
            status,
            last: 30000,
            changes: {'trade_satoshis': invoice, 'invoice_amount': invoice},
          );
          final chain = await _chain([
            makerOrderJson(0),
            makerOrderJson(1),
            asked(6),
            asked(8),
            makerOrderJson(9, last: 30000),
          ], terms: terms);
          for (final seen in chain.skip(2)) {
            expect(
              CheckPayoutRateUsecase.amountsDisagree(seen.status),
              isFalse,
              reason: '$invoice',
            );
          }
          final (_, watch) = await _show(
            tester,
            chain[2],
            rate: _rateCubit(() => atWallet, terms: terms),
          );
          await tester.pump();
          watch
            ..add(TradeScreenStatuses.watched(chain[3], of: _record))
            ..add(TradeScreenStatuses.watched(chain[4], of: _record));
          await tester.pump();
          await tester.pump();
          expect(
            find.textContaining('Confirm 100 EUR sent'),
            findsOneWidget,
            reason: '$invoice',
          );
          expect(
            find.textContaining('but asked for an invoice of'),
            moved ? findsOneWidget : findsNothing,
            reason: '$invoice',
          );
          // The smaller of the two compared, in both cases.
          expect(
            find.textContaining('You receive 29,995 sats'),
            findsOneWidget,
            reason: '$invoice',
          );
        }
      },
    );

    testWidgets(
      'the third security pass\'s attack E5: a contract seen late with amounts that do not add up at 9, nothing kept: the alert that its invoice was never seen beside the amounts\' warning, on the screen and in « Confirm … sent » (R13)',
      (tester) async {
        final chain = await _chain([
          makerOrderJson(0),
          makerOrderJson(1),
          makerOrderJson(6, last: 50000),
          makerOrderJson(7, last: 50000),
          makerOrderJson(
            9,
            taker: third,
            last: 106900,
            changes: {'trade_satoshis': 200000},
          ),
        ]);
        expect(chain[4].status.has<ContractSeenLate>(), isTrue);
        expect(CheckPayoutRateUsecase.amountsDisagree(chain[4].status), isTrue);
        final (_, watch) = await _show(
          tester,
          chain[2],
          rate: _rateCubit(() => atWallet),
        );
        await tester.pump();
        watch
          ..add(TradeScreenStatuses.watched(chain[3], of: _record))
          ..add(TradeScreenStatuses.watched(chain[4], of: _record));
        await tester.pump();
        await tester.pump();
        final alert = find.text(
          'Bull Market has not seen this contract\'s payout invoice: do not send the money before checking in the official app.',
        );
        expect(alert, findsOneWidget);
        expect(tester.widget<Text>(alert).style?.color, testBullTheme.error);
        expect(find.textContaining('do not add up'), findsOneWidget);
        expect(
          find.textContaining('At the Bull wallet\'s price'),
          findsNothing,
        );
        final confirm = find.textContaining('Confirm 100 EUR sent');
        await _reveal(tester, confirm);
        await tester.tap(confirm);
        await tester.pumpAndSettle();
        for (final words in ['do not add up', 'has not seen this contract']) {
          expect(
            find.descendant(
              of: find.byType(ConfirmFiatSentDialog),
              matching: find.textContaining(words),
            ),
            findsOneWidget,
            reason: words,
          );
        }
        await capture(tester, 'en-createur-9-vu-tard-montants');
      },
    );

    testWidgets(
      'a range order\'s contract seen late at 9, then a read refused as a whole (the status kept from no order, so no contract\'s amount), nothing kept: the alert beside « rate not checked » (R13, review of #208, R2)',
      (tester) async {
        final terms = madeTerms(range: true);
        final chain = await _chain([
          makerOrderJson(0, range: true),
          makerOrderJson(1, range: true),
          makerOrderJson(6, range: true, last: 50000),
          makerOrderJson(7, range: true, last: 50000),
          makerOrderJson(9, range: true, taker: third, last: 106900),
        ], terms: terms);
        expect(chain[4].status.has<ContractSeenLate>(), isTrue);
        // As `TradeReader` keeps a status after a read the state machine refuses as a whole: from no order (`TradeScreenStatuses.refusedRead`).
        final kept = TradeSeen(chain[4].status, order: null, stored: true);
        final maker = switch (terms.side) {
          MadeSide(:final maker) => maker,
        };
        expect(maker.contractAmount(kept.order?.takenAmount), isNull);
        expect(
          CheckPayoutRateUsecase.subjectAt(_record, maker, kept),
          const PayoutRateNoSats(notSeen: true),
        );
        final (_, watch) = await _show(
          tester,
          chain[2],
          rate: _rateCubit(() => atWallet, terms: terms),
        );
        await tester.pump();
        watch
          ..add(TradeScreenStatuses.watched(chain[3], of: _record))
          ..add(TradeScreenStatuses.watched(kept, of: _record));
        await tester.pump();
        await tester.pump();
        expect(
          find.textContaining('has not seen this contract\'s payout invoice'),
          findsOneWidget,
        );
        expect(find.textContaining('Rate not checked'), findsOneWidget);
      },
    );

    testWidgets(
      'a contract seen late whose read gives no sats at 9, nothing kept: the alert beside « rate not checked » (R13)',
      (tester) async {
        final chain = await _chain([
          makerOrderJson(0),
          makerOrderJson(1),
          makerOrderJson(6, last: 50000),
          makerOrderJson(7, last: 50000),
          makerOrderJson(9, taker: third, changes: {'satoshis_now': null}),
        ]);
        expect(chain[4].status.has<ContractSeenLate>(), isTrue);
        expect(chain[4].order?.satoshisNow, isNull);
        final (_, watch) = await _show(
          tester,
          chain[2],
          rate: _rateCubit(() => atWallet),
        );
        await tester.pump();
        watch
          ..add(TradeScreenStatuses.watched(chain[3], of: _record))
          ..add(TradeScreenStatuses.watched(chain[4], of: _record));
        await tester.pump();
        await tester.pump();
        expect(
          find.textContaining('has not seen this contract\'s payout invoice'),
          findsOneWidget,
        );
        expect(find.textContaining('Rate not checked'), findsOneWidget);
      },
    );
  });

  group(
    '« Confirm … sent » after a price read again at the press: the dialog\'s lines are those of the read, never « Reading… » (security review of #208, C1)',
    () {
      final atWallet = P2pWalletRateRead(91711.15);

      /// The rule's cubit whose first read answers at once, every later read held by the test until it completes it.
      (PayoutRateCubit, List<Completer<P2pWalletBitcoinRate>>) heldCubit(
        DateTime Function() clock,
      ) {
        final answers = <Completer<P2pWalletBitcoinRate>>[];
        var first = true;
        final maker = switch (madeTerms().side) {
          MadeSide(:final maker) => maker,
        };
        final cubit = PayoutRateCubit(
          _record,
          terms: (_) async => MakerPayoutTerms(maker),
          price: (_, _) {
            if (first) {
              first = false;
              return Future.value(atWallet);
            }
            final answer = Completer<P2pWalletBitcoinRate>();
            answers.add(answer);
            return answer.future;
          },
          memory: PayoutRateMemory(),
          now: clock,
        );
        addTearDown(cubit.close);
        return (cubit, answers);
      }

      Finder inDialog(String words) => find.descendant(
        of: find.byType(ConfirmFiatSentDialog),
        matching: find.textContaining(words),
      );

      /// Presses « Confirm 100 EUR sent » with a price 3 minutes old: the read is held over a frame (« Reading… » drawn), then answered with [answer].
      Future<void> pressAfterHeldRead(
        WidgetTester tester,
        List<Completer<P2pWalletBitcoinRate>> answers,
        P2pWalletBitcoinRate answer,
      ) async {
        final confirm = find.textContaining('Confirm 100 EUR sent');
        await _reveal(tester, confirm);
        await tester.tap(confirm);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.textContaining('Reading the Bull wallet'), findsOneWidget);
        expect(find.byType(ConfirmFiatSentDialog), findsNothing);
        expect(answers, hasLength(1));
        answers.single.complete(answer);
        await tester.pumpAndSettle();
        expect(find.byType(ConfirmFiatSentDialog), findsOneWidget);
        expect(inDialog('Reading the Bull wallet'), findsNothing);
      }

      testWidgets(
        'the red warning of the 10 % at 9 (nothing kept): in the dialog after the read (the review\'s SECU1)',
        (tester) async {
          var clock = tradeNow;
          final (cubit, answers) = heldCubit(() => clock);
          final seen = await _at([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 90000),
            makerOrderJson(8, last: 90000),
            makerOrderJson(9, last: 90000),
          ]);
          await _show(tester, seen, rate: cubit);
          await tester.pump();
          expect(find.textContaining('the coordinator pays'), findsOneWidget);
          clock = clock.add(const Duration(minutes: 3));
          await pressAfterHeldRead(tester, answers, atWallet);
          expect(inDialog('the coordinator pays'), findsOneWidget);
          expect(inDialog('At the Bull wallet\'s price'), findsOneWidget);
        },
      );

      testWidgets(
        'a contract seen late compared at 9: « has not seen this contract\'s payout invoice » in the dialog after the read (the review\'s SECU2)',
        (tester) async {
          var clock = tradeNow;
          final (cubit, answers) = heldCubit(() => clock);
          final chain = await _chain([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 50000),
            makerOrderJson(7, last: 50000),
            makerOrderJson(9, taker: third, last: 106900),
          ]);
          expect(chain[4].status.has<ContractSeenLate>(), isTrue);
          final (_, watch) = await _show(tester, chain[2], rate: cubit);
          await tester.pump();
          watch
            ..add(TradeScreenStatuses.watched(chain[3], of: _record))
            ..add(TradeScreenStatuses.watched(chain[4], of: _record));
          await tester.pump();
          await tester.pump();
          expect(
            find.textContaining('has not seen this contract'),
            findsOneWidget,
          );
          clock = clock.add(const Duration(minutes: 3));
          await pressAfterHeldRead(tester, answers, atWallet);
          expect(inDialog('has not seen this contract'), findsOneWidget);
          expect(inDialog('At the Bull wallet\'s price'), findsOneWidget);
        },
      );

      testWidgets(
        'within the margin, no alert: the comparison in the dialog after the read; and the dialog kept current when the coordinator\'s figure moves while it is open',
        (tester) async {
          var clock = tradeNow;
          final (cubit, answers) = heldCubit(() => clock);
          final chain = await _chain([
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 106900),
            makerOrderJson(8, last: 106900),
            makerOrderJson(9, last: 106900),
            makerOrderJson(9, last: 50000),
          ]);
          final (_, watch) = await _show(tester, chain[2], rate: cubit);
          await tester.pump();
          // The payout given from this wallet: no trace of #204 beside the comparison (security review of #249, C2).
          watch
            ..add(TradeScreenStatuses.watched(chain[3], of: _record))
            ..add(
              TradeScreenStatuses.watched(
                chain[4].withPayout(_givenHere),
                of: _record,
              ),
            );
          await tester.pump();
          await tester.pump();
          expect(find.textContaining('the coordinator pays'), findsNothing);
          clock = clock.add(const Duration(minutes: 3));
          await pressAfterHeldRead(tester, answers, atWallet);
          expect(inDialog('You receive 106,873 sats'), findsOneWidget);
          expect(inDialog('the coordinator pays'), findsNothing);
          expect(inDialog('but asked for an invoice of'), findsNothing);
          // The figure moves while the dialog is open: its lines follow.
          watch.add(
            TradeScreenStatuses.watched(
              chain[5].withPayout(_givenHere),
              of: _record,
            ),
          );
          await tester.pump();
          await tester.pump();
          expect(
            inDialog('but asked for an invoice of 106,873'),
            findsOneWidget,
          );
          expect(inDialog('the coordinator pays'), findsOneWidget);
        },
      );
    },
  );

  group(
    '« Confirm … sent » open while a read changes the sats: the dialog\'s gap line is the screen\'s, never one left from the press (#209, security review of #208, R4)',
    () {
      Finder inDialog(String words) => find.descendant(
        of: find.byType(ConfirmFiatSentDialog),
        matching: find.textContaining(words),
      );

      /// The chain to 9 with the contract fixed for [_lowSats], then a read at 9 whose sats are [later] (none when `null`).
      Future<List<TradeSeen>> chainTo9({required int? later}) => _chain([
        makerOrderJson(0),
        makerOrderJson(1),
        makerOrderJson(6, last: _lowSats),
        makerOrderJson(8, last: _lowSats),
        makerOrderJson(9, last: _lowSats),
        makerOrderJson(
          9,
          last: later ?? _lowSats,
          changes: {if (later == null) 'satoshis_now': null},
        ),
      ]);

      Future<void> openDialog(WidgetTester tester) async {
        final confirm = find.textContaining('Confirm 100 EUR sent');
        await _reveal(tester, confirm);
        await tester.tap(confirm);
        await tester.pumpAndSettle();
        expect(find.byType(ConfirmFiatSentDialog), findsOneWidget);
      }

      testWidgets(
        'without the rule (no wallet\'s port): the sats gone, the gap line goes from the dialog as from the screen',
        (tester) async {
          final chain = await chainTo9(later: null);
          expect(chain[5].status, isA<Chatting>());
          expect(chain[5].order?.satoshisNow, isNull);
          final (_, watch) = await _show(tester, chain[4]);
          await openDialog(tester);
          expect(inDialog('+5.85% from the rate'), findsOneWidget);
          watch.add(TradeScreenStatuses.watched(chain[5], of: _record));
          await tester.pump();
          await tester.pump();
          expect(find.byType(ConfirmFiatSentDialog), findsOneWidget);
          expect(
            find.textContaining('from the rate when you made it'),
            findsNothing,
          );
        },
      );

      testWidgets(
        'the Bull wallet\'s price not read: « rate not checked » alone, no gap (#234); the sats gone, « gives no sats » and no gap line, in the dialog as on the screen',
        (tester) async {
          final chain = await chainTo9(later: null);
          final (_, watch) = await _show(
            tester,
            chain[4],
            rate: _rateCubit(() => const P2pWalletRateUnavailable()),
          );
          await tester.pump();
          await openDialog(tester);
          expect(
            inDialog('could not be read: rate not checked'),
            findsOneWidget,
          );
          expect(inDialog('from the rate when you made it'), findsNothing);
          watch.add(TradeScreenStatuses.watched(chain[5], of: _record));
          await tester.pump();
          await tester.pump();
          expect(find.byType(ConfirmFiatSentDialog), findsOneWidget);
          expect(inDialog('gives no sats for this step'), findsOneWidget);
          expect(
            find.textContaining('from the rate when you made it'),
            findsNothing,
          );
        },
      );

      testWidgets(
        'the rule on this page that has not answered (its terms not read) at 9, « Confirm … sent » open: no gap from the creation\'s rate in the dialog (#234)',
        (tester) async {
          final chain = await chainTo9(later: 120000);
          final cubit = PayoutRateCubit(
            _record,
            terms: (_) async => null,
            price: (_, _) async => P2pWalletRateRead(91711.15),
            memory: PayoutRateMemory(),
            now: () => tradeNow,
          );
          addTearDown(cubit.close);
          final (_, watch) = await _show(tester, chain[4], rate: cubit);
          await tester.pump();
          await openDialog(tester);
          expect(cubit.state, isA<PayoutRateNone>());
          expect(inDialog('from the rate when you made it'), findsNothing);
          watch.add(TradeScreenStatuses.watched(chain[5], of: _record));
          await tester.pump();
          await tester.pump();
          expect(find.byType(ConfirmFiatSentDialog), findsOneWidget);
          expect(
            find.textContaining('from the rate when you made it'),
            findsNothing,
            reason: 'neither in the dialog nor on the screen behind it',
          );
        },
      );

      testWidgets(
        'without the rule (no wallet\'s port): the coordinator\'s figure moves while the dialog is open, the dialog\'s gap is the new one, the screen\'s (#209)',
        (tester) async {
          final chain = await chainTo9(later: 120000);
          final (_, watch) = await _show(tester, chain[4]);
          await tester.pump();
          await openDialog(tester);
          expect(inDialog('fixed 101,000 sats'), findsOneWidget);
          watch.add(TradeScreenStatuses.watched(chain[5], of: _record));
          await tester.pump();
          await tester.pump();
          expect(find.byType(ConfirmFiatSentDialog), findsOneWidget);
          expect(find.textContaining('fixed 101,000 sats'), findsNothing);
          expect(inDialog('fixed 120,000 sats'), findsOneWidget);
          expect(
            find.textContaining('fixed 120,000 sats'),
            findsNWidgets(2),
            reason: 'the screen behind the dialog says the same',
          );
        },
      );

      testWidgets(
        'a currency the Bull wallet does not price: the coordinator\'s figure moves while the dialog is open, the dialog says the alert alone, before and after, never a gap (#234)',
        (tester) async {
          final chain = await chainTo9(later: 120000);
          final (_, watch) = await _show(
            tester,
            chain[4],
            rate: _rateCubit(() => const P2pWalletRateNotPriced()),
          );
          await tester.pump();
          await openDialog(tester);
          expect(inDialog('has no price for EUR'), findsOneWidget);
          expect(inDialog('from the rate when you made it'), findsNothing);
          watch.add(TradeScreenStatuses.watched(chain[5], of: _record));
          await tester.pump();
          await tester.pump();
          expect(find.byType(ConfirmFiatSentDialog), findsOneWidget);
          expect(inDialog('has no price for EUR'), findsOneWidget);
          expect(
            find.textContaining('from the rate when you made it'),
            findsNothing,
            reason: 'neither in the dialog nor on the screen behind it',
          );
        },
      );
    },
  );

  group('captures (with P2P_CAPTURE_DIR)', () {
    setUpAll(loadCaptureFonts);
    for (final locale in const [Locale('fr'), Locale('en')]) {
      testWidgets(
        'the maker\'s panels in ${locale.languageCode}',
        skip: captureDirectory == null,
        (tester) async {
          final code = locale.languageCode;
          final book = await tester.runAsync(
            () => parseOrders([
              bookOrder(id: tradeOrderId, type: 0),
              bookOrder(id: 1, type: 0, premium: 1),
              bookOrder(id: 2, type: 0, premium: 3),
              bookOrder(id: 4, type: 1),
            ]),
          );
          Future<void> shoot(
            String name,
            List<Object> answers, {
            List<PublicOrder>? withBook,
            P2pWalletBitcoinRate? wallet,
            WalletBondState? paid,
          }) async {
            final seen = await tester.runAsync(() => _at(answers));
            if (seen == null) throw StateError(name);
            final rate = wallet == null ? null : _rateCubit(() => wallet);
            await _show(
              tester,
              seen,
              locale: locale,
              book: withBook,
              rate: rate,
              paid: paid,
            );
            await tester.pump();
            await tester.pump();
            await capture(tester, '$code-createur-$name');
          }

          await shoot(
            'public',
            [makerOrderJson(0), makerOrderJson(1)],
            withBook: book,
            paid: _bondPaidHere,
          );
          await shoot('public-sans-carnet', [
            makerOrderJson(0),
            makerOrderJson(1),
          ]);
          await shoot('pause', [
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(2),
          ]);
          await shoot('expire-0', [
            makerOrderJson(0),
            makerOrderJson(
              5,
              changes: {
                'expiry_reason': 1,
                'expiry_message': 'Maker bond not locked',
              },
            ),
          ]);
          await shoot('expire-1', [
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(5),
          ]);
          await shoot('annule', [
            makerOrderJson(0),
            makerOrderJson(1),
            const TradeOrderCancelled(),
          ]);
          await shoot('6-ecart', [
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: _lowSats),
          ]);
          await tester.tap(
            find.text(lookupP2pLocalizations(locale).p2pNavOrder).last,
          );
          await tester.pump();
          await capture(tester, '$code-createur-6-onglet-ordre');
          await shoot('6-ecart-favorable', [
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 110000),
          ]);
          await shoot('7', [
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6),
            makerOrderJson(7),
          ]);
          await shoot('retour-carnet', [
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6),
            makerOrderJson(1),
          ]);
          await shoot('nouveau-contrat', [
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6),
            makerOrderJson(1),
            makerOrderJson(
              6,
              taker: third,
              deadline: deadline1,
              last: _lowSats,
            ),
          ]);
          await shoot('contrat-vu-tard', [
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6),
            makerOrderJson(1),
            makerOrderJson(9, taker: third),
          ]);
          await shoot('9', [
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: _lowSats),
            makerOrderJson(8, last: _lowSats),
            makerOrderJson(9, last: _lowSats),
          ]);
          final confirm = find.text(
            lookupP2pLocalizations(locale).p2pEndConfirmSent('100', 'EUR'),
          );
          if (confirm.evaluate().isNotEmpty) {
            await tester.ensureVisible(confirm.last);
            await tester.pump();
            await tester.tap(confirm.last);
            await tester.pumpAndSettle();
            final dialog = find.byType(ConfirmFiatSentDialog);
            if (dialog.evaluate().isNotEmpty) {
              await capture(tester, '$code-createur-9-dialogue-ecart');
              Navigator.of(tester.element(dialog)).pop(false);
              await tester.pumpAndSettle();
            }
          }
          // The owner's payment rule on the buyer's side (#182): red, within, not priced, not read; and in « Confirm … sent ».
          final low = [
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6, last: 90000),
          ];
          await shoot(
            '6-regle-rouge',
            low,
            wallet: P2pWalletRateRead(91711.15),
          );
          await shoot('6-regle-info', [
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6),
          ], wallet: P2pWalletRateRead(91711.15));
          await shoot(
            '6-regle-non-cote',
            low,
            wallet: const P2pWalletRateNotPriced(),
          );
          await shoot(
            '6-regle-illisible',
            low,
            wallet: const P2pWalletRateUnavailable(),
          );
          await shoot('9-regle', [
            ...low,
            makerOrderJson(8, last: 90000),
            makerOrderJson(9, last: 90000),
          ], wallet: P2pWalletRateRead(91711.15));
          final confirmRule = find.text(
            lookupP2pLocalizations(locale).p2pEndConfirmSent('100', 'EUR'),
          );
          if (confirmRule.evaluate().isNotEmpty) {
            await tester.ensureVisible(confirmRule.last);
            await tester.pump();
            await tester.tap(confirmRule.last);
            await tester.pumpAndSettle();
            final dialog = find.byType(ConfirmFiatSentDialog);
            if (dialog.evaluate().isNotEmpty) {
              await capture(tester, '$code-createur-9-dialogue-regle');
              Navigator.of(tester.element(dialog)).pop(false);
              await tester.pumpAndSettle();
            }
          }
          await shoot('rupture', [
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6),
            makerOrderJson(7, taker: third),
          ]);
          final before = [
            makerOrderJson(0),
            makerOrderJson(1),
            makerOrderJson(6),
            makerOrderJson(8),
            makerOrderJson(9),
            makerOrderJson(11),
            makerOrderJson(16),
          ];
          await shoot('17', [...before, makerOrderJson(17)]);
          await shoot('18', [...before, makerOrderJson(18)]);
        },
      );
    }
  });
}

/// A Lightning invoice of exactly what the coordinator asks at [seen] with the default routing budget, made by the test from fixed bytes.
Bolt11TestInvoice _payoutInvoice(TradeSeen seen) {
  final ask = switch (PayoutAsk.of(_record, seen)) {
    Ok(:final value) => value,
    Err(:final failure) => throw StateError('$failure'),
  };
  final sats =
      ask.invoiceSatsFor(RoutingBudgetPpm.referenceDefault) ??
      (throw StateError('no amount'));
  return Bolt11TestInvoice(
    network: Bolt11Network.mainnet,
    sats: sats.value.toInt(),
    seed: 71,
    createdAt: tradeNow,
    expiry: const Duration(days: 2),
  );
}
