import 'dart:async';
import 'dart:convert';

import 'package:bull_ui/bull_ui.dart' show BullSpacing, BullTheme, BullThemeX;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/repositories/garage_key_repository.dart';
import 'package:p2p/src/domain/repositories/robot_binding_repository.dart';
import 'package:p2p/src/domain/trade/make_price_check.dart';
import 'package:p2p/src/domain/trade/trade_tolerances.dart';
import 'package:p2p/src/presentation/p2p_formats.dart';
import 'package:p2p/src/presentation/take_order_cubit.dart';
import 'package:p2p/src/ui/search_order_dialog.dart';
import 'package:p2p/src/ui/take_order_section.dart';
import 'package:p2p/src/ui/take_read_dialog.dart';
import 'package:p2p/src/ui/trade/trade_screen.dart';
import 'package:p2p/src/ui/unlisted_order_screen.dart';
import 'package:p2p/src/ui/widgets/moved_tap_guard.dart';
import 'package:p2p/src/ui/widgets/offer_row.dart';
import 'package:p2p/src/ui/widgets/price_check_lines.dart';
import 'package:p2p/src/ui/widgets/store_token_dialog.dart';
import 'package:p2p/testing.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/harness.dart';
import 'support/lean_confirmation.dart' show loadAppFont;
import 'support/signed_bodies.dart';
import 'support/trade_harness.dart' show HarnessKeys, TradeHarness, tradeKey;
import 'support/words_whole.dart' show rateUnitsCut;

/// The owner's payment rule on the order page, before the take (#249, slice 4; design note `docs/design/phase-3-taken-order-price-check.md` § 3, first row, § 8 point 4; option B decided on 2026-11-24, the alert only), on the app's real composition (`P2pFeature().route` over `setUpP2pForTesting`) by the user's gestures, in English and in French, for a taker buyer and a taker seller, from the book and from an order reached by its URL (#245).
///
/// The order's coordinator is played by `ScriptedCoordinator` (never a real one): 100 USD at +3.5 %, its sats at its price set per test (134,834 when its price without the premium is the Bull wallet's, 71,657 USD/BTC; 112,362 for a price 20 % higher, 168,543 for one 20 % lower); the other coordinators' books are empty. The wallet is `FakeP2pWalletPort`, its price the test's; nothing is ever paid.
const _net = RobosatsNetwork.testnet;

/// The Bull wallet's price of the tests.
const _bull = 71657.0;

/// temple's requests to [temple]; the other coordinators' books empty and their `/api/info/` their own; with [bookWithout] temple's book leaves the order out, which is then reached by its URL.
final class _Coordinators implements CoordinatorTransport {
  final ScriptedCoordinator temple;
  final bool bookWithout;
  final Map<String, ScriptedCoordinator> _others = {};

  _Coordinators(this.temple, {this.bookWithout = false});

  static CoordinatorResponse _empty() => CoordinatorResponse(
    statusCode: 404,
    headers: const {'content-type': 'application/json'},
    body: utf8.encode(
      jsonEncode({'not_found': 'No orders found, be the first to make one'}),
    ),
  );

  @override
  Future<Result<CoordinatorResponse, CoordinatorTransportFailure>> send(
    CoordinatorRequest request,
  ) async {
    final alias = _aliasOf(request.url.host);
    final book = request.url.path.startsWith('/api/book');
    if (alias == temple.coordinator.shortAlias) {
      if (bookWithout && book) return Ok(_empty());
      return temple.send(request);
    }
    if (book) return Ok(_empty());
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

final class _Journey {
  final WidgetTester tester;
  final ScriptedCoordinator coordinator;
  final FakeP2pWalletPort wallet;
  final void Function(Duration) advance;
  final Locale locale;
  final int sats;

  _Journey(
    this.tester,
    this.coordinator,
    this.wallet,
    this.advance,
    this.locale,
    this.sats,
  );

  P2pLocalizations get l10n => lookupP2pLocalizations(locale);

  P2pFormats get formats => P2pFormats(l10n);

  /// The bodies of the takes, as sent, oldest first.
  List<String> get takes => [
    for (final request in coordinator.requests)
      if (request.method == CoordinatorHttpMethod.post &&
          request.url.path == '/api/order/')
        unsignedBodyOf(request.body),
  ];

  Future<void> waitFor(Finder finder, {int seconds = 60}) async {
    for (var i = 0; i < seconds * 4; i++) {
      if (finder.evaluate().isNotEmpty) return;
      advance(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));
    }
    fail('never shown: $finder');
  }

  Future<void> tap(Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pump();
    await tester.tap(finder);
    await tester.pump();
  }

  /// A taker buyer takes the sell order, a seller ([seller]) the buy order; [sats], the order's sats at the coordinator's price; [currency], the order's (1, USD; 7, CHF, which the Bull wallet does not price); [rate], the Bull wallet's price; [byUrl], the order left out of the book.
  static Future<_Journey> start(
    WidgetTester tester,
    Locale locale, {
    bool seller = false,
    int sats = 134834,
    int currency = 1,
    P2pWalletBitcoinRate? rate,
    bool byUrl = false,
    int? explicit,
  }) async {
    tester.view
      ..physicalSize = const Size(390 * 3, 3200 * 3)
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    FakeSecureStoragePlatform().install();
    var clock = DateTime.utc(2026, 11, 20, 9);
    final coordinator =
        ScriptedCoordinator(
            network: _net,
            robots: TradeHarness.robotsOf(_net),
            clock: () => clock,
            orderType: seller ? 0 : 1,
          )
          ..currency = currency
          ..premium = 3.5
          ..satoshisNow = sats
          ..price = double.parse((1e10 / sats).toStringAsPrecision(5))
          ..explicitSatoshis = explicit;
    final wallet = FakeP2pWalletPort(Ok(Sats.fromInt(5000000)))
      ..rate = rate ?? P2pWalletRateRead(_bull);
    final locator = GetIt.asNewInstance();
    addTearDown(locator.reset);
    final tor = StreamController<P2pTorState>.broadcast();
    addTearDown(tor.close);
    setUpP2pForTesting(
      locator,
      transport: _Coordinators(coordinator, bookWithout: byUrl),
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
    final journey = _Journey(
      tester,
      coordinator,
      wallet,
      (by) => clock = clock.add(by),
      locale,
      sats,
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
    return journey;
  }

  /// The order's page: tapped in the book, or reached by its URL (« Search », its URL, « Search »), the robot reading it then; nothing of the Bull wallet's price read either way.
  Future<void> open({required bool byUrl}) async {
    if (byUrl) {
      await tap(find.text(l10n.p2pCommonSearch));
      await settle(tester);
      final dialog = find.byType(SearchOrderDialog);
      final host = Uri.parse(
        coordinator.coordinator.origins(_net).onion ?? '',
      ).host;
      await tester.enterText(
        find.descendant(of: dialog, matching: find.byType(TextField)),
        'http://$host/order/temple/42',
      );
      await tap(
        find.descendant(of: dialog, matching: find.text(l10n.p2pCommonSearch)),
      );
      await waitFor(find.text(l10n.p2pTakeOrder));
      expect(find.byType(UnlistedOrderScreen), findsOneWidget);
    } else {
      await waitFor(find.byType(OfferRow));
      await tap(find.byType(OfferRow).first);
      await settle(tester);
      await waitFor(find.text(l10n.p2pTakeOrder));
    }
    await settle(tester);
    expect(wallet.ratesAsked, isEmpty, reason: 'nothing read at the opening');
  }

  /// The dialog shown before the take when there is something to read (#319).
  Finder get dialog => find.byType(TakeReadDialog);

  /// « Take Order »: the robot reads the order and the Bull wallet's price is compared with it; then the dialog when there is something to read, else « Store your garage key » at once (the key of the tests is an external Garage Key, #318).
  Future<void> prepare() async {
    await tap(find.text(l10n.p2pTakeOrder));
    for (var i = 0; i < 240; i++) {
      if (dialog.evaluate().isNotEmpty ||
          find.byType(StoreTokenDialog).evaluate().isNotEmpty ||
          find.byType(TradeScreen).evaluate().isNotEmpty) {
        break;
      }
      advance(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));
    }
    await settle(tester);
  }

  /// [prepare] in a zone of the test's, which receives what the take's cubit reports to its zone from then on, as the app's zone does (#270): the [wallet]'s `rateError` only, which the list returned collects, whenever it is thrown; anything else fails the test.
  Future<List<(Object, StackTrace)>> prepareReporting() async {
    final reported = <(Object, StackTrace)>[];
    final done = Completer<void>();
    runZonedGuarded(
      () async {
        await prepare();
        done.complete();
      },
      (error, stack) {
        if (identical(error, wallet.rateError)) {
          reported.add((error, stack));
        } else if (!done.isCompleted) {
          done.completeError(error, stack);
        } else {
          Zone.root.handleUncaughtError(error, stack);
        }
      },
    );
    await done.future;
    return reported;
  }

  Finder get continueButton => find.byKey(TakeReadDialog.continueButton);

  /// « Continue » of the dialog, when there is one, then « Done »: the trade's screen.
  Future<void> send() async {
    if (dialog.evaluate().isNotEmpty) {
      await tap(continueButton);
      await settle(tester);
    }
    // « Done » of « Store your garage key » once its guard is over (#330, security review of PR 336, C1).
    await tester.pump(MovedTapGuard.afterMove);
    await tap(find.text(l10n.p2pCommonDone));
    await settle(tester);
    await waitFor(find.byType(TradeScreen));
  }

  Finder get alert => find.byKey(TakeReadDialog.priceAlert);

  /// The comparison of the page for [sats] at the Bull wallet's price of the tests.
  MakePriceCompared compared() => switch (MakePriceCheck.of(
    currency: some(RobosatsCurrency.fromId(1)),
    coordinatorPrice: 1e10 / sats / 1.035,
    wallet: P2pWalletRateRead(_bull),
  )) {
    final MakePriceCompared compared => compared,
    final other => throw StateError('not compared: $other'),
  };

  /// The texts of the comparison's lines, joined.
  String lines() => [
    for (final text in tester.widgetList<Text>(
      find.descendant(of: alert, matching: find.byType(Text)),
    ))
      text.data ?? '',
  ].join(' | ');

  /// The colour of the comparison's line that says [text].
  Color? colorOf(String text) {
    final found = find.descendant(of: alert, matching: find.text(text));
    expect(found, findsOneWidget);
    return tester.widget<Text>(found).style?.color;
  }

  /// « Price not usable », its sentence and, once opened, its explanation, all in the red of « Price against you », the strongest alert of the dialog, never the orange of « Price not checked » (#270, Q9, decided on 2026-12-11).
  Future<void> expectUnusableInRed() async {
    final colors = tester.element(alert).bull;
    expect(colors.error, isNot(colors.warning));
    for (final text in [
      l10n.p2pTakePriceUnusable,
      l10n.p2pTakePriceUnusableLine,
    ]) {
      expect(colorOf(text), colors.error, reason: text);
    }
    await tap(link);
    expect(
      colorOf(l10n.p2pTakePriceUnusableDetail),
      colors.error,
      reason: 'its explanation',
    );
    await tap(link);
    expectFolded(l10n.p2pTakePriceUnusableDetail);
    await tester.pump(MovedTapGuard.afterMove);
  }

  /// No line of the comparison, never a reassuring one.
  void expectNothing() {
    expect(alert, findsNothing);
    for (final text in [
      l10n.p2pTakePriceAgainst,
      l10n.p2pTakePriceFarBelow,
      l10n.p2pTakePriceUnverified,
      l10n.p2pTakePriceUnusable,
      l10n.p2pPayoutBreakdownGap,
      l10n.p2pPayoutBreakdownGapNotPriced,
      l10n.p2pPayoutBreakdownSmallGap,
    ]) {
      expect(find.text(text), findsNothing);
    }
  }

  /// After « Retry » brought a price within the threshold to a dialog opened for « Price not checked » alone: no alert, only the gap to the Bull price, the dialog still waiting for « Continue » (review of #319, C2).
  void expectGapOnly() {
    expect(alert, findsNothing);
    for (final text in [
      l10n.p2pTakePriceAgainst,
      l10n.p2pTakePriceFarBelow,
      l10n.p2pTakePriceUnverified,
      l10n.p2pPayoutBreakdownGapNotPriced,
    ]) {
      expect(find.text(text), findsNothing);
    }
    expect(find.byKey(PriceCheckLines.gapRow), findsOneWidget);
    expect(dialog, findsOneWidget);
  }

  /// The red alert's explanation, behind « Show details ».
  String get redDetail =>
      l10n.p2pTakePriceDetail(formats.threshold(TradeTolerances.walletRateGap));

  /// The red alert in two lines, its bold line ([farBelow] for a buyer and a price far below), the gap with its sign, the two prices without the premium, then « Show details » just under them, its explanation folded (#270).
  void expectRed({bool farBelow = false}) {
    final check = compared();
    expect(
      lines(),
      [
        farBelow ? l10n.p2pTakePriceFarBelow : l10n.p2pTakePriceAgainst,
        formats.gap(check.gapHundredths),
        P2pFormats.rateUnitWhole(
          l10n.p2pTakePriceFigures(
            formats.orderRate(_bull),
            'USD',
            formats.orderRate(1e10 / sats / 1.035),
          ),
        ),
        l10n.p2pDetailShow,
      ].join(' | '),
    );
    expectFolded(redDetail);
    expect(
      tester.widget<Icon>(
        find.descendant(
          of: find.byKey(PriceCheckLines.alertRow),
          matching: find.byType(Icon),
        ),
      ),
      isA<Icon>().having((i) => i.icon, 'icon', Icons.warning_amber_rounded),
    );
  }

  /// « Show details » / « Hide details » of the alert.
  Finder get toggle => find.byKey(TakeReadDialog.priceDetailToggle);

  /// The link itself, its button: at the start of its line in the dialog (review of #319, R3), so that a tap is aimed at it, not at the middle of the line (`toggle` spans the line).
  Finder get link =>
      find.descendant(of: toggle, matching: find.byType(TextButton));

  /// The alert's explanation [detail] folded: « Show details » in the alert's frame, under its lines, said folded to a screen reader; the explanation nowhere.
  void expectFolded(String detail) {
    expect(
      find.descendant(of: alert, matching: toggle),
      findsOneWidget,
      reason: 'the link in the alert\'s frame',
    );
    expect(find.text(l10n.p2pDetailShow), findsOneWidget);
    expect(find.text(l10n.p2pDetailHide), findsNothing);
    expect(find.text(detail), findsNothing);
    expect(find.byKey(PriceCheckLines.explanationLine), findsNothing);
    expect(
      tester.getSemantics(toggle),
      isSemantics(
        label: l10n.p2pDetailShow,
        isButton: true,
        hasExpandedState: true,
        isExpanded: false,
        hasTapAction: true,
        hasEnabledState: true,
        isEnabled: true,
        isFocusable: true,
      ),
    );
  }

  /// The alert's explanation [detail] open under « Hide details », the last line of the alert's frame, said open to a screen reader.
  void expectOpen(String detail) {
    expect(lines(), endsWith('${l10n.p2pDetailHide} | $detail'));
    expect(find.byKey(PriceCheckLines.explanationLine), findsOneWidget);
    expect(
      tester.getTopLeft(find.byKey(PriceCheckLines.explanationLine)).dy,
      greaterThanOrEqualTo(tester.getBottomLeft(toggle).dy),
      reason: 'the detail opens under the link',
    );
    expect(
      tester.getSemantics(toggle),
      isSemantics(
        label: l10n.p2pDetailHide,
        isButton: true,
        hasExpandedState: true,
        isExpanded: true,
        hasTapAction: true,
        hasEnabledState: true,
        isEnabled: true,
        isFocusable: true,
      ),
    );
  }

  /// The alert's explanation [detail] opened by a tap on « Show details », then folded by a tap on « Hide details »: neither tap opens « Store your garage key » nor sends anything, and « Continue », moved by each, ignores a tap at once; then it goes on, once the delay of its guard is over.
  Future<void> openAndFold(String detail) async {
    expectFolded(detail);
    final folded = lines();
    expect(folded, endsWith(' | ${l10n.p2pDetailShow}'));
    // The alert's own lines, drawn the same whether the detail is open or not.
    final alertLines = folded.substring(
      0,
      folded.length - ' | ${l10n.p2pDetailShow}'.length,
    );
    await tap(link);
    expectOpen(detail);
    expect(lines(), '$alertLines | ${l10n.p2pDetailHide} | $detail');
    expect(find.byType(StoreTokenDialog), findsNothing);
    // The detail opened under the link moved « Continue » down: a tap at once was aimed at what stood there.
    await tap(continueButton);
    expect(find.byType(StoreTokenDialog), findsNothing);
    await tester.pump(MovedTapGuard.afterMove);
    await tap(link);
    expectFolded(detail);
    expect(lines(), folded);
    expect(find.byType(StoreTokenDialog), findsNothing);
    await tap(continueButton);
    expect(find.byType(StoreTokenDialog), findsNothing);
    expect(takes, isEmpty);
    await tester.pump(MovedTapGuard.afterMove);
  }

  Future<void> close() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester);
    await tester.pump(const Duration(seconds: 61));
  }
}

T some<T>(T? value) => value ?? (throw StateError('missing'));

void main() {
  for (final locale in const [Locale('en'), Locale('fr')]) {
    final code = locale.languageCode;

    group('the order page before the take, $code', () {
      for (final byUrl in const [false, true]) {
        final from = byUrl ? 'by its URL' : 'from the book';

        for (final seller in const [false, true]) {
          final who = seller ? 'a taker seller' : 'a taker buyer';

          testWidgets(
            '$who, $from, the coordinator\'s price that of the Bull wallet: nothing shown, one read at « Take Order », the take sent on the terms compared',
            (tester) async {
              final journey = await _Journey.start(
                tester,
                locale,
                seller: seller,
                byUrl: byUrl,
              );
              await journey.open(byUrl: byUrl);
              await journey.prepare();
              expect(journey.wallet.ratesAsked, hasLength(1));
              expect(journey.wallet.ratesAsked.single.$2.code, 'USD');
              journey.expectNothing();
              await journey.send();
              // Not compared again at the confirmation: the take is the one of the read compared.
              expect(journey.wallet.ratesAsked, hasLength(1));
              expect(journey.takes, ['{"action":"take","amount":0}']);
              await journey.close();
            },
          );

          testWidgets(
            '$who, $from, the coordinator\'s price 20 % above the Bull wallet\'s: ${seller ? 'nothing (fewer sats to lock)' : 'the red alert « against you »'}; « Continue » offered',
            (tester) async {
              final journey = await _Journey.start(
                tester,
                locale,
                seller: seller,
                sats: 112362,
                byUrl: byUrl,
              );
              await journey.open(byUrl: byUrl);
              await journey.prepare();
              if (seller) {
                journey.expectNothing();
              } else {
                journey.expectRed();
              }
              // Never a lock: « Continue » and « Done » take it.
              await tester.pump(MovedTapGuard.afterMove);
              await journey.send();
              expect(journey.takes, hasLength(1));
              await journey.close();
            },
          );

          testWidgets(
            '$who, $from, the coordinator\'s price 20 % below the Bull wallet\'s: the red alert ${seller ? '« against you »' : '« far below the Bull price »'}',
            (tester) async {
              final journey = await _Journey.start(
                tester,
                locale,
                seller: seller,
                sats: 168543,
                byUrl: byUrl,
              );
              await journey.open(byUrl: byUrl);
              await journey.prepare();
              journey.expectRed(farBelow: !seller);
              await tester.pump(MovedTapGuard.afterMove);
              await journey.send();
              expect(journey.takes, hasLength(1));
              await journey.close();
            },
          );
        }
      }

      testWidgets(
        '« Take Order » stays busy while the Bull wallet\'s price is read: no dialog, no reminder, nothing sent; its verdict, the red alert, then opens the dialog',
        (tester) async {
          final journey = await _Journey.start(tester, locale, sats: 112362);
          final held = journey.wallet.rateHeld = Completer();
          await journey.open(byUrl: false);
          await journey.tap(find.text(journey.l10n.p2pTakeOrder));
          for (var i = 0; i < 40; i++) {
            journey.advance(const Duration(milliseconds: 250));
            await tester.pump(const Duration(milliseconds: 250));
          }
          expect(journey.wallet.ratesAsked, hasLength(1));
          expect(journey.dialog, findsNothing);
          expect(find.byType(StoreTokenDialog), findsNothing);
          expect(journey.takes, isEmpty);
          final cubit = BlocProvider.of<TakeOrderCubit>(
            tester.element(find.byType(TakeOrderSection)),
          );
          expect(cubit.state, isA<TakePreparing>());
          held.complete();
          await settle(tester);
          expect(journey.dialog, findsOneWidget);
          journey.expectRed();
          expect(journey.takes, isEmpty);
          await journey.close();
        },
      );

      testWidgets(
        'an order priced in sats whose robot\'s read gives no price and a premium of 39.55 % where the book said 3.5 %: the dialog says « The order changed. » with the premium from 3.5 % to 39.55 %; nothing is compared beyond the threshold; « Continue » goes on (#319)',
        (tester) async {
          // 100 USD for 100,000 sats: 100,000 USD/BTC, 39.55 % above the Bull wallet's 71,657; without that premium, 71,659: within the threshold.
          final journey = await _Journey.start(
            tester,
            locale,
            sats: 100000,
            explicit: 100000,
          );
          journey.coordinator.robotView
            ..['price_now'] = null
            ..['premium_now'] = 39.55;
          await journey.open(byUrl: false);
          await journey.prepare();
          final l10n = journey.l10n;
          final formats = journey.formats;
          // The dialog says it: « The order changed. », then the premium, from the book's to the read's.
          expect(journey.dialog, findsOneWidget);
          expect(find.text(l10n.p2pTakeBeforeTitle), findsOneWidget);
          expect(find.text(l10n.p2pTakeOrderChangedRead), findsOneWidget);
          expect(
            find.descendant(
              of: find.byKey(TakeReadDialog.changeBlock),
              matching: find.text(l10n.p2pBookColumnPremium),
            ),
            findsOneWidget,
          );
          expect(
            find.text(formats.premium(some(Premium.tryCreate(3.5)))),
            findsOneWidget,
          );
          expect(
            find.text(formats.premium(some(Premium.tryCreate(39.55)))),
            findsOneWidget,
          );
          expect(
            tester.getTopLeft(find.text(l10n.p2pTakeOrderChangedRead)).dy,
            lessThan(tester.getTopLeft(journey.continueButton).dy),
          );
          journey.expectNothing();
          await tester.pump(MovedTapGuard.afterMove);
          await journey.send();
          expect(journey.takes, hasLength(1));
          await journey.close();
        },
      );

      testWidgets(
        'a premium of −100 %: « Price not usable », its own sentence saying not to take the order, without « Retry » (reading again would change nothing), its explanation behind « Show details »; the Bull wallet\'s price never read; « Continue » still goes on (#270, Q9)',
        (tester) async {
          // An order priced in sats whose robot's read gives a premium of −100 %: its coordinator's price without the premium has no figure.
          final journey = await _Journey.start(
            tester,
            locale,
            sats: 100000,
            explicit: 100000,
          );
          journey.coordinator.robotView
            ..['price_now'] = null
            ..['premium_now'] = -100;
          await journey.open(byUrl: false);
          await journey.prepare();
          final l10n = journey.l10n;
          expect(journey.dialog, findsOneWidget);
          expect(
            journey.lines(),
            [
              l10n.p2pTakePriceUnusable,
              l10n.p2pTakePriceUnusableLine,
              l10n.p2pDetailShow,
            ].join(' | '),
          );
          expect(find.byKey(PriceCheckLines.retryButton), findsNothing);
          expect(find.text(l10n.p2pCommonRetry), findsNothing);
          expect(find.text(l10n.p2pTakePriceUnverified), findsNothing);
          expect(
            find.text(l10n.p2pPayoutBreakdownUnverifiedLine),
            findsNothing,
          );
          expect(journey.wallet.ratesAsked, isEmpty);
          // Its explanation folded, opened and folded again by taps that never open the take.
          await journey.openAndFold(l10n.p2pTakePriceUnusableDetail);
          await journey.expectUnusableInRed();
          // The premium moved from the book's: « The order changed. » too.
          expect(find.text(l10n.p2pTakeOrderChangedRead), findsOneWidget);
          // Never a lock: « Continue » goes on.
          await journey.send();
          expect(journey.takes, hasLength(1));
          expect(journey.wallet.ratesAsked, isEmpty);
          await journey.close();
        },
      );

      testWidgets(
        'a price out of bounds at an ordinary premium: « Price not usable » as for a premium of −100 %, in red, without « Retry »; the Bull wallet\'s price never read; « Continue » still goes on (#270, Q9)',
        (tester) async {
          // The robot's read gives 0.00000001 for the order's sats: a price of about 0.00001 per bitcoin, below the lowest a coordinator can give (`TradePriceBounds.lowest`).
          final journey = await _Journey.start(tester, locale);
          journey.coordinator.robotView['amount'] = '0.00000001';
          await journey.open(byUrl: false);
          await journey.prepare();
          final l10n = journey.l10n;
          expect(journey.dialog, findsOneWidget);
          expect(
            journey.lines(),
            [
              l10n.p2pTakePriceUnusable,
              l10n.p2pTakePriceUnusableLine,
              l10n.p2pDetailShow,
            ].join(' | '),
          );
          expect(find.byKey(PriceCheckLines.retryButton), findsNothing);
          expect(find.text(l10n.p2pCommonRetry), findsNothing);
          expect(find.text(l10n.p2pTakePriceUnverified), findsNothing);
          expect(journey.wallet.ratesAsked, isEmpty);
          await journey.expectUnusableInRed();
          // Never a lock: « Continue » goes on.
          await journey.send();
          expect(journey.takes, hasLength(1));
          expect(journey.wallet.ratesAsked, isEmpty);
          await journey.close();
        },
      );

      testWidgets(
        'an honest order priced in sats: nothing to read, no dialog, no « The order changed. »; the take goes on (#319)',
        (tester) async {
          final journey = await _Journey.start(
            tester,
            locale,
            sats: 134834,
            explicit: 134834,
          );
          await journey.open(byUrl: false);
          await journey.prepare();
          // Nothing to read: no dialog, the reminder of the external key at once.
          expect(journey.dialog, findsNothing);
          expect(find.byType(StoreTokenDialog), findsOneWidget);
          journey.expectNothing();
          await journey.send();
          expect(journey.takes, hasLength(1));
          await journey.close();
        },
      );

      testWidgets(
        'an order public again, taken from its trade screen: compared as from the book and by its URL at its « Take Order », from the read the book\'s page made less than 3 minutes before (#270)',
        (tester) async {
          final journey = await _Journey.start(tester, locale, sats: 112362);
          final l10n = journey.l10n;
          await journey.open(byUrl: false);
          await journey.prepare();
          journey.expectRed();
          await tester.pump(MovedTapGuard.afterMove);
          await journey.send();
          expect(journey.wallet.ratesAsked, hasLength(1));
          // The taker gone, the order is public again: its trade screen offers « Take Order », read anew by a fresh robot.
          journey.coordinator.backToPublic();
          await journey.waitFor(find.text(l10n.p2pTakeOrder));
          expect(find.byType(TradeScreen), findsOneWidget);
          expect(journey.alert, findsNothing);
          expect(journey.wallet.ratesAsked, hasLength(1));
          await journey.prepare();
          // One read for the whole feature: the trade screen's take compares from the book's page's (#270).
          expect(journey.wallet.ratesAsked, hasLength(1));
          journey.expectRed();
          await journey.close();
        },
      );

      testWidgets(
        'one read of the Bull wallet\'s price for the whole feature (#270): the order\'s page left and opened again, « Take Order » within 3 minutes compares from the read made, the red alert again; 3 minutes after that read, it reads anew',
        (tester) async {
          final journey = await _Journey.start(tester, locale, sats: 112362);
          final l10n = journey.l10n;
          // « Go back » of the dialog, the page left, then opened again from the book and « Take Order ».
          Future<void> takeAgain() async {
            await journey.tap(
              find.descendant(
                of: journey.dialog,
                matching: find.text(l10n.p2pCommonGoBack),
              ),
            );
            await settle(tester);
            expect(journey.dialog, findsNothing);
            GoRouter.of(tester.element(find.byType(TakeOrderSection))).pop();
            for (
              var i = 0;
              i < 20 && find.byType(TakeOrderSection).evaluate().isNotEmpty;
              i++
            ) {
              await settle(tester);
            }
            expect(find.byType(TakeOrderSection), findsNothing);
            await journey.waitFor(find.byType(OfferRow));
            await journey.tap(find.byType(OfferRow).first);
            await settle(tester);
            await journey.waitFor(find.text(l10n.p2pTakeOrder));
            await journey.prepare();
          }

          await journey.open(byUrl: false);
          await journey.prepare();
          journey.expectRed();
          expect(journey.wallet.ratesAsked, hasLength(1));
          await takeAgain();
          journey.expectRed();
          expect(journey.wallet.ratesAsked, hasLength(1));
          journey.advance(const Duration(minutes: 3));
          await takeAgain();
          journey.expectRed();
          expect(journey.wallet.ratesAsked, hasLength(2));
          expect(journey.takes, isEmpty);
          await journey.close();
        },
      );

      testWidgets(
        'the Bull wallet\'s price unreadable: « Price not checked » in orange with « Retry », in two lines, its explanation behind « Show details »; « Retry » reads again, the alert gone within the threshold',
        (tester) async {
          final journey = await _Journey.start(
            tester,
            locale,
            rate: const P2pWalletRateUnavailable(),
          );
          final l10n = journey.l10n;
          await journey.open(byUrl: false);
          await journey.prepare();
          expect(
            journey.lines(),
            [
              l10n.p2pTakePriceUnverified,
              l10n.p2pCommonRetry,
              l10n.p2pPayoutBreakdownUnverifiedLine,
              l10n.p2pDetailShow,
            ].join(' | '),
          );
          journey.expectFolded(l10n.p2pTakePriceUnverifiedDetail);
          expect(
            tester
                .widget<Text>(find.text(l10n.p2pPayoutBreakdownUnverifiedLine))
                .style
                ?.color,
            Theme.of(
              tester.element(journey.alert),
            ).extension<BullTheme>()?.warning,
          );
          journey.wallet.rate = P2pWalletRateRead(_bull);
          await journey.tap(find.byKey(PriceCheckLines.retryButton));
          await settle(tester);
          expect(journey.wallet.ratesAsked, hasLength(2));
          journey.expectGapOnly();
          await tester.pump(MovedTapGuard.afterMove);
          await journey.send();
          await journey.close();
        },
      );

      for (final (name, sats, rate) in [
        ('« Price against you »', 112362, null),
        ('« Price far below the Bull price »', 168543, null),
        ('« Price not checked »', 134834, const P2pWalletRateUnavailable()),
      ]) {
        testWidgets(
          '$name: its explanation behind « Show details », opened and folded by taps that never open the take; « Continue » goes on after the delay (#270)',
          (tester) async {
            final journey = await _Journey.start(
              tester,
              locale,
              sats: sats,
              rate: rate,
            );
            final l10n = journey.l10n;
            await journey.open(byUrl: false);
            await journey.prepare();
            final detail = rate == null
                ? journey.redDetail
                : l10n.p2pTakePriceUnverifiedDetail;
            if (rate == null) {
              journey.expectRed(farBelow: sats == 168543);
            } else {
              expect(
                journey.lines(),
                [
                  l10n.p2pTakePriceUnverified,
                  l10n.p2pCommonRetry,
                  l10n.p2pPayoutBreakdownUnverifiedLine,
                  l10n.p2pDetailShow,
                ].join(' | '),
              );
            }
            // The link is not against « Continue »: at least the gap above the dialog's buttons stands between them (« Continue » above « Go back » since the security review of #319, C4; a tap after a move of either is ignored, `openAndFold`).
            expect(
              tester.getTopLeft(journey.continueButton).dy -
                  tester.getBottomLeft(journey.toggle).dy,
              greaterThanOrEqualTo(BullSpacing.lg),
            );
            await tester.pump(MovedTapGuard.afterMove);
            await journey.openAndFold(detail);
            // Opened again, then « Continue » once its guard is over: the take goes on, the detail still open.
            await journey.tap(journey.link);
            journey.expectOpen(detail);
            await tester.pump(MovedTapGuard.afterMove);
            await journey.send();
            expect(journey.takes, hasLength(1));
            await journey.close();
          },
        );
      }

      testWidgets(
        'a new alert arrives folded: « Price not checked » opened, « Retry » keeps it open while it reads, then the red alert that comes is folded; the detail never opens by itself (#270)',
        (tester) async {
          final journey = await _Journey.start(
            tester,
            locale,
            rate: const P2pWalletRateUnavailable(),
          );
          final l10n = journey.l10n;
          await journey.open(byUrl: false);
          await journey.prepare();
          await journey.tap(journey.link);
          journey.expectOpen(l10n.p2pTakePriceUnverifiedDetail);
          // The Bull wallet's price 20 % below the coordinator's: red for a buyer.
          journey.wallet.rate = P2pWalletRateRead(_bull / 1.2);
          final held = journey.wallet.rateHeld = Completer();
          await journey.tap(find.byKey(PriceCheckLines.retryButton));
          await settle(tester);
          // The same alert, read again: as the user left it.
          journey.expectOpen(l10n.p2pTakePriceUnverifiedDetail);
          held.complete();
          await settle(tester);
          expect(find.text(l10n.p2pTakePriceAgainst), findsOneWidget);
          journey.expectFolded(
            l10n.p2pTakePriceDetail(
              journey.formats.threshold(TradeTolerances.walletRateGap),
            ),
          );
          await tester.pump(const Duration(seconds: 5));
          await settle(tester);
          expect(find.text(l10n.p2pDetailShow), findsOneWidget);
          await journey.close();
        },
      );

      testWidgets(
        'a new alert arrives folded: « Price not checked » opened, « Retry » that fails again brings a new one, folded (#270)',
        (tester) async {
          final journey = await _Journey.start(
            tester,
            locale,
            rate: const P2pWalletRateUnavailable(),
          );
          final l10n = journey.l10n;
          await journey.open(byUrl: false);
          await journey.prepare();
          await journey.tap(journey.link);
          journey.expectOpen(l10n.p2pTakePriceUnverifiedDetail);
          await journey.tap(find.byKey(PriceCheckLines.retryButton));
          await settle(tester);
          expect(journey.wallet.ratesAsked, hasLength(2));
          journey.expectFolded(l10n.p2pTakePriceUnverifiedDetail);
          await journey.close();
        },
      );

      testWidgets(
        '« Retry » that fails again: « Price not checked » again with « Retry » offered, and « Continue » goes on: never a lock, as the create form (#270, Q15)',
        (tester) async {
          final journey = await _Journey.start(
            tester,
            locale,
            rate: const P2pWalletRateUnavailable(),
          );
          final l10n = journey.l10n;
          await journey.open(byUrl: false);
          await journey.prepare();
          expect(find.text(l10n.p2pTakePriceUnverified), findsOneWidget);
          await journey.tap(find.byKey(PriceCheckLines.retryButton));
          await settle(tester);
          expect(journey.wallet.ratesAsked, hasLength(2));
          // Failed again: the same alert, « Retry » offered again, « Continue » not busy.
          expect(find.text(l10n.p2pTakePriceUnverified), findsOneWidget);
          final retry = tester.widget<TextButton>(
            find.byKey(PriceCheckLines.retryButton),
          );
          expect(retry.onPressed, isNotNull);
          expect(journey.takes, isEmpty);
          await tester.pump(MovedTapGuard.afterMove);
          await journey.send();
          expect(journey.takes, hasLength(1));
          expect(journey.wallet.ratesAsked, hasLength(2));
          await journey.close();
        },
      );

      testWidgets(
        'a currency the Bull wallet does not price: the grey « not quoted » line, nothing else',
        (tester) async {
          final journey = await _Journey.start(
            tester,
            locale,
            currency: 7,
            rate: const P2pWalletRateNotPriced(),
          );
          final l10n = journey.l10n;
          await journey.open(byUrl: false);
          await journey.prepare();
          expect(
            journey.lines(),
            '${l10n.p2pPayoutBreakdownGapNotPriced} | ${l10n.p2pPayoutBreakdownNotPriced}',
          );
          expect(find.byKey(PriceCheckLines.retryButton), findsNothing);
          expect(
            find.descendant(
              of: journey.alert,
              matching: find.byIcon(Icons.warning_amber_rounded),
            ),
            findsNothing,
          );
          await journey.close();
        },
      );

      testWidgets(
        '« Take Order » waits for a currency the Bull wallet does not price: the « not quoted » line in the dialog, never after it opened',
        (tester) async {
          final journey = await _Journey.start(
            tester,
            locale,
            currency: 7,
            rate: const P2pWalletRateNotPriced(),
          );
          final held = journey.wallet.rateHeld = Completer();
          await journey.open(byUrl: false);
          await journey.tap(find.text(journey.l10n.p2pTakeOrder));
          for (var i = 0; i < 40; i++) {
            journey.advance(const Duration(milliseconds: 250));
            await tester.pump(const Duration(milliseconds: 250));
          }
          expect(journey.dialog, findsNothing);
          expect(find.byType(StoreTokenDialog), findsNothing);
          held.complete();
          await settle(tester);
          expect(journey.dialog, findsOneWidget);
          expect(
            find.text(journey.l10n.p2pPayoutBreakdownNotPriced),
            findsOneWidget,
          );
          await tester.pump(MovedTapGuard.afterMove);
          await journey.send();
          expect(journey.takes, hasLength(1));
          await journey.close();
        },
      );

      testWidgets(
        '« Retry », then « Continue » while the price is read again: « Continue » waits, busy, a tap sends nothing; back within the threshold, it goes on and the take is sent once',
        (tester) async {
          final journey = await _Journey.start(
            tester,
            locale,
            rate: const P2pWalletRateUnavailable(),
          );
          await journey.open(byUrl: false);
          await journey.prepare();
          expect(
            find.text(journey.l10n.p2pTakePriceUnverified),
            findsOneWidget,
          );
          journey.wallet.rate = P2pWalletRateRead(_bull);
          final held = journey.wallet.rateHeld = Completer();
          await journey.tap(find.byKey(PriceCheckLines.retryButton));
          await tester.pump(MovedTapGuard.afterMove);
          await journey.tap(journey.continueButton);
          await settle(tester);
          // « Continue » waits for the read « Retry » started: the dialog stays, nothing sent.
          expect(journey.dialog, findsOneWidget);
          expect(find.byType(StoreTokenDialog), findsNothing);
          held.complete();
          await settle(tester);
          journey.expectGapOnly();
          expect(journey.dialog, findsOneWidget);
          expect(journey.takes, isEmpty);
          await tester.pump(MovedTapGuard.afterMove);
          await journey.send();
          expect(journey.takes, hasLength(1));
          expect(journey.wallet.ratesAsked, hasLength(2));
          await journey.close();
        },
      );

      testWidgets(
        'a read of the Bull wallet\'s price that throws (a bug of its service): « Price not checked » with « Retry », its explanation folded; « Continue » opens « Store your garage key » and the take goes on (#270)',
        (tester) async {
          final journey = await _Journey.start(tester, locale);
          final l10n = journey.l10n;
          final bug = journey.wallet.rateError = StateError(
            'a bug of the price',
          );
          await journey.open(byUrl: false);
          final reported = await journey.prepareReporting();
          expect(journey.wallet.ratesAsked, hasLength(1));
          // Reported to the zone once, as thrown, never silenced.
          expect(reported, hasLength(1));
          expect(reported.single.$1, same(bug));
          expect(
            journey.lines(),
            [
              l10n.p2pTakePriceUnverified,
              l10n.p2pCommonRetry,
              l10n.p2pPayoutBreakdownUnverifiedLine,
              l10n.p2pDetailShow,
            ].join(' | '),
          );
          journey.expectFolded(l10n.p2pTakePriceUnverifiedDetail);
          final retry = tester.widget<TextButton>(
            find.byKey(PriceCheckLines.retryButton),
          );
          expect(retry.onPressed, isNotNull);
          await tester.pump(MovedTapGuard.afterMove);
          await journey.tap(journey.continueButton);
          await settle(tester);
          expect(find.byType(StoreTokenDialog), findsOneWidget);
          // « Done » of « Store your garage key » once its guard is over (#330, security review of PR 336, C1).
          await tester.pump(MovedTapGuard.afterMove);
          await journey.tap(find.text(l10n.p2pCommonDone));
          await journey.waitFor(find.byType(TradeScreen));
          expect(journey.takes, hasLength(1));
          await journey.close();
        },
      );

      testWidgets(
        'the red alert that « Retry » brings after the dialog opened: a tap on « Continue » at once is ignored, moved or not, the next one after the delay goes on',
        (tester) async {
          final journey = await _Journey.start(
            tester,
            locale,
            sats: 112362,
            rate: const P2pWalletRateUnavailable(),
          );
          await journey.open(byUrl: false);
          await journey.prepare();
          await tester.pump(MovedTapGuard.afterMove);
          journey.wallet.rate = P2pWalletRateRead(_bull);
          final held = journey.wallet.rateHeld = Completer();
          await journey.tap(find.byKey(PriceCheckLines.retryButton));
          await tester.pump(MovedTapGuard.afterMove);
          held.complete();
          await tester.pump();
          await tester.pump();
          expect(find.text(journey.l10n.p2pTakePriceAgainst), findsOneWidget);
          // A new comparison arms the guard, whether its lines moved « Continue » or not (in French the two alerts take the same room): a tap at once was aimed at what stood there before, nothing opens.
          await tester.tap(journey.continueButton);
          await tester.pump();
          expect(find.byType(StoreTokenDialog), findsNothing);
          expect(journey.dialog, findsOneWidget);
          await tester.pump(MovedTapGuard.afterMove);
          await tester.tap(journey.continueButton);
          await settle(tester);
          expect(find.byType(StoreTokenDialog), findsOneWidget);
          await journey.close();
        },
      );

      testWidgets(
        'the dialog just opened: a tap on « Continue » at once is ignored (a tap repeated as it opens), the next one after the delay goes on',
        (tester) async {
          final journey = await _Journey.start(tester, locale, sats: 112362);
          await journey.open(byUrl: false);
          await journey.tap(find.text(journey.l10n.p2pTakeOrder));
          await journey.waitFor(journey.continueButton);
          await tester.pump();
          await tester.tap(journey.continueButton);
          await tester.pump();
          expect(find.byType(StoreTokenDialog), findsNothing);
          expect(journey.dialog, findsOneWidget);
          await tester.pump(MovedTapGuard.afterMove);
          await tester.tap(journey.continueButton);
          await settle(tester);
          expect(find.byType(StoreTokenDialog), findsOneWidget);
          await journey.close();
        },
      );

      testWidgets(
        'on a phone of 320 points, at the text size ×1, ×2 and ×3: the alerts and their explanation opened cut nothing in the dialog; « Show details » reached',
        (tester) async {
          await loadAppFont();
          final journey = await _Journey.start(tester, locale, sats: 168543);
          await journey.open(byUrl: false);
          await journey.prepare();
          expect(journey.alert, findsOneWidget);
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          tester.view
            ..physicalSize = const Size(320 * 3, 6000 * 3)
            ..devicePixelRatio = 3;
          for (final scale in const [1.0, 2.0, 3.0]) {
            tester.platformDispatcher.textScaleFactorTestValue = scale;
            await tester.pump();
            _expectNothingCut(tester, journey.alert, 'red ×$scale');
            _expectNothingCut(tester, journey.dialog, 'dialog ×$scale');
            // « USD/BTC » of the figures' line never cut at its slash (#270).
            expect(
              rateUnitsCut(
                tester,
                paragraphs: find.descendant(
                  of: journey.dialog,
                  matching: find.byType(RichText),
                ),
              ),
              isEmpty,
              reason: 'red ×$scale',
            );
            await _expectDetailReachable(
              journey,
              journey.redDetail,
              'red ×$scale',
            );
          }
          await journey.close();
        },
      );

      testWidgets(
        'on a phone of 320 points, at the text size ×1, ×2 and ×3: « Price not checked », « Retry » and the explanation opened cut nothing; « Show details » reached',
        (tester) async {
          await loadAppFont();
          final journey = await _Journey.start(
            tester,
            locale,
            rate: const P2pWalletRateUnavailable(),
          );
          await journey.open(byUrl: false);
          await journey.prepare();
          expect(
            find.text(journey.l10n.p2pTakePriceUnverified),
            findsOneWidget,
          );
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          tester.view
            ..physicalSize = const Size(320 * 3, 6000 * 3)
            ..devicePixelRatio = 3;
          for (final scale in const [1.0, 2.0, 3.0]) {
            tester.platformDispatcher.textScaleFactorTestValue = scale;
            await tester.pump();
            _expectNothingCut(tester, journey.alert, 'unverified ×$scale');
            expect(find.byKey(PriceCheckLines.retryButton), findsOneWidget);
            await _expectDetailReachable(
              journey,
              journey.l10n.p2pTakePriceUnverifiedDetail,
              'unverified ×$scale',
            );
          }
          await journey.close();
        },
      );
    });
  }

  // Follow-ups of #270, #273 and #283: « Show details » with a large text, and « The order changed. » for its two causes at once.
  for (final locale in const [Locale('en'), Locale('fr')]) {
    final code = locale.languageCode;

    group('the order page with a large text, $code', () {
      testWidgets(
        'at 320 and 360 points, at the text size ×1, ×2 and ×3: « Show details » and « Hide details » keep the same place and size, a target of at least 44 points, their words whole; two quick taps at the same place open then fold the explanation, and never reach « Continue » (review of #276, R3)',
        (tester) async {
          await loadAppFont();
          final journey = await _Journey.start(tester, locale, sats: 112362);
          await journey.open(byUrl: false);
          await journey.prepare();
          journey.expectRed();
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          final button = find.descendant(
            of: journey.toggle,
            matching: find.byType(TextButton),
          );
          for (final width in const [320.0, 360.0]) {
            for (final scale in const [1.0, 2.0, 3.0]) {
              final reason = '$width points ×$scale';
              // Tall enough for the page not to scroll: a fold at the page's end moves the link with the page (#270, left as it is).
              tester.view.physicalSize = Size(width * 3, 6000 * 3);
              tester.platformDispatcher.textScaleFactorTestValue = scale;
              await tester.pump();
              await tester.ensureVisible(journey.toggle);
              await tester.pump();
              journey.expectFolded(journey.redDetail);
              _expectNothingCut(tester, journey.toggle, '$reason, folded');
              final folded = tester.getRect(button);
              expect(
                folded.width >= 44 && folded.height >= 44,
                isTrue,
                reason: '$reason: $folded',
              );
              final finger = folded.center;
              await tester.tapAt(finger);
              await tester.pump(const Duration(milliseconds: 100));
              journey.expectOpen(journey.redDetail);
              _expectNothingCut(tester, journey.toggle, '$reason, open');
              final open = tester.getRect(button);
              _expectSameRoom(open, folded, finger, scale, reason);
              await tester.tapAt(finger);
              await tester.pump(const Duration(milliseconds: 100));
              journey.expectFolded(journey.redDetail);
              expect(tester.getRect(button), folded, reason: reason);
              expect(find.byType(StoreTokenDialog), findsNothing);
              expect(journey.takes, isEmpty);
              await tester.pump(MovedTapGuard.afterMove);
            }
          }
          await journey.close();
        },
      );

      testWidgets(
        'an order priced in sats whose premium read moved from the book\'s, found changed again at « Done » (its description): « The order changed. » is said in the dialog, then once more in a dialog over the new read, never sent by itself',
        (tester) async {
          await loadAppFont();
          final journey = await _Journey.start(
            tester,
            locale,
            sats: 100000,
            explicit: 100000,
          );
          journey.coordinator.robotView
            ..['price_now'] = null
            ..['premium_now'] = 39.55;
          await journey.open(byUrl: false);
          await journey.prepare();
          final said = find.text(journey.l10n.p2pTakeOrderChangedRead);
          // The first cause alone: the premium read moved, said in the dialog.
          expect(said, findsOneWidget);
          await tester.pump(MovedTapGuard.afterMove);
          await journey.tap(journey.continueButton);
          await settle(tester);
          expect(find.byType(StoreTokenDialog), findsOneWidget);
          // The second cause: the robot's read at « Done » finds another description.
          journey.coordinator.description = 'Revolut only.';
          // « Done » of « Store your garage key » once its guard is over (#330, security review of PR 336, C1).
          await tester.pump(MovedTapGuard.afterMove);
          await journey.tap(find.text(journey.l10n.p2pCommonDone));
          await settle(tester);
          await journey.waitFor(find.text('Revolut only.'));
          await settle(tester);
          expect(journey.takes, isEmpty);
          expect(find.byType(TradeScreen), findsNothing);
          expect(
            BlocProvider.of<TakeOrderCubit>(
              tester.element(find.byType(TakeOrderSection)),
            ).state,
            isA<TakeReady>().having((s) => s.changed, 'found changed', isTrue),
          );
          // Said once, over the new description, in the dialog again.
          expect(said, findsOneWidget);
          expect(journey.dialog, findsOneWidget);
          expect(
            tester.getTopLeft(said).dy,
            lessThan(tester.getTopLeft(find.text('Revolut only.')).dy),
          );
          await journey.close();
        },
      );
    });
  }
}

/// « Show details » of the alert reached by a tap at the text size set: the explanation [detail] opened cuts nothing, then is folded again.
Future<void> _expectDetailReachable(
  _Journey journey,
  String detail,
  String reason,
) async {
  final tester = journey.tester;
  await tester.ensureVisible(journey.toggle);
  await tester.pump();
  final link = journey.link;
  expect(link.hitTestable(), findsOneWidget, reason: reason);
  await tester.tap(link);
  await tester.pump();
  journey.expectOpen(detail);
  _expectNothingCut(tester, journey.alert, '$reason, opened');
  await journey.tap(link);
  journey.expectFolded(detail);
  expect(find.byType(StoreTokenDialog), findsNothing, reason: reason);
}

/// « Show details » and « Hide details » at the same place: with a text larger than normal, exactly the same room; at the normal size, as before the follow-ups of #270, #273 and #283, the same top and height, each word its own width, the finger on both.
void _expectSameRoom(
  Rect now,
  Rect folded,
  Offset finger,
  double scale,
  String reason,
) {
  if (scale > 1) {
    expect(now, folded, reason: '$reason: the link kept its room');
  } else {
    expect((now.top, now.height), (folded.top, folded.height), reason: reason);
    expect(now.contains(finger), isTrue, reason: '$reason: $now');
  }
}

/// Nothing overflows under [scope], no paragraph exceeds its lines, and no line breaks between two letters (as `LeanConfirmation.expectNothingCut` checks the confirmations).
void _expectNothingCut(WidgetTester tester, Finder scope, String reason) {
  expect(tester.takeException(), isNull, reason: reason);
  for (final paragraph in tester.renderObjectList<RenderParagraph>(
    find.descendant(of: scope, matching: find.byType(RichText)),
  )) {
    expect(paragraph.didExceedMaxLines, isFalse, reason: reason);
    final text = paragraph.text.toPlainText();
    final painter = TextPainter(
      text: paragraph.text,
      textDirection: paragraph.textDirection,
      textAlign: paragraph.textAlign,
      textScaler: paragraph.textScaler,
      maxLines: paragraph.maxLines,
      strutStyle: paragraph.strutStyle,
      textWidthBasis: paragraph.textWidthBasis,
    )..layout(maxWidth: paragraph.size.width);
    var offset = 0;
    while (offset < text.length) {
      final end = painter.getLineBoundary(TextPosition(offset: offset)).end;
      if (end <= offset) break;
      if (end < text.length) {
        expect(
          _letter(text[end - 1]) && _letter(text[end]),
          isFalse,
          reason: '$reason: a word cut in « $text » at $end',
        );
      }
      offset = end;
    }
    painter.dispose();
  }
}

bool _letter(String char) =>
    RegExp(r'[\p{L}\p{N}]', unicode: true).hasMatch(char);
