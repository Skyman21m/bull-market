import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/repositories/garage_key_repository.dart';
import 'package:p2p/src/domain/repositories/robot_binding_repository.dart';
import 'package:p2p/src/presentation/p2p_formats.dart';
import 'package:p2p/src/ui/bond_waiting_card.dart';
import 'package:p2p/src/ui/book_view.dart';
import 'package:p2p/src/ui/order_details_screen.dart';
import 'package:p2p/src/ui/trade/trade_screen.dart';
import 'package:p2p/src/ui/widgets/moved_tap_guard.dart';
import 'package:p2p/src/ui/widgets/offer_row.dart';
import 'package:p2p/src/ui/widgets/store_token_dialog.dart';
import 'package:p2p/src/ui/widgets/trade_button.dart';
import 'package:p2p/src/ui/widgets/word_fit_text.dart';
import 'package:p2p/testing.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/harness.dart';
import 'support/signed_bodies.dart';
import 'support/trade_harness.dart' show HarnessKeys, TradeHarness, tradeKey;

/// The card above the book while a trade taken here waits for its bond (#346, decided on 2026-12-02 on mock-ups), on the app's real composition (`P2pFeature().route` over `setUpP2pForTesting`), the coordinator scripted, never a real one.
///
/// The take of #341: sent, then its page left by the system's back while its answer comes; the trade is recorded at its bond, its screen never opens, the user is on the book. The card says so: « Taker bond », the time left as the trade screen counts it down, « Active order #42 · Temple of Sats »; a tap opens the trade. It goes once the bond locked (a read of the trade stored) or its time is over, and asks nothing of any coordinator meanwhile.
///
/// Nothing is paid; the key is the test key of the trade harness (`tradeKey`), imported as the external Garage Key.
const _net = RobosatsNetwork.testnet;

/// The Bull wallet's price, the coordinator's without its premium: nothing to say of the price.
const _bull = 71657.0;

/// temple's requests to [temple], every request counted; the other coordinators' books empty and their `/api/info/` their own.
final class _Coordinators implements CoordinatorTransport {
  final ScriptedCoordinator temple;
  final Map<String, ScriptedCoordinator> _others = {};

  /// Every request sent to any coordinator, in order.
  final List<CoordinatorRequest> all = [];

  _Coordinators(this.temple);

  @override
  Future<Result<CoordinatorResponse, CoordinatorTransportFailure>> send(
    CoordinatorRequest request,
  ) async {
    all.add(request);
    final alias = _aliasOf(request.url.host);
    final book = request.url.path.startsWith('/api/book');
    if (alias == temple.coordinator.shortAlias) return temple.send(request);
    if (book) {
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
      clock: () => DateTime.utc(2026, 12, 2, 9),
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

/// The app over the scripted coordinator, on the book.
final class _App {
  final WidgetTester tester;
  final ScriptedCoordinator coordinator;
  final _Coordinators transport;
  final P2pLocalizations l10n;
  final DateTime Function() clock;
  final void Function(Duration) advance;

  _App(
    this.tester,
    this.coordinator,
    this.transport,
    this.l10n,
    this.clock,
    this.advance,
  );

  Completer<void> _gate = Completer();

  Finder get card => find.byKey(BondWaitingCard.cardKey);

  Finder get takeOrder => find
      .ancestor(
        of: find.text(l10n.p2pTakeOrder),
        matching: find.byType(TradeButton),
      )
      .first;

  /// The bodies of the takes sent, oldest first.
  List<String> get takes => [
    for (final request in coordinator.requests)
      if (request.method == CoordinatorHttpMethod.post &&
          request.url.path == '/api/order/')
        unsignedBodyOf(request.body),
  ].where((body) => body.contains('"take"')).toList();

  /// The robot of the key that holds the pre-take.
  RobotIdentity get preTaker =>
      TradeHarness.robotsOf(_net).firstWhere(coordinator.holdsPreTake);

  /// The deadline the coordinator gave the pre-take, read from its order as its robot reads it: the trade screen counts it down.
  P2pFormats get formats => P2pFormats(l10n);

  Future<void> pass(Duration by) async {
    advance(by);
    await tester.pump(by);
  }

  Future<void> waitFor(Finder finder) async {
    for (var i = 0; i < 240; i++) {
      if (finder.evaluate().isNotEmpty) return;
      await pass(const Duration(milliseconds: 250));
    }
    fail('never shown: $finder');
  }

  void hold() {
    _gate = Completer();
    coordinator.hold = _gate.future;
  }

  Future<void> letGo() async {
    final passing = _gate;
    hold();
    passing.complete();
    await pass(const Duration(milliseconds: 50));
  }

  Future<void> release() async {
    coordinator.hold = null;
    if (!_gate.isCompleted) _gate.complete();
    await pass(const Duration(milliseconds: 50));
  }

  /// The texts of the card, in order.
  List<String> cardTexts() => [
    for (final element
        in find
            .descendant(of: card, matching: find.byType(WordFitText))
            .evaluate())
      (element.widget as WordFitText).text,
  ];

  /// The order of the book opened, « Take Order » pressed with nothing to read, « Done » of « Store your garage key »: the take sent, held at the coordinator; then the system's back while it is answered (#341). The trade is recorded at its bond; its screen never opens.
  Future<void> takeAndLeave() async {
    await waitFor(find.byType(OfferRow));
    await tester.tap(find.byType(OfferRow).first);
    await settle(tester);
    // « Take Order » at the foot of the order's page, a lazy list: the page scrolled to it.
    await waitFor(find.byType(OrderDetailsScreen));
    final page = find
        .descendant(
          of: find.byType(OrderDetailsScreen),
          matching: find.byType(Scrollable),
        )
        .first;
    for (
      var i = 0;
      i < 80 && find.text(l10n.p2pTakeOrder).evaluate().isEmpty;
      i++
    ) {
      await tester.drag(page, const Offset(0, -300));
      await pass(const Duration(milliseconds: 250));
    }
    await tester.ensureVisible(takeOrder);
    await settle(tester);
    await tester.tap(takeOrder);
    await waitFor(find.byType(StoreTokenDialog));
    await pass(MovedTapGuard.afterMove + const Duration(milliseconds: 50));
    hold();
    await tester.tap(find.text(l10n.p2pCommonDone));
    await pass(const Duration(milliseconds: 50));
    for (var i = 0; i < 80 && takes.isEmpty; i++) {
      await letGo();
    }
    expect(takes, hasLength(1));
    // The take is at the coordinator: the system's back, then its answer let go while the page goes out.
    await tester.binding.handlePopRoute();
    await tester.pump();
    await release();
    for (var i = 0; i < 40 && card.evaluate().isEmpty; i++) {
      await pass(const Duration(milliseconds: 250));
    }
    // The page's way out over.
    for (var i = 0; i < 4; i++) {
      await pass(const Duration(milliseconds: 250));
    }
    expect(find.byType(OrderDetailsScreen), findsNothing);
    expect(find.byType(TradeScreen), findsNothing);
    expect(coordinator.holdsPreTake(preTaker), isTrue);
  }

  static Future<_App> start(
    WidgetTester tester,
    Locale locale, {
    Size size = const Size(390, 844),
    double scale = 1,
  }) async {
    tester.view
      ..physicalSize = size * 3
      ..devicePixelRatio = 3;
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    FakeSecureStoragePlatform().install();
    var clock = DateTime.utc(2026, 12, 2, 9);
    final coordinator =
        ScriptedCoordinator(
            network: _net,
            robots: TradeHarness.robotsOf(_net),
            clock: () => clock,
          )
          ..currency = 1
          ..premium = 3.5
          ..satoshisNow = 134834
          ..price = double.parse((1e10 / 134834).toStringAsPrecision(5))
          ..description = null;
    final transport = _Coordinators(coordinator);
    final wallet = FakeP2pWalletPort(Ok(Sats.fromInt(5000000)))
      ..rate = P2pWalletRateRead(_bull);
    final locator = GetIt.asNewInstance();
    addTearDown(locator.reset);
    final tor = StreamController<P2pTorState>.broadcast();
    addTearDown(tor.close);
    setUpP2pForTesting(
      locator,
      transport: transport,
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
    await tester.runAsync(() async {
      expect(
        await locator<GarageKeyRepository>().import(_net, tradeKey),
        isA<Ok>(),
      );
      expect(
        await locator<RobotBindingRepository>().recordGeneratedKey(
          _net,
          fingerprint,
        ),
        isA<Ok>(),
      );
    });
    await tester.pumpWidget(routerHarness(router, locale: locale));
    tor.add(P2pTorState.ready);
    await settle(tester);
    await settle(tester);
    return _App(
      tester,
      coordinator,
      transport,
      lookupP2pLocalizations(locale),
      () => clock,
      (by) => clock = clock.add(by),
    );
  }

  Future<void> close() async {
    await release();
    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester);
    await tester.pump(const Duration(seconds: 61));
  }
}

void main() {
  for (final locale in const [Locale('en'), Locale('fr')]) {
    final code = locale.languageCode;

    group('$code, the card of a bond that waits (#346)', () {
      testWidgets(
        'a take sent from a page left: the book shows the card, with the title of the taker bond, the time left of the trade screen, the order and its coordinator, and no amount; nothing is asked of a coordinator while it shows; a tap opens the trade, whose « Order » tab counts down the same time; the trade screen left, the card again; the bond locked and read, no card',
        (tester) async {
          final app = await _App.start(tester, locale);
          await app.takeAndLeave();
          final l10n = app.l10n;
          expect(app.card, findsOneWidget);
          // The deadline: the coordinator's pre-take, as the trade's stored trail holds it.
          final robot = app.preTaker;
          final temple = Federation.robosats.byAlias('temple');
          final where = l10n.p2pBookBondWaitingOrder(
            l10n.p2pRobotActiveOrder('${app.coordinator.orderId}'),
            temple?.longAlias ?? 'temple',
          );
          final texts = app.cardTexts();
          debugPrint('CARD $code: $texts');
          expect(texts.first, l10n.p2pTakerBond);
          expect(texts.last, where);
          expect(texts, hasLength(3));
          // No amount: the device holds no bond invoice, and the card reads none (the bond screen's title comes from its read).
          final bond = app.coordinator.bondOf(robot)?.facts.amount;
          expect(bond, isNotNull);
          final sats = app.formats.sats(bond?.value.toInt() ?? 0);
          for (final text in texts) {
            expect(text.contains(sats), isFalse, reason: text);
          }
          expect(
            find.descendant(
              of: app.card,
              matching: find.textContaining(l10n.p2pTradeTitleLockBond(sats)),
            ),
            findsNothing,
          );

          // Ticking, nothing asked of any coordinator: 30 s on the book.
          final before = app.transport.all.length;
          final first = texts[1];
          for (var i = 0; i < 30; i++) {
            await app.pass(const Duration(seconds: 1));
          }
          expect(app.transport.all.length, before);
          final later = app.cardTexts()[1];
          expect(later, isNot(first));
          debugPrint('CARD $code: $first, 30 s later $later');

          // A tap opens the trade, the app's clock still: its « Order » tab counts down the time the card showed.
          await tester.tap(app.card);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          final title = find.textContaining(l10n.p2pTradeTitleLockBond(sats));
          for (var i = 0; i < 40 && title.evaluate().isEmpty; i++) {
            await tester.pump(const Duration(milliseconds: 250));
          }
          expect(find.byType(TradeScreen), findsOneWidget);
          expect(title, findsOneWidget);
          await tester.tap(
            find
                .descendant(
                  of: find.byType(TradeScreen),
                  matching: find.text(l10n.p2pNavOrder),
                )
                .last,
          );
          await tester.pump(const Duration(milliseconds: 100));
          await tester.pump(const Duration(milliseconds: 100));
          expect(
            find.descendant(
              of: find.byType(TradeScreen),
              matching: find.text(later),
            ),
            findsOneWidget,
          );

          // The trade screen left, its bond still waiting: the card again.
          GoRouter.of(tester.element(find.byType(TradeScreen))).pop();
          await settle(tester);
          expect(find.byType(TradeScreen), findsNothing);
          expect(app.card, findsOneWidget);

          // Opened again, the bond locks; the trade's read stores it: back on the book, no card, nothing asked for it.
          await tester.tap(app.card);
          await settle(tester);
          app.coordinator.lockBond(robot);
          final locked = find.text(l10n.p2pTradeBondLocked);
          for (var i = 0; i < 120 && locked.evaluate().isEmpty; i++) {
            await app.pass(const Duration(milliseconds: 250));
          }
          expect(locked, findsOneWidget);
          await app.pass(const Duration(seconds: 1));
          GoRouter.of(tester.element(find.byType(TradeScreen))).pop();
          await settle(tester);
          expect(find.byType(OfferRow), findsWidgets);
          expect(app.card, findsNothing);
          final after = app.transport.all.length;
          for (var i = 0; i < 10; i++) {
            await app.pass(const Duration(seconds: 1));
          }
          expect(app.card, findsNothing);
          expect(app.transport.all.length, after);
          await app.close();
        },
      );

      testWidgets(
        'the time over: the card goes by itself at zero, the tab not left, and does not come back; nothing asked of any coordinator',
        (tester) async {
          final app = await _App.start(tester, locale);
          await app.takeAndLeave();
          expect(app.card, findsOneWidget);
          final before = app.transport.all.length;
          // The pre-take lasts 190 s from its take: well before its end, the card; then none.
          var shown = 0;
          var gone = false;
          for (var i = 0; i < 200; i++) {
            await app.pass(const Duration(seconds: 1));
            if (app.card.evaluate().isNotEmpty) {
              expect(gone, isFalse, reason: 'back after it went, at $i s');
              shown++;
              // Never at zero.
              expect(
                app.cardTexts()[1],
                isNot(app.formats.countdown(Duration.zero)),
              );
            } else {
              gone = true;
            }
          }
          debugPrint('TIME $code: shown $shown s more, then gone');
          expect(gone, isTrue);
          expect(shown, greaterThan(150));
          expect(app.transport.all.length, before);
          // Still none, long after.
          await app.pass(const Duration(minutes: 5));
          expect(app.card, findsNothing);
          await app.close();
        },
      );

      testWidgets('no trade waits: no card, nothing asked', (tester) async {
        final app = await _App.start(tester, locale);
        await app.waitFor(find.byType(OfferRow));
        expect(app.card, findsNothing);
        expect(find.byType(BondWaitingCard), findsOneWidget);
        final before = app.transport.all.length;
        for (var i = 0; i < 30; i++) {
          await app.pass(const Duration(seconds: 1));
        }
        expect(app.card, findsNothing);
        expect(app.transport.all.length, before);
        await app.close();
      });

      testWidgets(
        'a screen reader reads the card as one button: its title, the time left, then the order',
        (tester) async {
          final semantics = tester.ensureSemantics();
          final app = await _App.start(tester, locale);
          await app.takeAndLeave();
          final texts = app.cardTexts();
          final node = tester.getSemantics(app.card);
          debugPrint(
            'SEMANTICS $code: ${node.getSemanticsData().label.replaceAll('\n', ' / ')}',
          );
          expect(
            node,
            isSemantics(
              label: texts.join('\n'),
              isButton: true,
              hasTapAction: true,
            ),
          );
          await app.close();
          semantics.dispose();
        },
      );

      testWidgets('on the « Garage », no card; back on « Offers », the card', (
        tester,
      ) async {
        final app = await _App.start(tester, locale);
        await app.takeAndLeave();
        expect(app.card, findsOneWidget);
        await tester.tap(find.text(app.l10n.p2pNavGarage));
        await settle(tester);
        expect(app.card, findsNothing);
        await tester.tap(find.text(app.l10n.p2pNavOffers));
        await settle(tester);
        expect(app.card, findsOneWidget);
        await app.close();
      });
    });
  }

  // A small phone, the text ×3, in French: nothing overflows, the card moves the book down and covers none of it, and the book stays usable under it: an order opened from it.
  testWidgets(
    'fr, 320 × 568, the text ×3: the card above the book, nothing overflows, the book usable under it',
    (tester) async {
      const locale = Locale('fr');
      final app = await _App.start(tester, locale);
      await app.takeAndLeave();
      tester.view.physicalSize = const Size(320, 568) * 3;
      tester.platformDispatcher.textScaleFactorTestValue = 3;
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(app.card, findsOneWidget);
      final card = tester.getRect(app.card);
      final screen = Offset.zero & const Size(320, 568);
      final books = find.descendant(
        of: find.byType(BookView),
        matching: find.byType(Scrollable),
      );
      final book = tester.getRect(books.first);
      debugPrint('SMALL: card $card, book $book, texts ${app.cardTexts()}');
      expect(screen.contains(card.topLeft), isTrue);
      expect(card.right, lessThanOrEqualTo(320));
      expect(card.bottom, lessThanOrEqualTo(book.top));
      expect(book.height, greaterThan(0));
      // At most half the room under the entries: its content scrolls inside its frame, the title first.
      final room = tester.getRect(find.byType(BookView)).bottom - card.top;
      expect(card.height, lessThanOrEqualTo(room / 2 + 1));
      expect(
        tester.getRect(find.text(app.l10n.p2pTakerBond)).top,
        greaterThanOrEqualTo(card.top),
      );
      // An order of the book, scrolled into the book's view under the card, and opened by a tap on its part in view.
      Rect? inView() {
        final rows = find.byType(OfferRow);
        for (var k = 0; k < rows.evaluate().length; k++) {
          final part = tester.getRect(rows.at(k)).intersect(book);
          if (part.width > 0 && part.height > 4) return part;
        }
        return null;
      }

      for (var i = 0; i < 60 && inView() == null; i++) {
        await tester.drag(books.first, const Offset(0, -40));
        await settle(tester);
      }
      final part = inView();
      debugPrint('SMALL: an order in view at $part');
      expect(part, isNotNull);
      if (part != null) {
        expect(part.top, greaterThanOrEqualTo(card.bottom));
        await tester.tapAt(part.center);
      }
      await settle(tester);
      expect(find.byType(OrderDetailsScreen), findsOneWidget);
      await app.close();
    },
  );
}
