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

/// A tap repeated where « Take Order » stood while the order was read never takes « Continue » of the dialog before the take (security review of #319, C4), on the app's real composition (`P2pFeature().route` over `setUpP2pForTesting`), the coordinator scripted, never a real one.
///
/// For each language, width (320, 360, 390), height (568, 640, 800) and text size (×1, ×2, ×3), 54 cases: « Take Order » of an order with a description (something to read), then a tap every 50 ms at the middle of where « Take Order » stood, for 2 s from the dialog's appearance. Each tap lands on the barrier, on the dialog's content or on « Go back » at the very bottom, never on « Continue »; no take is sent and « Store your garage key » never opens. On the barrier, after its inert moments, a tap is « Go back » and the next one, on « Take Order » again, reads anew and opens another dialog: each is checked as the first. Once no dialog is shown (« Go back » taken), the taps stop.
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

/// The first 24 usable robots of [tradeKey] on the network: each read of the test reserves a fresh one, and a read given up never gives it back.
List<RobotIdentity> _robots() {
  final key = NetworkGarageKey(_net, tradeKey);
  final found = <RobotIdentity>[];
  var from = 0;
  while (found.length < 24) {
    switch (key.firstUsableRobot(from)) {
      case Ok(:final value):
        found.add(value.identity);
        from = value.accountIndex + 1;
      case Err(:final failure):
        throw StateError('$failure');
    }
  }
  return found;
}

/// Where a tap at [at] lands while the dialog is shown.
String _landing(WidgetTester tester, Offset at, P2pLocalizations l10n) {
  // While a dialog closes and the next opens, the newest, on top, is the one a tap reaches.
  bool on(Finder finder) =>
      finder.evaluate().isNotEmpty && tester.getRect(finder.last).contains(at);
  final goBack = find.ancestor(
    of: find.descendant(
      of: find.byType(TakeReadDialog),
      matching: find.text(l10n.p2pCommonGoBack),
    ),
    matching: find.byType(TradeButton),
  );
  if (on(find.byKey(TakeReadDialog.continueButton))) return 'Continue';
  if (on(goBack)) return 'Go back';
  // The dialog's own surface, not the whole room `Dialog` lays it out in.
  final shown = find.byType(TakeReadDialog);
  if (shown.evaluate().isNotEmpty &&
      on(
        find.ancestor(of: shown.last, matching: find.byType(Material)).first,
      )) {
    return 'content';
  }
  return 'barrier';
}

void main() {
  for (final locale in const [Locale('en'), Locale('fr')]) {
    for (final width in const [320.0, 360.0, 390.0]) {
      for (final height in const [568.0, 640.0, 800.0]) {
        testWidgets(
          '${locale.languageCode}, $width × $height, the text ×1, ×2, ×3: taps where « Take Order » stood never take « Continue »',
          (tester) async {
            tester.view
              ..physicalSize = const Size(390 * 3, 3200 * 3)
              ..devicePixelRatio = 3;
            addTearDown(tester.view.reset);
            addTearDown(
              tester.platformDispatcher.clearTextScaleFactorTestValue,
            );
            FakeSecureStoragePlatform().install();
            var clock = DateTime.utc(2026, 11, 20, 9);
            final coordinator =
                ScriptedCoordinator(
                    network: _net,
                    robots: _robots(),
                    clock: () => clock,
                  )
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
              garageKeys: Secrets(
                scratchDirectory: () async => '.',
              ).garageKeys(),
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

            Future<void> pass(Duration by) async {
              clock = clock.add(by);
              await tester.pump(by);
            }

            Future<void> waitFor(Finder finder) async {
              for (var i = 0; i < 240; i++) {
                if (finder.evaluate().isNotEmpty) return;
                await pass(const Duration(milliseconds: 250));
              }
              fail('never shown: $finder');
            }

            int takes() => coordinator.requests
                .where(
                  (request) =>
                      request.method == CoordinatorHttpMethod.post &&
                      request.url.path == '/api/order/',
                )
                .map((request) => unsignedBodyOf(request.body))
                .where((body) => body.contains('"take"'))
                .length;

            await waitFor(find.byType(OfferRow));
            await tester.tap(find.byType(OfferRow).first);
            await settle(tester);
            final takeOrder = find.text(l10n.p2pTakeOrder);
            await waitFor(takeOrder);
            final dialog = find.byType(TakeReadDialog);
            for (final scale in const [1.0, 2.0, 3.0]) {
              final size = '$width × $height ×$scale';
              tester.view.physicalSize = Size(width * 3, height * 3);
              tester.platformDispatcher.textScaleFactorTestValue = scale;
              await tester.pump();
              await tester.scrollUntilVisible(
                takeOrder,
                150,
                scrollable: find
                    .descendant(
                      of: find.byType(OrderDetailsScreen),
                      matching: find.byType(Scrollable),
                    )
                    .first,
              );
              await settle(tester);
              final at = tester.getCenter(takeOrder);
              await tester.tapAt(at);
              await tester.pump();
              for (var i = 0; i < 1200 && dialog.evaluate().isEmpty; i++) {
                await pass(const Duration(milliseconds: 50));
              }
              expect(dialog, findsOneWidget, reason: size);
              final surfaceRect = tester.getRect(
                find
                    .ancestor(of: dialog.last, matching: find.byType(Material))
                    .first,
              );
              final landings = <String>[];
              // The reads shown, by the read each dialog was opened on: a tap on the barrier after its inert moments is « Go back », and the next one, on « Take Order » again, reads anew and opens another dialog (no take, a fresh robot each time).
              final reads = <Object>{};
              for (var i = 0; i < 40 && dialog.evaluate().isNotEmpty; i++) {
                for (final shown in tester.widgetList<TakeReadDialog>(dialog)) {
                  reads.add(shown.prepared);
                }
                landings.add(_landing(tester, at, l10n));
                await tester.tapAt(at);
                await pass(const Duration(milliseconds: 50));
                expect(
                  find.byType(StoreTokenDialog),
                  findsNothing,
                  reason: '$size: « Continue » taken at tap ${i + 1}',
                );
              }
              debugPrint(
                'STORM ${locale.languageCode} $size: Take Order at $at, the dialog $surfaceRect: ${landings.toSet().join(', ')} (${landings.length} taps, ${reads.length} dialogs)${dialog.evaluate().isEmpty ? ', the dialog gone' : ''}',
              );
              expect(landings, isNot(contains('Continue')), reason: size);
              expect(takes(), 0, reason: size);
              // The read given up when a dialog is still open, or opens from a read the last taps started: back to the order page.
              for (var i = 0; i < 20; i++) {
                await pass(const Duration(milliseconds: 250));
                if (dialog.evaluate().isEmpty) continue;
                await pass(const Duration(milliseconds: 750));
                final goBack = find.descendant(
                  of: dialog,
                  matching: find.text(l10n.p2pCommonGoBack),
                );
                if (goBack.evaluate().isEmpty) continue;
                await tester.tap(
                  find
                      .descendant(
                        of: dialog,
                        matching: find.text(l10n.p2pCommonGoBack),
                      )
                      .last,
                );
              }
              await settle(tester);
              expect(find.byType(StoreTokenDialog), findsNothing, reason: size);
              expect(takes(), 0, reason: size);
              expect(dialog, findsNothing, reason: size);
              tester.platformDispatcher.textScaleFactorTestValue = 1;
              tester.view.physicalSize = const Size(390 * 3, 3200 * 3);
              await settle(tester);
            }
            await tester.pumpWidget(const SizedBox.shrink());
            await settle(tester);
            await tester.pump(const Duration(seconds: 61));
          },
        );
      }
    }
  }
}
