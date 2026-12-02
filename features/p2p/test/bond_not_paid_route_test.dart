import 'dart:async';
import 'dart:convert';

import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/order_history.dart' show ClosedTrade;
import 'package:p2p/src/domain/repositories/garage_key_repository.dart';
import 'package:p2p/src/domain/repositories/robot_binding_repository.dart';
import 'package:p2p/src/domain/repositories/trade_record_repository.dart';
import 'package:p2p/src/domain/repositories/trade_trail_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/trade/trade_edges.dart' show TradePosition;
import 'package:p2p/src/presentation/coordinator_text.dart';
import 'package:p2p/src/ui/trade/trade_screen.dart';
import 'package:p2p/src/ui/widgets/moved_tap_guard.dart';
import 'package:p2p/src/ui/widgets/offer_row.dart';
import 'package:p2p/testing.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/fakes.dart' show coordinator;
import 'support/harness.dart';
import 'support/history_records.dart';
import 'support/take_steps.dart';
import 'support/trade_harness.dart' show HarnessKeys, TradeHarness, tradeKey;

/// « Bond not paid » in the history of the Garage (#273, decided on 2026-12-02; design note `docs/design/phase-3-order-history.md` § 4), on the app's real composition (`P2pFeature().route` over `setUpP2pForTesting`) by the user's gestures, in English and in French: an order of the book taken, then left as a trial left it, its bond never paid and the order public again; the coordinator played by `ScriptedCoordinator` (never a real one), the wallet `FakeP2pWalletPort` (no money).
///
/// The word is said only when the trail recorded at that end that the bond never locked: the same end read once the escrow duration has passed since the pre-take was last seen, and a bond paid then given up at 6 (the taker's cancel, its bond settled), both read « End unknown ».
const _net = RobosatsNetwork.testnet;

/// The `no_screenshot` plugin behind the Garage's `PrivacyScreen`: the protection is said on, so the Garage draws.
const _privacyChannel = MethodChannel('com.flutterplaza.no_screenshot_methods');

/// The book's coordinator played by `ScriptedCoordinator`, the other coordinators' books empty.
final class _Coordinators implements CoordinatorTransport {
  final ScriptedCoordinator temple;
  final DateTime Function() clock;
  final Map<String, ScriptedCoordinator> _others = {};

  _Coordinators(this.temple, this.clock);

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
      clock: clock,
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

/// How the take ends, after its pre-take was shown.
enum _Ending {
  /// The bond never paid: the pre-take runs out and the order is public again, read within minutes.
  bondNeverPaid,

  /// The same, but the read that shows it comes an escrow duration after the pre-take was last seen: the bond could have locked and been lost meanwhile.
  readLate,

  /// The bond paid and locked (6), then the order public again without this robot: a taker's cancel at 6, its bond settled.
  paidThenGivenUp,
}

void main() {
  for (final locale in const [Locale('en'), Locale('fr')]) {
    final code = locale.languageCode;

    group('a take left before the trade, in the history, $code', () {
      for (final ending in _Ending.values) {
        final notPaid = ending == _Ending.bondNeverPaid;
        testWidgets(
          switch (ending) {
            _Ending.bondNeverPaid =>
              'its bond never paid, the order public again: « Bond not paid », in grey, on its line of the history',
            _Ending.readLate =>
              'its bond never paid, the order public again, read an escrow duration later: « End unknown »',
            _Ending.paidThenGivenUp =>
              'its bond paid, then given up at 6, the order public again: « End unknown »',
          },
          (tester) async {
            tester.view
              ..physicalSize = const Size(390 * 3, 2600 * 3)
              ..devicePixelRatio = 3;
            addTearDown(tester.view.reset);
            FakeSecureStoragePlatform().install();
            final messenger = TestDefaultBinaryMessengerBinding
                .instance
                .defaultBinaryMessenger;
            messenger.setMockMethodCallHandler(
              _privacyChannel,
              (call) async => true,
            );
            addTearDown(
              () => messenger.setMockMethodCallHandler(_privacyChannel, null),
            );
            var clock = DateTime.utc(2026, 11, 20, 9);
            void advance(Duration by) => clock = clock.add(by);
            DateTime now() => clock;
            final temple = ScriptedCoordinator(
              network: _net,
              robots: TradeHarness.robotsOf(_net),
              clock: now,
            );
            final locator = GetIt.asNewInstance();
            addTearDown(locator.reset);
            final tor = StreamController<P2pTorState>.broadcast();
            addTearDown(tor.close);
            setUpP2pForTesting(
              locator,
              transport: _Coordinators(temple, now),
              torStates: () => tor.stream,
              clock: now,
              garageKeys: Secrets(
                scratchDirectory: () async => '.',
              ).garageKeys(),
              robotKeys: HarnessKeys(),
              bolt11Decoder: temple.decoder,
              wallet: FakeP2pWalletPort(Ok(Sats.fromInt(5000000))),
            );
            final router = GoRouter(
              initialLocation: P2pFeature.path,
              routes: [const P2pFeature().route(locator, network: (_) => _net)],
            );
            final fingerprint = switch (GarageKeyFingerprint.of(tradeKey)) {
              Ok(:final value) => value,
              Err(:final failure) => throw StateError('$failure'),
            };
            final records = HistoryRecords(
              locator<TradeRecordRepository>(),
              locator<TradeTrailRepository>(),
              _net,
            );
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
              // Two orders traded before, of other robots: the « Last order #N » lines show two orders, the history's link the others.
              for (final index in const [20, 21]) {
                await records.taken(
                  RobotSlot(_net, fingerprint, index),
                  orderId: 900 + index,
                  alias: 'lake',
                );
              }
            });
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

            /// The closed records with what their trails say, read through the feature's own repository.
            Future<List<ClosedTrade>> closed() async {
              final read = await tester.runAsync(
                () => locator<TradeRecordRepository>()
                    .watchClosedTrades(_net)
                    .first,
              );
              return switch (read) {
                Ok(:final value) => value,
                final other => fail('$other'),
              };
            }

            // The take: the order of the book, « Take Order », « Done ».
            await waitFor(find.byType(OfferRow));
            await tap(find.byType(OfferRow).first);
            await settle(tester);
            await waitFor(find.text(l10n.p2pTakeOrder));
            await tap(find.text(l10n.p2pTakeOrder));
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
            ).firstWhere(temple.holdsPreTake);
            await pass(5);
            switch (ending) {
              case _Ending.bondNeverPaid:
                // Nothing paid: the pre-take runs out (190 s) and the reads go on.
                await pass(300);
              case _Ending.readLate:
                // A read held on its way while the clock passes the escrow duration (3 h): it shows the order public again only then.
                final held = Completer<void>();
                temple.hold = held.future;
                await pass(10);
                advance(const Duration(hours: 3));
                temple.hold = null;
                held.complete();
                await pass(30);
              case _Ending.paidThenGivenUp:
                temple.lockBond(robot);
                await pass(10);
                // The taker's cancel at 6, as the reference does it: its bond settled, the order back in the book.
                temple.backToPublic();
                await pass(30);
            }
            // The record closed, its trail at the end out of the order, saying what the status said of the bond.
            final ended = (await closed()).singleWhere(
              (trade) => trade.record.orderId == temple.orderId,
            );
            expect(ended.lastPosition, TradePosition.publicAgain);
            expect(ended.bondNeverLocked, notPaid);

            // The Garage, its history unfolded.
            router.go(P2pFeature.path);
            await settle(tester);
            await tester.tap(find.text(l10n.p2pNavGarage));
            await settle(tester);
            await tester.pump(const Duration(seconds: 6));
            await settle(tester);
            await tap(find.text(l10n.p2pHistoryShow));
            await settle(tester);
            final title = find.text(
              l10n.p2pHistoryTitle(
                '${temple.orderId}',
                CoordinatorText.of(
                  coordinator(temple.coordinator.shortAlias).longAlias,
                  maxCodePoints: CoordinatorText.name,
                ),
              ),
            );
            expect(title, findsOneWidget);
            final line = find
                .ancestor(of: title, matching: find.byType(InkWell))
                .first;
            final shown = notPaid
                ? l10n.p2pHistoryBondNotPaid
                : l10n.p2pHistoryEndUnknown;
            final other = notPaid
                ? l10n.p2pHistoryEndUnknown
                : l10n.p2pHistoryBondNotPaid;
            final word = find.descendant(of: line, matching: find.text(shown));
            expect(word, findsOneWidget);
            expect(find.text(other), findsNothing);
            // In the grey of the ends without a trade, as « End unknown ».
            expect(
              tester.widget<Text>(word).style?.color,
              tester.element(word).bull.textMuted,
            );
            // A screen reader says the word as it says the other ends: the text of the line.
            final semantics = tester.ensureSemantics();
            await tester.pump();
            expect(tester.getSemantics(word).label, contains(shown));
            semantics.dispose();

            await tester.pumpWidget(const SizedBox.shrink());
            await settle(tester);
            await tester.pump(const Duration(seconds: 61));
          },
        );
      }
    });
  }
}
