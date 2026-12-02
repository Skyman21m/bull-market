import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/garage_keyring.dart';
import 'package:p2p/src/domain/repositories/garage_key_repository.dart';
import 'package:p2p/src/domain/repositories/robot_binding_repository.dart';
import 'package:p2p/src/domain/trade/trade_take.dart';
import 'package:p2p/src/presentation/take_order_cubit.dart';
import 'package:p2p/src/ui/order_details_screen.dart';
import 'package:p2p/src/ui/search_order_dialog.dart';
import 'package:p2p/src/ui/take_order_section.dart';
import 'package:p2p/src/ui/take_read_dialog.dart';
import 'package:p2p/src/ui/take_steps_card.dart';
import 'package:p2p/src/ui/trade/trade_screen.dart';
import 'package:p2p/src/ui/widgets/moved_tap_guard.dart';
import 'package:p2p/src/ui/widgets/offer_row.dart';
import 'package:p2p/src/ui/widgets/store_token_dialog.dart';
import 'package:p2p/src/ui/widgets/trade_button.dart';
import 'package:p2p/testing.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/harness.dart';
import 'support/signed_bodies.dart';
import 'support/take_steps.dart';
import 'support/trade_harness.dart' show HarnessKeys, TradeHarness, tradeKey;

/// The take survives the page scrolled far from « Take Order » while it runs (#337), on the app's real composition (`P2pFeature().route` over `setUpP2pForTesting`), the coordinator scripted, never a real one, its requests held to stop the take where the test wants.
///
/// The page of an order is a lazy list, which disposes of what it scrolled far out of view: at 320 × 568, the text ×3, the page scrolled to its top while a take runs takes « Take Order » far out of it. Measured on `main` before the fix (#337): the section disposed, what listened to the take went with it: (A) a read that ends while the page is at its top opens no dialog and sends nothing, and the steps stay ticked with no button; (B) a page scrolled there and back before the read ends gives the dialog no place where « Take Order » was pressed; (C) a take sent while the page is at its top never opens its trade. Each case on the order's page and on the trade screen of an order public again, in English and in French; an order with something to read and one with nothing; the key of the wallet's words and the external Garage Key; a password-protected order, whose password typed must survive the page scrolled.
///
/// Nothing is paid; the keys are the test key of the trade harness (`tradeKey`), the password a test text.
const _net = RobosatsNetwork.testnet;

/// The Bull wallet's price, the coordinator's without its premium: nothing to say of the price.
const _bull = 71657.0;

const _description = 'Revolut only, no notes in the transfer.';

/// A password of the tests, and its SHA-256 in lowercase hexadecimal (as `protected_order_route_test.dart` computes it apart).
const _password = 'a test password';
const _passwordHash =
    '7c8c067cf46835b89fb83f6e9f1faab5bfadabd658aba621d7ecd6b36534d6f8';

/// temple's requests to [temple]; the other coordinators' books empty and their `/api/info/` their own; with [bookWithout], temple's book leaves its order out, which is then reached by its URL.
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

/// Which Garage Key new trades take.
enum _Key {
  /// The external Garage Key, imported: « Store your garage key » before the take (#318).
  external,

  /// Key 0 of the wallet's words: the take sent at once (#318).
  words,
}

/// The app over a scripted coordinator, on the page that holds « Take Order »: the order's page, or the trade screen of an order public again ([onTrade]).
final class _App {
  final WidgetTester tester;
  final ScriptedCoordinator coordinator;
  final P2pLocalizations l10n;
  final void Function(Duration) advance;
  final bool onTrade;
  final FakeP2pWalletPort wallet;

  _App(
    this.tester,
    this.coordinator,
    this.l10n,
    this.advance,
    this.onTrade,
    this.wallet,
  );

  /// The gate the coordinator's requests wait on while the test holds them.
  Completer<void> _gate = Completer();

  Finder get screen =>
      find.byType(onTrade ? TradeScreen : OrderDetailsScreen).last;

  Finder get list =>
      find.descendant(of: screen, matching: find.byType(Scrollable)).first;

  ScrollPosition get position => tester.state<ScrollableState>(list).position;

  Finder get takeOrder => find
      .ancestor(
        of: find.text(l10n.p2pTakeOrder),
        matching: find.byType(TradeButton),
      )
      .first;

  /// The take's section, built, in view or kept out of it.
  Finder get section => find.byType(TakeOrderSection, skipOffstage: false);

  Finder get steps => find.byType(TakeStepsCard, skipOffstage: false);

  Finder get dialog => find.byType(TakeReadDialog);

  Finder get reminder => find.byType(StoreTokenDialog);

  Finder get passwordField => find.byWidgetPredicate(
    (widget) => widget is TextField && widget.obscureText,
    skipOffstage: false,
  );

  /// The section's state, `null` when the section is not built.
  State? get sectionState =>
      section.evaluate().isEmpty ? null : tester.state(section);

  /// The take's cubit: the section's, or the order page's when the section is gone; `null` when neither is built.
  TakeOrderCubit? get cubit {
    if (section.evaluate().isNotEmpty) {
      return tester.element(section).read<TakeOrderCubit>();
    }
    final page = find.byType(OrderDetailsScreen);
    if (!onTrade && page.evaluate().isNotEmpty) {
      return tester.element(page.last).read<TakeOrderCubit>();
    }
    return null;
  }

  TakeOrderState? get state => cubit?.state;

  TakeStep? get step => switch (state) {
    TakePreparing(:final step) => step,
    TakeConfirming(:final step) => step,
    _ => null,
  };

  /// How many takes were sent before the test's own: the first take of an order public again.
  int before = 0;

  /// The bodies of the test's own takes, as sent, oldest first.
  List<String> get takes => allTakes.skip(before).toList();

  /// The bodies of every take, as sent, oldest first.
  List<String> get allTakes => [
    for (final request in coordinator.requests)
      if (request.method == CoordinatorHttpMethod.post &&
          request.url.path == '/api/order/')
        unsignedBodyOf(request.body),
  ].where((body) => body.contains('"take"')).toList();

  /// The requests temple received to make or read back a robot (`/api/robot/`).
  int robotRequests() => coordinator.requests
      .where((request) => request.url.path == '/api/robot/')
      .length;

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

  /// The coordinator's requests held from now on.
  void hold() {
    _gate = Completer();
    coordinator.hold = _gate.future;
  }

  /// The requests held so far let go, the next ones held.
  Future<void> letGo() async {
    final passing = _gate;
    hold();
    passing.complete();
    await pass(const Duration(milliseconds: 50));
  }

  /// The requests no longer held.
  Future<void> release() async {
    coordinator.hold = null;
    if (!_gate.isCompleted) _gate.complete();
    await pass(const Duration(milliseconds: 50));
  }

  /// The requests let go one batch at a time until the take is at [at].
  Future<void> until(TakeStep at) async {
    for (var i = 0; i < 80 && step != at; i++) {
      await letGo();
    }
    expect(step, at, reason: '$state');
    await settled();
  }

  Future<void> settled() async {
    await pass(const Duration(milliseconds: 50));
    await pass(const Duration(milliseconds: 50));
  }

  /// The view at [width] × [height], the text ×[scale], the page scrolled to its end, as the user scrolls to « Take Order »: where « Take Order » stands.
  Future<Rect> size(double width, double height, double scale) async {
    tester.view.physicalSize = Size(width * 3, height * 3);
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    await tester.pump();
    await toEnd();
    // The stretch of the page's end over: « Take Order » where it stays.
    await pass(const Duration(seconds: 1));
    return tester.getRect(takeOrder);
  }

  /// The user scrolls the page to its end, by drags; the lazy list's extent, an estimate until its children are laid out, read again after each.
  Future<void> toEnd() async {
    double? last;
    for (var i = 0; i < 10; i++) {
      await tester.drag(list, const Offset(0, -3000));
      await settled();
      await settled();
      final now = position.pixels;
      if (now >= position.maxScrollExtent - 0.5 && now == last) break;
      last = now;
    }
    expect(
      position.pixels,
      greaterThanOrEqualTo(position.maxScrollExtent - 0.5),
    );
  }

  /// The user scrolls the page to its top, by drags: far from « Take Order » at this size.
  Future<void> toTop() async {
    double? last;
    for (var i = 0; i < 10; i++) {
      await tester.drag(list, const Offset(0, 3000));
      await settled();
      await settled();
      final now = position.pixels;
      if (now <= position.minScrollExtent + 0.5 && now == last) break;
      last = now;
    }
    expect(position.pixels, lessThanOrEqualTo(position.minScrollExtent + 0.5));
  }

  /// A point of « Continue » that it takes, given the place it keeps ([TakeReadDialog.continueTakes]), « Continue » brought into view first and its guard let pass.
  Future<Offset> continueAim() async {
    final go = find.byKey(TakeReadDialog.continueButton).last;
    await tester.ensureVisible(go);
    await pass(MovedTapGuard.afterMove + const Duration(milliseconds: 50));
    final shown = tester.widget<TakeReadDialog>(dialog.last);
    final button = tester.getRect(go);
    for (var y = button.top + 2; y < button.bottom - 1; y += 4) {
      for (var x = button.left + 2; x < button.right - 1; x += 8) {
        final at = Offset(x, y);
        if (TakeReadDialog.continueTakes(
          button: button,
          takeOrderAt: shown.takeOrderAt,
          stepsAt: shown.stepsAt,
          downs: [at],
        )) {
          return at;
        }
      }
    }
    throw StateError('no point of « Continue » taken: $button');
  }

  /// « Done » of « Store your garage key », brought into view, once its guard is over.
  Future<void> done() async {
    final done = find.descendant(
      of: reminder,
      matching: find.text(l10n.p2pCommonDone),
    );
    await tester.ensureVisible(done);
    await pass(MovedTapGuard.afterMove + const Duration(milliseconds: 50));
    await tester.tap(done);
    await pass(const Duration(milliseconds: 50));
  }

  /// What the page shows of the take, said for the measures.
  String shown() {
    final rows = steps.evaluate().isEmpty
        ? 'no steps'
        : [
            for (var row = 0; row < 4; row++)
              find
                      .descendant(
                        of: find.byKey(
                          TakeStepsCard.rowKey(row),
                          skipOffstage: false,
                        ),
                        matching: find.byType(
                          CircularProgressIndicator,
                          skipOffstage: false,
                        ),
                        skipOffstage: false,
                      )
                      .evaluate()
                      .isNotEmpty
                  ? 'runs'
                  : find
                        .descendant(
                          of: find.byKey(
                            TakeStepsCard.rowKey(row),
                            skipOffstage: false,
                          ),
                          matching: find.byIcon(
                            Icons.check_circle,
                            skipOffstage: false,
                          ),
                          skipOffstage: false,
                        )
                        .evaluate()
                        .isNotEmpty
                  ? 'ticked'
                  : 'to come',
          ].join('/');
    final button = find
        .text(l10n.p2pTakeOrder, skipOffstage: false)
        .evaluate()
        .isNotEmpty;
    final problem = switch (state) {
      TakeIdle(:final problem?) =>
        ' ($problem${switch (problem) {
          TakeWasRefused(:final refusal) => ' $refusal',
          TakeWasNotMade(:final refusal) => ' $refusal',
        }})',
      _ => '',
    };
    return 'state ${state.runtimeType}$problem, steps $rows, « Take Order » ${button ? 'shown' : 'absent'}, dialog ${dialog.evaluate().length}, reminder ${reminder.evaluate().length}, trade screen ${find.byType(TradeScreen).evaluate().length}, takes ${takes.length}';
  }

  static Future<_App> start(
    WidgetTester tester,
    Locale locale, {
    String? description = _description,
    _Key key = _Key.external,
    bool trade = false,
    bool protected = false,
    bool priceUnread = false,
  }) async {
    tester.view
      ..physicalSize = const Size(390 * 3, 3200 * 3)
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    FakeSecureStoragePlatform().install();
    var clock = DateTime.utc(2026, 11, 20, 9);
    final coordinator =
        ScriptedCoordinator(
            network: _net,
            robots: TradeHarness.robotsOf(_net),
            clock: () => clock,
            password: protected ? _password : null,
          )
          ..currency = 1
          ..premium = 3.5
          ..satoshisNow = 134834
          ..price = double.parse((1e10 / 134834).toStringAsPrecision(5))
          ..description = description;
    if (protected) coordinator.paymentMethod = 'Cash F2F';
    final wallet = FakeP2pWalletPort(Ok(Sats.fromInt(5000000)))
      ..rate = priceUnread
          ? const P2pWalletRateUnavailable()
          : P2pWalletRateRead(_bull);
    final locator = GetIt.asNewInstance();
    addTearDown(locator.reset);
    final tor = StreamController<P2pTorState>.broadcast();
    addTearDown(tor.close);
    setUpP2pForTesting(
      locator,
      transport: _Coordinators(coordinator, bookWithout: protected),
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
      final keys = locator<GarageKeyRepository>();
      expect(await keys.import(_net, tradeKey), isA<Ok>());
      expect(
        await locator<RobotBindingRepository>().recordGeneratedKey(
          _net,
          fingerprint,
        ),
        isA<Ok>(),
      );
      if (key == _Key.words) {
        // Key 0 of the words activated, as the Garage's first opening does, and selected: new trades take it.
        expect(await keys.keyring(_net), isA<Ok>());
        expect(await keys.select(_net, const SelectedWordsKey(0)), isA<Ok>());
      }
    });
    await tester.pumpWidget(routerHarness(router, locale: locale));
    tor.add(P2pTorState.ready);
    await settle(tester);
    await settle(tester);
    final l10n = lookupP2pLocalizations(locale);
    void forward(Duration by) => clock = clock.add(by);
    final app = _App(tester, coordinator, l10n, forward, false, wallet);
    if (protected) {
      // « Search », the order's URL, « Search »: the page its robot read, « Password » above « Take Order ».
      await tester.tap(find.text(l10n.p2pCommonSearch));
      await settle(tester);
      final search = find.byType(SearchOrderDialog);
      final host = Uri.parse(
        coordinator.coordinator.origins(_net).onion ?? '',
      ).host;
      await tester.enterText(
        find.descendant(of: search, matching: find.byType(TextField)),
        'http://$host/order/temple/42',
      );
      await tester.tap(
        find.descendant(of: search, matching: find.text(l10n.p2pCommonSearch)),
      );
      await app.waitFor(app.passwordField);
      await settle(tester);
      return app;
    }
    await app.waitFor(find.byType(OfferRow));
    await tester.tap(find.byType(OfferRow).first);
    await settle(tester);
    await app.waitFor(find.text(l10n.p2pTakeOrder));
    if (!trade) return app;
    // A first take, its trade's screen; then the taker gone, the order public again: the trade screen offers « Take Order », as the reference does to a robot that takes no part.
    await tester.tap(app.takeOrder);
    await passReadStep(
      tester,
      key == _Key.external
          ? find.text(l10n.p2pCommonDone)
          : find.byType(TradeScreen),
      advance: forward,
    );
    if (key == _Key.external) {
      await tester.tap(find.text(l10n.p2pCommonDone));
      await settle(tester);
    }
    await app.waitFor(find.byType(TradeScreen));
    coordinator.backToPublic();
    final onTrade = _App(tester, coordinator, l10n, forward, true, wallet)
      ..before = app.allTakes.length;
    await onTrade.waitFor(find.text(l10n.p2pTakeOrder));
    await settle(tester);
    return onTrade;
  }

  Future<void> close() async {
    await release();
    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester);
    await tester.pump(const Duration(seconds: 61));
  }
}

/// Whether [given] is [take], to within a point: the button's height can move by a fraction of a point between its measure and its press.
bool _near(Rect? given, Rect take) =>
    given != null &&
    (given.topLeft - take.topLeft).distance < 1 &&
    (given.bottomRight - take.bottomRight).distance < 1;

void main() {
  for (final locale in const [Locale('en'), Locale('fr')]) {
    final code = locale.languageCode;
    for (final trade in const [false, true]) {
      final where = trade
          ? 'the trade screen of an order public again'
          : 'the order\'s page';

      group('$code, $where, 320 × 568, the text ×3', () {
        testWidgets(
          'A, something to read: the page scrolled to its top while the order is read; the dialog opens all the same, over the page where it is, given where « Take Order » was pressed; « Go back »: « Take Order » back, the robot kept',
          (tester) async {
            final app = await _App.start(tester, locale, trade: trade);
            final take = await app.size(320, 568, 3);
            final before = app.robotRequests();
            app.hold();
            await tester.tapAt(take.center);
            await app.pass(const Duration(milliseconds: 50));
            await app.until(TakeStep.readingOrder);
            final built = app.sectionState;
            await app.toTop();
            debugPrint(
              'A $code $where, at the top: section ${app.sectionState == null
                  ? 'disposed'
                  : identical(app.sectionState, built)
                  ? 'kept'
                  : 'built anew'}; ${app.shown()}',
            );
            await app.release();
            for (var i = 0; i < 20 && app.dialog.evaluate().isEmpty; i++) {
              await app.pass(const Duration(milliseconds: 250));
            }
            debugPrint('A $code $where, the read over: ${app.shown()}');
            // The dialog over the page as the user left it, at its top.
            expect(app.dialog, findsOneWidget, reason: app.shown());
            expect(
              app.position.pixels,
              closeTo(app.position.minScrollExtent, 0.5),
            );
            final shown = tester.widget<TakeReadDialog>(app.dialog);
            expect(
              _near(shown.takeOrderAt, take),
              isTrue,
              reason: '${shown.takeOrderAt} for $take',
            );
            // The steps far out of view: no place of theirs on the screen to keep.
            final screen =
                tester.view.physicalSize / tester.view.devicePixelRatio;
            final steps = shown.stepsAt;
            debugPrint('A $code $where: steps given $steps');
            expect(
              steps == null || !steps.overlaps(Offset.zero & screen),
              isTrue,
              reason: '$steps',
            );
            expect(app.takes, isEmpty);
            // « Go back »: nothing sent, « Take Order » back at the foot of the page, nothing left running.
            await app.pass(const Duration(seconds: 1));
            Navigator.of(tester.element(app.dialog)).pop(false);
            await settle(tester);
            expect(app.dialog, findsNothing);
            expect(app.state, isA<TakeIdle>());
            await app.toEnd();
            expect(app.takeOrder, findsOneWidget);
            expect(find.byType(TakeStepsCard), findsNothing);
            // The robot kept for the next read of the order (#324): « Take Order » again reads with it, no robot made.
            final kept = app.robotRequests();
            expect(kept, greaterThan(before));
            await tester.tap(app.takeOrder);
            await app.waitFor(app.dialog);
            expect(app.robotRequests(), kept);
            expect(app.takes, isEmpty);
            await app.close();
          },
        );

        testWidgets(
          'B, something to read: the page scrolled to its top and back before the read ends; the dialog keeps the place where « Take Order » was pressed, where a tap never takes « Continue »',
          (tester) async {
            final app = await _App.start(tester, locale, trade: trade);
            final take = await app.size(320, 568, 3);
            app.hold();
            await tester.tapAt(take.center);
            await app.pass(const Duration(milliseconds: 50));
            await app.until(TakeStep.readingOrder);
            final built = app.sectionState;
            await app.toTop();
            await app.toEnd();
            debugPrint(
              'B $code $where, back: section ${identical(app.sectionState, built) ? 'kept' : 'built anew'}; ${app.shown()}',
            );
            await app.release();
            await app.waitFor(app.dialog);
            final shown = tester.widget<TakeReadDialog>(app.dialog);
            debugPrint(
              'B $code $where: pressed $take, given ${shown.takeOrderAt}, steps ${shown.stepsAt}, Continue ${tester.getRect(find.byKey(TakeReadDialog.continueButton))}',
            );
            expect(
              _near(shown.takeOrderAt, take),
              isTrue,
              reason: '${shown.takeOrderAt} for $take',
            );
            expect(shown.stepsAt, isNotNull);
            // Taps where « Take Order » was pressed, past the inert moments and the guard: never « Continue ».
            for (var i = 0; i < 30; i++) {
              await tester.tapAt(take.center);
              await app.pass(const Duration(milliseconds: 100));
              expect(app.reminder, findsNothing, reason: 'tap $i');
              if (app.dialog.evaluate().isEmpty) break;
            }
            expect(app.takes, isEmpty);
            await app.close();
          },
        );

        testWidgets(
          'C, something to read, the external Garage Key: the page scrolled to its top while the take is sent; its trade opens',
          (tester) async {
            final app = await _App.start(tester, locale, trade: trade);
            final take = await app.size(320, 568, 3);
            await tester.tapAt(take.center);
            await app.waitFor(app.dialog);
            await tester.tapAt(await app.continueAim());
            await app.waitFor(app.reminder);
            app.hold();
            await app.done();
            await app.until(TakeStep.sendingTake);
            final built = app.sectionState;
            await app.toTop();
            debugPrint(
              'C $code $where, at the top: section ${app.sectionState == null
                  ? 'disposed'
                  : identical(app.sectionState, built)
                  ? 'kept'
                  : 'built anew'}; ${app.shown()}',
            );
            await app.release();
            // The trade's screen at its bond's page, the « Contract » tab shown: never on the page that took it, whose order is public.
            final contract = find.text(app.l10n.p2pTradeTabContract);
            for (var i = 0; i < 40 && contract.evaluate().isEmpty; i++) {
              await app.pass(const Duration(milliseconds: 250));
            }
            await settle(tester);
            debugPrint('C $code $where, the take over: ${app.shown()}');
            expect(app.takes, hasLength(1));
            // The trade of the take, in place of the page that took it.
            expect(find.byType(TakeOrderSection), findsNothing);
            expect(find.byType(TradeScreen), findsOneWidget);
            expect(find.text(app.l10n.p2pTradeTabContract), findsOneWidget);
            await app.close();
          },
        );
      });
    }

    // The order's page left while the order is read (#341), by the system's back: the read that ends during the page's way out never opens a dialog over the page under it, never sends a take; the robot reserved is forgotten with the page, as before: « Take Order » again on the order makes a robot anew.
    // A at sizes of phones in common use (functional review of PR 343, R1): on `main` the dialog never opened there either, the section disposed as the page was scrolled to its top.
    for (final (width, height, scale) in [
      if (code == 'fr') (360.0, 640.0, 1.0),
      (360.0, 640.0, 1.3),
      (390.0, 844.0, 1.3),
    ]) {
      testWidgets(
        '$code, the order\'s page, $width × $height, the text ×$scale, A: the page scrolled to its top while the order is read; the dialog opens, given where « Take Order » was pressed',
        (tester) async {
          final app = await _App.start(tester, locale);
          final take = await app.size(width, height, scale);
          app.hold();
          await tester.tapAt(take.center);
          await app.pass(const Duration(milliseconds: 50));
          await app.until(TakeStep.readingOrder);
          final built = app.sectionState;
          await app.toTop();
          debugPrint(
            'COMMON $code $width × $height ×$scale, at the top: section ${app.sectionState == null
                ? 'disposed'
                : identical(app.sectionState, built)
                ? 'kept'
                : 'built anew'}',
          );
          await app.release();
          for (var i = 0; i < 20 && app.dialog.evaluate().isEmpty; i++) {
            await app.pass(const Duration(milliseconds: 250));
          }
          expect(app.dialog, findsOneWidget, reason: app.shown());
          final shown = tester.widget<TakeReadDialog>(app.dialog);
          expect(_near(shown.takeOrderAt, take), isTrue);
          expect(app.takes, isEmpty);
          await app.pass(const Duration(seconds: 1));
          Navigator.of(tester.element(app.dialog)).pop(false);
          await settle(tester);
          expect(app.state, isA<TakeIdle>());
          await app.toEnd();
          expect(app.takeOrder, findsOneWidget);
          await app.close();
        },
      );
    }

    group('$code, the order\'s page left while the order is read (#341)', () {
      for (final (what, description, key) in const [
        ('something to read, the external key', _description, _Key.external),
        ('nothing to read, the external key', null, _Key.external),
        ('nothing to read, the words key', null, _Key.words),
      ]) {
        testWidgets('$what: nothing opens over the book, nothing is sent', (
          tester,
        ) async {
          final app = await _App.start(
            tester,
            locale,
            description: description,
            key: key,
          );
          final take = await app.size(320, 568, 3);
          app.hold();
          await tester.tapAt(take.center);
          await app.pass(const Duration(milliseconds: 50));
          await app.until(TakeStep.readingOrder);
          final robots = app.robotRequests();
          // The system's back, then the coordinator's answers let go while the page goes out.
          await tester.binding.handlePopRoute();
          await tester.pump();
          await app.release();
          var dialogs = 0;
          var reminders = 0;
          var trades = 0;
          for (var i = 0; i < 60; i++) {
            await app.pass(const Duration(milliseconds: 16));
            dialogs += app.dialog.evaluate().length;
            reminders += app.reminder.evaluate().length;
            trades += find.byType(TradeScreen).evaluate().length;
          }
          await settle(tester);
          debugPrint(
            'LEFT $code $what: frames with a dialog $dialogs, with « Store your garage key » $reminders, with a trade $trades; takes ${app.takes.length}; order page ${find.byType(OrderDetailsScreen).evaluate().length}, book ${find.byType(OfferRow).evaluate().length}',
          );
          expect(find.byType(OrderDetailsScreen), findsNothing);
          expect(dialogs, 0);
          expect(reminders, 0);
          expect(trades, 0);
          expect(app.takes, isEmpty);
          // Back on the book; the robot forgotten with the page: the order taken again makes a robot anew.
          tester.platformDispatcher.textScaleFactorTestValue = 1;
          tester.view.physicalSize = const Size(390 * 3, 3200 * 3);
          await settle(tester);
          expect(find.byType(OfferRow), findsWidgets);
          await tester.tap(find.byType(OfferRow).first);
          await settle(tester);
          await app.waitFor(find.text(app.l10n.p2pTakeOrder));
          await tester.tap(app.takeOrder);
          for (var i = 0; i < 40; i++) {
            if (app.dialog.evaluate().isNotEmpty ||
                app.reminder.evaluate().isNotEmpty ||
                find.byType(TradeScreen).evaluate().isNotEmpty) {
              break;
            }
            await app.pass(const Duration(milliseconds: 250));
          }
          debugPrint(
            'LEFT $code $what, taken again: robot requests $robots then ${app.robotRequests()}',
          );
          expect(app.robotRequests(), greaterThan(robots));
          await app.close();
        });
      }
    });

    // After a failure at the check, with a large text on a small phone: « Take Order » comes back and why is brought into view, as on `main`; taps repeated from 6 points under the top of where « Take Order » was pressed, there or drifted 18 points up (12 points above it), never send a take, nothing to read and the key of the words, where a start again is a take (security review of PR 343, C1 and C2: a reveal skipped there, tried and withdrawn, #338, sent one). A test against a regression.
    for (final (width, height) in const [(320.0, 568.0), (390.0, 568.0)]) {
      for (final drift in const [0.0, 18.0]) {
        testWidgets(
          '$code, $width × $height, the text ×3, a failure at the check: taps repeated near the top of where « Take Order » was pressed, drifted ${drift.toInt()} points up, send no take',
          (tester) async {
            final app = await _App.start(
              tester,
              locale,
              description: null,
              key: _Key.words,
            );
            final take = await app.size(width, height, 3);
            final at = Offset(take.center.dx, take.top + 6);
            final storm = at.translate(0, -drift);
            app.hold();
            await tester.tapAt(at);
            await app.pass(const Duration(milliseconds: 50));
            await app.until(TakeStep.checkingOrder);
            app.coordinator.failNext(
              ScriptedRequest.order,
              ScriptedFault.unreachable,
            );
            await app.release();
            final why = find.byType(TakeStepsCard);
            for (var i = 0; i < 40 && why.evaluate().isNotEmpty; i++) {
              await app.pass(const Duration(milliseconds: 50));
            }
            await app.settled();
            final back = tester.getRect(app.takeOrder);
            debugPrint(
              'AGAIN $code ${width.toInt()}x${height.toInt()} drift ${drift.toInt()}: pressed $take, « Take Order » back at $back, the page at ${app.position.pixels}; ${app.shown()}',
            );
            // Every start again of the take reads the order from the coordinator first: the reads counted, however fast a start runs. (Not the cubit's stream: a subscription of the test's to it left the next frame never ending.)
            int reads() => app.coordinator.requests
                .where(
                  (request) =>
                      request.method == CoordinatorHttpMethod.get &&
                      request.url.path.startsWith('/api/order'),
                )
                .length;
            final readsBefore = reads();
            for (var i = 0; i < 60; i++) {
              await tester.tapAt(storm);
              await app.pass(const Duration(milliseconds: 50));
            }
            final starts = reads() - readsBefore;
            debugPrint(
              'AGAIN $code ${width.toInt()}x${height.toInt()} drift ${drift.toInt()}: $starts reads of the order after the failure, ${app.takes.length} takes; ${app.shown()}',
            );
            expect(app.takes, isEmpty);
            await app.close();
          },
        );
      }
    }


    group('$code, the order\'s page, 320 × 568, the text ×3', () {
      for (final key in _Key.values) {
        testWidgets(
          'A, nothing to read, the ${key.name} key: the page scrolled to its top while the order is read; ${key == _Key.words ? 'the take sent at once, its trade opens' : '« Store your garage key » opens all the same, « Done » sends the take, its trade opens'}',
          (tester) async {
            final app = await _App.start(
              tester,
              locale,
              description: null,
              key: key,
            );
            final take = await app.size(320, 568, 3);
            app.hold();
            await tester.tapAt(take.center);
            await app.pass(const Duration(milliseconds: 50));
            await app.until(TakeStep.readingOrder);
            await app.toTop();
            debugPrint(
              'A-nothing $code ${key.name}, at the top: section ${app.sectionState == null ? 'disposed' : 'kept'}; ${app.shown()}',
            );
            await app.release();
            for (var i = 0; i < 20; i++) {
              if (app.reminder.evaluate().isNotEmpty ||
                  find.byType(TradeScreen).evaluate().isNotEmpty) {
                break;
              }
              await app.pass(const Duration(milliseconds: 250));
            }
            debugPrint(
              'A-nothing $code ${key.name}, the read over: ${app.shown()}',
            );
            if (key == _Key.external) {
              expect(app.reminder, findsOneWidget, reason: app.shown());
              expect(app.takes, isEmpty);
              await app.done();
            }
            await app.waitFor(find.byType(TradeScreen));
            await settle(tester);
            expect(app.takes, hasLength(1));
            expect(find.byType(OrderDetailsScreen), findsNothing);
            await app.close();
          },
        );
      }

      testWidgets(
        'C, nothing to read, the words key: the page scrolled to its top while the take is sent; its trade opens',
        (tester) async {
          final app = await _App.start(
            tester,
            locale,
            description: null,
            key: _Key.words,
          );
          final take = await app.size(320, 568, 3);
          app.hold();
          await tester.tapAt(take.center);
          await app.pass(const Duration(milliseconds: 50));
          await app.until(TakeStep.sendingTake);
          await app.toTop();
          debugPrint(
            'C-nothing $code, at the top: section ${app.sectionState == null ? 'disposed' : 'kept'}; ${app.shown()}',
          );
          await app.release();
          for (var i = 0; i < 40; i++) {
            if (find.byType(TradeScreen).evaluate().isNotEmpty) break;
            await app.pass(const Duration(milliseconds: 250));
          }
          await settle(tester);
          debugPrint('C-nothing $code, the take over: ${app.shown()}');
          expect(app.takes, hasLength(1));
          expect(find.byType(TradeScreen), findsOneWidget);
          expect(find.byType(OrderDetailsScreen), findsNothing);
          await app.close();
        },
      );

      testWidgets(
        'taps where « Take Order » was pressed, before and after the page scrolled to its top and back while the order is read, then from the dialog\'s appearance: never « Continue », never a second dialog of the same read, no take',
        (tester) async {
          final app = await _App.start(tester, locale);
          final take = await app.size(320, 568, 3);
          app.hold();
          await tester.tapAt(take.center);
          await app.pass(const Duration(milliseconds: 50));
          await app.until(TakeStep.readingOrder);
          final reads = <Object>{};
          var doubled = 0;
          void look() {
            final open = [
              for (final shown in tester.widgetList<TakeReadDialog>(app.dialog))
                shown.prepared,
            ];
            reads.addAll(open);
            if (open.toSet().length != open.length) doubled++;
            expect(app.reminder, findsNothing);
          }

          for (var i = 0; i < 10; i++) {
            await tester.tapAt(take.center);
            await app.pass(const Duration(milliseconds: 50));
            look();
          }
          await app.toTop();
          await app.toEnd();
          for (var i = 0; i < 6; i++) {
            await tester.tapAt(take.center);
            await app.pass(const Duration(milliseconds: 50));
            look();
          }
          await app.release();
          // The dialog seen first, before the next tap: where the place of the press falls on its « Go back » (French), a tap closes it at once.
          for (var i = 0; i < 20 && app.dialog.evaluate().isEmpty; i++) {
            await app.pass(const Duration(milliseconds: 50));
          }
          look();
          // Then every 50 ms for 3 s.
          for (var i = 0; i < 60; i++) {
            await tester.tapAt(take.center);
            await app.pass(const Duration(milliseconds: 50));
            look();
          }
          debugPrint(
            'STORM $code: ${reads.length} reads shown, doubled $doubled; ${app.shown()}',
          );
          // The place of the press can fall on « Go back », at the very bottom of the dialog, which takes a tap at once by design (security review of #319, C4); never « Continue », never a take.
          expect(reads, isNotEmpty);
          expect(doubled, 0);
          expect(app.takes, isEmpty);
          await app.close();
        },
      );

      testWidgets(
        '« Retry » of the price: one dialog all along, the steps and the page under it still, nothing sent (the listener never handles one read twice)',
        (tester) async {
          final app = await _App.start(
            tester,
            locale,
            description: null,
            priceUnread: true,
          );
          final take = await app.size(320, 568, 3);
          await tester.tapAt(take.center);
          await app.waitFor(app.dialog);
          await app.pass(const Duration(seconds: 1));
          bool runs(int row) => find
              .descendant(
                of: find.byKey(TakeStepsCard.rowKey(row), skipOffstage: false),
                matching: find.byType(
                  CircularProgressIndicator,
                  skipOffstage: false,
                ),
                skipOffstage: false,
              )
              .evaluate()
              .isNotEmpty;
          expect(runs(2), isFalse);
          final retry = find.descendant(
            of: app.dialog,
            matching: find.text(app.l10n.p2pCommonRetry),
          );
          app.wallet.rateHeld = Completer();
          await tester.ensureVisible(retry);
          await app.pass(MovedTapGuard.afterMove);
          // The page under the dialog stays still all along: the steps do not change while the price is read again, as on `main` (the third row run again was tried and withdrawn, #338).
          final still = app.position.pixels;
          await tester.tap(retry);
          await app.pass(const Duration(milliseconds: 50));
          await app.settled();
          expect(app.position.pixels, still);
          debugPrint('RETRY $code, the price read again: ${app.shown()}');
          expect(app.state, isA<TakeReady>());
          expect(runs(2), isFalse);
          expect(runs(3), isFalse);
          expect(app.dialog, findsOneWidget);
          app.wallet.rate = P2pWalletRateRead(_bull);
          app.wallet.rateHeld?.complete();
          await app.settled();
          await settle(tester);
          debugPrint('RETRY $code, the price read: ${app.shown()}');
          expect(app.position.pixels, still);
          expect(runs(2), isFalse);
          expect(app.dialog, findsOneWidget);
          expect(app.takes, isEmpty);
          await app.close();
        },
      );

      testWidgets(
        'a password-protected order (#245): « Password » typed keeps its text when the page is scrolled to its top and back, idle and while the order is read; the take carries its hash',
        (tester) async {
          final app = await _App.start(
            tester,
            locale,
            description: null,
            protected: true,
          );
          await tester.enterText(app.passwordField, _password);
          await settle(tester);
          final take = await app.size(320, 568, 3);
          await app.toTop();
          await app.toEnd();
          final typed = tester.widget<TextField>(app.passwordField);
          debugPrint(
            'PASSWORD $code, idle, back: ${typed.controller?.text.length} characters',
          );
          expect(typed.controller?.text, _password);
          app.hold();
          await tester.tapAt(take.center);
          await app.pass(const Duration(milliseconds: 50));
          await app.until(TakeStep.readingOrder);
          await app.toTop();
          await app.toEnd();
          final locked = tester.widget<TextField>(app.passwordField);
          debugPrint(
            'PASSWORD $code, during the read, back: ${locked.controller?.text.length} characters, enabled ${locked.enabled}; ${app.shown()}',
          );
          expect(locked.controller?.text, _password);
          expect(locked.enabled, isFalse);
          await app.release();
          await app.waitFor(app.reminder);
          await app.done();
          for (var i = 0; i < 40; i++) {
            if (find.byType(TradeScreen).evaluate().isNotEmpty) break;
            await app.pass(const Duration(milliseconds: 250));
          }
          debugPrint('PASSWORD $code, after « Done »: ${app.takes}');
          expect(app.takes, [
            '{"action":"take","password":"$_passwordHash","amount":0}',
          ]);
          expect(find.byType(TradeScreen), findsOneWidget);
          await app.close();
        },
      );
    });
  }
}
