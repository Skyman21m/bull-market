import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/repositories/garage_key_repository.dart';
import 'package:p2p/src/domain/repositories/robot_binding_repository.dart';
import 'package:p2p/src/domain/trade/make_price_check.dart';
import 'package:p2p/src/domain/trade/trade_make.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/domain/usecases/trade/make_order_usecase.dart';
import 'package:p2p/src/p2p_router.dart';
import 'package:p2p/src/presentation/p2p_formats.dart';
import 'package:p2p/src/presentation/payout_rate_cubit.dart';
import 'package:p2p/src/ui/trade/payout_breakdown_view.dart';
import 'package:p2p/src/ui/trade/payout_panel.dart';
import 'package:p2p/src/ui/trade/trade_screen.dart';
import 'package:p2p/src/ui/widgets/amount_row.dart';
import 'package:p2p/src/ui/widgets/moved_tap_guard.dart';
import 'package:p2p/src/ui/widgets/offer_row.dart';
import 'package:p2p/src/ui/widgets/trade_button.dart';
import 'package:p2p/testing.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/captures.dart';
import 'support/fakes.dart' show FakeTransport;
import 'support/harness.dart';
import 'support/take_steps.dart';
import 'support/make_harness.dart';
import 'support/trade_harness.dart' show HarnessKeys, TradeHarness, tradeKey;

/// At 15 (the payout failed, a new invoice asked), the new invoice against the one asked at 6 or 8 for the same contract (#281; design note `docs/design/phase-3-making-an-order.md` § 3.3 bis, point 4), on the app's real composition (`P2pFeature().route` over `setUpP2pForTesting`) by the user's gestures, in English and in French: the real router, records, use cases, state machine and trade screen; the coordinator played by `ScriptedMakerCoordinator` for an order made here and `ScriptedCoordinator` for an order taken here (never a real one); the wallet `FakeP2pWalletPort` (no price service, no swap service, no money).
///
/// The order made here: 100 EUR (or GBP, which the Bull wallet does not price) bought at a premium of 0, made and taken at the coordinator's 50,000 per bitcoin: 200,000 sats, the maker fee 0.025 %, so the coordinator pays 199,950 at 6 (`round(200,000 − 50)`); the Bull wallet's price 50,000, so a gap of −0.03 % at 6.
const _net = RobosatsNetwork.testnet;

/// The scripted maker coordinator for every robot's request and the anonymous information and limits; the book, anonymous and unknown to it, to an empty fake.
final class _MakerCoordinators implements CoordinatorTransport {
  final ScriptedMakerCoordinator maker;
  final FakeTransport rest = FakeTransport(network: _net);

  _MakerCoordinators(this.maker);

  @override
  Future<Result<CoordinatorResponse, CoordinatorTransportFailure>> send(
    CoordinatorRequest request,
  ) async {
    final path = request.url.path;
    if (request.robot != null ||
        path == '/api/info/' ||
        path == '/api/limits/' ||
        path == '/api/make/') {
      return maker.send(request);
    }
    return rest.send(request);
  }
}

final class _App {
  final WidgetTester tester;
  final GoRouter router;
  final GetIt locator;
  final ScriptedMakerCoordinator coordinator;
  final FakeP2pWalletPort wallet;
  final Locale locale;
  final void Function(Duration) advance;
  late TradeRecord record;

  _App(
    this.tester,
    this.router,
    this.locator,
    this.coordinator,
    this.wallet,
    this.locale,
    this.advance,
  );

  P2pLocalizations get l10n => lookupP2pLocalizations(locale);

  P2pFormats get formats =>
      P2pFormats.of(tester.element(find.byType(TradeScreen)));

  Future<void> settle([int rounds = 8]) async {
    for (var i = 0; i < rounds; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<T> wait<T>(Future<T> Function() run) async {
    late T value;
    Object? error;
    var done = false;
    unawaited(
      run().then(
        (v) {
          value = v;
          done = true;
        },
        onError: (Object e) {
          error = e;
          done = true;
        },
      ),
    );
    for (var i = 0; i < 400 && !done; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    if (error case final error?) throw error;
    if (!done) throw StateError('never done');
    return value;
  }

  /// Waits, the clock running, until [finder] shows.
  Future<void> waitFor(Finder finder) async {
    for (var i = 0; i < 240; i++) {
      if (finder.evaluate().isNotEmpty) return;
      advance(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));
    }
    fail('never shown: $finder');
  }

  Future<void> tap(Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pump();
    // A guarded button just shown (« Pay ») ignores taps for a moment (security review of #291, B1): the tap comes later, as a user's.
    if (find
        .ancestor(of: finder, matching: find.byType(MovedTapGuard))
        .evaluate()
        .isNotEmpty) {
      await tester.pump(MovedTapGuard.afterMove);
    }
    await tester.tap(finder);
    await tester.pump();
  }

  /// The trade screen of the order, opened as « Active trades » opens it.
  Future<void> openTrade() async {
    unawaited(
      router.pushNamed(P2pRouter.tradeName, extra: P2pTradeRouteArgs(record)),
    );
    await settle(12);
  }

  /// The trade screen closed, back to the tab.
  Future<void> closeTrade() async {
    router.pop();
    await settle(12);
  }

  /// What a restart does to the rule's memory: a new one; the records on the device (`p2p.sqlite`, its first invoices since schema 16, #285) stay.
  void restart() {
    locator
      ..unregister<PayoutRateMemory>()
      ..registerLazySingleton<PayoutRateMemory>(PayoutRateMemory.new);
  }

  /// The first invoices the device kept forgotten, as for a trade whose 6 or 8 was seen by a build before schema 16, which kept none (#285): the rows deleted by the test's own statements, the trigger that keeps them dropped then made again as it was.
  Future<void> forgetFirsts() => wait(() async {
    final database = locator<P2pDatabase>();
    final trigger = await database
        .customSelect(
          "SELECT sql FROM sqlite_master WHERE name = 'trade_payout_firsts_never_deleted'",
        )
        .getSingle();
    await database.customStatement(
      'DROP TRIGGER trade_payout_firsts_never_deleted',
    );
    await database.customStatement('DELETE FROM trade_payout_firsts');
    await database.customStatement(trigger.read<String>('sql'));
  });

  /// The order of the tests made in [currency] at 50,000 and bought, its bond locked and taken by robot 5 at the same price: at 6.
  static Future<_App> start(
    WidgetTester tester, {
    String currency = 'EUR',
    P2pWalletBitcoinRate? rate,
    Locale locale = const Locale('en'),
  }) async {
    tester.view
      ..physicalSize = const Size(390 * 3, 2600 * 3)
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    FakeSecureStoragePlatform().install();
    var clock = DateTime.utc(2026, 11, 14, 9);
    final coordinator = ScriptedMakerCoordinator(
      network: _net,
      robots: TradeHarness.robotsOf(_net),
      clock: () => clock,
    );
    final ofOrder =
        RobosatsCurrency.fromCode(currency) ??
        (throw StateError('no currency $currency'));
    coordinator.prices[ofOrder.id] = 50000;
    final locator = GetIt.asNewInstance();
    addTearDown(locator.reset);
    final tor = StreamController<P2pTorState>.broadcast();
    addTearDown(tor.close);
    final wallet = FakeP2pWalletPort(Ok(Sats.fromInt(5000000)))
      ..rate = rate ?? P2pWalletRateRead(50000);
    setUpP2pForTesting(
      locator,
      transport: _MakerCoordinators(coordinator),
      torStates: () => tor.stream,
      clock: () => clock,
      garageKeys: Secrets(scratchDirectory: () async => '.').garageKeys(),
      wallet: wallet,
      robotKeys: HarnessKeys(),
      bolt11Decoder: coordinator.decoder,
    );
    final router = GoRouter(
      initialLocation: P2pFeature.path,
      routes: [const P2pFeature().route(locator, network: (_) => _net)],
    );
    final app = _App(
      tester,
      router,
      locator,
      coordinator,
      wallet,
      locale,
      (by) => clock = clock.add(by),
    );
    final fingerprint = switch (GarageKeyFingerprint.of(tradeKey)) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    };
    await app.wait(
      () async => (
        await locator<GarageKeyRepository>().import(_net, tradeKey),
        await locator<RobotBindingRepository>().recordGeneratedKey(
          _net,
          fingerprint,
        ),
      ),
    );
    await loadCaptureFonts();
    // In a frame the captures of #285 and #267 draw, written only when `P2P_CAPTURE_DIR` names a folder.
    await tester.pumpWidget(
      RepaintBoundary(
        key: captureFrame,
        child: routerHarness(router, locale: locale),
      ),
    );
    tor.add(P2pTorState.ready);
    await app.settle();
    final request = MakeHarness.request(premium: 0, currency: ofOrder);
    app.record = switch (await app.wait(
      () => locator<MakeOrderUsecase>().execute(
        request,
        coordinator: coordinator.coordinator,
        network: _net,
        seen: MakePriceSeen.of(
          currency: request.currency,
          coordinatorPrice: 50000,
        ),
      ),
    )) {
      Ok(value: MakeStarted(:final record)) => record,
      final other => throw StateError('$other'),
    };
    coordinator
      ..lockMakerBond(app.record.orderId)
      ..take(app.record.orderId, TradeHarness.robotsOf(_net)[5]);
    return app;
  }

  /// The order's `last_satoshis`: what the coordinator fixed for the contract, from which it computes what it pays (`Logics.payout_amount`).
  set last(int sats) => coordinator.order(record.orderId).lastSatoshis = sats;

  /// The trade moved by the coordinator to [statuses] in turn, each shown before the next.
  Future<void> moveTo(List<int> statuses, Finder shownLast) async {
    for (final status in statuses) {
      coordinator.order(record.orderId).status = status;
      for (var i = 0; i < 40; i++) {
        advance(const Duration(milliseconds: 250));
        await tester.pump(const Duration(milliseconds: 250));
      }
    }
    await waitFor(shownLast);
  }

  /// From 6: the escrow locked, the fiat sent, the payout tried (8, 9, 10, 13).
  Future<void> toSending() async {
    coordinator.lockEscrow(record.orderId);
    await moveTo(const [9, 10, 13], find.text(l10n.p2pEndSendingSats));
  }

  /// The payout failed and its invoice expired: 13 → 15, a new invoice asked, the coordinator's `last_satoshis` [last] from then on when given.
  Future<void> failPayout({int? last}) async {
    if (last != null) this.last = last;
    coordinator.failPayout(record.orderId);
    await waitFor(find.text(l10n.p2pPayoutInvoiceExpiredSubmitNew));
    await settle();
  }

  String sats(int value) => formats.bigSats(BigInt.from(value));

  Finder get breakdown => find.byType(PayoutBreakdownView);

  Finder get fewer => find.text(l10n.p2pPayoutFirstFewer);

  Finder figures(int first, int now) =>
      find.text(l10n.p2pPayoutFirstFewerFigures(sats(first), sats(now)));

  Finder get unknown => find.text(l10n.p2pPayoutFirstUnknown);

  Finder get indicative => find.text(l10n.p2pPayoutBreakdownGap);

  Finder get smallGap => find.text(l10n.p2pPayoutBreakdownSmallGap);

  Finder get fewerDetail => find.text(l10n.p2pPayoutFirstFewerDetail);

  Finder get unknownDetail => find.text(l10n.p2pPayoutFirstUnknownDetail);

  Finder get bullRed => find.text(l10n.p2pPayoutBreakdownAgainst);

  Finder inBreakdown(Finder finder) =>
      find.descendant(of: breakdown, matching: finder);

  AmountRowTone get givenTone =>
      tester.widget<AmountRow>(find.byKey(PayoutBreakdownView.givenRow)).tone;

  /// « Show details » of the breakdown.
  Future<void> openDetail() async {
    await tap(find.text(l10n.p2pDetailShow));
    await settle();
  }

  Future<void> close() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await settle();
    await tester.pump(const Duration(seconds: 61));
  }

  ScriptedMadeOrder get order => coordinator.order(record.orderId);

  /// The orange line of an invoice never given from this app at 15, under the same words as « Not compared with the first invoice » (#285), and its own sentence in the explanation.
  Finder get notSeenLine => find.byKey(PayoutCheckLines.notSeenLine);
  Finder get notSeenDetail => find.text(l10n.p2pPayoutFirstNotSeenDetail);

  /// « Cannot reach … » (#87), whatever the coordinator and the time.
  Finder get cannotReach => find.textContaining(
    l10n.p2pTradeReadsFailing('\u0001', '\u0002').split('\u0001').first,
  );

  /// How many reads of the order the coordinator received.
  int get orderReads => coordinator.requests
      .where(
        (request) =>
            request.method == CoordinatorHttpMethod.get &&
            request.url.path == '/api/order/',
      )
      .length;

  /// Lets the watch read the order [count] more times, at its cadence.
  Future<void> nextReads(int count) async {
    final target = orderReads + count;
    for (var i = 0; i < 960 && orderReads < target; i++) {
      advance(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));
    }
    expect(orderReads, greaterThanOrEqualTo(target));
    await settle();
  }

  /// Opens the explanation of the rule's check drawn alone above the form (#285).
  Future<void> openLooseDetail() async {
    await tap(find.byKey(PayoutPanel.looseCheckToggle));
    await settle();
  }

  /// That nothing presses at 15 (#285).
  Finder get noRush => find.text(l10n.p2pPayoutFirstNoRush);

  /// The line of a read refused for invalid figures (#267).
  Finder get invalidFigures => find.text(l10n.p2pTradeReadInvalidFigures);

  /// [words] drawn as an orange alert, a bold line with its icon in the gap's place (#285, as « Amount not checked »).
  Finder orangeAlert(String words) => find.byWidgetPredicate(
    (widget) =>
        widget is AmountRow &&
        widget.label == words &&
        widget.tone == AmountRowTone.warning &&
        widget.icon != null,
  );

  /// At 6, an invoice of the test for the 199,750 sats asked with the default routing budget, typed in the field (so recorded as pasted, #204) and given with « Submit »: this device then holds the record that the payout of contract 0 was given from it.
  Future<void> giveInvoice() async {
    final invoice = Bolt11TestInvoice(
      network: Bolt11Network.testnet,
      sats: 199750,
      seed: 83,
      createdAt: DateTime.utc(2026, 11, 14, 9),
      expiry: const Duration(days: 2),
    );
    coordinator.decoder.add(invoice);
    final field = find.byKey(PayoutPanel.invoiceField);
    await tester.ensureVisible(field);
    await tester.pump();
    await tester.enterText(field, invoice.text);
    await settle();
    await waitFor(find.text(l10n.p2pTradeInvoiceExpires));
    await tap(find.widgetWithText(TradeButton, l10n.p2pPayoutSubmit));
    for (var i = 0; i < 240 && order.payoutHash == null; i++) {
      advance(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));
    }
    expect(order.payoutHash, isNotNull);
  }

  /// [name] captured on a phone of 360 × 640 points, [at] near the top, when captures are asked.
  Future<void> shot(String name, Finder at) =>
      _shot(tester, '${locale.languageCode}-$name', at);
}

/// [name] captured on a phone of 360 × 640 points with [at] near the top, when `P2P_CAPTURE_DIR` names a folder; the view's size given back after.
Future<void> _shot(WidgetTester tester, String name, Finder at) async {
  if (captureDirectory == null) return;
  final size = tester.view.physicalSize;
  final ratio = tester.view.devicePixelRatio;
  tester.view
    ..physicalSize = const Size(360 * 3, 640 * 3)
    ..devicePixelRatio = 3;
  await tester.pump();
  final list = find
      .descendant(of: find.byType(ListView), matching: find.byType(Scrollable))
      .first;
  tester.state<ScrollableState>(list).position.jumpTo(0);
  await tester.pump();
  await tester.scrollUntilVisible(at.first, 200, scrollable: list);
  await Scrollable.ensureVisible(tester.element(at.first), alignment: 0.05);
  await tester.pump(const Duration(milliseconds: 300));
  await capture(tester, name);
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = ratio;
  await tester.pump();
}

/// The order taken here: the book's coordinator played by `ScriptedCoordinator`, its other coordinators' books empty.
final class _TakerCoordinators implements CoordinatorTransport {
  final ScriptedCoordinator temple;
  final Map<String, ScriptedCoordinator> _others = {};

  _TakerCoordinators(this.temple);

  @override
  Future<Result<CoordinatorResponse, CoordinatorTransportFailure>> send(
    CoordinatorRequest request,
  ) async {
    final alias = _aliasOf(request.url.host);
    if (alias == temple.coordinator.shortAlias) return temple.send(request);
    if (request.url.path.startsWith('/api/book')) {
      return Ok(
        CoordinatorResponse(
          statusCode: 404,
          headers: const {'content-type': 'application/json'},
          body: utf8.encode(
            jsonEncode({
              'not_found': 'No orders found, be the first to make one',
            }),
          ),
        ),
      );
    }
    final other = _others[alias] ??= ScriptedCoordinator(
      network: _net,
      robots: const [],
      clock: () => DateTime.utc(2026, 11, 20, 9),
      alias: alias,
    );
    return other.send(request);
  }

  static String _aliasOf(String host) {
    for (final coordinator in Federation.robosats.on(_net)) {
      if (Uri.parse(coordinator.origins(_net).onion ?? '').host == host) {
        return coordinator.shortAlias;
      }
    }
    throw StateError('unknown host');
  }
}

/// An order taken here, bought: 100 USD at +3.5 %, 134,834 sats at the coordinator's price, the taker fee 0.175 %, so 134,598 paid at 6 and an invoice of 134,463 with the default routing budget; the Bull wallet's price 71,657. [start] takes it by the user's gestures and leaves it at 6, its breakdown shown.
final class _Taker {
  final WidgetTester tester;
  final ScriptedCoordinator coordinator;
  final FakeP2pWalletPort wallet;
  final P2pLocalizations l10n;
  final void Function(Duration) advance;

  _Taker(this.tester, this.coordinator, this.wallet, this.l10n, this.advance);

  P2pFormats get formats =>
      P2pFormats.of(tester.element(find.byType(TradeScreen)));

  Future<void> waitFor(Finder finder) async {
    for (var i = 0; i < 240; i++) {
      if (finder.evaluate().isNotEmpty) return;
      advance(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));
    }
    fail('never shown: $finder');
  }

  Future<void> tap(Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pump();
    if (find
        .ancestor(of: finder, matching: find.byType(MovedTapGuard))
        .evaluate()
        .isNotEmpty) {
      await tester.pump(MovedTapGuard.afterMove);
    }
    await tester.tap(finder);
    await tester.pump();
  }

  Future<void> pass(int seconds) async {
    for (var i = 0; i < seconds * 4; i++) {
      advance(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));
    }
  }

  static Future<_Taker> start(WidgetTester tester, Locale locale) async {
    tester.view
      ..physicalSize = const Size(390 * 3, 3200 * 3)
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    FakeSecureStoragePlatform().install();
    var clock = DateTime.utc(2026, 11, 20, 9);
    void advance(Duration by) => clock = clock.add(by);
    final coordinator =
        ScriptedCoordinator(
            network: _net,
            robots: TradeHarness.robotsOf(_net),
            clock: () => clock,
            orderType: 1,
          )
          ..currency = 1
          ..premium = 3.5
          ..satoshisNow = 134834
          ..price = double.parse((1e10 / 134834).toStringAsPrecision(5));
    final wallet = FakeP2pWalletPort(Ok(Sats.fromInt(5000000)))
      ..rate = P2pWalletRateRead(71657);
    final locator = GetIt.asNewInstance();
    addTearDown(locator.reset);
    final tor = StreamController<P2pTorState>.broadcast();
    addTearDown(tor.close);
    setUpP2pForTesting(
      locator,
      transport: _TakerCoordinators(coordinator),
      torStates: () => tor.stream,
      clock: () => clock,
      garageKeys: Secrets(scratchDirectory: () async => '.').garageKeys(),
      robotKeys: HarnessKeys(),
      bolt11Decoder: coordinator.decoder,
      wallet: wallet,
    );
    final router = GoRouter(
      initialLocation: P2pFeature.path,
      routes: [const P2pFeature().route(locator, network: (_) => _net)],
    );
    final fingerprint = switch (GarageKeyFingerprint.of(tradeKey)) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    };
    await tester.runAsync(
      () async => (
        await locator<GarageKeyRepository>().import(_net, tradeKey),
        await locator<RobotBindingRepository>().recordGeneratedKey(
          _net,
          fingerprint,
        ),
      ),
    );
    await loadCaptureFonts();
    await tester.pumpWidget(
      RepaintBoundary(
        key: captureFrame,
        child: routerHarness(router, locale: locale),
      ),
    );
    tor.add(P2pTorState.ready);
    await settle(tester);
    await settle(tester);
    final taker = _Taker(
      tester,
      coordinator,
      wallet,
      lookupP2pLocalizations(locale),
      advance,
    );
    final l10n = taker.l10n;
    // The take: the order of the book, « Take Order », « Done » (nothing to read before the take, #319).
    await taker.waitFor(find.byType(OfferRow));
    await taker.tap(find.byType(OfferRow).first);
    await settle(tester);
    await taker.waitFor(find.text(l10n.p2pTakeOrder));
    await taker.tap(find.text(l10n.p2pTakeOrder));
    await passReadStep(tester, find.text(l10n.p2pCommonDone), advance: advance);
    await taker.tap(find.text(l10n.p2pCommonDone));
    await settle(tester);
    await taker.waitFor(find.byType(TradeScreen));
    final robot = TradeHarness.robotsOf(
      _net,
    ).firstWhere(coordinator.holdsPreTake);
    coordinator.lockBond(robot);
    await taker.waitFor(
      find.textContaining(taker.formats.bigSats(BigInt.from(134598))),
    );
    await taker.waitFor(find.text(l10n.p2pPayoutBreakdownGap));
    await settle(tester);
    return taker;
  }
}

void main() {
  for (final locale in const [Locale('en'), Locale('fr')]) {
    final code = locale.languageCode;

    group('an order made here, EUR, $code', () {
      testWidgets(
        'the security review\'s scenario: honest at 6 (−0.03 %), 9 % fewer sats at 15: the red alert with both figures, visible without a tap, « Paid by the coordinator » in red, no gap « (indicative) », never « A small gap is normal »; its explanation in the detail; « Submit » never blocked',
        (tester) async {
          final app = await _App.start(tester, locale: locale);
          await app.openTrade();
          await app.waitFor(app.indicative);
          await app.settle();
          expect(app.fewer, findsNothing);
          await app.toSending();
          // 182,000 sats fixed: the coordinator pays `round(182,000 − 45.5)` = 181,954, 9.00 % fewer than the 199,950 of 6 (−9.03 % from the Bull price).
          await app.failPayout(last: 182000);
          await app.waitFor(app.fewer);
          await app.settle();
          expect(app.inBreakdown(app.fewer), findsOneWidget);
          expect(app.inBreakdown(app.figures(199950, 181954)), findsOneWidget);
          expect(app.givenTone, AmountRowTone.alert);
          expect(app.indicative, findsNothing);
          expect(app.bullRed, findsNothing);
          expect(app.fewerDetail, findsNothing);
          await app.openDetail();
          expect(app.inBreakdown(app.fewerDetail), findsOneWidget);
          expect(app.smallGap, findsNothing);
          expect(app.wallet.paid, isEmpty);
          // Nothing blocked: the invoice is still asked, « Generate Invoice » offered.
          expect(
            find.text(app.l10n.p2pPayoutInvoiceExpiredSubmitNew),
            findsOneWidget,
          );
          await app.close();
        },
      );

      testWidgets(
        'the same sum at 15: nothing more than before #281 (the gap « (indicative) », « A small gap is normal » in the detail)',
        (tester) async {
          final app = await _App.start(tester, locale: locale);
          await app.openTrade();
          await app.waitFor(app.indicative);
          await app.toSending();
          await app.failPayout();
          await app.waitFor(app.indicative);
          await app.settle();
          expect(app.fewer, findsNothing);
          expect(app.unknown, findsNothing);
          expect(app.givenTone, AmountRowTone.plain);
          await app.openDetail();
          expect(app.smallGap, findsOneWidget);
          expect(app.fewerDetail, findsNothing);
          expect(app.unknownDetail, findsNothing);
          await app.close();
        },
      );

      testWidgets(
        'one sat fewer at 15 (199,949 for 199,950): the alert, no tolerance',
        (tester) async {
          final app = await _App.start(tester, locale: locale);
          await app.openTrade();
          await app.waitFor(app.indicative);
          await app.toSending();
          await app.failPayout(last: 199999);
          await app.waitFor(app.fewer);
          await app.settle();
          expect(app.figures(199950, 199949), findsOneWidget);
          expect(app.indicative, findsNothing);
          await app.close();
        },
      );

      testWidgets(
        'more than 10 % fewer at 15: the Bull wallet\'s red alert and the new alert, both visible, both explained in the detail',
        (tester) async {
          final app = await _App.start(tester, locale: locale);
          await app.openTrade();
          await app.waitFor(app.indicative);
          await app.toSending();
          // 178,000 sats: `round(177,955.5)` = 177,956, −11.03 % from the 200,000 expected (rounded away from zero).
          await app.failPayout(last: 178000);
          await app.waitFor(app.fewer);
          await app.settle();
          expect(app.inBreakdown(app.bullRed), findsOneWidget);
          expect(app.inBreakdown(app.fewer), findsOneWidget);
          expect(app.figures(199950, 177956), findsOneWidget);
          await app.openDetail();
          expect(app.fewerDetail, findsOneWidget);
          expect(find.byKey(PayoutBreakdownDetail.explanation), findsOneWidget);
          await app.close();
        },
      );

      testWidgets(
        'the Bull wallet\'s price unreadable: « Amount not checked » with « Retry » and the new alert, neither silencing the other',
        (tester) async {
          final app = await _App.start(
            tester,
            rate: const P2pWalletRateUnavailable(),
            locale: locale,
          );
          await app.openTrade();
          await app.waitFor(
            find.text(app.l10n.p2pPayoutBreakdownUnverifiedLine),
          );
          await app.toSending();
          await app.failPayout(last: 190000);
          await app.waitFor(app.fewer);
          await app.settle();
          expect(
            find.text(app.l10n.p2pPayoutBreakdownUnverifiedLine),
            findsOneWidget,
          );
          expect(find.text(app.l10n.p2pCommonRetry), findsOneWidget);
          expect(app.figures(199950, 189952), findsOneWidget);
          await app.close();
        },
      );

      testWidgets(
        'the coordinator showed the trade once with another premium (the trace of #231 stays to the end), then 5 % fewer at 15, within the Bull wallet\'s threshold: the trace and the new alert both drawn, neither silencing the other (security review C2 of #281, its scenario E5)',
        (tester) async {
          final app = await _App.start(tester, locale: locale);
          await app.openTrade();
          await app.waitFor(app.indicative);
          final changed = find.text(app.l10n.p2pTradeWarnTerms);
          app.coordinator.orderChanges[app.record.orderId] = {
            'premium': '9.00',
          };
          await app.waitFor(changed);
          app.coordinator.orderChanges.remove(app.record.orderId);
          for (var i = 0; i < 240 && changed.evaluate().isNotEmpty; i++) {
            app.advance(const Duration(milliseconds: 250));
            await tester.pump(const Duration(milliseconds: 250));
          }
          expect(changed, findsNothing);
          final trace = find.textContaining(
            code == 'fr'
                ? 'a montré cet échange avec d’autres conditions'
                : 'showed this trade with other terms',
          );
          expect(trace, findsOneWidget);
          await app.toSending();
          await app.failPayout(last: 190000);
          await app.waitFor(app.fewer);
          await app.settle();
          expect(trace, findsOneWidget);
          expect(app.inBreakdown(app.fewer), findsOneWidget);
          expect(app.figures(199950, 189952), findsOneWidget);
          // The gap within the threshold beside an alert: not drawn, as everywhere.
          expect(app.indicative, findsNothing);
          await app.close();
        },
      );

      testWidgets(
        '15 → 13 → 15: still compared with the invoice of 6, never with the 15 before',
        (tester) async {
          final app = await _App.start(tester, locale: locale);
          await app.openTrade();
          await app.waitFor(app.indicative);
          await app.toSending();
          await app.failPayout(last: 190000);
          await app.waitFor(app.fewer);
          // A new invoice given, tried again (13), failed again (15).
          await app.moveTo(const [13], find.text(app.l10n.p2pEndSendingSats));
          expect(app.fewer, findsNothing);
          await app.failPayout();
          await app.waitFor(app.fewer);
          await app.settle();
          expect(app.figures(199950, 189952), findsOneWidget);
          await app.close();
        },
      );

      testWidgets(
        'two sums asked at 6 then 8 (189,952 then 199,950): the largest is the reference, so a 15 that asks the smaller again is said',
        (tester) async {
          final app = await _App.start(tester, locale: locale);
          app.last = 190000;
          await app.openTrade();
          await app.waitFor(find.textContaining(app.sats(189952)));
          app.last = 200000;
          await app.waitFor(find.textContaining(app.sats(199950)));
          await app.settle();
          app.coordinator.lockEscrow(app.record.orderId);
          await app.moveTo(const [8], app.indicative);
          await app.moveTo(const [
            9,
            10,
            13,
          ], find.text(app.l10n.p2pEndSendingSats));
          await app.failPayout(last: 190000);
          await app.waitFor(app.fewer);
          await app.settle();
          expect(app.figures(199950, 189952), findsOneWidget);
          await app.close();
        },
      );

      testWidgets(
        '#285, point c (decided on 2026-12-10): the app started again between 13 and 15, 5 % fewer at 15: the sum of 6 kept on the device, compared: the red alert with both figures, never « Not compared with the first invoice »',
        (tester) async {
          final app = await _App.start(tester, locale: locale);
          await app.openTrade();
          await app.waitFor(app.indicative);
          await app.toSending();
          await app.closeTrade();
          app
            ..restart()
            ..last = 190000
            ..coordinator.failPayout(app.record.orderId);
          await app.openTrade();
          await app.waitFor(app.fewer);
          await app.settle();
          expect(app.inBreakdown(app.figures(199950, 189952)), findsOneWidget);
          expect(app.givenTone, AmountRowTone.alert);
          expect(app.unknown, findsNothing);
          expect(app.notSeenLine, findsNothing);
          expect(app.indicative, findsNothing);
          await app.close();
        },
      );

      testWidgets(
        '#285, point c: the invoice given from this app at 6, the app started again between 13 and 15, the same sum at 15: compared, nothing more than before #281 (the gap « (indicative) »), never « Not compared with the first invoice »',
        (tester) async {
          final app = await _App.start(tester, locale: locale);
          await app.openTrade();
          await app.waitFor(app.indicative);
          await app.giveInvoice();
          await app.toSending();
          await app.closeTrade();
          app
            ..restart()
            ..coordinator.failPayout(app.record.orderId);
          await app.openTrade();
          await app.waitFor(app.indicative);
          await app.settle();
          expect(app.fewer, findsNothing);
          expect(app.unknown, findsNothing);
          expect(app.givenTone, AmountRowTone.plain);
          await app.close();
        },
      );

      testWidgets(
        'the page closed at 13 and opened again at 15: the sum of 6 still kept, compared',
        (tester) async {
          final app = await _App.start(tester, locale: locale);
          await app.openTrade();
          await app.waitFor(app.indicative);
          await app.toSending();
          await app.closeTrade();
          app
            ..last = 190000
            ..coordinator.failPayout(app.record.orderId);
          await app.openTrade();
          await app.waitFor(app.fewer);
          expect(app.figures(199950, 189952), findsOneWidget);
          await app.close();
        },
      );

      testWidgets(
        'the app started again between 13 and 15, nothing kept of 6 (seen by a build before schema 16), the invoice of 6 never given from this app (no record of this contract\'s payout here): no comparison invented, a lower sum not said as fewer; « Not compared with the first invoice » as an orange alert in the gap\'s place, no gap « (indicative) », never « A small gap is normal »; behind « Show details » « The app did not see this contract\'s first invoice. », then the decided explanation and « No rush » (#285)',
        (tester) async {
          final app = await _App.start(tester, locale: locale);
          await app.openTrade();
          await app.waitFor(app.indicative);
          await app.toSending();
          await app.closeTrade();
          await app.forgetFirsts();
          app
            ..restart()
            ..last = 190000
            ..coordinator.failPayout(app.record.orderId);
          await app.openTrade();
          await app.waitFor(app.notSeenLine);
          await app.settle();
          expect(
            app.inBreakdown(app.orangeAlert(app.l10n.p2pPayoutFirstUnknown)),
            findsOneWidget,
          );
          expect(find.byKey(PayoutCheckLines.unknownLine), findsNothing);
          expect(app.notSeenDetail, findsNothing);
          expect(app.indicative, findsNothing);
          expect(app.fewer, findsNothing);
          expect(app.givenTone, AmountRowTone.plain);
          expect(app.unknownDetail, findsNothing);
          await app.shot('15-facture-pas-donnee-ici', app.breakdown);
          await app.openDetail();
          expect(app.smallGap, findsNothing);
          expect(app.inBreakdown(app.notSeenDetail), findsOneWidget);
          expect(app.inBreakdown(app.unknownDetail), findsOneWidget);
          expect(app.inBreakdown(app.noRush), findsOneWidget);
          await app.shot('15-facture-pas-donnee-ici-detail', app.notSeenLine);
          await app.close();
        },
      );
    });

    group('#285 and #267, an order made here, $code', () {
      testWidgets(
        'the invoice given from this app at 6, the app started again between 13 and 15, nothing kept of 6 (seen by a build before schema 16), 5 % fewer at 15: « Not compared with the first invoice » as an orange alert in the gap\'s place, drawn already while the Bull wallet\'s price is read; no gap « (indicative) », never the line of an invoice not given here; behind « Show details » the decided explanation and that nothing presses',
        (tester) async {
          final app = await _App.start(tester, locale: locale);
          await app.openTrade();
          await app.waitFor(app.indicative);
          await app.giveInvoice();
          await app.toSending();
          await app.closeTrade();
          await app.forgetFirsts();
          final held = Completer<void>();
          app
            ..restart()
            ..last = 190000
            ..coordinator.failPayout(app.record.orderId)
            ..wallet.rateHeld = held;
          await app.openTrade();
          await app.waitFor(app.unknown);
          await app.settle();
          // The price is still being read: the comparison with the first invoice does not wait for it.
          expect(find.text(app.l10n.p2pPayoutRateReading), findsOneWidget);
          expect(
            app.inBreakdown(app.orangeAlert(app.l10n.p2pPayoutFirstUnknown)),
            findsOneWidget,
          );
          await app.shot('15-non-compare-pendant-la-lecture', app.breakdown);
          held.complete();
          await app.settle();
          expect(find.text(app.l10n.p2pPayoutRateReading), findsNothing);
          expect(
            app.inBreakdown(app.orangeAlert(app.l10n.p2pPayoutFirstUnknown)),
            findsOneWidget,
          );
          expect(app.notSeenLine, findsNothing);
          expect(app.indicative, findsNothing);
          expect(app.fewer, findsNothing);
          expect(app.givenTone, AmountRowTone.plain);
          expect(app.unknownDetail, findsNothing);
          await app.shot('15-non-compare', app.breakdown);
          await app.openDetail();
          expect(app.smallGap, findsNothing);
          expect(app.inBreakdown(app.unknownDetail), findsOneWidget);
          expect(app.inBreakdown(app.noRush), findsOneWidget);
          expect(app.notSeenDetail, findsNothing);
          await app.shot('15-non-compare-detail', app.unknown);
          await app.close();
        },
      );

      testWidgets(
        'fewer sats at 15 while the Bull wallet\'s price is read again: the red alert and its figures drawn at once, beside « Reading… », then kept',
        (tester) async {
          final app = await _App.start(tester, locale: locale);
          await app.openTrade();
          await app.waitFor(app.indicative);
          await app.toSending();
          // The price read at 6 is now 4 minutes old: 15, a step shown anew, reads it again, held.
          app.advance(const Duration(minutes: 4));
          final held = Completer<void>();
          app.wallet.rateHeld = held;
          await app.failPayout(last: 190000);
          await app.waitFor(app.fewer);
          await app.settle();
          expect(find.text(app.l10n.p2pPayoutRateReading), findsOneWidget);
          expect(app.inBreakdown(app.fewer), findsOneWidget);
          expect(app.inBreakdown(app.figures(199950, 189952)), findsOneWidget);
          expect(app.givenTone, AmountRowTone.alert);
          expect(app.indicative, findsNothing);
          await app.shot('15-moins-de-sats-pendant-la-lecture', app.breakdown);
          held.complete();
          await app.settle();
          expect(find.text(app.l10n.p2pPayoutRateReading), findsNothing);
          expect(app.inBreakdown(app.fewer), findsOneWidget);
          await app.openDetail();
          expect(app.inBreakdown(app.fewerDetail), findsOneWidget);
          expect(app.inBreakdown(app.noRush), findsOneWidget);
          await app.shot('15-moins-de-sats-detail', app.fewer);
          await app.close();
        },
      );

      testWidgets(
        'at 15 the amounts do not agree (`invoice_amount` other than `trade_satoshis`) and 5 % fewer sats than at 6: the state machine\'s alert, no breakdown, and above the form the red alert of fewer sats with its figures, its explanation and that nothing presses',
        (tester) async {
          final app = await _App.start(tester, locale: locale);
          await app.openTrade();
          await app.waitFor(app.indicative);
          await app.toSending();
          app.coordinator.orderChanges[app.record.orderId] = {
            'invoice_amount': 180000,
          };
          await app.failPayout(last: 190000);
          await app.waitFor(app.fewer);
          await app.settle();
          expect(
            find.text(
              app.l10n.p2pTradeWarnAmounts(
                app.coordinator.coordinator.longAlias,
              ),
            ),
            findsWidgets,
          );
          expect(app.breakdown, findsNothing);
          final loose = find.byKey(PayoutPanel.looseCheck);
          expect(
            find.descendant(of: loose, matching: app.fewer),
            findsOneWidget,
          );
          expect(
            find.descendant(of: loose, matching: app.figures(199950, 189952)),
            findsOneWidget,
          );
          // No breakdown, so its explanation behind its own « Show details », never shown at once (#285).
          expect(app.fewerDetail, findsNothing);
          expect(app.noRush, findsNothing);
          expect(app.indicative, findsNothing);
          await app.shot('15-moins-de-sats-montants-discordants', loose);
          await app.openLooseDetail();
          expect(
            find.descendant(of: loose, matching: app.fewerDetail),
            findsOneWidget,
          );
          expect(
            find.descendant(of: loose, matching: app.noRush),
            findsOneWidget,
          );
          await app.shot('15-moins-de-sats-montants-discordants-detail', loose);
          await app.close();
        },
      );

      testWidgets(
        'a read refused for invalid figures (`trade_satoshis` negative) at 6: « The coordinator gave invalid figures; the last valid ones are shown. », the breakdown of the last valid read kept under it; three such reads never say « Cannot reach … », the coordinator answers (functional review of #285, C1); a read that then times out keeps the line, the figures shown being still the last valid ones (security review of #285, R3); the next valid read takes the line away',
        (tester) async {
          final app = await _App.start(tester, locale: locale);
          await app.openTrade();
          await app.waitFor(app.indicative);
          expect(app.invalidFigures, findsNothing);
          app.coordinator.orderChanges[app.record.orderId] = {
            'trade_satoshis': -5,
          };
          await app.waitFor(app.invalidFigures);
          await app.settle();
          expect(app.invalidFigures, findsOneWidget);
          expect(app.inBreakdown(app.indicative), findsOneWidget);
          expect(
            find.descendant(
              of: app.breakdown,
              matching: find.textContaining(app.sats(199950)),
            ),
            findsOneWidget,
          );
          await app.shot('chiffres-invalides', app.invalidFigures);
          await app.nextReads(3);
          expect(app.invalidFigures, findsOneWidget);
          expect(app.cannotReach, findsNothing);
          await app.shot(
            'chiffres-invalides-trois-lectures',
            app.invalidFigures,
          );
          app.coordinator.orderChanges.remove(app.record.orderId);
          app.coordinator.failNext(
            ScriptedMakerRequest.order,
            ScriptedFault.timedOut,
          );
          await app.nextReads(1);
          expect(app.invalidFigures, findsOneWidget);
          expect(
            find.descendant(
              of: app.breakdown,
              matching: find.textContaining(app.sats(199950)),
            ),
            findsOneWidget,
          );
          for (
            var i = 0;
            i < 240 && app.invalidFigures.evaluate().isNotEmpty;
            i++
          ) {
            app.advance(const Duration(milliseconds: 250));
            await tester.pump(const Duration(milliseconds: 250));
          }
          expect(app.invalidFigures, findsNothing);
          expect(app.inBreakdown(app.indicative), findsOneWidget);
          await app.close();
        },
      );

      testWidgets(
        'reads refused for invalid figures outside the buyer\'s payout steps (13, the payout sending): no line of invalid figures, « Cannot reach … » after three as before (functional review of #285, C6)',
        (tester) async {
          final app = await _App.start(tester, locale: locale);
          await app.openTrade();
          await app.waitFor(app.indicative);
          await app.giveInvoice();
          await app.toSending();
          app.coordinator.orderChanges[app.record.orderId] = {
            'trade_satoshis': -5,
          };
          await app.nextReads(1);
          expect(app.invalidFigures, findsNothing);
          await app.nextReads(2);
          await app.waitFor(app.cannotReach);
          expect(app.invalidFigures, findsNothing);
          await app.close();
        },
      );
    });

    group('#267 and #285, an order taken here, $code', () {
      testWidgets(
        'its terms shown otherwise at 6 (another premium): no breakdown, « Submit invoice for … sats » instead, the alert alone, as for an order made here whose amounts do not agree; the terms back, the breakdown back; at 15 with the terms shown otherwise again and fewer sats, the red alert of fewer sats above the form beside the alert of the terms',
        (tester) async {
          final taker = await _Taker.start(tester, locale);
          final l10n = taker.l10n;
          final terms = find.text(l10n.p2pTradeWarnTerms);
          final breakdown = find.byType(PayoutBreakdownView);
          final submitFor = find.text(
            l10n.p2pPayoutSubmitInvoiceFor(taker.formats.sats(134463)),
          );
          expect(breakdown, findsOneWidget);
          expect(submitFor, findsNothing);
          taker.coordinator.premium = 5;
          await taker.waitFor(terms);
          await settle(tester);
          expect(breakdown, findsNothing);
          expect(submitFor, findsOneWidget);
          expect(find.text(l10n.p2pPayoutBreakdownGap), findsNothing);
          await _shot(tester, '$code-pris-conditions-changees', terms);
          taker.coordinator.premium = 3.5;
          await taker.waitFor(breakdown);
          await settle(tester);
          expect(terms, findsNothing);
          expect(submitFor, findsNothing);
          taker.coordinator
            ..lockEscrow()
            ..moveTo(9);
          await taker.pass(10);
          taker.coordinator.moveTo(10);
          await taker.pass(10);
          taker.coordinator.moveTo(13);
          await taker.waitFor(find.text(l10n.p2pEndSendingSats));
          taker.coordinator
            ..premium = 5
            ..lastSatoshis = 133000
            ..payoutExpired = true
            ..moveTo(15);
          final fewer = find.text(l10n.p2pPayoutFirstFewer);
          await taker.waitFor(fewer);
          await settle(tester);
          expect(terms, findsOneWidget);
          expect(breakdown, findsNothing);
          final loose = find.byKey(PayoutPanel.looseCheck);
          expect(find.descendant(of: loose, matching: fewer), findsOneWidget);
          expect(
            find.descendant(
              of: loose,
              matching: find.text(
                l10n.p2pPayoutFirstFewerFigures(
                  taker.formats.bigSats(BigInt.from(134598)),
                  taker.formats.bigSats(BigInt.from(132767)),
                ),
              ),
            ),
            findsOneWidget,
          );
          expect(find.text(l10n.p2pPayoutFirstFewerDetail), findsNothing);
          expect(find.byKey(PayoutPanel.looseCheckToggle), findsOneWidget);
          expect(taker.wallet.paid, isEmpty);
          await _shot(tester, '$code-pris-15-moins-de-sats-conditions', loose);
          await tester.pumpWidget(const SizedBox.shrink());
          await settle(tester);
          await tester.pump(const Duration(seconds: 61));
        },
      );
    });

    group('an order made here, GBP (not priced by the Bull wallet), $code', () {
      testWidgets(
        '5 % fewer at 15: the grey « not quoted » line and the new alert',
        (tester) async {
          final app = await _App.start(
            tester,
            currency: 'GBP',
            rate: const P2pWalletRateNotPriced(),
            locale: locale,
          );
          await app.openTrade();
          final notQuoted = find.text(app.l10n.p2pPayoutBreakdownNotPriced);
          await app.waitFor(notQuoted);
          await app.toSending();
          await app.failPayout(last: 190000);
          await app.waitFor(app.fewer);
          await app.settle();
          expect(app.inBreakdown(notQuoted), findsOneWidget);
          expect(app.figures(199950, 189952), findsOneWidget);
          await app.close();
        },
      );
    });

    group('an order taken here, $code', () {
      testWidgets(
        'a taker buyer: its sats 1.36 % lower at 15, within the state machine\'s 2 %: the new alert, the state machine silent',
        (tester) async {
          tester.view
            ..physicalSize = const Size(390 * 3, 3200 * 3)
            ..devicePixelRatio = 3;
          addTearDown(tester.view.reset);
          FakeSecureStoragePlatform().install();
          var clock = DateTime.utc(2026, 11, 20, 9);
          void advance(Duration by) => clock = clock.add(by);
          // The owner's example: 100 USD at +3.5 %, 134,834 sats at the coordinator's price, the Bull wallet's 71,657; the taker fee 0.175 %, so 134,598 paid at 6.
          final coordinator =
              ScriptedCoordinator(
                  network: _net,
                  robots: TradeHarness.robotsOf(_net),
                  clock: () => clock,
                  orderType: 1,
                )
                ..currency = 1
                ..premium = 3.5
                ..satoshisNow = 134834
                ..price = double.parse((1e10 / 134834).toStringAsPrecision(5));
          final wallet = FakeP2pWalletPort(Ok(Sats.fromInt(5000000)))
            ..rate = P2pWalletRateRead(71657);
          final locator = GetIt.asNewInstance();
          addTearDown(locator.reset);
          final tor = StreamController<P2pTorState>.broadcast();
          addTearDown(tor.close);
          setUpP2pForTesting(
            locator,
            transport: _TakerCoordinators(coordinator),
            torStates: () => tor.stream,
            clock: () => clock,
            garageKeys: Secrets(scratchDirectory: () async => '.').garageKeys(),
            robotKeys: HarnessKeys(),
            bolt11Decoder: coordinator.decoder,
            wallet: wallet,
          );
          final router = GoRouter(
            initialLocation: P2pFeature.path,
            routes: [const P2pFeature().route(locator, network: (_) => _net)],
          );
          final fingerprint = switch (GarageKeyFingerprint.of(tradeKey)) {
            Ok(:final value) => value,
            Err(:final failure) => throw StateError('$failure'),
          };
          await tester.runAsync(
            () async => (
              await locator<GarageKeyRepository>().import(_net, tradeKey),
              await locator<RobotBindingRepository>().recordGeneratedKey(
                _net,
                fingerprint,
              ),
            ),
          );
          await tester.pumpWidget(routerHarness(router, locale: locale));
          tor.add(P2pTorState.ready);
          await settle(tester);
          await settle(tester);
          final l10n = lookupP2pLocalizations(locale);
          Future<void> waitFor(Finder finder) async {
            for (var i = 0; i < 240; i++) {
              if (finder.evaluate().isNotEmpty) return;
              advance(const Duration(milliseconds: 250));
              await tester.pump(const Duration(milliseconds: 250));
            }
            fail('never shown: $finder');
          }

          Future<void> tap(Finder finder) async {
            await tester.ensureVisible(finder);
            await tester.pump();
            // A guarded button just shown (« Pay ») ignores taps for a moment (security review of #291, B1): the tap comes later, as a user's.
            if (find
                .ancestor(of: finder, matching: find.byType(MovedTapGuard))
                .evaluate()
                .isNotEmpty) {
              await tester.pump(MovedTapGuard.afterMove);
            }
            await tester.tap(finder);
            await tester.pump();
          }

          Future<void> pass(int seconds) async {
            for (var i = 0; i < seconds * 4; i++) {
              advance(const Duration(milliseconds: 250));
              await tester.pump(const Duration(milliseconds: 250));
            }
          }

          // The take: the order of the book, « Take Order », « Done » (nothing to read before the take, #319).
          await waitFor(find.byType(OfferRow));
          await tap(find.byType(OfferRow).first);
          await settle(tester);
          await waitFor(find.text(l10n.p2pTakeOrder));
          await tap(find.text(l10n.p2pTakeOrder));
          // The dialog before the take when there is something to read (#319), then « Store your garage key ».
          await passReadStep(
            tester,
            find.text(l10n.p2pCommonDone),
            advance: advance,
          );
          await tap(find.text(l10n.p2pCommonDone));
          await settle(tester);
          await waitFor(find.byType(TradeScreen));
          final robot = TradeHarness.robotsOf(
            _net,
          ).firstWhere(coordinator.holdsPreTake);
          coordinator.lockBond(robot);
          final formats = P2pFormats.of(
            tester.element(find.byType(TradeScreen)),
          );
          String sats(int value) => formats.bigSats(BigInt.from(value));
          await waitFor(find.textContaining(sats(134598)));
          await waitFor(find.text(l10n.p2pPayoutBreakdownGap));
          coordinator
            ..lockEscrow()
            ..moveTo(9);
          await pass(10);
          coordinator.moveTo(10);
          await pass(10);
          coordinator.moveTo(13);
          await waitFor(find.text(l10n.p2pEndSendingSats));
          // 133,000 sats at 15 (−1.36 %, within the state machine's 2 %): `round(133,000 − 232.75)` = 132,767 paid.
          coordinator
            ..lastSatoshis = 133000
            ..payoutExpired = true
            ..moveTo(15);
          final fewer = find.text(l10n.p2pPayoutFirstFewer);
          await waitFor(fewer);
          await settle(tester);
          expect(
            find.text(
              l10n.p2pPayoutFirstFewerFigures(sats(134598), sats(132767)),
            ),
            findsOneWidget,
          );
          expect(find.text(l10n.p2pTradeWarnPrice), findsNothing);
          expect(find.text(l10n.p2pPayoutBreakdownGap), findsNothing);
          expect(wallet.paid, isEmpty);
          await tester.pumpWidget(const SizedBox.shrink());
          await settle(tester);
          await tester.pump(const Duration(seconds: 61));
        },
      );
    });
  }
}
