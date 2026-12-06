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

/// The take-over of a trade found again whose robot made the order (#359, its third pull request's second part, decided on 2026-12-03: as the official client opens a pasted key's active order on its trade screen, the screen of an order made here, no screen, alert or text of its own), on the app's real composition: `P2pFeature().route` over `setUpP2pForTesting`, temple played by [ScriptedMakerCoordinator] (never a real coordinator), relays in memory, the keys of the public test phrase « abandon ×11 about » derived by the real package; the wallet a fake that counts its calls, never asked to pay.
///
/// Robot 0 of internal Garage Key 0 is bound again to temple by the note of the words, with no record on the device; temple holds it as the maker of order 42 (made before on a device since lost), at the status of each test. « Active order #42 » reads the order once, takes the trade over (the record, found terms of the side `maker` and the first trail, in one transaction) and opens the trade screen of a maker: the bond's and the collateral's invoices with their QR code and copy, never « Pay with this wallet »; the pause, « Unpause Order » and the cancel at 1 and 2; no renewal.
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
  }) async {
    tester.view
      ..physicalSize = const Size(390, 2600) * 3
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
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

  /// Nothing asked of the wallet that would pay, and « Pay with this wallet » never shown.
  void expectWalletClosed({String? reason}) {
    expect(wallet.quoted, isEmpty, reason: reason);
    expect(wallet.paid, isEmpty, reason: reason);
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
        '« Active order #42 » of a robot restored by the note, the maker who is the $side, at each status 0, 1, 2 and 6 to 10, in $lang: one read at temple, the take-over recorded (the record recovered and open, found terms of the side `maker`, the first trail at its position, its history unknown), the trade screen of a maker opened with the warning of an unknown history; the bond\'s and a seller\'s collateral invoice with their QR code, never « Pay with this wallet »; the pause, « Unpause Order » and the cancel at 1 and 2; the buyer\'s payout at 6 and 8, the chat\'s confirmations at 9 and 10',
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
            // The invoices of the maker's steps that pay, with their QR code, never the wallet: the maker bond at 0, a seller's collateral at 6 and 7.
            final pays =
                status == 0 || (seller && (status == 6 || status == 7));
            expect(
              find.byType(QrImageView, skipOffstage: false),
              pays ? findsOneWidget : findsNothing,
              reason: reason,
            );
            expect(
              find.text(
                status == 0
                    ? l10n.p2pPayWalletUnavailable
                    : l10n.p2pPayEscrowWalletUnavailable,
                skipOffstage: false,
              ),
              pays ? findsOneWidget : findsNothing,
              reason: reason,
            );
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
            scene.expectWalletClosed(reason: reason);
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
    'two contracts: taken over public, taken (6), back in the book (1), taken by another (6): the trail follows, the second contract seen since the take-over is its contract 1; a seller\'s collateral of each contract shown with its QR code, never the wallet',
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
      // The collateral of a maker who sells, never offered to the wallet.
      scene.expectWalletClosed();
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
      expect(
        find.text(scene.l10n.p2pPayEscrowWalletUnavailable),
        findsOneWidget,
      );
      scene.expectWalletClosed();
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
      expect(
        await scene.rows('SELECT position, breached FROM trade_trails'),
        [
          {'position': 'cancelled', 'breached': 0},
        ],
      );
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
      expect(find.textContaining(l10n.p2pTradeTitleOrderPublic), findsOneWidget);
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
    'a robot that made its order and that a link of the note places at lake too: the sheet « View only », nothing recorded, no trade screen',
    (tester) async {
      final scene = await _Scene.open(
        tester,
        locale: const Locale('en'),
        status: 9,
        placedElsewhere: true,
      );
      expect(scene.activeLink, findsOneWidget);
      await scene.tapActive();
      expect(find.byType(FoundOrderScreen), findsOneWidget);
      expect(find.byType(TradeScreen), findsNothing);
      expect(find.byKey(FoundOrderScreen.viewOnlyAlert), findsOneWidget);
      expect(await scene.trades(), isEmpty);
      expect(await scene.rows('SELECT * FROM found_terms'), isEmpty);
      scene.expectWalletClosed();
      await scene.close();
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
}
