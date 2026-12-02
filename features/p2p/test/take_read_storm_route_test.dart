import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/repositories/garage_key_repository.dart';
import 'package:p2p/src/domain/repositories/robot_binding_repository.dart';
import 'package:p2p/src/ui/order_details_screen.dart';
import 'package:p2p/src/ui/take_read_dialog.dart';
import 'package:p2p/src/ui/take_steps_card.dart';
import 'package:p2p/src/ui/widgets/offer_row.dart';
import 'package:p2p/src/ui/widgets/store_token_dialog.dart';
import 'package:p2p/src/ui/widgets/trade_button.dart';
import 'package:p2p/testing.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/harness.dart';
import 'support/signed_bodies.dart';
import 'support/trade_harness.dart' show HarnessKeys, tradeKey;

/// Taps repeated where « Take Order » stood while the order was read never take « Continue » of the dialog before the take (security reviews of #319, C4), on the app's real composition (`P2pFeature().route` over `setUpP2pForTesting`), the coordinator scripted, never a real one.
///
/// « Take Order » of an order with a description (something to read), then taps where « Take Order » stood, from its press, while the order is read and the page scrolls under the finger to show the steps that stand in its place (#330), then from the dialog's appearance and for 2 s, every read given up and asked again by the same robot, made once (#324): at its middle, near its top edge, near its bottom edge and near its left edge (2 points inside), every 50 ms, every 800 ms and every second. No take is sent and « Store your garage key » (which « Continue » opens for this external Garage Key) never opens: « Continue » never takes a tap that touched down where « Take Order » was pressed (`TakeReadDialog.continueTakes`). On the barrier, after its inert moments, a tap is « Go back », and the next one, on « Take Order » again, reads anew and opens another dialog: each is checked as the first.
///
/// The sizes: each language, width (320, 360, 390), height (568, 640, 800) and text size (×1, ×2, ×3), 54. Every place and rhythm on the tight ones (568 and 640 high at ×2 and ×3, where « Continue » can stand over « Take Order »); the middle every 50 ms and the top edge every 800 ms and every second on the others, to keep the file's time within the CI's.
const _net = RobosatsNetwork.testnet;

/// The Bull wallet's price, the coordinator's without its premium: nothing to say of the price.
const _bull = 71657.0;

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

/// The first usable robots of [tradeKey] on the network, made once: each read of the test reserves a fresh one, and a read given up never gives it back.
final List<RobotIdentity> _robots = () {
  final key = NetworkGarageKey(_net, tradeKey);
  final found = <RobotIdentity>[];
  var from = 0;
  while (found.length < 160) {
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

/// Where a tap at [at] lands while a dialog is shown: the newest dialog, on top, while one closes and the next opens.
String _landing(WidgetTester tester, Offset at, P2pLocalizations l10n) {
  bool on(Finder finder) =>
      finder.evaluate().isNotEmpty && tester.getRect(finder.last).contains(at);
  final goBack = find.ancestor(
    of: find.descendant(
      of: find.byType(TakeReadDialog),
      matching: find.text(l10n.p2pCommonGoBack),
    ),
    matching: find.byType(TradeButton),
  );
  if (on(find.byKey(TakeReadDialog.continueButton))) return 'Continue (kept)';
  if (on(goBack)) return 'Go back';
  final shown = find.byType(TakeReadDialog);
  if (shown.evaluate().isNotEmpty &&
      on(
        find.ancestor(of: shown.last, matching: find.byType(Material)).first,
      )) {
    return 'content';
  }
  return 'barrier';
}

/// The order page of the app over a scripted coordinator, the order of the book opened, « Take Order » in view.
final class _Page {
  final WidgetTester tester;
  final ScriptedCoordinator coordinator;
  final P2pLocalizations l10n;
  final void Function(Duration) advance;

  _Page(this.tester, this.coordinator, this.l10n, this.advance);

  Finder get dialog => find.byType(TakeReadDialog);

  Finder get takeOrder => find
      .ancestor(
        of: find.text(l10n.p2pTakeOrder),
        matching: find.byType(TradeButton),
      )
      .first;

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

  /// The requests temple received to make or read back a robot (`/api/robot/`): two for each robot put on it.
  int robotRequests() => coordinator.requests
      .where((request) => request.url.path == '/api/robot/')
      .length;

  /// The view at [width] × [height], the text ×[scale], the page scrolled to its end, where « Take Order » is: where it stands.
  ///
  /// By the page's own position, not `scrollUntilVisible`: « Take Order » is kept alive out of view once the view shrinks (#337), and its last place in the list, from before the text grew, makes a finder see it on the screen while it is not.
  Future<Rect> size(double width, double height, double scale) async {
    tester.view.physicalSize = Size(width * 3, height * 3);
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    await tester.pump();
    final list = find
        .descendant(
          of: find.byType(OrderDetailsScreen),
          matching: find.byType(Scrollable),
        )
        .first;
    for (var i = 0; i < 3; i++) {
      final position = tester.state<ScrollableState>(list).position;
      position.jumpTo(position.maxScrollExtent);
      await tester.pump();
    }
    await settle(tester);
    return tester.getRect(takeOrder);
  }

  /// « Take Order » pressed at [at], then the dialog shown; with [storm], taps at [storm] every [every] ms from the press until the dialog shows, while the order is read and the page scrolls to show the steps (#330).
  ///
  /// With [storm], the coordinator's answers are held for [reading], as over Tor, so that the steps are shown and the page scrolls before the dialog opens; unless [instant], where they are not held and the dialog can open before the steps are ever laid out.
  Future<void> open(
    Offset at, {
    Offset? storm,
    int every = 50,
    Duration reading = const Duration(milliseconds: 1500),
    bool instant = false,
  }) async {
    final held = Completer<void>();
    final holds = storm != null && !instant;
    if (holds) coordinator.hold = held.future;
    await tester.tapAt(at);
    await tester.pump();
    for (var i = 0; i < 1200 && dialog.evaluate().isEmpty; i++) {
      if (storm != null && i > 0 && (i * 50) % every == 0) {
        await tester.tapAt(storm);
      }
      if (holds && i * 50 == reading.inMilliseconds) {
        // The steps shown in place of « Take Order », the page scrolled under the finger.
        {
          expect(find.byType(TakeStepsCard), findsOneWidget);
          expect(find.text(l10n.p2pTakeOrder), findsNothing);
        }
        coordinator.hold = null;
        held.complete();
      }
      await pass(const Duration(milliseconds: 50));
    }
    if (!held.isCompleted) held.complete();
    coordinator.hold = null;
    expect(dialog, findsOneWidget);
  }

  /// What the dialog was given, the place it keeps from taps, and « Continue », said for the measures (#330).
  String place(Rect take) {
    final shown = tester.widget<TakeReadDialog>(dialog.last);
    final pressed = shown.takeOrderAt;
    final steps = shown.stepsAt;
    final go = find.byKey(TakeReadDialog.continueButton);
    final button = go.evaluate().isEmpty ? null : tester.getRect(go.last);
    final both = pressed != null && steps != null
        ? pressed.expandToInclude(steps)
        : null;
    final kept = button == null
        ? 'Continue not laid out'
        : both != null &&
              TakeReadDialog.leavesWayOut(button: button, place: both)
        ? 'both kept'
        : pressed != null &&
              TakeReadDialog.leavesWayOut(button: button, place: pressed)
        ? 'the press kept alone'
        : 'no place kept';
    return 'pressed $pressed, steps $steps, Continue $button: $kept';
  }

  /// Every dialog still open, or opened by a read the last taps started, given up by its « Go back »: back to the order page.
  Future<void> giveUp() async {
    for (var i = 0; i < 20; i++) {
      await pass(const Duration(milliseconds: 250));
      if (dialog.evaluate().isEmpty) continue;
      await pass(const Duration(milliseconds: 750));
      final goBack = find.descendant(
        of: dialog,
        matching: find.text(l10n.p2pCommonGoBack),
      );
      if (goBack.evaluate().isEmpty) continue;
      await tester.tap(goBack.last);
    }
    await settle(tester);
  }

  static Future<_Page> start(WidgetTester tester, Locale locale) async {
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
          ..description = 'Revolut only, no notes in the transfer.';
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
    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester);
    await tester.pump(const Duration(seconds: 61));
  }
}

/// Where a tap is aimed, in « Take Order » at [take]: its middle, or 2 points inside one of its edges.
enum _Place {
  middle,
  top,
  bottom,
  left;

  Offset of(Rect take) => switch (this) {
    _Place.middle => take.center,
    _Place.top => Offset(take.center.dx, take.top + 2),
    _Place.bottom => Offset(take.center.dx, take.bottom - 2),
    _Place.left => Offset(take.left + 2, take.center.dy),
  };
}

void main() {
  for (final locale in const [Locale('en'), Locale('fr')]) {
    for (final width in const [320.0, 360.0, 390.0]) {
      for (final height in const [568.0, 640.0, 800.0]) {
        testWidgets(
          '${locale.languageCode}, $width × $height, the text ×1, ×2, ×3: taps where « Take Order » stood never take « Continue »',
          (tester) async {
            final page = await _Page.start(tester, locale);
            final taken = <String>[];
            final misplaced = <String>[];
            // The robot of the first read, made once: every read given up keeps it for the next « Take Order » of the order (#324).
            int? robots;
            for (final scale in const [1.0, 2.0, 3.0]) {
              final tight = height <= 640 && scale >= 2;
              final cases = tight
                  ? [
                      for (final place in _Place.values)
                        for (final every in const [50, 800, 1000])
                          (place, every),
                    ]
                  : const [
                      (_Place.middle, 50),
                      (_Place.top, 800),
                      (_Place.top, 1000),
                    ];
              for (final (place, every) in cases) {
                final size =
                    '${locale.languageCode} $width × $height ×$scale, ${place.name} every $every ms';
                final take = await page.size(width, height, scale);
                final at = place.of(take);
                await page.open(take.center, storm: at, every: every);
                robots ??= page.robotRequests();
                // The dialog is given where « Take Order » was pressed, whatever the page scrolled since: checked once the storm is over, every case played.
                final given = page.tester
                    .widget<TakeReadDialog>(page.dialog.last)
                    .takeOrderAt;
                if (given == null ||
                    (given.topLeft - take.topLeft).distance >= 1 ||
                    (given.bottomRight - take.bottomRight).distance >= 1) {
                  misplaced.add('$size: given $given for $take');
                }
                debugPrint('PLACE $size: ${page.place(take)}');
                final landings = <String>{};
                final reads = <Object>{};
                // A tap at the dialog's appearance, then every [every] ms for 2 s, the screen read every 50 ms.
                for (var t = 0; t <= 2000; t += 50) {
                  for (final shown in page.tester.widgetList<TakeReadDialog>(
                    page.dialog,
                  )) {
                    reads.add(shown.prepared);
                  }
                  if (t % every == 0) {
                    if (page.dialog.evaluate().isNotEmpty) {
                      landings.add(_landing(tester, at, page.l10n));
                    } else {
                      landings.add('the order page');
                    }
                    await tester.tapAt(at);
                  }
                  await page.pass(const Duration(milliseconds: 50));
                  // « Continue » taken: « Store your garage key » open. Said, then given up, and the next case played: every case that fails is listed.
                  if (find.byType(StoreTokenDialog).evaluate().isNotEmpty) {
                    taken.add('$size: « Continue » taken at $t ms');
                    // Its « Go back » may stand off this small screen: the reminder closed as « Go back » closes it.
                    Navigator.of(
                      tester.element(find.byType(StoreTokenDialog).last),
                    ).pop(false);
                    await settle(tester);
                    break;
                  }
                }
                debugPrint(
                  'STORM $size: Take Order $take, at $at: ${landings.join(', ')} (${reads.length} dialogs)',
                );
                expect(page.takes(), 0, reason: size);
                await page.giveUp();
                expect(page.takes(), 0, reason: size);
                tester.platformDispatcher.textScaleFactorTestValue = 1;
                tester.view.physicalSize = const Size(390 * 3, 3200 * 3);
                await settle(tester);
              }
            }
            for (final line in taken) {
              debugPrint('TAKEN $line');
            }
            expect(taken, isEmpty);
            expect(misplaced, isEmpty);
            // One robot for all these reads given up and asked again: none made after the first (#324).
            expect(robots, isNotNull);
            expect(page.robotRequests(), robots);
            await page.close();
          },
        );
      }
    }
  }

  // A read that comes at once (security review of PR 336, R3): the dialog may open before the steps are ever laid out, and is then given « Take Order » itself as where the steps stood. Taps from the press, at its middle and near its top edge, every 50 ms and every 800 ms, then for 2 s once the dialog shows: never « Continue », no take.
  for (final locale in const [Locale('en'), Locale('fr')]) {
    testWidgets(
      '${locale.languageCode}, 320 × 568 and 360 × 640, the text ×1 and ×2, a read that comes at once: taps where « Take Order » was pressed never take « Continue »',
      (tester) async {
        final page = await _Page.start(tester, locale);
        final taken = <String>[];
        final misplaced = <String>[];
        for (final (width, height) in const [(320.0, 568.0), (360.0, 640.0)]) {
          for (final scale in const [1.0, 2.0]) {
            for (final (place, every) in const [
              (_Place.middle, 50),
              (_Place.top, 800),
            ]) {
              final size =
                  '${locale.languageCode} $width × $height ×$scale, at once, ${place.name} every $every ms';
              final take = await page.size(width, height, scale);
              final at = place.of(take);
              await page.open(
                take.center,
                storm: at,
                every: every,
                instant: true,
              );
              final shown = tester.widget<TakeReadDialog>(page.dialog.last);
              final given = shown.takeOrderAt;
              if (given == null ||
                  (given.topLeft - take.topLeft).distance >= 1 ||
                  (given.bottomRight - take.bottomRight).distance >= 1) {
                misplaced.add('$size: given $given for $take');
              }
              debugPrint('PLACE $size: ${page.place(take)}');
              for (var t = 0; t <= 2000; t += 50) {
                if (t % every == 0) await tester.tapAt(at);
                await page.pass(const Duration(milliseconds: 50));
                if (find.byType(StoreTokenDialog).evaluate().isNotEmpty) {
                  taken.add('$size: « Continue » taken at $t ms');
                  Navigator.of(
                    tester.element(find.byType(StoreTokenDialog).last),
                  ).pop(false);
                  await settle(tester);
                  break;
                }
              }
              expect(page.takes(), 0, reason: size);
              await page.giveUp();
              expect(page.takes(), 0, reason: size);
              tester.platformDispatcher.textScaleFactorTestValue = 1;
              tester.view.physicalSize = const Size(390 * 3, 3200 * 3);
              await settle(tester);
            }
          }
        }
        for (final line in taken) {
          debugPrint('TAKEN $line');
        }
        expect(taken, isEmpty);
        expect(misplaced, isEmpty);
        await page.close();
      },
    );
  }

  // Where « Continue » stood over « Take Order » (security review of #319, C4: French, 568 high, text ×3): it still goes on, once its guard's delay is over, at a tap outside where « Take Order » stood.
  for (final width in const [320.0, 360.0, 390.0]) {
    testWidgets(
      'fr, $width × 568, the text ×3: « Continue » tapped outside where « Take Order » stood goes on',
      (tester) async {
        final page = await _Page.start(tester, const Locale('fr'));
        final take = await page.size(width, 568, 3);
        await page.open(take.center);
        final go = find.byKey(TakeReadDialog.continueButton);
        final button = tester.getRect(go);
        debugPrint(
          'OUTSIDE fr $width × 568 ×3: Take Order $take, Continue $button',
        );
        // A band of « Continue » above where « Take Order » stood.
        expect(button.top + 4, lessThan(take.top));
        await page.pass(const Duration(milliseconds: 800));
        await tester.tapAt(Offset(button.center.dx, button.top + 4));
        await page.pass(const Duration(milliseconds: 50));
        await settle(tester);
        expect(find.byType(StoreTokenDialog), findsOneWidget);
        expect(page.takes(), 0);
        await tester.tap(find.text(page.l10n.p2pCommonGoBack).last);
        await settle(tester);
        await page.close();
      },
    );
  }

  // Two fingers (security review of #319, R8): one left where « Take Order » stood, another on the free band of « Continue ». Whichever is lifted first, « Continue » is not taken; one finger on the free band alone still takes it.
  for (final width in const [320.0, 360.0, 390.0]) {
    testWidgets(
      'fr, $width × 568, the text ×3: two fingers, one put where « Take Order » stood, never take « Continue » (#328)',
      (tester) async {
        final page = await _Page.start(tester, const Locale('fr'));
        final take = await page.size(width, 568, 3);
        await page.open(take.center);
        final button = tester.getRect(
          find.byKey(TakeReadDialog.continueButton),
        );
        final inside = Offset(take.center.dx, take.top + 2);
        final free = Offset(button.center.dx, button.top + 4);
        // Where « Continue » stands over « Take Order », and its band outside.
        expect(button.contains(inside), isTrue);
        expect(take.contains(free), isFalse);
        await page.pass(const Duration(milliseconds: 800));
        var pointer = 40;
        for (final firstLifted in const [true, false]) {
          final one = await tester.startGesture(inside, pointer: ++pointer);
          await page.pass(const Duration(milliseconds: 50));
          final two = await tester.startGesture(free, pointer: ++pointer);
          await page.pass(const Duration(milliseconds: 50));
          await (firstLifted ? one : two).up();
          await page.pass(const Duration(milliseconds: 50));
          await (firstLifted ? two : one).up();
          await page.pass(const Duration(milliseconds: 50));
          await settle(tester);
          expect(
            find.byType(StoreTokenDialog),
            findsNothing,
            reason: firstLifted ? 'first lifted first' : 'second lifted first',
          );
          expect(page.dialog, findsOneWidget);
        }
        // One finger on the free band: taken.
        await tester.tapAt(free);
        await page.pass(const Duration(milliseconds: 50));
        await settle(tester);
        expect(find.byType(StoreTokenDialog), findsOneWidget);
        expect(page.takes(), 0);
        // Its « Go back » may stand off this small screen: the reminder closed as « Go back » closes it.
        Navigator.of(tester.element(find.byType(StoreTokenDialog))).pop(false);
        await settle(tester);
        await page.close();
      },
    );
  }

  // A landscape view with a large text (security review of #319, R9): the buttons scroll with the content, which can be read; nothing overflows. In portrait, the buttons stay in view under the content (review of #319, C1).
  for (final locale in const [Locale('en'), Locale('fr')]) {
    for (final (width, height) in const [
      (568.0, 320.0),
      (640.0, 360.0),
      (667.0, 375.0),
    ]) {
      testWidgets(
        '${locale.languageCode}, $width × $height, the text ×3: the content can be read, the buttons reached, nothing overflows (#328)',
        (tester) async {
          final page = await _Page.start(tester, locale);
          final take = await page.size(width, height, 3);
          await page.open(take.center);
          await page.pass(const Duration(milliseconds: 800));
          final screen = Offset.zero & Size(width, height);
          final description = find.descendant(
            of: page.dialog,
            matching: find.text('Revolut only, no notes in the transfer.'),
          );
          // The content is given at least its smallest height in the dialog: never a band of a few points.
          final box = tester.getRect(
            find
                .ancestor(of: page.dialog, matching: find.byType(Material))
                .first,
          );
          final content = tester.getRect(
            find
                .ancestor(of: description, matching: find.byType(Scrollable))
                .first,
          );
          expect(
            content.intersect(box).height,
            greaterThanOrEqualTo(TakeReadDialog.minContent),
          );
          // The title at the top of the dialog, in view; the description brought into view and read whole.
          final title = find.descendant(
            of: page.dialog,
            matching: find.text(page.l10n.p2pOrderDescription),
          );
          expect(screen.contains(tester.getRect(title).topLeft), isTrue);
          await tester.ensureVisible(description);
          await settle(tester);
          expect(tester.getRect(description).top, greaterThanOrEqualTo(0));
          unawaited(
            Scrollable.ensureVisible(tester.element(description), alignment: 1),
          );
          await settle(tester);
          expect(tester.getRect(description).bottom, lessThanOrEqualTo(height));
          // « Go back » and « Continue » reached by scrolling, « Continue » taken once its guard's delay is over, at a place where « Take Order » did not stand.
          final goBack = find.descendant(
            of: page.dialog,
            matching: find.text(page.l10n.p2pCommonGoBack),
          );
          await tester.ensureVisible(goBack);
          await settle(tester);
          expect(screen.contains(tester.getRect(goBack).center), isTrue);
          final go = find.byKey(TakeReadDialog.continueButton);
          await tester.ensureVisible(go);
          await settle(tester);
          final at = tester.getRect(go);
          expect(at.top, greaterThanOrEqualTo(0));
          expect(at.bottom, lessThanOrEqualTo(height));
          await page.pass(const Duration(milliseconds: 800));
          final aim =
              [
                at.center,
                Offset(at.center.dx, at.top + 4),
                Offset(at.center.dx, at.bottom - 4),
              ].firstWhere(
                (point) => !take.contains(point),
                orElse: () => at.center,
              );
          await tester.tapAt(aim);
          await page.pass(const Duration(milliseconds: 50));
          await settle(tester);
          expect(find.byType(StoreTokenDialog), findsOneWidget);
          expect(page.takes(), 0);
          Navigator.of(
            tester.element(find.byType(StoreTokenDialog)),
          ).pop(false);
          await settle(tester);
          expect(tester.takeException(), isNull);
          await page.close();
        },
      );
    }
    for (final width in const [320.0, 390.0]) {
      testWidgets(
        '${locale.languageCode}, $width × 568, the text ×3: the buttons in view under the content as the dialog opens (#328)',
        (tester) async {
          const height = 568.0;
          final page = await _Page.start(tester, locale);
          final take = await page.size(width, height, 3);
          await page.open(take.center);
          // The content keeps at least its smallest height above the buttons.
          final content = tester.getRect(
            find
                .ancestor(
                  of: find.descendant(
                    of: page.dialog,
                    matching: find.text(
                      'Revolut only, no notes in the transfer.',
                    ),
                  ),
                  matching: find.byType(Scrollable),
                )
                .first,
          );
          expect(
            content.height,
            greaterThanOrEqualTo(TakeReadDialog.minContent),
          );
          for (final button in [
            find.byKey(TakeReadDialog.continueButton),
            find.descendant(
              of: page.dialog,
              matching: find.text(page.l10n.p2pCommonGoBack),
            ),
          ]) {
            final at = tester.getRect(button);
            expect(at.top, greaterThanOrEqualTo(0), reason: '$at');
            expect(at.bottom, lessThanOrEqualTo(height), reason: '$at');
          }
          await page.giveUp();
          await page.close();
        },
      );
    }
  }
}
