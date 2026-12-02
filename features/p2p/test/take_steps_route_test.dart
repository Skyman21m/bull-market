import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/repositories/garage_key_repository.dart';
import 'package:p2p/src/domain/repositories/robot_binding_repository.dart';
import 'package:p2p/src/domain/trade/trade_take.dart';
import 'package:p2p/src/presentation/take_order_cubit.dart';
import 'package:p2p/src/ui/order_details_screen.dart';
import 'package:p2p/src/ui/take_order_section.dart';
import 'package:p2p/src/ui/take_read_dialog.dart';
import 'package:p2p/src/ui/take_steps_card.dart';
import 'package:p2p/src/ui/trade/trade_screen.dart';
import 'package:p2p/src/ui/widgets/moved_tap_guard.dart';
import 'package:p2p/src/ui/widgets/offer_row.dart';
import 'package:p2p/src/ui/widgets/store_token_dialog.dart';
import 'package:p2p/testing.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/harness.dart';
import 'support/signed_bodies.dart';
import 'support/trade_harness.dart' show HarnessKeys, tradeKey;

/// The steps of a take while it runs, in place of « Take Order » (#330, decided on 2026-12-01, on mock-ups: the list of the steps), on the app's real composition (`P2pFeature().route` over `setUpP2pForTesting`), the coordinator scripted, never a real one, its requests held to stop the take at each step.
///
/// Each moment of the mock-ups (the order checked, the robot built, the order read, the wait that runs long, the end with something to read, the end with nothing to read then the bond's page), the robot kept from a read given up (#324), the order found changed at the confirmation, a step that fails, the page that scrolls by itself, and a large text on a small phone.
const _net = RobosatsNetwork.testnet;

/// The Bull wallet's price, the coordinator's without its premium: nothing to say of the price.
const _bull = 71657.0;

const _description = 'Revolut only, no notes in the transfer.';

/// temple's requests to [temple]; the other coordinators' books empty and their `/api/info/` their own.
final class _Coordinators implements CoordinatorTransport {
  final ScriptedCoordinator temple;
  final Map<String, ScriptedCoordinator> _others = {};

  _Coordinators(this.temple);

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

/// The first usable robots of [tradeKey] on the network, made once.
final List<RobotIdentity> _robots = () {
  final key = NetworkGarageKey(_net, tradeKey);
  final found = <RobotIdentity>[];
  var from = 0;
  while (found.length < 8) {
    switch (key.firstUsableRobot(from)) {
      case Ok(:final value):
        found.add(value.identity);
        from = value.accountIndex + 1;
      case Err(:final failure):
        throw StateError('$failure');
    }
  }
  return found;
}();

/// The order page of the app over a scripted coordinator, the order of the book opened.
final class _Page {
  final WidgetTester tester;
  final ScriptedCoordinator coordinator;
  final P2pLocalizations l10n;
  final void Function(Duration) advance;

  _Page(this.tester, this.coordinator, this.l10n, this.advance);

  /// The gate the coordinator's requests wait on while the test holds them.
  Completer<void> _gate = Completer();

  Finder get takeOrder => find.text(l10n.p2pTakeOrder);
  Finder get steps => find.byType(TakeStepsCard);
  Finder get dialog => find.byType(TakeReadDialog);

  Finder get list => find
      .descendant(
        of: find.byType(OrderDetailsScreen),
        matching: find.byType(Scrollable),
      )
      .first;

  ScrollPosition get position => tester.state<ScrollableState>(list).position;

  TakeOrderState get state => tester
      .element(find.byType(TakeOrderSection))
      .read<TakeOrderCubit>()
      .state;

  TakeStep? get step => switch (state) {
    TakePreparing(:final step) => step,
    TakeConfirming(:final step) => step,
    _ => null,
  };

  /// The takes the coordinator received.
  int takes() => coordinator.requests
      .where(
        (request) =>
            request.method == CoordinatorHttpMethod.post &&
            request.url.path == '/api/order/',
      )
      .map((request) => unsignedBodyOf(request.body))
      .where((body) => body.contains('"take"'))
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

  /// The requests let go one batch at a time until the take is at [at]; each step seen on the way recorded with the rows drawn then.
  Future<void> until(TakeStep at, {List<List<TakeStepMark>>? seen}) async {
    for (var i = 0; i < 80 && step != at; i++) {
      await letGo();
      seen?.add(marks());
    }
    expect(step, at, reason: '$state');
    await settled();
  }

  /// Two frames: the one that shows a change of the take, and the one that lays the page out where the card brought it, after that frame.
  Future<void> settled() async {
    await pass(const Duration(milliseconds: 50));
    await pass(const Duration(milliseconds: 50));
  }

  /// What each row of the steps shows, as drawn: empty when the steps are not shown.
  List<TakeStepMark> marks() {
    if (steps.evaluate().isEmpty) return const [];
    bool holds(int row, Finder what) => find
        .descendant(of: find.byKey(TakeStepsCard.rowKey(row)), matching: what)
        .evaluate()
        .isNotEmpty;
    return [
      for (var row = 0; row < TakeStepRows.steps.length; row++)
        if (holds(row, find.byType(CircularProgressIndicator)))
          TakeStepMark.running
        else if (holds(row, find.byIcon(Icons.check_circle)))
          TakeStepMark.done
        else if (holds(row, find.byIcon(Icons.radio_button_unchecked)))
          TakeStepMark.toCome,
    ];
  }

  /// The view of the page, on the screen.
  Rect view() => tester.getRect(list);

  /// Whether [finder] stands whole in the view of the page.
  bool whole(Finder finder) {
    final at = tester.getRect(finder);
    final view = this.view();
    return at.top >= view.top - 0.5 && at.bottom <= view.bottom + 0.5;
  }

  /// The view at [width] × [height], the text ×[scale], the page scrolled to its end, as the user scrolls to « Take Order »: where it stands.
  Future<Rect> size(double width, double height, double scale) async {
    tester.view.physicalSize = Size(width * 3, height * 3);
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    await tester.pump();
    await tester.scrollUntilVisible(takeOrder, 150, scrollable: list);
    for (var i = 0; i < 3; i++) {
      position.jumpTo(position.maxScrollExtent);
      await settle(tester);
    }
    return tester.getRect(takeOrder);
  }

  static Future<_Page> start(
    WidgetTester tester,
    Locale locale, {
    String? description = _description,
  }) async {
    tester.view
      ..physicalSize = const Size(390 * 3, 3200 * 3)
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    FakeSecureStoragePlatform().install();
    var clock = DateTime.utc(2026, 11, 20, 9);
    final coordinator =
        ScriptedCoordinator(network: _net, robots: _robots, clock: () => clock)
          ..currency = 1
          ..premium = 3.5
          ..satoshisNow = 134834
          ..price = double.parse((1e10 / 134834).toStringAsPrecision(5))
          ..description = description;
    final wallet = FakeP2pWalletPort(Ok(Sats.fromInt(5000000)))
      ..rate = P2pWalletRateRead(_bull);
    final locator = GetIt.asNewInstance();
    addTearDown(locator.reset);
    final tor = StreamController<P2pTorState>.broadcast();
    addTearDown(tor.close);
    setUpP2pForTesting(
      locator,
      transport: _Coordinators(coordinator),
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
    final page = _Page(
      tester,
      coordinator,
      lookupP2pLocalizations(locale),
      (by) => clock = clock.add(by),
    );
    await page.waitFor(find.byType(OfferRow));
    await tester.tap(find.byType(OfferRow).first);
    await settle(tester);
    await page.waitFor(page.takeOrder);
    return page;
  }

  Future<void> close() async {
    await release();
    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester);
    await tester.pump(const Duration(seconds: 61));
  }
}

/// The rows before [row] done, [row] running, the others to come.
List<TakeStepMark> _running(int row) => [
  for (var at = 0; at < TakeStepRows.steps.length; at++)
    at < row
        ? TakeStepMark.done
        : at == row
        ? TakeStepMark.running
        : TakeStepMark.toCome,
];

/// The rows while the read waits for the user: the first three done, none running.
const _read3 = [
  TakeStepMark.done,
  TakeStepMark.done,
  TakeStepMark.done,
  TakeStepMark.toCome,
];

/// The text of row [row] of the steps.
String _rowText(WidgetTester tester, int row) =>
    tester
        .widget<Text>(
          find.descendant(
            of: find.byKey(TakeStepsCard.rowKey(row)),
            matching: find.byType(Text),
          ),
        )
        .data ??
    '';

void main() {
  for (final locale in const [Locale('fr'), Locale('en')]) {
    testWidgets(
      '${locale.languageCode}, 360 × 640: each moment of the mock-ups, the robot kept, then nothing to read and the bond\'s page',
      (tester) async {
        final page = await _Page.start(tester, locale);
        final l10n = page.l10n;
        final take = await page.size(360, 640, 1);
        page.hold();
        await tester.tapAt(take.center);
        await page.pass(const Duration(milliseconds: 50));

        // 1: the order checked. The steps in place of « Take Order », the page scrolled to show them whole.
        await page.until(TakeStep.checkingOrder);
        expect(page.takeOrder, findsNothing);
        expect(page.marks(), _running(0));
        expect(page.whole(page.steps), isTrue);
        // 2: the robot built.
        await page.until(TakeStep.creatingRobot);
        expect(page.marks(), _running(1));
        expect(page.whole(page.steps), isTrue);
        // 2b: the order read by the robot, its price compared meanwhile, no row of its own.
        await page.until(TakeStep.readingOrder);
        expect(page.marks(), _running(2));
        // 3: over 30 s: « Still waiting », under the rows, in view.
        await page.pass(const Duration(seconds: 31));
        await page.settled();
        final still = find.text(
          l10n.p2pRobotStillWaiting(page.coordinator.coordinator.longAlias),
        );
        expect(
          find.descendant(of: page.steps, matching: still),
          findsOneWidget,
        );
        expect(
          tester.getTopLeft(still).dy,
          greaterThan(
            tester.getBottomLeft(find.byKey(TakeStepsCard.rowKey(3))).dy,
          ),
        );
        expect(page.whole(page.steps), isTrue);
        expect(page.marks(), _running(2));
        // 4: the end with something to read: the dialog over the steps, the first three done, none running.
        await page.release();
        await page.waitFor(page.dialog);
        await page.pass(const Duration(seconds: 1));
        expect(page.marks(), _read3);
        expect(tester.takeException(), isNull);
        // « Go back »: nothing sent, « Take Order » back, no step left running.
        await tester.tap(
          find.descendant(
            of: page.dialog,
            matching: find.text(l10n.p2pCommonGoBack),
          ),
        );
        await settle(tester);
        expect(page.dialog, findsNothing);
        expect(page.steps, findsNothing);
        expect(page.takeOrder, findsOneWidget);
        expect(page.takes(), 0);

        // The robot kept (#324), nothing to read: no robot built, its row never running; ticked once the order is read.
        page.coordinator.description = null;
        final again = await page.size(360, 640, 1);
        page.hold();
        await tester.tapAt(again.center);
        await page.pass(const Duration(milliseconds: 50));
        await page.until(TakeStep.checkingOrder);
        expect(page.marks(), _running(0));
        final seen = <List<TakeStepMark>>[];
        await page.until(TakeStep.readingOrder, seen: seen);
        expect(page.marks(), _running(2));
        expect(
          seen.where(
            (marks) => marks.length == 4 && marks[1] == TakeStepMark.running,
          ),
          isEmpty,
        );
        // « Store your garage key » (the external Garage Key, #318): the read waits for the user, the first three done.
        await page.release();
        await page.waitFor(find.byType(StoreTokenDialog));
        expect(page.marks(), _read3);
        // « Done »: the robot reads the order again on the third row, said so, then the take on the fourth (5).
        page.hold();
        // « Done » once its guard is over (#330, security review of PR 336, C1).
        await page.pass(MovedTapGuard.afterMove);
        await tester.tap(find.text(l10n.p2pCommonDone));
        await page.pass(const Duration(milliseconds: 50));
        await page.until(TakeStep.readingOrderAgain);
        expect(page.marks(), _running(2));
        expect(_rowText(tester, 2), l10n.p2pTakeStepReadingOrderAgain);
        await page.until(TakeStep.sendingTake);
        expect(page.marks(), _running(3));
        expect(_rowText(tester, 2), l10n.p2pTakeStepReadingOrder);
        expect(page.whole(page.steps), isTrue);
        // 5b: the bond's page.
        await page.release();
        await page.waitFor(find.text(l10n.p2pTradeTabContract));
        expect(find.byType(TradeScreen), findsOneWidget);
        expect(page.takes(), 1);
        await page.close();
      },
    );
  }

  testWidgets(
    'en, the order found changed at the confirmation: « The order changed. » above the steps, which start again; then the dialog again',
    (tester) async {
      final page = await _Page.start(tester, const Locale('en'));
      final l10n = page.l10n;
      final take = await page.size(390, 844, 1);
      await tester.tapAt(take.center);
      await page.waitFor(page.dialog);
      await page.pass(const Duration(seconds: 1));
      await tester.tap(find.byKey(TakeReadDialog.continueButton));
      await settle(tester);
      await page.waitFor(find.byType(StoreTokenDialog));
      // The robot's read at « Done » finds another description.
      page.coordinator.description = 'Revolut only.';
      page.hold();
      // « Done » once its guard is over (#330, security review of PR 336, C1).
      await page.pass(MovedTapGuard.afterMove);
      await tester.tap(find.text(l10n.p2pCommonDone));
      await page.pass(const Duration(milliseconds: 50));
      for (var i = 0; i < 40 && page.state is! TakePreparing; i++) {
        await page.letGo();
      }
      expect(page.state, isA<TakePreparing>());
      await page.settled();
      final said = find.descendant(
        of: page.steps,
        matching: find.text(l10n.p2pTakeOrderChangedRead),
      );
      expect(said, findsOneWidget);
      expect(
        tester.getBottomLeft(said).dy,
        lessThan(tester.getTopLeft(find.byKey(TakeStepsCard.rowKey(0))).dy),
      );
      expect(page.marks().first, TakeStepMark.running);
      expect(page.marks().skip(1), everyElement(TakeStepMark.toCome));
      expect(tester.getSemantics(said), isSemantics(isLiveRegion: true));
      expect(page.whole(page.steps), isTrue);
      await page.release();
      await page.waitFor(find.text('Revolut only.'));
      expect(page.dialog, findsOneWidget);
      expect(page.marks(), _read3);
      expect(page.takes(), 0);
      await page.close();
    },
  );

  testWidgets(
    'en, a step that fails (the order taken by another meanwhile): the steps gone, « Take Order » back with why, no step left running',
    (tester) async {
      final page = await _Page.start(tester, const Locale('en'));
      final take = await page.size(390, 844, 1);
      page.hold();
      await tester.tapAt(take.center);
      await page.pass(const Duration(milliseconds: 50));
      await page.until(TakeStep.checkingOrder);
      expect(page.marks(), _running(0));
      page.coordinator.takenByAnother();
      await page.release();
      await page.waitFor(find.text(page.l10n.p2pOrderNotAvailable));
      await page.settled();
      expect(page.steps, findsNothing);
      // At this size « Take Order » and why stand whole in view, as before (#330, functional review of PR 336, C1).
      expect(page.whole(find.text(page.l10n.p2pOrderNotAvailable)), isTrue);
      expect(page.whole(page.takeOrder), isTrue);
      expect(
        find.descendant(
          of: find.byType(TakeOrderSection),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsNothing,
      );
      expect(page.takeOrder, findsOneWidget);
      expect(page.takes(), 0);
      await page.close();
    },
  );

  for (final (width, height) in const [(360.0, 640.0), (390.0, 844.0)]) {
    testWidgets(
      'en, $width × $height, the text ×1: the page scrolls by itself to show the steps whole, keeps them in view, and never against the user',
      (tester) async {
        final page = await _Page.start(tester, const Locale('en'));
        final take = await page.size(width, height, 1);
        // « Take Order » at the foot of the view: the steps, taller, would stand below it.
        expect(take.bottom, greaterThan(page.view().bottom - 40));
        page.hold();
        await tester.tapAt(take.center);
        await page.pass(const Duration(milliseconds: 50));
        await page.until(TakeStep.checkingOrder);
        final steps = tester.getRect(page.steps);
        expect(steps.height, greaterThan(take.height));
        expect(page.whole(page.steps), isTrue, reason: '$steps');
        await page.until(TakeStep.readingOrder);
        await page.pass(const Duration(seconds: 31));
        await page.settled();
        expect(page.whole(page.steps), isTrue);
        // The user scrolls up to read the order: the page stays where the user put it as the steps go on.
        await tester.drag(page.list, const Offset(0, 300));
        await settle(tester);
        final left = page.position.pixels;
        page.coordinator.description = null;
        await page.release();
        await page.waitFor(find.byType(StoreTokenDialog));
        expect(page.position.pixels, left);
        Navigator.of(tester.element(find.byType(StoreTokenDialog))).pop(false);
        await settle(tester);
        expect(
          find.text(page.l10n.p2pTakeOrder, skipOffstage: false),
          findsOneWidget,
        );
        await page.close();
      },
    );
  }

  for (final locale in const [Locale('en'), Locale('fr')]) {
    for (final scale in const [2.0, 3.0]) {
      testWidgets(
        '${locale.languageCode}, 320 × 568, the text ×$scale: the steps whole or the one that runs in view, nothing cut, nothing overflows',
        (tester) async {
          final page = await _Page.start(tester, locale);
          final take = await page.size(320, 568, scale);
          page.hold();
          await tester.tapAt(take.center);
          await page.pass(const Duration(milliseconds: 50));
          for (final step in const [
            TakeStep.checkingOrder,
            TakeStep.creatingRobot,
            TakeStep.readingOrder,
          ]) {
            await page.until(step);
            final row = TakeStepRows.steps.indexOf(step);
            expect(page.marks(), _running(row));
            // The step that runs in view, whole at ×2; the start of the list may stand above it. At ×3 one step's line can be taller than the view under the top bar (measured: 268 points of view, a line of 504 to 630): its start then stands at the top of the view.
            final at = tester.getRect(find.byKey(TakeStepsCard.rowKey(row)));
            final view = page.view();
            final reason =
                '$step: $at in $view, the steps ${tester.getRect(page.steps)}';
            debugPrint('ROW ${locale.languageCode} ×$scale $reason');
            if (scale == 2) {
              expect(
                page.whole(find.byKey(TakeStepsCard.rowKey(row))),
                isTrue,
                reason: reason,
              );
            } else {
              expect(
                at.top,
                greaterThanOrEqualTo(view.top - 0.5),
                reason: reason,
              );
              expect(at.top, lessThan(view.bottom), reason: reason);
            }
          }
          await page.pass(const Duration(seconds: 31));
          await page.settled();
          expect(tester.takeException(), isNull);
          for (final paragraph in tester.renderObjectList<RenderParagraph>(
            find.descendant(of: page.steps, matching: find.byType(RichText)),
          )) {
            expect(
              paragraph.didExceedMaxLines,
              isFalse,
              reason: paragraph.text.toPlainText(),
            );
          }
          // The card no wider than the view.
          final steps = tester.getRect(page.steps);
          expect(steps.left, greaterThanOrEqualTo(0));
          expect(steps.right, lessThanOrEqualTo(320));
          await page.release();
          await page.waitFor(page.dialog);
          expect(tester.takeException(), isNull);
          await page.close();
        },
      );
    }
  }

  // « Done » of « Store your garage key » (security review of PR 336, C1): nothing to read, the external Garage Key, the reminder opens where the steps stood; taps repeated on a row of the steps or on its spinner, from the robot's read and on, never send the take before « Done »'s guard is over. The sizes where the review saw a take sent without the guard.
  for (final (locale, width, height, scale) in const [
    (Locale('en'), 360.0, 640.0, 1.0),
    (Locale('en'), 360.0, 844.0, 1.3),
    (Locale('en'), 390.0, 844.0, 1.3),
    (Locale('fr'), 390.0, 640.0, 1.0),
  ]) {
    for (final target in const [0, 1, 2, 3, -1]) {
      final aim = target < 0 ? 'the spinner' : 'row $target';
      testWidgets(
        '${locale.languageCode}, $width × $height ×$scale, nothing to read: taps on $aim never send the take before the guard of « Done »',
        (tester) async {
          final page = await _Page.start(tester, locale, description: null);
          final take = await page.size(width, height, scale);
          page.hold();
          await tester.tapAt(take.center);
          await page.pass(const Duration(milliseconds: 50));
          await page.until(TakeStep.readingOrder);
          final at = tester.getCenter(
            target < 0
                ? find.descendant(
                    of: page.steps,
                    matching: find.byType(CircularProgressIndicator),
                  )
                : find.byKey(TakeStepsCard.rowKey(target)),
          );
          await page.release();
          var elapsed = Duration.zero;
          Duration? opened;
          Duration? sent;
          // The reminder may already be open once the read is let go.
          var shown = find.byType(StoreTokenDialog).evaluate().isNotEmpty;
          if (shown) opened = Duration.zero;
          bool goneOn() =>
              find.byType(TradeScreen).evaluate().isNotEmpty ||
              (find.byType(TakeOrderSection).evaluate().isNotEmpty &&
                  page.state is TakeConfirming) ||
              page.takes() > 0;
          // A tap every 50 ms for 3.5 s, the reminder's appearance and the take's start noted.
          for (var i = 0; i < 70 && sent == null; i++) {
            await tester.tapAt(at);
            await page.pass(const Duration(milliseconds: 50));
            elapsed += const Duration(milliseconds: 50);
            final now = find.byType(StoreTokenDialog).evaluate().isNotEmpty;
            if (now && !shown) opened = elapsed;
            shown = now;
            if (opened != null && goneOn()) sent = elapsed;
          }
          debugPrint(
            'DONE ${locale.languageCode} $width × $height ×$scale, $aim at $at: reminder at $opened, take at $sent',
          );
          if (sent case final went?) {
            expect(opened, isNotNull, reason: 'a take with no reminder seen');
            // The frames are 50 ms apart: the tap that took « Done » came at least the guard's delay less one frame after the reminder was seen.
            expect(
              went - (opened ?? Duration.zero),
              greaterThanOrEqualTo(
                MovedTapGuard.afterMove - const Duration(milliseconds: 50),
              ),
              reason: 'taken at $went, shown at $opened',
            );
          }
          await page.close();
        },
      );
    }
  }

  // After a step that fails, with a large text on a small phone (functional review of PR 336, C1): the page had scrolled far down the steps; while it still followed them, why the take did not happen is brought into view, its start at the top, only when its start is not in view already (#338); once the user scrolled the page, nothing moves.
  for (final locale in const [Locale('en'), Locale('fr')]) {
    for (final (stage, at) in const [
      ('the check', TakeStep.checkingOrder),
      ('the read', TakeStep.readingOrder),
    ]) {
      testWidgets(
        '${locale.languageCode}, 320 × 568, the text ×3, a failure at $stage: why is brought into view',
        (tester) async {
          final page = await _Page.start(tester, locale);
          final take = await page.size(320, 568, 3);
          page.hold();
          await tester.tapAt(take.center);
          await page.pass(const Duration(milliseconds: 50));
          await page.until(at);
          page.coordinator.takenByAnother();
          await page.release();
          final why = find.text(page.l10n.p2pOrderNotAvailable);
          await page.waitFor(why);
          await page.settled();
          final line = tester.getRect(why);
          final view = page.view();
          debugPrint(
            'WHY ${locale.languageCode} $stage: $line in $view, Take Order ${tester.getRect(page.takeOrder)}, page at ${page.position.pixels} of ${page.position.maxScrollExtent}',
          );
          expect(page.steps, findsNothing);
          expect(
            line.top,
            greaterThanOrEqualTo(view.top - 0.5),
            reason: '$line in $view',
          );
          expect(line.top, lessThan(view.bottom), reason: '$line in $view');
          // « Take Order », back, never under where it was pressed: at the check, at this size, it would come back there, and the page is moved as before (#338, security review of PR 343, C1).
          if (at == TakeStep.checkingOrder) {
            final back = tester.getRect(page.takeOrder);
            expect(
              back.overlaps(take),
              isFalse,
              reason: '$back, pressed $take',
            );
          }
          await page.close();
        },
      );
    }
    // Where the start of why stands in view and « Take Order » comes back clear of where it was pressed (measured at text ×3: 16 of 72 sizes, 360 × 640 among them), the page is left where it was: « Take Order » above why, in view, never taken above the view to show the end of why (#338).
    testWidgets(
      '${locale.languageCode}, 360 × 640, the text ×3, a failure at the check: « Take Order » stays in view above why',
      (tester) async {
        final page = await _Page.start(tester, locale);
        final take = await page.size(360, 640, 3);
        page.hold();
        await tester.tapAt(take.center);
        await page.pass(const Duration(milliseconds: 50));
        await page.until(TakeStep.checkingOrder);
        page.coordinator.takenByAnother();
        await page.release();
        final why = find.text(page.l10n.p2pOrderNotAvailable);
        await page.waitFor(why);
        await page.settled();
        final line = tester.getRect(why);
        final view = page.view();
        final back = tester.getRect(page.takeOrder);
        debugPrint(
          'KEPT ${locale.languageCode}: $line in $view, Take Order $back, pressed $take',
        );
        expect(line.top, greaterThanOrEqualTo(view.top - 0.5));
        expect(line.bottom, greaterThan(view.bottom));
        // Nearly whole: its top a few points under the top bar, as before the failure.
        expect(back.center.dy, greaterThan(view.top), reason: '$back in $view');
        expect(back.bottom, lessThanOrEqualTo(line.top), reason: '$back');
        expect(back.overlaps(take), isFalse);
        await page.close();
      },
    );
    testWidgets(
      '${locale.languageCode}, 320 × 568, the text ×3, a failure after the user scrolled up: nothing moves',
      (tester) async {
        final page = await _Page.start(tester, locale);
        final take = await page.size(320, 568, 3);
        page.hold();
        await tester.tapAt(take.center);
        await page.pass(const Duration(milliseconds: 50));
        await page.until(TakeStep.readingOrder);
        // The user scrolls the page up by 1,200 points, the steps still built.
        await tester.drag(page.list, const Offset(0, 1200));
        await settle(tester);
        final left = page.position.pixels;
        expect(find.byType(TakeStepsCard, skipOffstage: false), findsOneWidget);
        page.coordinator.takenByAnother();
        await page.release();
        await page.waitFor(
          find.text(page.l10n.p2pOrderNotAvailable, skipOffstage: false),
        );
        await page.settled();
        // The page left above its new end: a reveal would have moved it down to why.
        final end = page.position.maxScrollExtent;
        debugPrint(
          'LEFT ${locale.languageCode}: $left, now ${page.position.pixels}, end $end',
        );
        expect(left, lessThan(end));
        expect(page.position.pixels, left);
        await page.close();
      },
    );
  }
}
