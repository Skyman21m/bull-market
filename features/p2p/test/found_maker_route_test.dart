import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/repositories/garage_key_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/trade/active_trade.dart';
import 'package:p2p/src/domain/trade/bond_payment.dart';
import 'package:p2p/src/domain/trade/escrow_contract.dart';
import 'package:p2p/src/domain/trade/trade_status.dart' show InvoiceStep;
import 'package:p2p/src/domain/trade/wallet_rate_check.dart';
import 'package:p2p/src/domain/usecases/trade/pay_bond_from_wallet_usecase.dart';
import 'package:p2p/src/presentation/p2p_formats.dart';
import 'package:p2p/src/ui/trade/bond_payment_panel.dart';
import 'package:p2p/src/ui/trade/pay_confirmation_card.dart';
import 'package:p2p/src/ui/widgets/moved_tap_guard.dart';
import 'package:p2p/src/domain/trade/trade_edges.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/presentation/active_trades_cubit.dart';
import 'package:p2p/src/ui/found_order_screen.dart';
import 'package:p2p/src/ui/garage/robot_coordinator_panel.dart';
import 'package:p2p/src/ui/trade/trade_screen.dart';
import 'package:p2p/testing.dart';
import 'package:primitives/primitives.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/fakes.dart' show bookOrder, parseOrders;
import 'support/garage_words.dart';
import 'support/harness.dart';
import 'support/note_relays.dart';
import 'support/robot_coordinators.dart';
import 'support/trade_harness.dart' show tradeKey;

/// The take-over of a trade found again whose robot made the order (#359, its third pull request's second part, decided on 2026-12-03: as the official client opens a pasted key's active order on its trade screen, the screen of an order made here, no screen, alert or text of its own), and its payment from the wallet (#359's last pull request: the maker bond at 0 and a maker seller's collateral at 6 and 7, contract by contract), on the app's real composition: `P2pFeature().route` over `setUpP2pForTesting`, temple played by [ScriptedMakerCoordinator] (never a real coordinator), relays in memory, the keys of the public test phrase « abandon ×11 about » derived by the real package; the wallet a fake that counts its calls and pays nothing real.
///
/// Robot 0 of internal Garage Key 0 is bound again to temple by the note of the words, with no record on the device; temple holds it as the maker of order 42 (made before on a device since lost), at the status of each test. « Active order #42 » reads the order once, takes the trade over (the record, found terms of the side `maker` and the first trail, in one transaction) and opens the trade screen of a maker: « Pay with this wallet » at the maker bond's and the collateral's steps only, the bond's invoice with its QR code and copy folded under « Pay with another wallet », the collateral's with its QR code and copy shown; the pause, « Unpause Order » and the cancel at 1 and 2; no renewal.
const _net = RobosatsNetwork.mainnet;

const _privacyChannel = MethodChannel('com.flutterplaza.no_screenshot_methods');

/// temple's robot requests to the scripted maker coordinator; every other request (another coordinator, a book) an empty answer.
final class _Coordinators implements CoordinatorTransport {
  ScriptedMakerCoordinator? temple;
  final List<CoordinatorRequest> all = [];

  @override
  Future<Result<CoordinatorResponse, CoordinatorTransportFailure>> send(
    CoordinatorRequest request,
  ) async {
    all.add(request);
    final temples = Federation.robosats.byAlias('temple');
    final host = Uri.parse(temples?.origins(_net).onion ?? '').host;
    if (request.url.host == host && request.robot != null) {
      final scripted = temple ?? (throw StateError('temple not ready'));
      return scripted.send(request);
    }
    return Ok(
      CoordinatorResponse(
        statusCode: 404,
        headers: const {'content-type': 'application/json'},
        body: utf8.encode(jsonEncode({'not_found': 'No orders found'})),
      ),
    );
  }

  List<CoordinatorRequest> get robotRequests => [
    for (final request in all)
      if (request.robot != null) request,
  ];
}

final class _TempleDecoder implements Bolt11Decoder {
  ScriptedMakerCoordinator? temple;

  @override
  Result<Bolt11Invoice, Bolt11Refusal> decode(String invoice) =>
      (temple ?? (throw StateError('temple not ready'))).decoder.decode(
        invoice,
      );
}

Coordinator _coordinator(String alias) =>
    Federation.robosats.byAlias(alias) ?? (throw StateError(alias));

WordsNoteCoordinator _tagOf(String alias) {
  final identity =
      CoordinatorIdentity.of(_coordinator(alias), _net) ??
      (throw StateError('a coordinator without an onion address'));
  return WordsNoteCoordinator.ofIdentity(
    network: _net,
    alias: identity.alias,
    onion: identity.onion,
    nodeKeys: identity.nodeKeys,
    nostrKey: identity.nostrKey,
  );
}

Future<T> _wait<T>(WidgetTester tester, Future<T> Function() run) async {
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

/// One app over the note of the words that binds robot 0 of internal Garage Key 0 again to temple, which holds it as the maker of order 42 at [status], a buy order ([seller] false: the maker buys) or a sell order; the Garage shown on robot 0.
final class _Scene {
  final WidgetTester tester;
  final GetIt locator;
  final _Coordinators transport;
  final ScriptedMakerCoordinator temple;
  final FakeP2pWalletPort wallet;
  final NetworkGarageKey key0;
  final P2pLocalizations l10n;
  final int orderId;

  /// Moves the composition's clock, and the coordinator's, forward by a duration.
  final void Function(Duration) advance;

  _Scene._(
    this.tester,
    this.locator,
    this.transport,
    this.temple,
    this.wallet,
    this.key0,
    this.l10n,
    this.orderId,
    this.advance,
  );

  static Future<_Scene> open(
    WidgetTester tester, {
    required Locale locale,
    required int status,
    bool seller = false,
    bool placedElsewhere = false,
    bool range = false,
    Size size = const Size(390, 2600),
    double textScale = 1,
  }) async {
    tester.view
      ..physicalSize = size * 3
      ..devicePixelRatio = 3;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_privacyChannel, (call) async => true);
    addTearDown(
      () => messenger.setMockMethodCallHandler(_privacyChannel, null),
    );
    FakeSecureStoragePlatform().install();
    // In the past of any run: a robot's signature is never dated after the test runs.
    var now = DateTime.utc(2026, 12, 2, 12);
    final words = TestWordsPort(noteKey: true);
    final relays = FakeNoteRelays();
    final noteRelays = nostrRelaysOfNetwork(Federation.robosats, _net);
    await tester.runAsync(() async {
      await words.precompute([(_net, 0)], noteKeys: [_net]);
      final material = switch (await words.wordsNoteKey(_net)) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };
      final note = WordsNote.compose(
        WordsNoteKeys.fromNoteKey(material.bytes),
        WordsNoteContent(
          index: 0,
          coordinators: [_tagOf('temple'), if (placedElsewhere) _tagOf('lake')],
          links: [
            WordsNoteLink.internal(0, 0, _tagOf('temple')),
            if (placedElsewhere) WordsNoteLink.internal(0, 0, _tagOf('lake')),
          ],
        ),
        now: now.subtract(const Duration(days: 2)),
        random: Random(7),
      );
      for (final relay in noteRelays) {
        relays.on(relay).add(eventOf(note));
      }
    });
    final pairs = <RobotHashId, RobotPgpKey>{};
    final vault = Secrets(scratchDirectory: () async => '.').garageKeys();
    final locator = GetIt.asNewInstance();
    addTearDown(locator.reset);
    final wallet = FakeP2pWalletPort(Ok(Sats.fromInt(5000000)));
    final transport = _Coordinators();
    final decoder = _TempleDecoder();
    setUpP2pForTesting(
      locator,
      transport: transport,
      torStates: () => Stream.value(P2pTorState.ready),
      clock: () => now,
      garageKeys: vault,
      derivedGarageKeys: words,
      robotKeys: PairsByRobot(pairs),
      noteRelays: relays,
      noteCompute: InlineNoteCompute(),
      wallet: wallet,
      bolt11Decoder: decoder,
    );
    expect(
      await _wait(tester, () => locator<GarageKeyRepository>().keyring(_net)),
      isA<Ok<Object?, Failure>>(),
    );
    final key0 = switch (await _wait(
      tester,
      () => locator<GarageKeyRepository>().derived(_net, 0),
    )) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    };
    final identities = [for (var i = 0; i < 4; i++) robotOf(key0, i).identity];
    final temple = ScriptedMakerCoordinator(
      network: _net,
      robots: identities,
      clock: () => now,
    );
    late final int orderId;
    await tester.runAsync(() async {
      final robot = identities[0];
      final pair = pairOf(robot);
      pairs[robot.hashId] = pair;
      orderId = temple
          .heldBy(
            robot,
            publicKeyArmored: pair.publicKey.armored,
            encryptedPrivateKeyArmored: pair.encryptedPrivateKeyArmored,
            status: status,
            type: seller ? 1 : 0,
            taker: identities[3],
            range: range,
          )
          .id;
    });
    if (placedElsewhere) {
      // Bound to temple before the note is read, which names lake too: the binding stays, and a link places the robot elsewhere (#349).
      final temples =
          CoordinatorIdentity.of(_coordinator('temple'), _net) ??
          (throw StateError('no temple'));
      await _wait(
        tester,
        () => locator<P2pDatabase>().customStatement(
          'INSERT INTO robot_bindings (network, key_fingerprint, robot_index, '
          'coordinator_alias, coordinator_onion, coordinator_node_keys, '
          'coordinator_nostr_key, bound_at, provenance) VALUES '
          "('mainnet', '${robotOf(key0, 0).slot.keyFingerprint.hex}', 0, 'temple', "
          "'${temples.onion}', '${temples.nodeKeys.join(',')}', "
          "'${temples.nostrKey}', 5, 'acknowledged')",
        ),
      );
    }
    transport.temple = temple;
    decoder.temple = temple;
    final scene = _Scene._(
      tester,
      locator,
      transport,
      temple,
      wallet,
      key0,
      lookupP2pLocalizations(locale),
      orderId,
      (by) => now = now.add(by),
    );
    final router = GoRouter(
      initialLocation: P2pFeature.path,
      routes: [const P2pFeature().route(locator, network: (_) => _net)],
    );
    await tester.pumpWidget(routerHarness(router, locale: locale));
    await scene.pumpFor(const Duration(seconds: 1));
    await tester.tap(find.text(scene.l10n.p2pNavGarage));
    await scene.pumpFor(const Duration(seconds: 8));
    return scene;
  }

  static NetworkRobot robotOf(NetworkGarageKey key, int index) =>
      switch (key.firstUsableRobot(index)) {
        Ok(:final value) when value.accountIndex == index => value,
        _ => throw StateError('no robot $index'),
      };

  RobotIdentity robot(int index) => robotOf(key0, index).identity;

  Future<void> pumpFor(Duration duration) async {
    final steps = duration.inMilliseconds ~/ 100;
    for (var i = 0; i < steps; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// The work away from the UI isolate (the proofs of the robot's pair, the database) and the screen, given [rounds] steps.
  Future<void> settle([int rounds = 30]) async {
    for (var i = 0; i < rounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  Finder get activeLink => find.byKey(RobotCoordinatorPanel.activeOrderLink);

  Future<void> tapActive() async {
    await tester.ensureVisible(activeLink);
    await tester.tap(activeLink);
    await settle();
  }

  /// The watch of the trade screen reads the order again at its own pace: the time of a few of its reads given.
  ///
  /// [seconds] covers the cadence of the status shown: 100 s at 11, 300 s at 16 (`trade_cadence.dart`).
  Future<void> readAgain({int seconds = 80}) async {
    for (var i = 0; i < seconds ~/ 2; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(seconds: 2));
    }
  }

  Future<void> tapAndSettle(Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pump();
    await tester.tap(finder);
    await settle(40);
  }

  Future<List<Map<String, Object?>>> rows(String sql) async => [
    for (final row in await _wait(
      tester,
      () => locator<P2pDatabase>().customSelect(sql).get(),
    ))
      row.data,
  ];

  /// The rows of the trades, as (robot, order, role, origin, open).
  Future<List<(int, int?, String, String, bool)>> trades() async => [
    for (final row in await rows(
      'SELECT robot_index, order_id, role, origin, closed_at '
      'FROM trades ORDER BY robot_index',
    ))
      (
        row['robot_index'] as int,
        row['order_id'] as int?,
        row['role'] as String,
        row['origin'] as String,
        row['closed_at'] == null,
      ),
  ];

  /// Nothing asked of the wallet that would pay.
  void expectNothingPaid({String? reason}) {
    expect(wallet.quoted, isEmpty, reason: reason);
    expect(wallet.paid, isEmpty, reason: reason);
  }

  /// Nothing asked of the wallet that would pay, and « Pay with this wallet » never shown.
  void expectWalletClosed({String? reason}) {
    expectNothingPaid(reason: reason);
    expect(
      find.text(l10n.p2pPayWithThisWallet, skipOffstage: false),
      findsNothing,
      reason: reason,
    );
  }

  /// The robot requests: each to temple, with the robot's short header (no key, never a first contact).
  void expectShortHeadersAtTemple() {
    final temple = Uri.parse(
      _coordinator('temple').origins(_net).onion ?? '',
    ).host;
    for (final request in transport.robotRequests) {
      expect(request.url.host, temple);
      expect(
        request.headers['Authorization']?.split(' | '),
        hasLength(1),
        reason: request.url.path,
      );
    }
  }

  Future<void> close() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump(const Duration(seconds: 61));
  }
}

/// The position each status the scene opens at leaves a maker's trail at.
const _positions = {
  0: 'makerBondStep',
  1: 'public',
  2: 'paused',
  6: 'waitingForBoth',
  7: 'waitingForEscrow',
  8: 'waitingForPayout',
  9: 'chatting',
  10: 'fiatSent',
};

void main() {
  for (final locale in const [Locale('en'), Locale('fr')]) {
    final lang = locale.languageCode;
    for (final seller in [false, true]) {
      final side = seller ? 'seller' : 'buyer';
      testWidgets(
        '« Active order #42 » of a robot restored by the note, the maker who is the $side, at each status 0, 1, 2 and 6 to 10, in $lang: one read at temple, the take-over recorded (the record recovered and open, found terms of the side `maker`, the first trail at its position, its history unknown), the trade screen of a maker opened with the warning of an unknown history; « Pay with this wallet » at the maker bond (its invoice and QR code under « Pay with another wallet ») and at a seller\'s collateral (its QR code shown) and nowhere else, nothing paid without a tap; the pause, « Unpause Order » and the cancel at 1 and 2; the buyer\'s payout at 6 and 8, the chat\'s confirmations at 9 and 10',
        (tester) async {
          for (final MapEntry(key: status, value: position)
              in _positions.entries) {
            final reason = 'status $status, $side';
            final scene = await _Scene.open(
              tester,
              locale: locale,
              status: status,
              seller: seller,
            );
            final l10n = scene.l10n;
            expect(scene.activeLink, findsOneWidget, reason: reason);
            await scene.tapActive();
            expect(find.byType(TradeScreen), findsOneWidget, reason: reason);
            expect(
              find.byType(FoundOrderScreen, skipOffstage: false),
              findsNothing,
              reason: reason,
            );
            expect(await scene.trades(), [
              (0, scene.orderId, side, 'recovered', true),
            ], reason: reason);
            expect(
              await scene.rows(
                'SELECT role, side, order_type, amount, is_range, min_amount '
                'FROM found_terms',
              ),
              [
                {
                  'role': side,
                  'side': 'maker',
                  'order_type': seller ? 1 : 0,
                  'amount': 100.0,
                  'is_range': 0,
                  'min_amount': null,
                },
              ],
              reason: reason,
            );
            expect(
              await scene.rows(
                'SELECT position, history_unknown, take FROM trade_trails',
              ),
              [
                {'position': position, 'history_unknown': 1, 'take': 0},
              ],
              reason: reason,
            );
            expect(await scene.rows('SELECT * FROM maker_terms'), isEmpty);
            expect(await scene.rows('SELECT * FROM trade_terms'), isEmpty);
            expect(
              find.text(l10n.p2pTradeWarnHistoryUnknown),
              findsOneWidget,
              reason: reason,
            );
            // The wallet offered at the maker's steps that pay, and there only (#359, last pull request): the maker bond at 0, its invoice, QR code and copy under « Pay with another wallet », closed, as for an order made here; a seller's collateral at 6 and 7, its QR code under the wallet's offer.
            final pays =
                status == 0 || (seller && (status == 6 || status == 7));
            expect(
              find.text(l10n.p2pTradePayOtherWallet, skipOffstage: false),
              status == 0 ? findsOneWidget : findsNothing,
              reason: reason,
            );
            expect(
              find.byType(QrImageView, skipOffstage: false),
              pays && status != 0 ? findsOneWidget : findsNothing,
              reason: reason,
            );
            expect(
              find.text(l10n.p2pPayWithThisWallet, skipOffstage: false),
              pays ? findsOneWidget : findsNothing,
              reason: reason,
            );
            for (final unavailable in [
              l10n.p2pPayWalletUnavailable,
              l10n.p2pPayEscrowWalletUnavailable,
            ]) {
              expect(
                find.text(unavailable, skipOffstage: false),
                findsNothing,
                reason: reason,
              );
            }
            expect(
              find.textContaining('PUBLISH', skipOffstage: false),
              status == 0 && lang == 'en' ? findsOneWidget : findsNothing,
              reason: reason,
            );
            // The maker's public and paused order: its text, its pause or « Unpause Order », and the cancel.
            expect(
              find.textContaining(l10n.p2pTradeTitleOrderPublic),
              status == 1 ? findsOneWidget : findsNothing,
              reason: reason,
            );
            expect(
              find.byTooltip(l10n.p2pTradePauseOrder),
              status == 1 ? findsOneWidget : findsNothing,
              reason: reason,
            );
            expect(
              find.textContaining(l10n.p2pTradeTitleOrderPaused),
              status == 2 ? findsOneWidget : findsNothing,
              reason: reason,
            );
            expect(
              find.text(l10n.p2pTradeUnpauseOrder),
              status == 2 ? findsOneWidget : findsNothing,
              reason: reason,
            );
            expect(
              find.text(l10n.p2pCommonCancel, skipOffstage: false),
              // At 0, 1 and 2 free; at 6 and 7 at the bond's risk, as for an order made here.
              [0, 1, 2, 6, 7].contains(status) ? findsOneWidget : findsNothing,
              reason: reason,
            );
            expect(
              find.text(l10n.p2pPayoutSubmit),
              !seller && (status == 6 || status == 8)
                  ? findsOneWidget
                  : findsNothing,
              reason: reason,
            );
            // A maker buyer waiting for the collateral (7), a maker seller for the buyer's invoice (8): the maker's line, the order going back to the book with its bond locked.
            expect(
              find.text(l10n.p2pTradeEscrowWaitMaker),
              !seller && status == 7 ? findsOneWidget : findsNothing,
              reason: reason,
            );
            expect(
              find.text(l10n.p2pTradePayoutWaitMaker),
              seller && status == 8 ? findsOneWidget : findsNothing,
              reason: reason,
            );
            expect(
              find.text(l10n.p2pEndConfirmSent('100', 'EUR')),
              !seller && status == 9 ? findsOneWidget : findsNothing,
              reason: reason,
            );
            expect(
              find.text(l10n.p2pEndConfirmReceived('100', 'EUR')),
              seller && (status == 9 || status == 10)
                  ? findsOneWidget
                  : findsNothing,
              reason: reason,
            );
            expect(find.byKey(const ValueKey('trade-renew')), findsNothing);
            scene.expectShortHeadersAtTemple();
            scene.expectNothingPaid(reason: reason);
            await scene.close();
          }
        },
        timeout: const Timeout(Duration(minutes: 9)),
      );
    }
  }

  for (final locale in const [Locale('en'), Locale('fr')]) {
    testWidgets(
      'a maker taken over at 1, in ${locale.languageCode}: the pause, then « Unpause Order », each sent once and signed, as for an order made here; then the cancel, free, the order cancelled and the trade closed',
      (tester) async {
        final scene = await _Scene.open(tester, locale: locale, status: 1);
        final l10n = scene.l10n;
        await scene.tapActive();
        expect(
          find.textContaining(l10n.p2pTradeTitleOrderPublic),
          findsOneWidget,
        );
        await scene.tapAndSettle(find.byTooltip(l10n.p2pTradePauseOrder));
        expect(scene.temple.order(scene.orderId).status, 2);
        expect(
          scene.temple.received.where((k) => k == ScriptedMakerRequest.pause),
          hasLength(1),
        );
        expect(
          find.textContaining(l10n.p2pTradeTitleOrderPaused),
          findsOneWidget,
        );
        await scene.tapAndSettle(find.text(l10n.p2pTradeUnpauseOrder));
        expect(scene.temple.order(scene.orderId).status, 1);
        expect(
          scene.temple.received.where((k) => k == ScriptedMakerRequest.pause),
          hasLength(2),
        );
        expect(
          find.textContaining(l10n.p2pTradeTitleOrderPublic),
          findsOneWidget,
        );
        // The cancel of a maker's public order: one tap, no dialog, the bond returned (`CancelButton.tsx:30`).
        await scene.tapAndSettle(find.text(l10n.p2pCommonCancel));
        expect(scene.temple.order(scene.orderId).status, 4);
        expect(
          scene.temple.received.where((k) => k == ScriptedMakerRequest.cancel),
          hasLength(1),
        );
        expect(await scene.trades(), [
          (0, scene.orderId, 'buyer', 'recovered', false),
        ]);
        scene.expectWalletClosed();
        await scene.close();
      },
    );
  }

  testWidgets(
    'a maker taken over at 2: the cancel, free, the order cancelled and the trade closed; nothing of the wallet',
    (tester) async {
      final scene = await _Scene.open(
        tester,
        locale: const Locale('en'),
        status: 2,
        seller: true,
      );
      final l10n = scene.l10n;
      await scene.tapActive();
      expect(
        find.textContaining(l10n.p2pTradeTitleOrderPaused),
        findsOneWidget,
      );
      await scene.tapAndSettle(find.text(l10n.p2pCommonCancel));
      expect(scene.temple.order(scene.orderId).status, 4);
      expect(await scene.trades(), [
        (0, scene.orderId, 'seller', 'recovered', false),
      ]);
      scene.expectWalletClosed();
      await scene.close();
    },
  );

  testWidgets(
    'two contracts: taken over public, taken (6), back in the book (1), taken by another (6): the trail follows, the second contract seen since the take-over is its contract 1; a seller\'s collateral of each contract shown with its QR code and « Pay with this wallet », nothing paid without a tap',
    (tester) async {
      final scene = await _Scene.open(
        tester,
        locale: const Locale('en'),
        status: 1,
        seller: true,
      );
      await scene.tapActive();
      expect(await scene.rows('SELECT position, take FROM trade_trails'), [
        {'position': 'public', 'take': 0},
      ]);
      // Time passes between the contracts, as it does at a coordinator: a next contract starts later than the one before.
      scene.advance(const Duration(minutes: 5));
      scene.temple.take(scene.orderId, scene.robot(3));
      await scene.readAgain();
      expect(await scene.rows('SELECT position, take FROM trade_trails'), [
        {'position': 'waitingForBoth', 'take': 0},
      ]);
      expect(find.byType(QrImageView), findsOneWidget);
      // The collateral of a maker who sells, offered to the wallet.
      expect(find.text(scene.l10n.p2pPayWithThisWallet), findsOneWidget);
      scene.expectNothingPaid();
      final first = (await scene.rows(
        'SELECT escrow_hash FROM trade_trails',
      )).single['escrow_hash'];
      expect(first, isA<String>());
      scene.temple.backToBook(scene.orderId);
      await scene.readAgain();
      expect((await scene.rows('SELECT position FROM trade_trails')).single, {
        'position': 'public',
      });
      scene.advance(const Duration(minutes: 5));
      scene.temple.take(scene.orderId, scene.robot(2));
      await scene.readAgain();
      final trail = (await scene.rows(
        'SELECT position, take, escrow_hash FROM trade_trails',
      )).single;
      expect(trail['position'], 'waitingForBoth');
      expect(trail['take'], 1);
      expect(trail['escrow_hash'], isNot(first));
      expect(find.byType(QrImageView), findsOneWidget);
      expect(find.text(scene.l10n.p2pPayWithThisWallet), findsOneWidget);
      scene.expectNothingPaid();
      await scene.close();
    },
  );

  testWidgets(
    'the ends of a maker taken over, read by the trade screen: expired (5) and « Trade finished! » (14) offer no « Renew Order » nor « Renew » (the terms of the creation are lost); the trade closed',
    (tester) async {
      for (final end in [5, 14]) {
        final scene = await _Scene.open(
          tester,
          locale: const Locale('en'),
          status: end == 5 ? 1 : 10,
          seller: end == 14,
        );
        await scene.tapActive();
        expect(find.byType(TradeScreen), findsOneWidget);
        if (end == 5) {
          scene.temple.expire(scene.orderId);
        } else {
          scene.temple
            ..sellerConfirms(scene.orderId)
            ..buyerPaid(scene.orderId);
        }
        await scene.readAgain();
        expect(
          (await scene.rows('SELECT position FROM trade_trails')).single,
          {'position': end == 5 ? 'expired' : 'succeeded'},
          reason: '$end',
        );
        expect(await scene.trades(), [
          (
            0,
            scene.orderId,
            end == 14 ? 'seller' : 'buyer',
            'recovered',
            false,
          ),
        ], reason: '$end');
        expect(find.byKey(const ValueKey('trade-renew')), findsNothing);
        expect(find.text(scene.l10n.p2pRenewOrder), findsNothing);
        scene.expectWalletClosed();
        await scene.close();
      }
    },
  );

  testWidgets(
    'the later statuses of a maker taken over read by the trade screen: 11, 16, then 17 and 18 ending the trade, buyer and seller; 13 and 15 for a buyer; as for an order made here (no « Renew », never the wallet)',
    (tester) async {
      for (final seller in [false, true]) {
        for (final (end, endPosition) in const [
          (17, 'makerLostDispute'),
          (18, 'takerLostDispute'),
        ]) {
          final reason = 'seller $seller, end $end';
          final scene = await _Scene.open(
            tester,
            locale: const Locale('en'),
            status: 10,
            seller: seller,
          );
          final l10n = scene.l10n;
          await scene.tapActive();
          // Each status read at the screen's own cadence: 11 every 100 s, 16 every 300 s.
          for (final (status, position, seconds) in [
            (11, 'inDispute', 150),
            (16, 'waitingDisputeResolution', 150),
            (end, endPosition, 400),
          ]) {
            scene.temple.order(scene.orderId).status = status;
            await scene.readAgain(seconds: seconds);
            expect(
              (await scene.rows('SELECT position FROM trade_trails')).single,
              {'position': position},
              reason: '$status, $reason',
            );
          }
          // 17: the maker lost the dispute; 18: the taker did.
          expect(
            find.textContaining(
              end == 17
                  ? l10n.p2pTradeTitleDisputeLost
                  : l10n.p2pTradeTitleDisputeWon,
            ),
            findsOneWidget,
            reason: reason,
          );
          expect(await scene.trades(), [
            (0, scene.orderId, seller ? 'seller' : 'buyer', 'recovered', false),
          ], reason: reason);
          expect(find.byKey(const ValueKey('trade-renew')), findsNothing);
          scene.expectWalletClosed(reason: reason);
          await scene.close();
        }
      }
      // 13 and 15 for a buyer.
      final scene = await _Scene.open(
        tester,
        locale: const Locale('en'),
        status: 10,
      );
      await scene.tapActive();
      for (final (status, position) in const [
        (13, 'sendingSats'),
        (15, 'routingFailed'),
      ]) {
        scene.temple.order(scene.orderId).status = status;
        await scene.readAgain();
        expect(
          (await scene.rows('SELECT position FROM trade_trails')).single,
          {'position': position},
          reason: '$status',
        );
      }
      expect(find.byKey(const ValueKey('trade-renew')), findsNothing);
      scene.expectWalletClosed();
      await scene.close();
    },
    timeout: const Timeout(Duration(minutes: 6)),
  );

  testWidgets(
    'a maker taken over at 1 whose cancel the coordinator answers with the whole order at 4: the order ended, its trail not breached, as for an order made here (security review of PR 373, R1)',
    (tester) async {
      final scene = await _Scene.open(
        tester,
        locale: const Locale('en'),
        status: 1,
      );
      scene.temple.cancelAnswersWholeOrder = true;
      await scene.tapActive();
      await scene.tapAndSettle(find.text(scene.l10n.p2pCommonCancel));
      expect(scene.temple.order(scene.orderId).status, 4);
      expect(await scene.trades(), [
        (0, scene.orderId, 'buyer', 'recovered', false),
      ]);
      expect(await scene.rows('SELECT position, breached FROM trade_trails'), [
        {'position': 'cancelled', 'breached': 0},
      ]);
      scene.expectWalletClosed();
      await scene.close();
    },
  );

  testWidgets(
    'a maker taken over at 1, its order paused at the coordinator between the read and the tap on « Cancel »: refused for the status moved (1020), « Tap "Cancel" again » said, nothing cancelled (functional review of PR 373, R5)',
    (tester) async {
      final scene = await _Scene.open(
        tester,
        locale: const Locale('en'),
        status: 1,
      );
      final l10n = scene.l10n;
      await scene.tapActive();
      expect(
        find.textContaining(l10n.p2pTradeTitleOrderPublic),
        findsOneWidget,
      );
      // Paused elsewhere (the official client with the same key): the cancel's guard, the status shown, no longer the stored one.
      scene.temple.pause(scene.orderId);
      await scene.tapAndSettle(find.text(l10n.p2pCommonCancel));
      expect(find.text(l10n.p2pTradeCancelMovedOnTapAgain), findsOneWidget);
      expect(scene.temple.order(scene.orderId).status, 2);
      expect(await scene.trades(), [
        (0, scene.orderId, 'buyer', 'recovered', true),
      ]);
      scene.expectWalletClosed();
      await scene.close();
    },
  );

  testWidgets(
    'a robot that made its order and that a link of the note places at lake too (#378, decided on 2026-12-08): taken over at temple, the coordinator of its binding, as any maker\'s order found again: the trade screen of a maker, found terms of the side `maker`, « Pay with this wallet » at the maker bond and at a seller\'s collateral, nothing paid without a tap; every robot request to temple with the short header, nothing to lake',
    (tester) async {
      for (final (seller, status) in [(false, 0), (true, 7)]) {
        final side = seller ? 'seller' : 'buyer';
        final reason = 'status $status, $side';
        final scene = await _Scene.open(
          tester,
          locale: const Locale('en'),
          status: status,
          seller: seller,
          placedElsewhere: true,
        );
        final l10n = scene.l10n;
        expect(scene.activeLink, findsOneWidget, reason: reason);
        await scene.tapActive();
        expect(find.byType(TradeScreen), findsOneWidget, reason: reason);
        expect(
          find.byType(FoundOrderScreen, skipOffstage: false),
          findsNothing,
          reason: reason,
        );
        expect(find.byKey(FoundOrderScreen.viewOnlyAlert), findsNothing);
        expect(await scene.trades(), [
          (0, scene.orderId, side, 'recovered', true),
        ], reason: reason);
        expect(await scene.rows('SELECT role, side FROM found_terms'), [
          {'role': side, 'side': 'maker'},
        ], reason: reason);
        expect(
          find.text(l10n.p2pTradeWarnHistoryUnknown),
          findsOneWidget,
          reason: reason,
        );
        expect(
          find.text(l10n.p2pPayWithThisWallet, skipOffstage: false),
          findsOneWidget,
          reason: reason,
        );
        scene.expectNothingPaid(reason: reason);
        scene.expectShortHeadersAtTemple();
        expect(scene.transport.robotRequests, isNotEmpty, reason: reason);
        await scene.close();
      }
    },
  );

  test(
    'the book opens as its trade an order of a maker taken over (origin recovered, a maker\'s role for the order\'s type), as an order made here; never a taker\'s record of that order, nor a closed one',
    () async {
      // A buy order: its maker buys.
      final order = (await parseOrders([bookOrder(id: 42, type: 0)])).single;
      final slot = RobotSlot(_net, switch (GarageKeyFingerprint.of(tradeKey)) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      }, 0);
      TradeRecord record(
        TradeOrigin origin,
        TradeRole role, {
        bool closed = false,
      }) => TradeRecord(
        robot: slot,
        coordinatorAlias: 'temple',
        coordinatorOnion: 'http://temple.onion',
        orderId: 42,
        role: role,
        origin: origin,
        takenAt: DateTime.utc(2026, 12, 2),
        confirmedAt: DateTime.utc(2026, 12, 2),
        closedAt: closed ? DateTime.utc(2026, 12, 2, 1) : null,
      );
      ActiveTradesListed listed(TradeRecord record) => ActiveTradesListed([
        ActiveTrade(
          record,
          const ActiveTradeAt(
            TradePosition.public,
            deadline: null,
            breached: false,
            historyUnknown: true,
          ),
        ),
      ]);
      final maker = record(TradeOrigin.recovered, TradeRole.buyer);
      expect(listed(maker).madeHere(order, _net), maker);
      final made = record(TradeOrigin.madeHere, TradeRole.buyer);
      expect(listed(made).madeHere(order, _net), made);
      expect(
        listed(
          record(TradeOrigin.recovered, TradeRole.seller),
        ).madeHere(order, _net),
        isNull,
      );
      expect(
        listed(
          record(TradeOrigin.takenHere, TradeRole.buyer),
        ).madeHere(order, _net),
        isNull,
      );
      expect(
        listed(
          record(TradeOrigin.recovered, TradeRole.buyer, closed: true),
        ).madeHere(order, _net),
        isNull,
      );
      expect(listed(maker).madeHere(order, RobosatsNetwork.testnet), isNull);
    },
  );

  group(
    'the wallet pays a maker taken over (#359, last pull request, decided on 2026-12-03)',
    () {
      /// The Bull wallet's price of a bitcoin in EUR that makes temple's sats for 100 EUR at +2 % fair.
      final fair = P2pWalletRateRead(91711);

      /// The invoice the screen shows at [status]: the maker bond at 0, the maker seller's collateral at 6 and 7.
      Bolt11TestInvoice invoiceOf(_Scene scene, int status) =>
          (status == 0
              ? scene.temple.order(scene.orderId).bond
              : scene.temple.order(scene.orderId).escrow) ??
          (throw StateError('no invoice at $status'));

      /// The swap service's quote of [invoice], as the fake wallet gives it.
      P2pWalletQuote quoteOf(Bolt11TestInvoice invoice) {
        final checked = checkedBolt11InvoiceForTesting(
          bolt11: invoice.text,
          amount: invoice.facts.amount,
          network: _net,
          paymentHash: invoice.facts.paymentHash,
          expiresAt: invoice.facts.createdAt.add(invoice.facts.expiry),
          now: invoice.facts.createdAt,
        );
        if (checked == null) fail('not a payable invoice');
        return P2pWalletQuote(
          invoice: checked,
          payin: Sats(checked.amount.value + BigInt.from(300)),
          networkFee: Sats.fromInt(27),
          balance: Sats.fromInt(5000000),
          quotedAt: invoice.facts.createdAt,
        );
      }

      /// A quote of [invoice] scripted, then « Pay with this wallet »: its confirmation.
      Future<P2pWalletQuote> confirm(
        _Scene scene,
        Bolt11TestInvoice invoice,
      ) async {
        final tester = scene.tester;
        final quote = quoteOf(invoice);
        scene.wallet.scriptQuote(Ok(quote));
        final offer = find.text(scene.l10n.p2pPayWithThisWallet);
        await tester.ensureVisible(offer);
        await tester.pump();
        await tester.tap(offer);
        await scene.settle(20);
        expect(find.byKey(PayConfirmationCard.goBack), findsOneWidget);
        // « Pay » just shown ignores taps for a moment (security review of #291, B1): a user's tap comes later.
        await tester.pump(MovedTapGuard.afterMove);
        return quote;
      }

      Finder payOf(_Scene scene, P2pWalletQuote quote) => find.text(
        scene.l10n.p2pPayConfirm(
          P2pFormats(scene.l10n).sats(quote.total.value.toInt()),
        ),
      );

      /// Two quick taps on « Pay » of [quote], the wallet answering with [payment] on its way; then its records hold it.
      Future<void> payTwice(
        _Scene scene,
        P2pWalletQuote quote,
        P2pWalletPayment payment,
      ) async {
        final tester = scene.tester;
        final pay = payOf(scene, quote);
        await tester.ensureVisible(pay);
        await tester.pump();
        scene.wallet
          ..scriptPayment(Ok(payment))
          ..setProgress(payment, const Ok(P2pWalletPaymentPending()));
        await tester.tap(pay);
        await tester.tap(pay, warnIfMissed: false);
        await tester.pump();
        await scene.settle(20);
        scene.wallet.setFound(
          payment.paymentHash,
          P2pWalletPaymentFound(
            payment: payment,
            progress: const P2pWalletPaymentPending(),
          ),
        );
      }

      Future<List<Map<String, Object?>>> payments(_Scene scene) => scene.rows(
        'SELECT step, payment_hash, take FROM trade_payments ORDER BY take, step',
      );

      for (final locale in const [Locale('en'), Locale('fr')]) {
        testWidgets(
          'a maker buyer and a maker seller at 0, a maker seller at 6 and at 7, in ${locale.languageCode}: « Pay with this wallet », the card of the confirmation with the sentence against paying twice above « Go back » and « Pay »; two taps on « Pay »: one quote, one payment, of the invoice shown, its exact amount, recorded once under contract 0; then followed, never offered again, the screen opened again included',
          (tester) async {
            for (final (status, seller) in const [
              (0, false),
              (0, true),
              (6, true),
              (7, true),
            ]) {
              final reason = 'status $status, ${seller ? 'seller' : 'buyer'}';
              final scene = await _Scene.open(
                tester,
                locale: locale,
                status: status,
                seller: seller,
              );
              final l10n = scene.l10n;
              scene.wallet.rate = fair;
              await scene.tapActive();
              expect(find.byType(TradeScreen), findsOneWidget, reason: reason);
              expect(
                find.text(l10n.p2pPayWithThisWallet),
                findsOneWidget,
                reason: reason,
              );
              final invoice = invoiceOf(scene, status);
              // Before it is offered, the wallet's own records asked of the invoice's hash.
              expect(
                scene.wallet.found,
                contains(invoice.facts.paymentHash),
                reason: reason,
              );
              final quote = await confirm(scene, invoice);
              final sentence = find.byKey(PayConfirmationCard.foundPaidBefore);
              expect(
                find.descendant(
                  of: sentence,
                  matching: find.text(l10n.p2pPayFoundPaidBefore),
                ),
                findsOneWidget,
                reason: reason,
              );
              final pay = payOf(scene, quote);
              expect(pay, findsOneWidget, reason: reason);
              expect(
                tester.getBottomLeft(sentence).dy,
                lessThan(tester.getTopLeft(pay).dy),
                reason: reason,
              );
              expect(
                tester.getBottomLeft(sentence).dy,
                lessThan(
                  tester.getTopLeft(find.byKey(PayConfirmationCard.goBack)).dy,
                ),
                reason: reason,
              );
              // The first contract of the take-over: no earlier collateral, no new contract to say.
              expect(
                find.byKey(PayConfirmationCard.earlierBlock),
                findsNothing,
                reason: reason,
              );
              expect(scene.wallet.quoted, hasLength(1), reason: reason);
              expect(
                scene.wallet.quoted.single.paymentHash,
                invoice.facts.paymentHash,
                reason: reason,
              );
              final payment = P2pWalletPayment(
                id: 'swap-maker-$status',
                paymentHash: invoice.facts.paymentHash,
              );
              await payTwice(scene, quote, payment);
              expect(scene.wallet.paid, hasLength(1), reason: reason);
              // On its way: « Pay with another wallet » closed, with neither the QR code nor the copy of the invoice, nothing to pay it a second time (functional review of PR 375, R1).
              expect(find.byType(QrImageView), findsNothing, reason: reason);
              expect(
                find.text(l10n.p2pTradeCopyToClipboard),
                findsNothing,
                reason: reason,
              );
              final (paidInvoice, paidQuote) = scene.wallet.paid.single;
              expect(paidInvoice.paymentHash, invoice.facts.paymentHash);
              expect(paidInvoice.amount, invoice.facts.amount, reason: reason);
              expect(paidQuote.total, quote.total, reason: reason);
              expect(await payments(scene), [
                {
                  'step': status == 0 ? 'bond' : 'escrow',
                  'payment_hash': invoice.facts.paymentHash,
                  'take': 0,
                },
              ], reason: reason);
              expect(
                find.text(l10n.p2pPayWithThisWallet),
                findsNothing,
                reason: reason,
              );
              // The screen left and opened again: the payment recorded is followed, never offered again.
              await tester.tap(find.byIcon(Icons.arrow_back).first);
              await scene.pumpFor(const Duration(seconds: 2));
              await scene.tapActive();
              expect(find.byType(TradeScreen), findsOneWidget, reason: reason);
              expect(
                find.text(l10n.p2pPayWithThisWallet),
                findsNothing,
                reason: reason,
              );
              expect(scene.wallet.paid, hasLength(1), reason: reason);
              await scene.close();
            }
          },
          timeout: const Timeout(Duration(minutes: 8)),
        );
      }

      /// [run] taken to its end with the screen running: the work away from the UI isolate and the screen's frames, in turn.
      Future<T> during<T>(_Scene scene, Future<T> Function() run) async {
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
        for (var i = 0; i < 80 && !done; i++) {
          await scene.settle(1);
        }
        if (error case final error?) throw error;
        if (!done) throw StateError('never done');
        return value;
      }

      Matcher refusedWith<T>() => isA<Err<P2pWalletPayment, BondPayRefusal>>()
          .having((e) => e.failure, 'failure', isA<T>());

      testWidgets(
        'a maker seller taken over, « Pay » asked of the use case directly (security review of PR 375, R1): with no contract confirmed, or with another contract\'s, refused before the wallet is asked, nothing paid nor recorded; at contract 1, the collateral of contract 0 « refund pending » at the confirmation and found kept since: a new confirmation asked, with that collateral kept, nothing paid; the new confirmation pays, under contract 1',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: const Locale('en'),
            status: 1,
            seller: true,
          );
          scene.wallet.rate = fair;
          await scene.tapActive();
          scene.advance(const Duration(minutes: 5));
          scene.temple.take(scene.orderId, scene.robot(3));
          await scene.readAgain();
          expect(find.text(scene.l10n.p2pPayWithThisWallet), findsOneWidget);
          final usecase = scene.locator<PayBondFromWalletUsecase>(
            instanceName: InvoiceStep.escrow.name,
          );
          final record = tester
              .widget<BondPaymentPanel>(find.byType(BondPaymentPanel).first)
              .request
              .record;
          expect(record.origin, TradeOrigin.recovered);
          // A wallet asked to pay where nothing is scripted throws « No payment scripted », which does not say why the test failed: the use case asked the wallet where it should have refused before it.
          Future<Result<P2pWalletPayment, BondPayRefusal>> pay(
            P2pWalletQuote quote,
            EscrowContract? contract,
          ) async {
            final asked = scene.wallet.paid.length;
            try {
              return await during(
                scene,
                () => usecase.payBond(
                  record,
                  accepted: quote,
                  contract: contract,
                ),
              );
            } on StateError catch (error) {
              expect(
                scene.wallet.paid,
                hasLength(asked),
                reason:
                    'the wallet was asked to pay ($error): the use case should have refused before asking it',
              );
              rethrow;
            }
          }

          Future<EscrowContract> contractOf(P2pWalletQuote quote) async =>
              switch (await during(
                scene,
                () => usecase.escrowContractOf(record, quote),
              )) {
                Ok(value: final contract?) => contract,
                final other => fail('no contract: $other'),
              };

          // Contract 0: no contract confirmed, then a contract of another take.
          final first = invoiceOf(scene, 6);
          final quote0 = quoteOf(first);
          expect(
            await pay(quote0, null),
            refusedWith<BondPayContractNotConfirmed>(),
          );
          final contract0 = await contractOf(quote0);
          expect(contract0.take, 0);
          expect(
            await pay(
              quote0,
              EscrowContract(
                take: 1,
                escrow: contract0.escrow,
                earlier: contract0.earlier,
              ),
            ),
            refusedWith<BondPayContractNotConfirmed>(),
          );
          scene.expectNothingPaid();
          expect(await payments(scene), isEmpty);

          // The collateral of contract 0 paid from the wallet, through the screen; then the service refunding it, not back yet.
          final quote = await confirm(scene, first);
          final payment0 = P2pWalletPayment(
            id: 'swap-c0',
            paymentHash: first.facts.paymentHash,
          );
          await payTwice(scene, quote, payment0);
          expect(scene.wallet.paid, hasLength(1));
          scene.wallet.setFound(
            first.facts.paymentHash,
            P2pWalletPaymentFound(
              payment: payment0,
              progress: const P2pWalletPaymentRefundPending(),
            ),
          );
          // Back in the book, taken by another: contract 1.
          scene.temple.backToBook(scene.orderId);
          await scene.readAgain();
          scene.advance(const Duration(minutes: 5));
          scene.temple.take(scene.orderId, scene.robot(2));
          await scene.readAgain();
          expect((await scene.rows('SELECT take FROM trade_trails')).single, {
            'take': 1,
          });
          final second = invoiceOf(scene, 6);
          final quote1 = quoteOf(second);
          final contract1 = await contractOf(quote1);
          expect(contract1.take, 1);
          expect(contract1.notBack.single.take, 0);
          expect(contract1.kept, isEmpty);
          expect(
            await pay(quote1, null),
            refusedWith<BondPayContractNotConfirmed>(),
          );
          // The service's failure was provisional: the collateral of contract 0 is now settled, the coordinator kept it.
          scene.wallet.setFound(
            first.facts.paymentHash,
            P2pWalletPaymentFound(
              payment: payment0,
              progress: const P2pWalletPaymentPaid(),
            ),
          );
          final again = switch (await pay(quote1, contract1)) {
            Err(failure: BondPayConfirmAgain(:final contract)) => contract,
            final other => fail('$other'),
          };
          expect(again.take, 1);
          expect(again.kept.single.take, 0);
          expect(again.notBack, isEmpty);
          expect(scene.wallet.paid, hasLength(1));
          expect(await payments(scene), [
            {
              'step': 'escrow',
              'payment_hash': first.facts.paymentHash,
              'take': 0,
            },
          ]);
          // The new confirmation, with the collateral kept, pays under contract 1.
          scene.wallet.scriptPayment(
            Ok(
              P2pWalletPayment(
                id: 'swap-c1',
                paymentHash: second.facts.paymentHash,
              ),
            ),
          );
          expect(
            await pay(quote1, await contractOf(quote1)),
            isA<Ok<P2pWalletPayment, BondPayRefusal>>(),
          );
          expect(scene.wallet.paid, hasLength(2));
          expect(
            scene.wallet.paid.last.$1.paymentHash,
            second.facts.paymentHash,
          );
          expect(await payments(scene), [
            {
              'step': 'escrow',
              'payment_hash': first.facts.paymentHash,
              'take': 0,
            },
            {
              'step': 'escrow',
              'payment_hash': second.facts.paymentHash,
              'take': 1,
            },
          ]);
          await scene.close();
        },
        timeout: const Timeout(Duration(minutes: 6)),
      );

      for (final (locale, status, seller) in const [
        (Locale('fr'), 0, false),
        (Locale('fr'), 6, true),
        (Locale('en'), 7, true),
      ]) {
        testWidgets(
          '320 × 568 at text ×3, in ${locale.languageCode}, a maker ${seller ? 'seller' : 'buyer'} taken over at $status: the card opens with its sentence against paying twice at the top of the view, wholly under the header, « Pay » reached (functional review of PR 375, R1)',
          (tester) async {
            final scene = await _Scene.open(
              tester,
              locale: locale,
              status: status,
              seller: seller,
              size: const Size(320, 568),
              textScale: 3,
            );
            scene.wallet.rate = fair;
            await scene.tapActive();
            final quote = await confirm(scene, invoiceOf(scene, status));
            await scene.settle(10);
            final view = tester.getRect(
              find
                  .descendant(
                    of: find.byType(TradeScreen),
                    matching: find.byType(ListView),
                  )
                  .first,
            );
            final sentence = find.byKey(PayConfirmationCard.foundPaidBefore);
            final top = tester.getTopLeft(sentence).dy;
            expect(top, greaterThanOrEqualTo(view.top - 0.5));
            expect(top, lessThan(view.top + view.height / 3));
            final pay = payOf(scene, quote);
            await tester.ensureVisible(pay);
            await tester.pump();
            expect(pay.hitTestable(), findsOneWidget);
            expect(scene.wallet.paid, isEmpty);
            await scene.close();
          },
        );
      }

      testWidgets(
        'a maker seller taken over, three contracts: the collateral of contract 0 paid from the wallet; back in the book, taken again: the collateral of contract 1 offered, its card alerts of the collateral of contract 0 not back, paid under contract 1; back in the book, taken again with the collateral of contract 0 presented anew: never offered',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: const Locale('en'),
            status: 1,
            seller: true,
          );
          final l10n = scene.l10n;
          scene.wallet.rate = fair;
          await scene.tapActive();
          scene.advance(const Duration(minutes: 5));
          scene.temple.take(scene.orderId, scene.robot(3));
          await scene.readAgain();
          expect((await scene.rows('SELECT take FROM trade_trails')).single, {
            'take': 0,
          });
          final first = invoiceOf(scene, 6);
          final firstQuote = await confirm(scene, first);
          await payTwice(
            scene,
            firstQuote,
            P2pWalletPayment(
              id: 'swap-c0',
              paymentHash: first.facts.paymentHash,
            ),
          );
          expect(scene.wallet.paid, hasLength(1));
          // Back in the book, taken by another: the trail's contract 1.
          scene.temple.backToBook(scene.orderId);
          await scene.readAgain();
          scene.advance(const Duration(minutes: 5));
          scene.temple.take(scene.orderId, scene.robot(2));
          await scene.readAgain();
          final trail = (await scene.rows(
            'SELECT take, escrow_hash FROM trade_trails',
          )).single;
          expect(trail['take'], 1);
          final second = invoiceOf(scene, 6);
          expect(second.facts.paymentHash, isNot(first.facts.paymentHash));
          expect(trail['escrow_hash'], second.facts.paymentHash);
          expect(find.text(l10n.p2pPayWithThisWallet), findsOneWidget);
          final secondQuote = await confirm(scene, second);
          // The collateral of contract 0, paid since the take-over and still out: the card's alert, never a refusal.
          expect(find.byKey(PayConfirmationCard.earlierBlock), findsOneWidget);
          expect(
            find.byKey(PayConfirmationCard.foundPaidBefore),
            findsOneWidget,
          );
          await payTwice(
            scene,
            secondQuote,
            P2pWalletPayment(
              id: 'swap-c1',
              paymentHash: second.facts.paymentHash,
            ),
          );
          expect(scene.wallet.paid, hasLength(2));
          expect(
            scene.wallet.paid.last.$1.paymentHash,
            second.facts.paymentHash,
          );
          expect(await payments(scene), [
            {
              'step': 'escrow',
              'payment_hash': first.facts.paymentHash,
              'take': 0,
            },
            {
              'step': 'escrow',
              'payment_hash': second.facts.paymentHash,
              'take': 1,
            },
          ]);
          // Back in the book, taken by a third robot, the collateral of contract 0 presented again: never offered, nothing quoted.
          scene.temple.backToBook(scene.orderId);
          await scene.readAgain();
          scene.advance(const Duration(minutes: 5));
          scene.temple.take(scene.orderId, scene.robot(1));
          scene.temple.order(scene.orderId).escrow = first;
          await scene.readAgain();
          expect((await scene.rows('SELECT take FROM trade_trails')).single, {
            'take': 2,
          });
          expect(find.text(l10n.p2pPayWithThisWallet), findsNothing);
          expect(scene.wallet.quoted, hasLength(2));
          expect(scene.wallet.paid, hasLength(2));
          await scene.close();
        },
        timeout: const Timeout(Duration(minutes: 6)),
      );

      testWidgets(
        'a maker seller taken over at 0 whose bond is paid from the wallet, then taken with a collateral of the bond\'s payment hash: never offered, the check refusing it as an invoice presented before (the collateral\'s line following the wallet\'s payment of that hash, the bond\'s); nothing quoted for it',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: const Locale('en'),
            status: 0,
            seller: true,
          );
          final l10n = scene.l10n;
          scene.wallet.rate = fair;
          await scene.tapActive();
          final bond = invoiceOf(scene, 0);
          final quote = await confirm(scene, bond);
          await payTwice(
            scene,
            quote,
            P2pWalletPayment(
              id: 'swap-bond',
              paymentHash: bond.facts.paymentHash,
            ),
          );
          expect(scene.wallet.paid, hasLength(1));
          scene.temple.lockMakerBond(scene.orderId);
          await scene.readAgain();
          expect(
            (await scene.rows('SELECT position FROM trade_trails')).single,
            {'position': 'public'},
          );
          scene.advance(const Duration(minutes: 5));
          scene.temple.take(scene.orderId, scene.robot(3));
          // The collateral's invoice with the bond's payment hash, its sats the trade's (`Logics.escrow_amount`).
          final made = scene.temple.order(scene.orderId);
          final seed = [
            for (var seed = 0; seed < 256; seed++)
              if (Bolt11TestInvoice(
                    network: bond.facts.network,
                    sats: 1,
                    seed: seed,
                    createdAt: bond.facts.createdAt,
                  ).facts.paymentHash ==
                  bond.facts.paymentHash)
                seed,
          ].first;
          final forged = Bolt11TestInvoice(
            network: bond.facts.network,
            sats:
                (made.lastSatoshis + made.lastSatoshis * scene.temple.makerFee)
                    .round(),
            seed: seed,
            createdAt: DateTime.utc(2026, 12, 2, 12, 5),
            expiry: Duration(seconds: made.escrowSeconds),
            description: "temple - Escrow amount for 'Order ${made.id}'",
          );
          expect(forged.facts.paymentHash, bond.facts.paymentHash);
          scene.temple.decoder.add(forged);
          made.escrow = forged;
          await scene.readAgain();
          expect(
            (await scene.rows('SELECT position FROM trade_trails')).single,
            {'position': 'waitingForBoth'},
          );
          // The collateral's line follows the wallet's payment of that hash, the bond's: never « Pay with this wallet ».
          expect(find.text(l10n.p2pPayWithThisWallet), findsNothing);
          // The check behind the offer, asked directly: first the wallet's own payment of that hash, on its way, refused with it.
          final request = tester
              .widget<BondPaymentPanel>(find.byType(BondPaymentPanel).first)
              .request;
          Future<Object?> check() => tester.runAsync(
            () => scene
                .locator<PayBondFromWalletUsecase>(
                  instanceName: InvoiceStep.escrow.name,
                )
                .checkBond(request.record, request.seen),
          );
          expect(
            await check(),
            isA<Err<Object?, BondPayRefusal>>().having(
              (e) => e.failure,
              'failure',
              isA<BondPayWalletRefused>(),
            ),
          );
          // The wallet's records saying that payment moved nothing: the device's records of the trade refuse an invoice presented before (`_contractOf`).
          scene.wallet.setFound(
            bond.facts.paymentHash,
            P2pWalletPaymentFound(
              payment: P2pWalletPayment(
                id: 'swap-bond',
                paymentHash: bond.facts.paymentHash,
              ),
              progress: const P2pWalletPaymentFailed(P2pWalletFunds.notSent),
            ),
          );
          expect(
            await check(),
            isA<Err<Object?, BondPayRefusal>>().having(
              (e) => e.failure,
              'failure',
              isA<BondPayEscrowSeenBefore>(),
            ),
          );
          expect(scene.wallet.quoted, hasLength(1));
          expect(scene.wallet.paid, hasLength(1));
          await scene.close();
        },
        timeout: const Timeout(Duration(minutes: 4)),
      );

      testWidgets(
        'a maker seller of a range (50 to 150 EUR) taken over, its order taken for 80 EUR at a coordinator\'s price 30 % below the Bull wallet\'s: the collateral compared with the sats of the contract\'s 80 EUR, never the range\'s largest, and the comparison warns; « Pay » still offered',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: const Locale('en'),
            status: 1,
            seller: true,
            range: true,
          );
          final l10n = scene.l10n;
          scene.wallet.rate = fair;
          await scene.tapActive();
          expect(
            await scene.rows(
              'SELECT is_range, amount, min_amount FROM found_terms',
            ),
            [
              {'is_range': 1, 'amount': 150.0, 'min_amount': 50.0},
            ],
          );
          scene.temple.prices[2] = 91711.15 / 1.3;
          scene.advance(const Duration(minutes: 5));
          scene.temple.take(scene.orderId, scene.robot(3), amount: 80);
          await scene.readAgain();
          expect(
            await scene.rows('SELECT position, taken_amount FROM trade_trails'),
            [
              {'position': 'waitingForBoth', 'taken_amount': 80.0},
            ],
          );
          expect(find.text(l10n.p2pPayWithThisWallet), findsOneWidget);
          final escrow = invoiceOf(scene, 6);
          final record = tester
              .widget<BondPaymentPanel>(find.byType(BondPaymentPanel).first)
              .request
              .record;
          final rate = await tester.runAsync(
            () => scene
                .locator<PayBondFromWalletUsecase>(
                  instanceName: InvoiceStep.escrow.name,
                )
                .rateOfBond(record, quoteOf(escrow)),
          );
          // 80 EUR at the Bull wallet's 91,711 EUR/BTC with +2 %: about 85,520 sats, the collateral about 30 % above.
          final compared = switch (rate) {
            Ok(value: final WalletRateCompared compared) => compared,
            _ => fail('no comparison: $rate'),
          };
          expect(
            compared.expected.value.toInt(),
            inInclusiveRange(85000, 86000),
          );
          expect(compared.warns, isTrue);
          scene.expectNothingPaid();
          await scene.close();
        },
      );

      testWidgets(
        'a payment of the maker bond the wallet already holds: followed, never offered, the check itself refusing with that payment; the wallet\'s records that cannot be read: never offered, the check refusing; a premium changed after the take-over: never offered',
        (tester) async {
          // The wallet holds a payment of the bond, begun before the screen opened.
          var scene = await _Scene.open(
            tester,
            locale: const Locale('en'),
            status: 0,
          );
          var l10n = scene.l10n;
          scene.wallet.rate = fair;
          // The bond's invoice is made at the first read of 0: the screen opened once, the wallet holding nothing yet.
          await scene.tapActive();
          await tester.tap(find.byIcon(Icons.arrow_back).first);
          await scene.pumpFor(const Duration(seconds: 2));
          final bond = invoiceOf(scene, 0);
          final payment = P2pWalletPayment(
            id: 'swap-before',
            paymentHash: bond.facts.paymentHash,
          );
          scene.wallet
            ..setFound(
              bond.facts.paymentHash,
              P2pWalletPaymentFound(
                payment: payment,
                progress: const P2pWalletPaymentPending(),
              ),
            )
            ..setProgress(payment, const Ok(P2pWalletPaymentPending()));
          await scene.tapActive();
          expect(find.byType(TradeScreen), findsOneWidget);
          expect(find.text(l10n.p2pPayWithThisWallet), findsNothing);
          expect(find.text(l10n.p2pPaySent('Temple of Sats')), findsOneWidget);
          Future<Object?> check() {
            final request = tester
                .widget<BondPaymentPanel>(find.byType(BondPaymentPanel))
                .request;
            return tester.runAsync(
              () => scene.locator<PayBondFromWalletUsecase>().checkBond(
                request.record,
                request.seen,
              ),
            );
          }

          expect(
            await check(),
            isA<Err<Object?, BondPayRefusal>>().having(
              (e) => e.failure,
              'failure',
              isA<BondPayWalletRefused>().having(
                (refused) => refused.refusal,
                'refusal',
                isA<P2pWalletPaymentExists>(),
              ),
            ),
          );
          scene.expectNothingPaid();
          await scene.close();
          // The wallet's records that cannot be read.
          scene = await _Scene.open(
            tester,
            locale: const Locale('en'),
            status: 0,
          );
          l10n = scene.l10n;
          scene.wallet
            ..rate = fair
            ..findRefusal = const P2pWalletUnavailable();
          await scene.tapActive();
          expect(find.byType(TradeScreen), findsOneWidget);
          expect(find.text(l10n.p2pPayWithThisWallet), findsNothing);
          expect(
            await check(),
            isA<Err<Object?, BondPayRefusal>>().having(
              (e) => e.failure,
              'failure',
              isA<BondPayWalletRefused>().having(
                (refused) => refused.refusal,
                'refusal',
                isA<P2pWalletUnavailable>(),
              ),
            ),
          );
          scene.expectNothingPaid();
          await scene.close();
          // The premium changed at the coordinator after the take-over, a maker seller at 6.
          scene = await _Scene.open(
            tester,
            locale: const Locale('en'),
            status: 6,
            seller: true,
          );
          l10n = scene.l10n;
          scene.wallet.rate = fair;
          await scene.tapActive();
          expect(find.text(l10n.p2pPayWithThisWallet), findsOneWidget);
          scene.temple.orderChanges[scene.orderId] = {'premium': '5.00'};
          await scene.readAgain();
          expect(find.text(l10n.p2pTradeWarnTerms), findsOneWidget);
          await scene.settle(20);
          expect(find.text(l10n.p2pPayWithThisWallet), findsNothing);
          scene.expectNothingPaid();
          await scene.close();
        },
        timeout: const Timeout(Duration(minutes: 5)),
      );
    },
  );

  testWidgets(
    'a maker seller of a range taken over at 10 (150 EUR), « Confirm » of « Confirm … received » tapped once the order went back to the book and the same robot took it again for 80 EUR up to 10 while the dialog was open: the trail keeps the same take, the trade sats alone tell the contract apart, so nothing is sent and « The order\'s terms have changed: your confirmation was not sent. » is said (decided on 2026-12-10), never « The order moved on » (#235); the button and the next dialog say the coordinator\'s 80 EUR, the coordinator\'s line both figures as before (#405); the next tap releases once',
    (tester) async {
      final scene = await _Scene.open(
        tester,
        locale: const Locale('en'),
        status: 10,
        seller: true,
        range: true,
      );
      final l10n = scene.l10n;
      final id = scene.orderId;
      int confirms() => scene.temple.received
          .where((kind) => kind == ScriptedMakerRequest.confirm)
          .length;
      await scene.tapActive();
      final button = find.text(l10n.p2pEndConfirmReceived('150', 'EUR'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await scene.pumpFor(const Duration(seconds: 1));
      expect(
        find.text(l10n.p2pEndConfirmReceivedTitle('150', 'EUR')),
        findsOneWidget,
      );
      // While the dialog is open: the order back in the book, which the watch reads and stores (a trail found again keeps no contract's deadline, so no contract seen late opens from it), then robot 3, the taker of the contract tapped, takes it again for 80 EUR up to 10.
      scene.temple.backToBook(id);
      await scene.readAgain(seconds: 40);
      expect(await scene.rows('SELECT position, take FROM trade_trails'), [
        {'position': 'public', 'take': 0},
      ]);
      scene.advance(const Duration(minutes: 5));
      scene.temple
        ..take(id, scene.robot(3), amount: 80)
        ..lockEscrow(id)
        ..buyerGivesInvoice(id)
        ..buyerSentFiat(id);
      await tester.tap(find.text(l10n.p2pEndConfirm));
      await scene.settle(40);
      expect(confirms(), 0);
      expect(scene.temple.sellerConfirmations, 0);
      expect(find.text(l10n.p2pEndTermsChanged), findsOneWidget);
      expect(find.text(l10n.p2pEndMovedOn), findsNothing);
      expect(await scene.rows('SELECT position, take FROM trade_trails'), [
        {'position': 'fiatSent', 'take': 0},
      ]);
      // The coordinator's figure on the button (#405, as the official client), the amount of the take kept by the trail in the coordinator's line, as before.
      final now = find.text(l10n.p2pEndConfirmReceived('80', 'EUR'));
      expect(now, findsOneWidget);
      expect(button, findsNothing);
      expect(
        find.text(
          l10n.p2pEndAmountDiffers('Temple of Sats', '80', 'EUR', '150', 'EUR'),
          skipOffstage: false,
        ),
        findsOneWidget,
      );
      await tester.ensureVisible(now);
      await tester.tap(now);
      await scene.pumpFor(const Duration(seconds: 1));
      // The dialog says the figure of the button, the one of the contract the tap hands to the use case.
      expect(
        find.text(l10n.p2pEndConfirmReceivedTitle('80', 'EUR')),
        findsOneWidget,
      );
      expect(
        find.text(l10n.p2pEndOnlyConfirmAfter('80', 'EUR')),
        findsOneWidget,
      );
      expect(
        find.text(l10n.p2pEndConfirmReceivedTitle('150', 'EUR')),
        findsNothing,
      );
      await tester.tap(find.text(l10n.p2pEndConfirm));
      await scene.settle(40);
      expect(confirms(), 1);
      expect(scene.temple.sellerConfirmations, 1);
      expect(scene.temple.order(id).status, 13);
      await scene.close();
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  testWidgets(
    'a maker seller of a range taken over at 10 (150 EUR), the coordinator then giving 80 EUR for the same contract (the same take, the same trade sats): the button and the dialog say the coordinator\'s 80 EUR, the alert of other terms and the coordinator\'s line stay; « Confirm » releases once (#405)',
    (tester) async {
      final scene = await _Scene.open(
        tester,
        locale: const Locale('en'),
        status: 10,
        seller: true,
        range: true,
      );
      final l10n = scene.l10n;
      final id = scene.orderId;
      await scene.tapActive();
      expect(
        find.text(l10n.p2pEndConfirmReceived('150', 'EUR')),
        findsOneWidget,
      );
      // The coordinator's answer alone gives another amount: its sats, `trade_satoshis` included, stay those of the contract.
      scene.temple.orderChanges[id] = {'amount': '80.00000000'};
      await scene.readAgain();
      // The same contract, its amount kept by the trail; the warning of other terms said.
      expect(await scene.rows('SELECT position, take FROM trade_trails'), [
        {'position': 'fiatSent', 'take': 0},
      ]);
      expect(find.text(l10n.p2pTradeWarnTerms), findsOneWidget);
      expect(
        find.text(
          l10n.p2pEndAmountDiffers('Temple of Sats', '80', 'EUR', '150', 'EUR'),
          skipOffstage: false,
        ),
        findsOneWidget,
      );
      final button = find.text(l10n.p2pEndConfirmReceived('80', 'EUR'));
      expect(button, findsOneWidget);
      expect(find.text(l10n.p2pEndConfirmReceived('150', 'EUR')), findsNothing);
      await tester.ensureVisible(button);
      await tester.tap(button);
      await scene.pumpFor(const Duration(seconds: 1));
      expect(
        find.text(l10n.p2pEndConfirmReceivedTitle('80', 'EUR')),
        findsOneWidget,
      );
      await tester.tap(find.text(l10n.p2pEndConfirm));
      await scene.settle(40);
      expect(scene.temple.sellerConfirmations, 1);
      expect(scene.temple.order(id).status, 13);
      await scene.close();
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  testWidgets(
    'a maker seller of a range taken over at 10 (150 EUR), « Confirm » of « Confirm … received » tapped once the order went back to the book and another robot (robot 4) took it again for 80 EUR up to 10 while the dialog was open: the trail of a trade found again keeps the taker of the contract tapped, so the state machine refuses that read (another taker, `TradeTakerChanged`) and nothing is sent: said as a read refused, never as « The order\'s terms have changed » (review of #408, C4)',
    (tester) async {
      final scene = await _Scene.open(
        tester,
        locale: const Locale('en'),
        status: 10,
        seller: true,
        range: true,
      );
      final l10n = scene.l10n;
      final id = scene.orderId;
      int confirms() => scene.temple.received
          .where((kind) => kind == ScriptedMakerRequest.confirm)
          .length;
      await scene.tapActive();
      final button = find.text(l10n.p2pEndConfirmReceived('150', 'EUR'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await scene.pumpFor(const Duration(seconds: 1));
      expect(
        find.text(l10n.p2pEndConfirmReceivedTitle('150', 'EUR')),
        findsOneWidget,
      );
      // While the dialog is open: the order back in the book, which the watch reads and stores (a trail found again keeps no contract's deadline, so no contract seen late opens from it), then robot 4, another robot than the contract's, takes it for 80 EUR up to 10.
      scene.temple.backToBook(id);
      await scene.readAgain(seconds: 40);
      expect(await scene.rows('SELECT position, take FROM trade_trails'), [
        {'position': 'public', 'take': 0},
      ]);
      scene.advance(const Duration(minutes: 5));
      scene.temple
        ..take(id, scene.robot(4), amount: 80)
        ..lockEscrow(id)
        ..buyerGivesInvoice(id)
        ..buyerSentFiat(id);
      await tester.tap(find.text(l10n.p2pEndConfirm));
      await scene.settle(40);
      expect(confirms(), 0);
      expect(scene.temple.sellerConfirmations, 0);
      expect(find.text(l10n.p2pEndNotSentReadRefused), findsOneWidget);
      expect(find.text(l10n.p2pEndTermsChanged), findsNothing);
      expect(find.text(l10n.p2pEndMovedOn), findsNothing);
      // The read refused is not kept: the trail stays in the book at the contract tapped.
      expect(await scene.rows('SELECT position, take FROM trade_trails'), [
        {'position': 'public', 'take': 0},
      ]);
      await scene.close();
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  testWidgets(
    'a maker buyer of a range taken over at 9 (150 EUR), the coordinator then giving 80 EUR for the same contract (the same take, the same trade sats): « Confirm … sent » and its dialog say the coordinator\'s 80 EUR, as the official client, the alert of other terms and the coordinator\'s line stay; « Confirm » sends « fiat sent » once (#410)',
    (tester) async {
      final scene = await _Scene.open(
        tester,
        locale: const Locale('en'),
        status: 9,
        range: true,
      );
      final l10n = scene.l10n;
      final id = scene.orderId;
      int confirms() => scene.temple.received
          .where((kind) => kind == ScriptedMakerRequest.confirm)
          .length;
      await scene.tapActive();
      expect(
        find.text(l10n.p2pEndConfirmSent('150', 'EUR')),
        findsOneWidget,
      );
      // The coordinator's answer alone gives another amount: its sats stay those of the contract.
      scene.temple.orderChanges[id] = {'amount': '80.00000000'};
      await scene.readAgain();
      expect(await scene.rows('SELECT position, take FROM trade_trails'), [
        {'position': 'chatting', 'take': 0},
      ]);
      expect(find.text(l10n.p2pTradeWarnTerms), findsOneWidget);
      expect(
        find.text(
          l10n.p2pEndAmountDiffers('Temple of Sats', '80', 'EUR', '150', 'EUR'),
          skipOffstage: false,
        ),
        findsOneWidget,
      );
      final button = find.text(l10n.p2pEndConfirmSent('80', 'EUR'));
      expect(button, findsOneWidget);
      expect(find.text(l10n.p2pEndConfirmSent('150', 'EUR')), findsNothing);
      await tester.ensureVisible(button);
      await tester.tap(button);
      await scene.pumpFor(const Duration(seconds: 1));
      expect(
        find.text(l10n.p2pEndConfirmSentTitle('80', 'EUR')),
        findsOneWidget,
      );
      expect(
        find.text(l10n.p2pEndConfirmSentTitle('150', 'EUR')),
        findsNothing,
      );
      await tester.tap(find.text(l10n.p2pEndConfirm));
      await scene.settle(40);
      expect(confirms(), 1);
      expect(scene.temple.order(id).status, 10);
      await scene.close();
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  testWidgets(
    'a maker buyer of a range taken over at 9 (150 EUR), « Confirm » of « Confirm … sent » tapped once the order went back to the book while the dialog was open: the read again no longer offers « fiat sent », so nothing is sent and « The order moved on: your confirmation was not sent. » is said; the guard is unchanged by the coordinator\'s figure on the button (#410)',
    (tester) async {
      final scene = await _Scene.open(
        tester,
        locale: const Locale('en'),
        status: 9,
        range: true,
      );
      final l10n = scene.l10n;
      final id = scene.orderId;
      int confirms() => scene.temple.received
          .where((kind) => kind == ScriptedMakerRequest.confirm)
          .length;
      await scene.tapActive();
      final button = find.text(l10n.p2pEndConfirmSent('150', 'EUR'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await scene.pumpFor(const Duration(seconds: 1));
      expect(
        find.text(l10n.p2pEndConfirmSentTitle('150', 'EUR')),
        findsOneWidget,
      );
      // While the dialog is open: the order back in the book.
      scene.temple.backToBook(id);
      await tester.tap(find.text(l10n.p2pEndConfirm));
      await scene.settle(40);
      expect(confirms(), 0);
      expect(scene.temple.order(id).status, 1);
      expect(find.text(l10n.p2pEndMovedOn), findsOneWidget);
      await scene.close();
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
