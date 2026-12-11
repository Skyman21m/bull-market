import 'dart:async';
import 'dart:convert';

import 'package:bull_ui/bull_ui.dart' show BullTopBar;
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/repositories/garage_key_repository.dart';
import 'package:p2p/src/domain/repositories/robot_binding_repository.dart';
import 'package:p2p/src/p2p_router.dart';
import 'package:p2p/src/presentation/trade_cubit.dart';
import 'package:p2p/src/ui/location_map_dialog.dart';
import 'package:p2p/src/ui/unlisted_order_screen.dart';
import 'package:p2p/src/ui/search_order_dialog.dart';
import 'package:p2p/src/ui/take_read_dialog.dart';
import 'package:p2p/src/ui/widgets/moved_tap_guard.dart';
import 'package:p2p/src/ui/take_steps_card.dart';
import 'package:p2p/src/ui/trade/trade_screen.dart';
import 'package:p2p/src/ui/widgets/map_tiles_controls.dart';
import 'package:p2p/src/ui/widgets/trade_button.dart';
import 'package:p2p/testing.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/harness.dart';
import 'support/map_tiles.dart';
import 'support/take_steps.dart';
import 'support/signed_bodies.dart';
import 'support/trade_harness.dart' show HarnessKeys, TradeHarness, tradeKey;

/// A password-protected order taken on the app's real composition (`P2pFeature().route` over `setUpP2pForTesting`) by the user's gestures (#245), in English and in French: « Search order » with its URL, the page its robot reads, « Password », « Take Order », « Done »; a wrong password, then the right one; the map of the order's place from the « Order » tab (#262), and from the page of a public order before the take (#395).
///
/// The order's coordinator is played by [ScriptedCoordinator] (never a real one), which leaves the protected order out of its book, hides its description and place from a robot that takes no part, and refuses a wrong password with error 1045, as the reference does; the other coordinators' books are empty. The password is a test text, never anyone's. Nothing is paid.
const _net = RobosatsNetwork.testnet;

/// A password of the tests.
const _password = 'a test password';

/// Its SHA-256 in lowercase hexadecimal, computed apart (`hashlib.sha256(b'a test password').hexdigest()`).
const _passwordHash =
    '7c8c067cf46835b89fb83f6e9f1faab5bfadabd658aba621d7ecd6b36534d6f8';

/// temple's requests to [temple]; the other coordinators' books empty and their `/api/info/` their own.
final class _Coordinators implements CoordinatorTransport {
  final ScriptedCoordinator temple;
  final Map<String, ScriptedCoordinator> _others = {};

  /// Whether temple's book leaves the order out, as a book read before the order was made.
  final bool bookWithout;

  _Coordinators(this.temple, {this.bookWithout = false});

  @override
  Future<Result<CoordinatorResponse, CoordinatorTransportFailure>> send(
    CoordinatorRequest request,
  ) async {
    final alias = _aliasOf(request.url.host);
    if (alias == temple.coordinator.shortAlias) {
      // An order made after the book was read: its coordinator's book, read when the tab opened, did not hold it.
      if (bookWithout && request.url.path.startsWith('/api/book')) {
        return Ok(
          CoordinatorResponse(
            statusCode: 404,
            headers: const {'content-type': 'application/json'},
            body: utf8.encode(jsonEncode({'not_found': 'No orders found'})),
          ),
        );
      }
      return temple.send(request);
    }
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

final class _Journey {
  final WidgetTester tester;
  final ScriptedCoordinator coordinator;
  final void Function(Duration) advance;
  final Locale locale;

  /// The tile provider of the test, for the map of the order's place (#262): never a request, never a real tile.
  final FakeMapTiles tiles;

  _Journey(
    this.tester,
    this.coordinator,
    this.advance,
    this.locale,
    this.tiles,
  );

  P2pLocalizations get l10n => lookupP2pLocalizations(locale);

  Finder get passwordField => find.byWidgetPredicate(
    (widget) => widget is TextField && widget.obscureText,
  );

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

  /// [password] `null`: a public order made after the book was read, which the book in memory does not hold; [taken]: an order already taken by another robot; [method], the order's payment method, « Cash F2F » for a protected order and « Revolut Instant SEPA » for a public one unless given.
  static Future<_Journey> start(
    WidgetTester tester,
    Locale locale, {
    String? password = _password,
    bool taken = false,
    String? method,
    bool tradesUnreadable = false,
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
            password: password,
          )
          ..description = 'Cash in hand, near the station.'
          ..meetingPoint = (45.76, 4.83)
          // « Cash F2F » for the protected order, as the reference shows the place only for it (`OrderDetails/index.tsx:409`).
          ..paymentMethod =
              method ??
              (password == null ? 'Revolut Instant SEPA' : 'Cash F2F');
    if (taken) coordinator.takenByAnother();
    final locator = GetIt.asNewInstance();
    addTearDown(locator.reset);
    final tor = StreamController<P2pTorState>.broadcast();
    addTearDown(tor.close);
    final tiles = FakeMapTiles();
    setUpP2pForTesting(
      locator,
      transport: _Coordinators(coordinator, bookWithout: password == null),
      torStates: () => tor.stream,
      clock: () => clock,
      garageKeys: Secrets(scratchDirectory: () async => '.').garageKeys(),
      robotKeys: HarnessKeys(),
      bolt11Decoder: coordinator.decoder,
      tiles: tiles,
    );
    final router = GoRouter(
      initialLocation: P2pFeature.path,
      routes: [const P2pFeature().route(locator, network: (_) => _net)],
    );
    final journey = _Journey(
      tester,
      coordinator,
      (by) => clock = clock.add(by),
      locale,
      tiles,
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
    // The trades' records that cannot be read, the Garage Key still stored (#260): the table out of reach, every read of it failing.
    if (tradesUnreadable) {
      await tester.runAsync(
        () => locator<P2pDatabase>().customStatement(
          'ALTER TABLE trades RENAME TO trades_out_of_reach',
        ),
      );
    }
    await tester.pumpWidget(routerHarness(router, locale: locale));
    tor.add(P2pTorState.ready);
    await settle(tester);
    await settle(tester);
    return journey;
  }

  /// « Search », the order's URL, « Search »: the order's page, read by its robot, until [shown].
  Future<void> searchOrder({Finder? shown}) async {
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
    await waitFor(shown ?? passwordField);
    await settle(tester);
  }

  /// « Take Order », then « Done »: for a [protected] order nothing to read (its description is hidden from a robot that takes no part in it), so « Store your garage key » at once, no dialog (#319); otherwise through the dialog before the take when there is one.
  Future<void> take({bool protected = true}) async {
    await tap(find.text(l10n.p2pTakeOrder));
    if (protected) {
      await waitFor(find.text(l10n.p2pCommonDone));
      await settle(tester);
      // Nothing to read: no dialog before the take was ever shown (functional review of #319, R4).
      expect(find.byType(TakeReadDialog), findsNothing);
      // The steps in place of « Take Order » while « Store your garage key » waits, the order read (#330); « Password » above them, locked.
      expect(find.byType(TakeStepsCard), findsOneWidget);
      expect(find.text(l10n.p2pTakeOrder), findsNothing);
      expect(tester.widget<TextField>(passwordField).enabled, isFalse);
    } else {
      // A public order shows its description to the robot: the dialog before the take, then « Store your garage key ».
      await passReadStep(
        tester,
        find.text(l10n.p2pCommonDone),
        advance: advance,
      );
    }
    // « Done » of « Store your garage key » once its guard is over (#330, security review of PR 336, C1).
    await tester.pump(MovedTapGuard.afterMove);
    await tap(find.text(l10n.p2pCommonDone));
    await settle(tester);
  }

  Future<void> close() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester);
    await tester.pump(const Duration(seconds: 61));
  }
}

void main() {
  for (final (locale, wrong, missing) in [
    (const Locale('en'), 'Wrong password', 'Enter the order\'s password.'),
    (
      const Locale('fr'),
      'Mot de passe incorrect',
      'Saisissez le mot de passe de l’ordre.',
    ),
  ]) {
    group('a protected order taken by its URL (#245), ${locale.languageCode}', () {
      testWidgets(
        'its page as its robot read it, « Password » above « Take Order »; empty, nothing starts; wrong, the coordinator\'s refusal and nothing taken; right, the trade, the take carrying the SHA-256 only',
        (tester) async {
          final journey = await _Journey.start(tester, locale);
          final l10n = journey.l10n;
          await journey.searchOrder();

          // The page of the order, its robot's read: no book listed it.
          expect(find.byType(UnlistedOrderScreen), findsOneWidget);
          expect(find.text('# 42'), findsOneWidget);
          expect(find.text(l10n.p2pMakePassword), findsOneWidget);
          expect(find.text(l10n.p2pTakeProtectedHidden), findsOneWidget);
          // Typed hidden, and nothing of it learnt, suggested or corrected by the keyboard.
          final field = tester.widget<TextField>(journey.passwordField);
          expect(field.obscureText, isTrue);
          expect(field.autocorrect, isFalse);
          expect(field.enableSuggestions, isFalse);
          expect(field.enableIMEPersonalizedLearning, isFalse);
          // Its description hidden from a robot that takes no part.
          expect(find.text('Cash in hand, near the station.'), findsNothing);
          // And its place (`api/views.py:294-298`): no row, no map button before the take, although the order is paid in cash face to face (#395).
          expect(find.text(l10n.p2pTradeMeetingPoint), findsNothing);
          expect(find.byTooltip(l10n.p2pTradeMeetingPoint), findsNothing);
          expect(find.text('45.76, 4.83'), findsNothing);
          expect(journey.takes, isEmpty);

          // Empty: nothing starts, and the reason under the button.
          final before = List.of(journey.coordinator.received);
          await journey.tap(find.text(l10n.p2pTakeOrder));
          await settle(tester);
          expect(find.text(missing), findsOneWidget);
          expect(journey.coordinator.received, before);

          // A wrong password: refused by the coordinator, nothing taken, the field kept to be corrected.
          await tester.enterText(journey.passwordField, 'not the password');
          await settle(tester);
          expect(find.text(missing), findsNothing);
          await journey.take();
          await journey.waitFor(find.text(wrong));
          expect(find.byType(TradeScreen), findsNothing);
          expect(journey.takes, hasLength(1));
          expect(journey.takes.single, isNot(contains('not the password')));
          expect(
            TradeHarness.robotsOf(_net).where(journey.coordinator.holdsPreTake),
            isEmpty,
          );
          expect(find.text(l10n.p2pTakeOrder), findsOneWidget);

          // The right one: the trade, its take carrying the hash only.
          await tester.enterText(journey.passwordField, _password);
          await settle(tester);
          await journey.take();
          await journey.waitFor(find.byType(TradeScreen));
          expect(journey.takes, hasLength(2));
          expect(
            journey.takes.last,
            '{"action":"take","password":"$_passwordHash","amount":0}',
          );
          expect(journey.takes.join(), isNot(contains(_password)));
          expect(
            TradeHarness.robotsOf(_net).where(journey.coordinator.holdsPreTake),
            hasLength(1),
          );

          // The description and the place, given now that the robot takes part, on the « Order » tab.
          await journey.tap(find.text(l10n.p2pNavOrder).last);
          await settle(tester);
          await journey.waitFor(find.text('Cash in hand, near the station.'));
          expect(find.text(l10n.p2pTradeMeetingPoint), findsOneWidget);
          expect(find.text('45.76, 4.83'), findsOneWidget);
          expect(
            find.text(l10n.p2pTradeMeetingPointApproximate),
            findsOneWidget,
          );
          // The reference's map button beside the payment methods (#262): the map of the place, read-only, its tiles from the composition's provider once acknowledged.
          await journey.tap(find.byTooltip(l10n.p2pTradeMeetingPoint));
          await settle(tester);
          final map = find.byType(LocationMapDialog);
          expect(tester.widget<LocationMapDialog>(map).readOnly, isTrue);
          expect(
            find.descendant(of: map, matching: find.text(l10n.p2pBookViewMap)),
            findsOneWidget,
          );
          expect(journey.tiles.sessions, isEmpty);
          await tester.tap(
            find.descendant(
              of: find.byType(MapTilesSwitch),
              matching: find.byType(Switch),
            ),
          );
          await settle(tester);
          await tester.tap(find.text(l10n.p2pMapTilesAcknowledged));
          await settle(tester);
          expect(journey.tiles.sessions, hasLength(1));
          await tester.tap(
            find.descendant(
              of: map,
              matching: find.widgetWithText(TradeButton, l10n.p2pMapTilesClose),
            ),
          );
          await settle(tester);
          expect(map, findsNothing);
          expect(journey.tiles.sessions.single.closed, isTrue);

          // The trade left with the tiles on, then opened again (#262, review C2): a new page starts off and asks the reference's dialog again, nothing asked meanwhile, as a new `OrderPage` mounts a new `OrderDetails`.
          final trade = find.byType(TradeScreen);
          final record = tester.element(trade).read<TradeCubit>().state.record;
          final router = GoRouter.of(tester.element(trade));
          await journey.tap(
            find
                .descendant(
                  of: find.byType(BullTopBar),
                  matching: find.byType(IconButton),
                )
                .first,
          );
          await settle(tester);
          expect(trade, findsNothing);
          unawaited(
            router.pushNamed(
              P2pRouter.tradeName,
              extra: P2pTradeRouteArgs(record),
            ),
          );
          await journey.waitFor(trade);
          await settle(tester);
          await journey.tap(find.text(l10n.p2pNavOrder).last);
          await settle(tester);
          await journey.waitFor(find.byTooltip(l10n.p2pTradeMeetingPoint));
          await journey.tap(find.byTooltip(l10n.p2pTradeMeetingPoint));
          await settle(tester);
          final toggle = find.descendant(
            of: find.byType(MapTilesSwitch),
            matching: find.byType(Switch),
          );
          expect(tester.widget<Switch>(toggle).value, isFalse);
          expect(journey.tiles.sessions, hasLength(1));
          await tester.tap(toggle);
          await settle(tester);
          expect(find.text(l10n.p2pMapTilesTitle), findsOneWidget);
          await tester.tap(find.text(l10n.p2pMapTilesClose).last);
          await settle(tester);
          expect(find.text(l10n.p2pMapTilesTitle), findsNothing);
          expect(tester.widget<Switch>(toggle).value, isFalse);
          expect(journey.tiles.sessions, hasLength(1));
          await journey.close();
        },
      );
    });

    group(
      'an order reached by its URL that the book in memory does not hold (#245), ${locale.languageCode}',
      () {
        testWidgets(
          'a public order made after the book was read: its page with no « Password », taken with every comparison, its description on the « Order » tab, no place without « Cash F2F »',
          (tester) async {
            final journey = await _Journey.start(
              tester,
              locale,
              password: null,
            );
            final l10n = journey.l10n;
            await journey.searchOrder(shown: find.text(l10n.p2pTakeOrder));
            expect(find.byType(UnlistedOrderScreen), findsOneWidget);
            expect(journey.passwordField, findsNothing);
            expect(find.text(l10n.p2pMakePassword), findsNothing);
            expect(find.text(l10n.p2pTakeProtectedHidden), findsNothing);
            expect(find.text(l10n.p2pOrderNotAvailable), findsNothing);
            await journey.take(protected: false);
            await journey.waitFor(find.byType(TradeScreen));
            expect(journey.takes, ['{"action":"take","amount":0}']);
            await journey.tap(find.text(l10n.p2pNavOrder).last);
            await settle(tester);
            await journey.waitFor(find.text('Cash in hand, near the station.'));
            expect(find.text(l10n.p2pTradeMeetingPoint), findsNothing);
            await journey.close();
          },
        );

        testWidgets(
          'a public « Cash F2F » order made after the book was read: its page as its robot read it shows the place, whose map opens read-only before the take, its tiles from the composition\'s provider once acknowledged (#395)',
          (tester) async {
            final journey = await _Journey.start(
              tester,
              locale,
              password: null,
              method: 'Cash F2F',
            );
            final l10n = journey.l10n;
            await journey.searchOrder(shown: find.text(l10n.p2pTakeOrder));
            expect(find.byType(UnlistedOrderScreen), findsOneWidget);
            expect(find.text(l10n.p2pTradeMeetingPoint), findsOneWidget);
            expect(find.text('45.76, 4.83'), findsOneWidget);
            expect(
              find.text(l10n.p2pTradeMeetingPointApproximate),
              findsOneWidget,
            );
            await journey.tap(find.byTooltip(l10n.p2pTradeMeetingPoint));
            await settle(tester);
            final map = find.byType(LocationMapDialog);
            expect(tester.widget<LocationMapDialog>(map).readOnly, isTrue);
            expect(journey.tiles.sessions, isEmpty);
            await tester.tap(
              find.descendant(
                of: find.byType(MapTilesSwitch),
                matching: find.byType(Switch),
              ),
            );
            await settle(tester);
            expect(journey.tiles.sessions, isEmpty);
            await tester.tap(find.text(l10n.p2pMapTilesAcknowledged));
            await settle(tester);
            expect(journey.tiles.sessions, hasLength(1));
            await tester.tap(
              find.descendant(
                of: map,
                matching: find.widgetWithText(
                  TradeButton,
                  l10n.p2pMapTilesClose,
                ),
              ),
            );
            await settle(tester);
            expect(map, findsNothing);
            expect(journey.tiles.sessions.single.closed, isTrue);
            expect(journey.takes, isEmpty);
            await journey.close();
          },
        );

        testWidgets(
          'an order a coordinator shows to a robot that takes no part although it is no longer public: « This order is not available », nothing to take',
          (tester) async {
            final journey = await _Journey.start(
              tester,
              locale,
              password: null,
            );
            // The reference answers 1044 there (`api/views.py:265-271`); a coordinator that shows the order at 6 all the same is not believed.
            journey.coordinator.robotView['status'] = 6;
            final l10n = journey.l10n;
            await journey.searchOrder(
              shown: find.text(l10n.p2pOrderNotAvailable),
            );
            final page = find.byType(UnlistedOrderScreen);
            expect(
              find.descendant(of: page, matching: find.text(l10n.p2pTakeOrder)),
              findsNothing,
            );
            expect(journey.takes, isEmpty);
            await journey.close();
          },
        );

        testWidgets(
          'an order already taken: « This order is not available », nothing to take',
          (tester) async {
            final journey = await _Journey.start(
              tester,
              locale,
              password: null,
              taken: true,
            );
            final l10n = journey.l10n;
            await journey.searchOrder(
              shown: find.text(l10n.p2pOrderNotAvailable),
            );
            expect(find.byType(UnlistedOrderScreen), findsOneWidget);
            // The page says it alone: no « Take Order », no « Retry » (the tab under it may show its own).
            final page = find.byType(UnlistedOrderScreen);
            expect(
              find.descendant(of: page, matching: find.text(l10n.p2pTakeOrder)),
              findsNothing,
            );
            expect(
              find.descendant(
                of: page,
                matching: find.text(l10n.p2pCommonRetry),
              ),
              findsNothing,
            );
            expect(journey.takes, isEmpty);
            await journey.close();
          },
        );

        testWidgets(
          'the app\'s records that cannot be read: the page stops before any robot and any request, and says a read failed, « could not read its records », never « could not write … The order was not taken » for an order only searched for; « Retry » kept (#260, decided on 2026-12-10)',
          (tester) async {
            final journey = await _Journey.start(
              tester,
              locale,
              password: null,
              tradesUnreadable: true,
            );
            final l10n = journey.l10n;
            final before = journey.coordinator.requests.length;
            await journey.searchOrder(
              shown: find.text(l10n.p2pRobotRecordsUnreadable),
            );
            final page = find.byType(UnlistedOrderScreen);
            expect(page, findsOneWidget);
            expect(
              find.descendant(
                of: page,
                matching: find.text(l10n.p2pRobotRecordsUnreadable),
              ),
              findsOneWidget,
            );
            expect(find.text(l10n.p2pTakeNotRecorded), findsNothing);
            expect(
              find.descendant(
                of: page,
                matching: find.text(l10n.p2pCommonRetry),
              ),
              findsOneWidget,
            );
            // Before any robot: no robot made, no read of the order, nothing sent to the coordinator since the search.
            expect(find.text(l10n.p2pTakeOrder), findsNothing);
            expect(journey.coordinator.requests.skip(before), isEmpty);
            expect(journey.takes, isEmpty);
            await journey.close();
          },
        );
      },
    );
  }
}
