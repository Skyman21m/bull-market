import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart'
    show DebugSemanticsDumpOrder, SemanticsNode;
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/domain/trade/bond_payment.dart';
import 'package:p2p/src/domain/usecases/trade/pay_bond_from_wallet_usecase.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/repositories/garage_key_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/presentation/robot_coordinator_cubit.dart';
import 'package:p2p/src/presentation/robot_coordinator_state.dart';
import 'package:p2p/src/presentation/trade_cubit.dart';
import 'package:p2p/src/domain/usecases/trade/recover_trade_usecase.dart';
import 'package:p2p/src/domain/usecases/trade/cancel_trade_usecase.dart';
import 'package:p2p/src/domain/trade/trade_watch.dart';
import 'package:p2p/src/domain/trade/trade_cancel.dart';
import 'package:p2p/src/ui/bond_waiting_card.dart';
import 'package:p2p/src/presentation/p2p_formats.dart';
import 'package:p2p/src/ui/found_order_screen.dart';
import 'package:p2p/src/ui/garage/robot_coordinator_panel.dart';
import 'package:p2p/src/ui/trade/bond_payment_panel.dart';
import 'package:p2p/src/ui/trade/pay_confirmation_card.dart';
import 'package:p2p/src/ui/trade/trade_screen.dart';
import 'package:p2p/src/ui/widgets/moved_tap_guard.dart';
import 'package:p2p/testing.dart';
import 'package:primitives/primitives.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/garage_words.dart';
import 'support/maker_orders.dart' show makerOrderJson;
import 'support/harness.dart';
import 'support/note_relays.dart';
import 'support/robot_coordinators.dart';
import 'support/trade_orders.dart' show readOrder;

/// The take-over of a trade found again (#354, PR A, decided on 2026-12-03: as the official client opens the active order of a robot on its trade screen), on the app's real composition: `P2pFeature().route` over `setUpP2pForTesting`, temple scripted (`ScriptedCoordinator`), relays in memory, never real ones; the keys of the public test phrase « abandon ×11 about » derived by the real package; the wallet a fake that counts its calls.
///
/// Robot 0 of internal Garage Key 0 is bound again to temple by the note of the words, with no record on the device; temple holds it as the taker of order 4242, at the status of each test. « Active order #4242 » reads the order once, takes the trade over (the record, the terms of that read and its first trail, in one transaction) and opens the trade screen.
const _net = RobosatsNetwork.mainnet;

const _privacyChannel = MethodChannel('com.flutterplaza.no_screenshot_methods');

/// What the framework reported while a scene with a large text opened, for the test of a small phone.
final List<String> _shown = [];

/// temple's requests to the scripted coordinator; lake's robot requests to [lake] where a test plays it (#378), and every other coordinator's too where the robot is looked up at every coordinator (#383); the other coordinators' books empty.
final class _Coordinators implements CoordinatorTransport {
  /// Set once the test's robots are derived, before anything is sent to temple.
  ScriptedCoordinator? temple;

  /// lake, knowing robot 0 or not, where the note places the robot there too and the robot has no binding (#378); and the coordinators but temple, where robot 0 is looked up at every coordinator ([others], #383).
  FakeRobotCoordinators? lake;

  /// Whether the robot requests to the coordinators other than temple and lake go to [lake] too (#383: robot 0 looked up at every coordinator), which does not know robot 0 there.
  bool others = false;
  final List<CoordinatorRequest> all = [];

  @override
  Future<Result<CoordinatorResponse, CoordinatorTransportFailure>> send(
    CoordinatorRequest request,
  ) async {
    all.add(request);
    final temples = Federation.robosats.byAlias('temple');
    final host = Uri.parse(temples?.origins(_net).onion ?? '').host;
    if (request.url.host == host) {
      final scripted = temple ?? (throw StateError('temple not ready'));
      return scripted.send(request);
    }
    if ((others ||
            request.url.host == FakeRobotCoordinators.hostOf('lake', _net)) &&
        request.robot != null) {
      if (lake case final lake?) return lake.send(request);
    }
    return Ok(
      CoordinatorResponse(
        statusCode: 404,
        headers: const {'content-type': 'application/json'},
        body: utf8.encode(jsonEncode({'not_found': 'No orders found'})),
      ),
    );
  }

  /// The robot requests, in order.
  List<CoordinatorRequest> get robotRequests => [
    for (final request in all)
      if (request.robot != null) request,
  ];

  /// The robot requests to each coordinator, by short alias.
  Map<String, int> robotRequestsByAlias() => {
    for (final listed in Federation.robosats.on(_net))
      if (robotRequestsTo(listed.shortAlias) case final sent
          when sent.isNotEmpty)
        listed.shortAlias: sent.length,
  };

  /// The robot requests to [alias].
  List<CoordinatorRequest> robotRequestsTo(String alias) => [
    for (final request in robotRequests)
      if (request.url.host == FakeRobotCoordinators.hostOf(alias, _net))
        request,
  ];
}

/// What lake does with robot 0, where the note places the robot at lake too and it has no binding (#378).
enum _Lake {
  /// The note does not name lake.
  none,

  /// lake knows robot 0, with a last order and no order in progress.
  knowsIdle,

  /// lake knows robot 0, with an order in progress of its own.
  knowsInProgress,

  /// lake cannot be reached.
  unreachable,
}

/// The invoices temple makes, read by its own decoder once it exists.
final class _TempleDecoder implements Bolt11Decoder {
  ScriptedCoordinator? temple;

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

/// One app over the note of the words that binds robot 0 of internal Garage Key 0 again to temple, which holds it as the taker of order 4242 at [status]; the Garage shown on robot 0.
final class _Scene {
  final WidgetTester tester;
  final GetIt locator;
  final _Coordinators transport;
  final ScriptedCoordinator temple;
  final FakeP2pWalletPort wallet;
  final NetworkGarageKey key0;
  final P2pLocalizations l10n;

  _Scene._(
    this.tester,
    this.locator,
    this.transport,
    this.temple,
    this.wallet,
    this.key0,
    this.l10n,
  );

  static Future<_Scene> open(
    WidgetTester tester, {
    required Locale locale,
    required int status,
    bool seller = false,
    bool placedElsewhere = false,
    _Lake lake = _Lake.none,
    bool lookedUp = false,
    List<RobotReply> freeport = const [],
    Map<String, Object?>? robotFields,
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
    final now = DateTime.utc(2026, 12, 2, 12);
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
          // Robot 0 looked up at every coordinator (#383): a note that names no robot.
          coordinators: [
            if (!lookedUp) _tagOf('temple'),
            if (!lookedUp && (placedElsewhere || lake != _Lake.none))
              _tagOf('lake'),
          ],
          links: [
            if (!lookedUp) WordsNoteLink.internal(0, 0, _tagOf('temple')),
            if (!lookedUp && (placedElsewhere || lake != _Lake.none))
              WordsNoteLink.internal(0, 0, _tagOf('lake')),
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
    final temple = ScriptedCoordinator(
      network: _net,
      robots: identities,
      clock: () => now,
      orderId: 4242,
      orderType: seller ? 0 : 1,
      maker: identities[3],
    );
    await tester.runAsync(() async {
      final robot = identities[0];
      final pair = pairOf(robot);
      pairs[robot.hashId] = pair;
      temple.heldBy(
        robot,
        publicKeyArmored: pair.publicKey.armored,
        encryptedPrivateKeyArmored: pair.encryptedPrivateKeyArmored,
        status: status,
      );
      if (robotFields != null) temple.robotAnswerHas(robot, robotFields);
      if (lake != _Lake.none || lookedUp) {
        final lakes = FakeRobotCoordinators(identities);
        switch (lake) {
          case _Lake.knowsIdle || _Lake.knowsInProgress:
            lakes.keepFor(robot, 'lake', _net, pair);
            lakes
                .kept[(
                  FakeRobotCoordinators.hostOf('lake', _net),
                  robot.sessionKey,
                )]
                ?.addAll(
                  lake == _Lake.knowsIdle
                      ? {'last_order_id': 1717}
                      : {'active_order_id': 1717},
                );
          case _Lake.unreachable:
            lakes.scriptByHost[FakeRobotCoordinators.hostOf('lake', _net)] =
                List.filled(20, RobotReply.unreachable, growable: true);
          case _Lake.none:
            break;
        }
        if (freeport.isNotEmpty) {
          lakes.scriptByHost[FakeRobotCoordinators.hostOf('freeport', _net)] = [
            ...freeport,
          ];
        }
        transport
          ..lake = lakes
          ..others = lookedUp;
      }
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
    );
    final router = GoRouter(
      initialLocation: P2pFeature.path,
      routes: [const P2pFeature().route(locator, network: (_) => _net)],
    );
    final previous = FlutterError.onError;
    if (textScale > 1) {
      FlutterError.onError = (details) => _shown.add(details.toString());
    }
    await tester.pumpWidget(routerHarness(router, locale: locale));
    await scene.pumpFor(const Duration(seconds: 1));
    await tester.tap(find.text(scene.l10n.p2pNavGarage));
    await scene.pumpFor(const Duration(seconds: 8));
    FlutterError.onError = previous;
    return scene;
  }

  static NetworkRobot robotOf(NetworkGarageKey key, int index) =>
      switch (key.firstUsableRobot(index)) {
        Ok(:final value) when value.accountIndex == index => value,
        _ => throw StateError('no robot $index'),
      };

  Future<void> pumpFor(Duration duration) async {
    final steps = duration.inMilliseconds ~/ 100;
    for (var i = 0; i < steps; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Finder get activeLink => find.byKey(RobotCoordinatorPanel.activeOrderLink);

  Future<void> tapActive() async {
    await tester.ensureVisible(activeLink);
    await tester.tap(activeLink);
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  Future<List<Map<String, Object?>>> rows(String sql) async => [
    for (final row in await _wait(
      tester,
      () => locator<P2pDatabase>().customSelect(sql).get(),
    ))
      row.data,
  ];

  Future<void> close() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump(const Duration(seconds: 61));
  }
}

/// The position each status leaves a taker's trail at.
const _positions = {
  3: 'bondStep',
  6: 'waitingForBoth',
  7: 'waitingForEscrow',
  8: 'waitingForPayout',
  9: 'chatting',
  10: 'fiatSent',
  11: 'inDispute',
  13: 'sendingSats',
  15: 'routingFailed',
  16: 'waitingDisputeResolution',
};

extension on _Scene {
  /// The rows of the trades, as (robot, order, role, origin, open, end).
  Future<List<(int, int?, String, String, bool, String?)>> trades() async => [
    for (final row in await rows(
      'SELECT robot_index, order_id, role, origin, closed_at, found_end '
      'FROM trades ORDER BY robot_index',
    ))
      (
        row['robot_index'] as int,
        row['order_id'] as int?,
        row['role'] as String,
        row['origin'] as String,
        row['closed_at'] == null,
        row['found_end'] as String?,
      ),
  ];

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

  int count(String path, {CoordinatorHttpMethod? method}) => [
    for (final request in transport.robotRequests)
      if (request.url.path == path &&
          (method == null || request.method == method))
        request,
  ].length;

  /// Nothing asked of the wallet that would pay.
  void expectNoWalletPayment() {
    expect(wallet.quoted, isEmpty);
    expect(wallet.paid, isEmpty);
  }
}

void main() {
  for (final locale in const [Locale('en'), Locale('fr')]) {
    final lang = locale.languageCode;
    for (final seller in [false, true]) {
      final side = seller ? 'seller' : 'buyer';
      testWidgets(
        '« Active order #4242 » of a robot restored by the note, taker and $side, at each status 3 and 6 to 16, in $lang: one read at temple, the take-over recorded (the record recovered and open, the terms of that read, the first trail at its position), the trade screen opened; its warning of an unknown history, at the steps that pay « Pay with this wallet » (since #359\'s PR B) with the invoice, its QR code and its copy (the bond\'s under « Pay with another wallet »), nothing quoted or paid before it is tapped (the wallet\'s records are read for a payment of the invoice)',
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
            // No sheet left under the trade screen either (functional review of PR 361, R5).
            expect(
              find.byType(FoundOrderScreen, skipOffstage: false),
              findsNothing,
              reason: reason,
            );
            expect(await scene.trades(), [
              (0, 4242, seller ? 'seller' : 'buyer', 'recovered', true, null),
            ], reason: reason);
            final found = await scene.rows(
              'SELECT role, side, order_type, currency_id, amount, is_range, '
              'premium_percent, explicit_satoshis, bond_size_percent, '
              'escrow_seconds FROM found_terms',
            );
            expect(found, [
              {
                'role': seller ? 'seller' : 'buyer',
                'side': 'taker',
                'order_type': seller ? 0 : 1,
                'currency_id': 2,
                'amount': 100.0,
                'is_range': 0,
                'premium_percent': 2.0,
                'explicit_satoshis': null,
                'bond_size_percent': 3.0,
                'escrow_seconds': 10800,
              },
            ], reason: reason);
            expect(
              await scene.rows(
                'SELECT position, history_unknown, breached FROM trade_trails',
              ),
              [
                {'position': position, 'history_unknown': 1, 'breached': 0},
              ],
              reason: reason,
            );
            expect(await scene.rows('SELECT * FROM trade_terms'), isEmpty);
            expect(
              find.text(l10n.p2pTradeWarnHistoryUnknown),
              findsOneWidget,
              reason: reason,
            );
            // What the screen offers, as for a trade taken here: since #359's PR B (decided on 2026-12-03) the wallet is offered at the steps that pay, the unknown history alone beside it; the bond's invoice, its QR code and its copy under « Pay with another wallet », closed; a seller's collateral invoice with its QR code under the wallet's offer.
            final pays =
                status == 3 || (seller && (status == 6 || status == 7));
            expect(
              find.text(l10n.p2pPayWithThisWallet),
              pays ? findsOneWidget : findsNothing,
              reason: reason,
            );
            expect(
              find.text(l10n.p2pTradePayOtherWallet),
              status == 3 ? findsOneWidget : findsNothing,
              reason: reason,
            );
            expect(
              find.byType(QrImageView),
              pays && status != 3 ? findsOneWidget : findsNothing,
              reason: reason,
            );
            expect(find.text(l10n.p2pPayWalletUnavailable), findsNothing);
            expect(find.text(l10n.p2pPayEscrowWalletUnavailable), findsNothing);
            // A taker taken over never pauses: no pause button, no « Unpause Order » (#359, functional review of PR 373, R2).
            expect(
              find.byTooltip(l10n.p2pTradePauseOrder),
              findsNothing,
              reason: reason,
            );
            expect(find.text(l10n.p2pTradeUnpauseOrder), findsNothing);
            expect(
              find.text(l10n.p2pPayoutSubmit),
              !seller && (status == 6 || status == 8)
                  ? findsOneWidget
                  : findsNothing,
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
            // One read of the sheet, then the trade screen's own reads: at temple only, short header; the robot read once, by the Garage's panel.
            expect(scene.count('/api/robot/'), 1, reason: reason);
            expect(
              scene.count('/api/order/', method: CoordinatorHttpMethod.post),
              0,
              reason: reason,
            );
            scene.expectShortHeadersAtTemple();
            scene.expectNoWalletPayment();
            await scene.close();
          }
        },
        timeout: const Timeout(Duration(minutes: 8)),
      );
    }

    testWidgets(
      'a second tap on « Active order #4242 » opens the trade screen again without reading at the sheet nor writing anything, in $lang',
      (tester) async {
        final scene = await _Scene.open(tester, locale: locale, status: 9);
        await scene.tapActive();
        expect(find.byType(TradeScreen), findsOneWidget);
        final trades = await scene.trades();
        final found = await scene.rows('SELECT * FROM found_terms');
        await tester.tap(find.byIcon(Icons.arrow_back).first);
        await scene.pumpFor(const Duration(seconds: 2));
        expect(find.byType(TradeScreen), findsNothing);
        expect(scene.activeLink, findsOneWidget);
        await scene.tapActive();
        expect(find.byType(TradeScreen), findsOneWidget);
        expect(find.byType(FoundOrderScreen), findsNothing);
        expect(await scene.trades(), trades);
        expect(await scene.rows('SELECT * FROM found_terms'), found);
        scene.expectNoWalletPayment();
        await scene.close();
      },
    );
  }

  testWidgets(
    'two quick taps on « Active order #4242 »: one sheet, one read of it, one take-over written, the trade screen alone (functional review of PR 361, R5)',
    (tester) async {
      final scene = await _Scene.open(
        tester,
        locale: const Locale('en'),
        status: 9,
      );
      final reads = scene.count('/api/order/');
      await tester.ensureVisible(scene.activeLink);
      await tester.tap(scene.activeLink);
      await tester.tap(scene.activeLink, warnIfMissed: false);
      await tester.pump();
      expect(
        find.byType(FoundOrderScreen, skipOffstage: false),
        findsOneWidget,
      );
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(find.byType(TradeScreen), findsOneWidget);
      expect(find.byType(FoundOrderScreen, skipOffstage: false), findsNothing);
      expect(await scene.trades(), [
        (0, 4242, 'buyer', 'recovered', true, null),
      ]);
      expect(await scene.rows('SELECT * FROM found_terms'), hasLength(1));
      expect(await scene.rows('SELECT * FROM trade_trails'), hasLength(1));
      // The sheet's one read, then the trade screen's own, as after one tap.
      expect(scene.count('/api/order/') - reads, 2);
      scene.expectNoWalletPayment();
      await scene.close();
    },
  );

  testWidgets(
    'a trade taken over at 3 is an active trade: the card of the bond above the book, as a take, and « Order » opens its trade screen',
    (tester) async {
      final scene = await _Scene.open(
        tester,
        locale: const Locale('en'),
        status: 3,
      );
      final l10n = scene.l10n;
      await scene.tapActive();
      expect(find.byType(TradeScreen), findsOneWidget);
      await tester.tap(find.byIcon(Icons.arrow_back).first);
      await scene.pumpFor(const Duration(seconds: 2));
      await tester.tap(find.text(l10n.p2pNavOffers));
      await scene.pumpFor(const Duration(seconds: 2));
      expect(find.byKey(BondWaitingCard.cardKey), findsOneWidget);
      await tester.tap(find.text(l10n.p2pNavOrder));
      await scene.pumpFor(const Duration(seconds: 2));
      // « Order » lists the active trades, the one taken over as a take, which opens its trade screen.
      final line = find.text(l10n.p2pActiveOrder('4242'));
      expect(line, findsOneWidget);
      await tester.tap(line);
      await scene.pumpFor(const Duration(seconds: 3));
      expect(find.byType(TradeScreen), findsOneWidget);
      scene.expectNoWalletPayment();
      await scene.close();
    },
  );

  for (final locale in const [Locale('en'), Locale('fr')]) {
    testWidgets(
      'a seller taken over at 10, in ${locale.languageCode}: « Confirm 100 EUR received » behind its dialog, sent once, signed with the robot\'s key read once at temple; the trade ends and joins the history « Sell · recovered » with its end',
      (tester) async {
        final scene = await _Scene.open(
          tester,
          locale: locale,
          status: 10,
          seller: true,
        );
        final l10n = scene.l10n;
        await scene.tapActive();
        expect(find.byType(TradeScreen), findsOneWidget);
        final confirm = find.text(l10n.p2pEndConfirmReceived('100', 'EUR'));
        await tester.ensureVisible(confirm);
        await tester.tap(confirm);
        await scene.pumpFor(const Duration(seconds: 1));
        // The dialog first: nothing sent before its confirmation.
        expect(
          find.text(l10n.p2pEndConfirmReceivedTitle('100', 'EUR')),
          findsOneWidget,
        );
        expect(scene.temple.received, isNot(contains(ScriptedRequest.confirm)));
        await tester.tap(find.text(l10n.p2pEndConfirm));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 200));
        }
        expect(
          scene.temple.received.where(
            (kind) => kind == ScriptedRequest.confirm,
          ),
          hasLength(1),
        );
        // The coordinator checks every signature (GHSA-22q8-9ghc-jg3h): the confirmation settled the escrow once.
        expect(scene.temple.escrowSettlements, 1);
        // The key read once more, by the trade's keyring, at temple, short header.
        expect(scene.count('/api/robot/'), 2);
        scene.expectShortHeadersAtTemple();
        // 13 for a seller: « Trade finished! », the trade still open until the buyer is paid.
        expect(find.text(l10n.p2pTradeTitleFinished), findsOneWidget);
        expect(await scene.trades(), [
          (0, 4242, 'seller', 'recovered', true, null),
        ]);
        // The buyer paid: the watch reads 14, the record is closed by the trade's own rule.
        scene.temple.moveTo(14);
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(seconds: 2));
        }
        expect(await scene.trades(), [
          (0, 4242, 'seller', 'recovered', false, null),
        ]);
        expect((await scene.rows('SELECT position FROM trade_trails')).single, {
          'position': 'succeeded',
        });
        expect(
          scene.temple.received.where(
            (kind) => kind == ScriptedRequest.confirm,
          ),
          hasLength(1),
        );
        await tester.tap(find.byIcon(Icons.arrow_back).first);
        await scene.pumpFor(const Duration(seconds: 2));
        await tester.ensureVisible(find.text(l10n.p2pHistoryShow));
        await tester.tap(find.text(l10n.p2pHistoryShow));
        await scene.pumpFor(const Duration(seconds: 1));
        expect(
          find.text(l10n.p2pHistoryRecoveredFacts(l10n.p2pHistorySell)),
          findsOneWidget,
        );
        scene.expectNoWalletPayment();
        await scene.close();
      },
    );
  }

  testWidgets(
    'a taker taken over shown a read that says it made the order, public: the cancel of a maker refused once its found terms are opened (`isMakerSide`), nothing sent (security review of PR 373, R2)',
    (tester) async {
      final scene = await _Scene.open(
        tester,
        locale: const Locale('en'),
        status: 9,
      );
      await scene.tapActive();
      expect(find.byType(TradeScreen), findsOneWidget);
      final record = switch (await _wait(
        tester,
        () => scene.locator<RecoverTradeUsecase>().heldRecordOf(
          _Scene.robotOf(scene.key0, 0).slot,
          4242,
        ),
      )) {
        Ok(value: final record?) => record,
        final other => throw StateError('$other'),
      };
      final shown = switch (BlocProvider.of<TradeCubit>(
        tester.element(find.byType(TradeScreen)),
      ).state.watch) {
        TradeWatchStatus(:final seen) => seen,
        final other => throw StateError('$other'),
      };
      // A coordinator that lies: the order of this very number, this robot its maker, public.
      final lie = await _wait(
        tester,
        () =>
            readOrder(makerOrderJson(1, changes: {'id': 4242}), orderId: 4242),
      );
      final cancels = scene.temple.received
          .where((kind) => kind == ScriptedRequest.cancel)
          .length;
      final outcome = await _wait(
        tester,
        () => scene.locator<CancelTradeUsecase>().execute(
          record,
          TradeSeen(shown.status, order: lie, stored: true),
        ),
      );
      expect(outcome, isA<Err<Object?, Object?>>());
      expect((outcome as Err).failure, isA<CancelNotPossible>());
      expect(
        scene.temple.received.where((kind) => kind == ScriptedRequest.cancel),
        hasLength(cancels),
      );
      scene.expectNoWalletPayment();
      await scene.close();
    },
  );

  group(
    'a robot the note places at two coordinators (#378, decided on 2026-12-08: its trade taken over where a coordinator announces it in progress), in en',
    () {
      const locale = Locale('en');
      testWidgets(
        'a bound robot a link of the note places at lake too: taken over at temple, the coordinator of its binding, as any trade found again (the record, the found terms, the trade screen, its warning of an unknown history, « Pay with this wallet » at the steps that pay, nothing paid without a tap); every robot request to temple with the short header, nothing to lake',
        (tester) async {
          for (final (seller, status) in [(false, 3), (true, 7)]) {
            final side = seller ? 'seller' : 'buyer';
            final reason = 'status $status, $side';
            final scene = await _Scene.open(
              tester,
              locale: locale,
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
            expect(await scene.trades(), [
              (0, 4242, side, 'recovered', true, null),
            ], reason: reason);
            expect(
              await scene.rows('SELECT role, side FROM found_terms'),
              [
                {'role': side, 'side': 'taker'},
              ],
              reason: reason,
            );
            expect(
              find.text(l10n.p2pTradeWarnHistoryUnknown),
              findsOneWidget,
              reason: reason,
            );
            expect(
              find.text(l10n.p2pPayWithThisWallet),
              findsOneWidget,
              reason: reason,
            );
            scene.expectNoWalletPayment();
            scene.expectShortHeadersAtTemple();
            expect(scene.transport.robotRequestsTo('lake'), isEmpty);
            expect(scene.count('/api/order/'), greaterThan(0));
            await scene.close();
          }
        },
      );

      testWidgets(
        'a robot without a binding that temple and lake both know, temple alone with an order in progress: the panel binds it at temple once both answered, « Active order #4242 » then takes the trade over at temple; lake read once, with the short header, and never again',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            status: 3,
            lake: _Lake.knowsIdle,
          );
          final l10n = scene.l10n;
          expect(
            await scene.rows(
              'SELECT robot_index, coordinator_alias, provenance '
              'FROM robot_bindings',
            ),
            [
              {
                'robot_index': 0,
                'coordinator_alias': 'temple',
                'provenance': 'acknowledged',
              },
            ],
          );
          expect(find.text(l10n.p2pRobotCoordinatorsTitle), findsNothing);
          expect(scene.activeLink, findsOneWidget);
          expect(scene.transport.robotRequestsTo('lake'), hasLength(1));
          await scene.tapActive();
          expect(find.byType(TradeScreen), findsOneWidget);
          expect(await scene.trades(), [
            (0, 4242, 'buyer', 'recovered', true, null),
          ]);
          expect(await scene.rows('SELECT role, side FROM found_terms'), [
            {'role': 'buyer', 'side': 'taker'},
          ]);
          expect(find.text(l10n.p2pTradeWarnHistoryUnknown), findsOneWidget);
          expect(find.text(l10n.p2pPayWithThisWallet), findsOneWidget);
          scene.expectNoWalletPayment();
          // The trade screen's reads over a minute and more: temple alone.
          await scene.pumpFor(const Duration(seconds: 70));
          final lake = scene.transport.robotRequestsTo('lake');
          expect(lake, hasLength(1), reason: 'nothing more to lake');
          for (final request in scene.transport.robotRequests) {
            expect(
              request.headers['Authorization']?.split(' | '),
              hasLength(1),
              reason: 'never a first contact: ${request.url}',
            );
          }
          expect(scene.transport.lake?.firstContacts, isEmpty);
          await scene.close();
        },
      );

      for (final (lake, what) in [
        (_Lake.knowsInProgress, 'lake knows it with an order in progress too'),
        (_Lake.unreachable, 'lake cannot be reached'),
      ]) {
        testWidgets(
          'a robot without a binding that temple knows with an order in progress, $what: nothing bound, the coordinators under the plural title, « Active order #4242 » a text, nothing recorded, nothing paid',
          (tester) async {
            final scene = await _Scene.open(
              tester,
              locale: locale,
              status: 9,
              lake: lake,
            );
            final l10n = scene.l10n;
            await scene.pumpFor(const Duration(seconds: 2));
            expect(await scene.rows('SELECT * FROM robot_bindings'), isEmpty);
            expect(find.text(l10n.p2pRobotCoordinatorsTitle), findsOneWidget);
            expect(find.text(l10n.p2pRobotActiveOrder('4242')), findsOneWidget);
            expect(scene.activeLink, findsNothing);
            expect(find.byType(TradeScreen), findsNothing);
            expect(await scene.trades(), isEmpty);
            expect(await scene.rows('SELECT * FROM found_terms'), isEmpty);
            expect(scene.count('/api/order/'), 0);
            scene.expectNoWalletPayment();
            await scene.close();
          },
        );
      }
    },
  );

  group(
    'a robot nothing places, looked up at every coordinator and found at several (#383, decided on 2026-12-08: bound where one alone announces an order in progress, on answers of the same lookup), in en',
    () {
      const locale = Locale('en');

      /// One robot request at each of the six coordinators.
      Map<String, int> once() => {
        for (final listed in Federation.robosats.on(_net)) listed.shortAlias: 1,
      };

      testWidgets(
        'temple and lake know it, temple alone with an order in progress: bound at temple once every coordinator answered, the panel of a bound robot; « Active order #4242 » takes the trade over at temple (the record, the found terms, the trade screen, « Pay with this wallet », nothing paid); lake and the four others asked once, with the short header, and never again',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            status: 3,
            lake: _Lake.knowsIdle,
            lookedUp: true,
          );
          final l10n = scene.l10n;
          expect(
            await scene.rows(
              'SELECT robot_index, coordinator_alias, provenance '
              'FROM robot_bindings',
            ),
            [
              {
                'robot_index': 0,
                'coordinator_alias': 'temple',
                'provenance': 'acknowledged',
              },
            ],
          );
          expect(await scene.rows('SELECT * FROM words_note_links'), isEmpty);
          expect(find.text(l10n.p2pRobotCoordinatorsTitle), findsNothing);
          expect(find.text(l10n.p2pRobotCoordinatorTitle), findsOneWidget);
          expect(scene.activeLink, findsOneWidget);
          final before = scene.transport.robotRequestsByAlias();
          expect(before['lake'], 1);
          for (final alias in [
            'bazaar',
            'freeport',
            'gumpellite',
            'ammanaya',
          ]) {
            expect(before[alias], 1, reason: alias);
          }
          await scene.tapActive();
          expect(find.byType(TradeScreen), findsOneWidget);
          expect(await scene.trades(), [
            (0, 4242, 'buyer', 'recovered', true, null),
          ]);
          expect(await scene.rows('SELECT role, side FROM found_terms'), [
            {'role': 'buyer', 'side': 'taker'},
          ]);
          expect(find.text(l10n.p2pTradeWarnHistoryUnknown), findsOneWidget);
          expect(find.text(l10n.p2pPayWithThisWallet), findsOneWidget);
          scene.expectNoWalletPayment();
          // The trade screen's reads over a minute and more: temple alone.
          await scene.pumpFor(const Duration(seconds: 70));
          final after = scene.transport.robotRequestsByAlias();
          expect(after['temple'], greaterThan(before['temple'] ?? 0));
          expect(
            {
              for (final MapEntry(:key, :value) in after.entries)
                if (key != 'temple') key: value,
            },
            {
              for (final MapEntry(:key, :value) in once().entries)
                if (key != 'temple') key: value,
            },
            reason: 'nothing more to any coordinator but temple',
          );
          for (final request in scene.transport.robotRequests) {
            expect(
              request.headers['Authorization']?.split(' | '),
              hasLength(1),
              reason: 'never a first contact: ${request.url}',
            );
          }
          expect(scene.transport.lake?.firstContacts, isEmpty);
          await scene.close();
        },
      );

      for (final (lake, freeport, what) in [
        (
          _Lake.knowsInProgress,
          const <RobotReply>[],
          'lake knows it with an order in progress too',
        ),
        (
          _Lake.knowsIdle,
          List.filled(4, RobotReply.unreachable),
          'lake knows it without one, freeport cannot be reached',
        ),
      ]) {
        testWidgets(
          'temple knows it with an order in progress, $what: nothing bound, the coordinators under the plural title, « Active order #4242 » a text, nothing recorded, nothing paid',
          (tester) async {
            final scene = await _Scene.open(
              tester,
              locale: locale,
              status: 9,
              lake: lake,
              lookedUp: true,
              freeport: freeport,
            );
            final l10n = scene.l10n;
            await scene.pumpFor(const Duration(seconds: 2));
            expect(await scene.rows('SELECT * FROM robot_bindings'), isEmpty);
            expect(find.text(l10n.p2pRobotCoordinatorsTitle), findsOneWidget);
            expect(find.text(l10n.p2pRobotActiveOrder('4242')), findsOneWidget);
            expect(scene.activeLink, findsNothing);
            expect(find.byType(TradeScreen), findsNothing);
            expect(await scene.trades(), isEmpty);
            expect(scene.count('/api/order/'), 0);
            scene.expectNoWalletPayment();
            // The tab's lookup and the Garage's share their requests: one each, but freeport's failure asked again by the Garage's own lookup.
            expect(
              scene.transport.robotRequestsByAlias()..remove('freeport'),
              once()..remove('freeport'),
            );
            await scene.close();
          },
        );
      }

      testWidgets(
        'temple alone with an order in progress, lake knows it without one, freeport failing: nothing bound; « Retry » asks freeport, which does not know the robot, then temple and lake again, their lines saying « Looking for orders! » meanwhile, and the robot is bound at temple, the panel going straight to the view of a bound robot (functional review of PR 384, C1, C2, R2); the three others never asked again, nothing more to lake afterwards',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            status: 9,
            lake: _Lake.knowsIdle,
            lookedUp: true,
            freeport: List.filled(4, RobotReply.unreachable),
          );
          final l10n = scene.l10n;
          await scene.pumpFor(const Duration(seconds: 2));
          expect(await scene.rows('SELECT * FROM robot_bindings'), isEmpty);
          final retry = find.text(l10n.p2pCommonRetry);
          expect(retry, findsOneWidget);
          final first = scene.transport.robotRequestsByAlias();
          final lakes = scene.transport.lake ?? (throw StateError('no lake'));
          lakes.scriptByHost.remove(
            FakeRobotCoordinators.hostOf('freeport', _net),
          );
          final cubit = tester
              .element(find.byType(RobotCoordinatorPanel))
              .read<RobotCoordinatorCubit>();
          // What the panel shows from « Retry » on, state by state.
          final shown = <RobotCoordinatorState>[];
          final watching = cubit.stream.listen(shown.add);
          await tester.ensureVisible(retry);
          await tester.tap(retry);
          await scene.pumpFor(const Duration(seconds: 3));
          // Never awaited: a subscription's cancel gives a future of the root zone, whose await would leave the fake clock of the test.
          unawaited(watching.cancel());
          expect(scene.transport.robotRequestsByAlias(), {
            ...first,
            for (final alias in ['freeport', 'temple', 'lake'])
              alias: (first[alias] ?? 0) + 1,
          });
          RobotActivity? lineOf(RobotCoordinatorState state, String alias) =>
              switch (state) {
                RobotLookingUp(:final coordinators) =>
                  coordinators
                      .where((line) => line.alias == alias)
                      .firstOrNull
                      ?.activity,
                _ => null,
              };
          // Once freeport answered, temple and lake asked again: their lines say « Looking for orders! » again, under the bar (functional review of PR 384, C2).
          expect(
            shown.any(
              (state) =>
                  state is RobotLookingUp &&
                  state.running &&
                  lineOf(state, 'freeport') is RobotUnknownAtNamed &&
                  lineOf(state, 'temple') is RobotContacting &&
                  lineOf(state, 'lake') is RobotContacting,
            ),
            isTrue,
            reason: '$shown',
          );
          // Then the view of a bound robot, with no other view between (functional review of PR 384, R2).
          final settled = shown.indexWhere(
            (state) => state is! RobotLookingUp || !state.running,
          );
          expect(settled, isNot(-1), reason: '$shown');
          expect(shown[settled], isA<RobotOnCoordinator>(), reason: '$shown');
          expect(find.text(l10n.p2pRobotCoordinatorsTitle), findsNothing);
          expect(find.text(l10n.p2pRobotCoordinatorTitle), findsOneWidget);
          expect(scene.activeLink, findsOneWidget);
          // A minute and more: nothing more to any coordinator but temple.
          final bound = scene.transport.robotRequestsByAlias();
          await scene.pumpFor(const Duration(seconds: 65));
          expect(
            await scene.rows(
              'SELECT robot_index, coordinator_alias, provenance '
              'FROM robot_bindings',
            ),
            [
              {
                'robot_index': 0,
                'coordinator_alias': 'temple',
                'provenance': 'acknowledged',
              },
            ],
          );
          final after = scene.transport.robotRequestsByAlias();
          expect(
            {
              for (final MapEntry(:key, :value) in after.entries)
                if (key != 'temple') key: value,
            },
            {
              for (final MapEntry(:key, :value) in bound.entries)
                if (key != 'temple') key: value,
            },
          );
          expect(after['lake'], (first['lake'] ?? 0) + 1);
          for (final alias in ['bazaar', 'gumpellite', 'ammanaya']) {
            expect(after[alias], first[alias], reason: alias);
          }
          for (final request in scene.transport.robotRequests) {
            expect(
              request.headers['Authorization']?.split(' | '),
              hasLength(1),
              reason: 'never a first contact: ${request.url}',
            );
          }
          expect(await scene.trades(), isEmpty);
          scene.expectNoWalletPayment();
          await scene.close();
        },
      );

      testWidgets(
        'temple alone with an order in progress, lake knows it without one, freeport failing: nothing bound; its order ended since, « Retry » asks freeport, which does not know the robot, then temple and lake again (functional review of PR 384, C1): nothing bound, temple having no order in progress now; shown again in the run, nothing sent',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            status: 9,
            lake: _Lake.knowsIdle,
            lookedUp: true,
            freeport: List.filled(4, RobotReply.unreachable),
          );
          final l10n = scene.l10n;
          await scene.pumpFor(const Duration(seconds: 2));
          expect(await scene.rows('SELECT * FROM robot_bindings'), isEmpty);
          final retry = find.text(l10n.p2pCommonRetry);
          expect(retry, findsOneWidget);
          final first = scene.transport.robotRequestsByAlias();
          // temple's order ended since its answer: it now says only its last order.
          scene.temple.robotAnswerHas(_Scene.robotOf(scene.key0, 0).identity, {
            'last_order_id': 4242,
          });
          scene.transport.lake?.scriptByHost.remove(
            FakeRobotCoordinators.hostOf('freeport', _net),
          );
          await tester.ensureVisible(retry);
          await tester.tap(retry);
          await scene.pumpFor(const Duration(seconds: 3));
          final second = scene.transport.robotRequestsByAlias();
          expect(second, {
            ...first,
            for (final alias in ['freeport', 'temple', 'lake'])
              alias: (first[alias] ?? 0) + 1,
          });
          expect(
            await scene.rows('SELECT * FROM robot_bindings'),
            isEmpty,
            reason: 'temple\'s order ended',
          );
          expect(find.text(l10n.p2pRobotLastOrder('4242')), findsOneWidget);
          expect(find.text(l10n.p2pRobotCoordinatorsTitle), findsOneWidget);
          expect(scene.activeLink, findsNothing);
          // Robot 1 shown, then robot 0 again: robot 0 asked of nobody in this run.
          final next = find.byTooltip(l10n.p2pGarageNextAccount);
          await tester.ensureVisible(next);
          await tester.tap(next);
          await scene.pumpFor(const Duration(seconds: 1));
          final previous = find.byTooltip(l10n.p2pGaragePreviousAccount);
          await tester.ensureVisible(previous);
          await tester.tap(previous);
          await scene.pumpFor(const Duration(seconds: 4));
          final robot0 = _Scene.robotOf(scene.key0, 0).identity.sessionKey;
          expect([
            for (final request in scene.transport.robotRequests)
              if (request.robot == robot0) request,
          ], hasLength(second.values.fold<int>(0, (sum, each) => sum + each)));
          expect(await scene.rows('SELECT * FROM robot_bindings'), isEmpty);
          expect(await scene.trades(), isEmpty);
          scene.expectNoWalletPayment();
          await scene.close();
        },
      );
    },
  );

  testWidgets(
    'a buyer taken over at 9: where the payout came from is unknown, never « not given from Bull Market »',
    (tester) async {
      final scene = await _Scene.open(
        tester,
        locale: const Locale('en'),
        status: 9,
      );
      final l10n = scene.l10n;
      await scene.tapActive();
      expect(find.text(l10n.p2pPayoutTraceUnknown), findsOneWidget);
      expect(find.text(l10n.p2pPayoutTraceNotGivenHere), findsNothing);
      await scene.close();
    },
  );

  testWidgets(
    'the coordinator changes the premium after the take-over: the next read says the terms are not those of the order taken, with the trace of the premium shown',
    (tester) async {
      final scene = await _Scene.open(
        tester,
        locale: const Locale('en'),
        status: 9,
      );
      final l10n = scene.l10n;
      await scene.tapActive();
      expect(find.text(l10n.p2pTradeWarnTerms), findsNothing);
      scene.temple.premium = 5;
      // The watch reads again within its cadence.
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(seconds: 2));
      }
      expect(find.text(l10n.p2pTradeWarnTerms), findsOneWidget);
      expect(
        (await scene.rows(
          'SELECT terms_changed_premium_high FROM trade_trails',
        )).single,
        {'terms_changed_premium_high': 5.0},
      );
      // The terms kept are the first read's, never changed.
      expect(
        (await scene.rows('SELECT premium_percent FROM found_terms')).single,
        {'premium_percent': 2.0},
      );
      scene.expectNoWalletPayment();
      await scene.close();
    },
  );

  testWidgets(
    '« Last order #4242 » that the read shows still in progress (13) is taken over as « Active order » is',
    (tester) async {
      final scene = await _Scene.open(
        tester,
        locale: const Locale('en'),
        status: 13,
        robotFields: {'last_order_id': 4242},
      );
      final link = find.byKey(RobotCoordinatorPanel.lastOrderLink);
      expect(scene.activeLink, findsNothing);
      expect(link, findsOneWidget);
      await tester.ensureVisible(link);
      await tester.tap(link);
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(find.byType(TradeScreen), findsOneWidget);
      expect(await scene.trades(), [
        (0, 4242, 'buyer', 'recovered', true, null),
      ]);
      scene.expectNoWalletPayment();
      await scene.close();
    },
  );

  testWidgets(
    'the coordinator answers another order than the one the panel named: the sheet says it could not read it, nothing recorded',
    (tester) async {
      final scene = await _Scene.open(
        tester,
        locale: const Locale('en'),
        status: 9,
        robotFields: {'active_order_id': 4243},
      );
      final l10n = scene.l10n;
      await scene.tapActive();
      expect(find.byType(FoundOrderScreen), findsOneWidget);
      expect(find.byType(TradeScreen), findsNothing);
      expect(
        find.text(l10n.p2pRobotBadAnswer('Temple of Sats')),
        findsOneWidget,
      );
      expect(await scene.trades(), isEmpty);
      expect(await scene.rows('SELECT * FROM found_terms'), isEmpty);
      await scene.close();
    },
  );

  testWidgets(
    'a robot that already has a record (a found order recorded at its end, which the coordinator now shows at 15) is never taken over: a robot serves once, the sheet stays read-only',
    (tester) async {
      final scene = await _Scene.open(
        tester,
        locale: const Locale('en'),
        status: 15,
      );
      final slot = _Scene.robotOf(scene.key0, 0).slot;
      final database = scene.locator<P2pDatabase>();
      // Through drift's own insert, so that the records' watchers see it, as after the write of a found order.
      await _wait(
        tester,
        () => database.customInsert(
          'INSERT INTO trades (network, key_fingerprint, robot_index, '
          'coordinator_alias, coordinator_onion, order_id, role, origin, '
          'taken_at, confirmed_at, closed_at, found_end) SELECT network, '
          'key_fingerprint, robot_index, coordinator_alias, coordinator_onion, '
          "4242, 'buyer', 'recovered', 5, 5, 5, 'succeeded' FROM robot_bindings "
          "WHERE key_fingerprint = '${slot.keyFingerprint.hex}' AND robot_index = 0",
          updates: {database.trades},
        ),
      );
      final before = await scene.trades();
      expect(before, [(0, 4242, 'buyer', 'recovered', false, 'succeeded')]);
      await scene.tapActive();
      expect(find.byType(FoundOrderScreen), findsOneWidget);
      expect(find.byType(TradeScreen), findsNothing);
      expect(await scene.trades(), before);
      expect(await scene.rows('SELECT * FROM found_terms'), isEmpty);
      expect(await scene.rows('SELECT * FROM trade_trails'), isEmpty);
      await scene.close();
    },
  );

  testWidgets(
    '320 × 568 at text ×3, in fr: the trade screen of a trade taken over at 3, 9 and a seller\'s 6 overflows nowhere',
    (tester) async {
      for (final (status, seller) in [(3, false), (9, false), (6, true)]) {
        _shown.clear();
        final scene = await _Scene.open(
          tester,
          locale: const Locale('fr'),
          status: status,
          seller: seller,
          size: const Size(320, 568),
          textScale: 3,
        );
        expect(_shown, isEmpty, reason: _shown.join('\n'));
        final shown = <String>[];
        final previous = FlutterError.onError;
        FlutterError.onError = (details) => shown.add(details.toString());
        await scene.tapActive();
        expect(find.byType(TradeScreen), findsOneWidget);
        for (var i = 0; i < 10; i++) {
          await tester.drag(find.byType(TradeScreen), const Offset(0, -300));
          await scene.pumpFor(const Duration(milliseconds: 300));
        }
        FlutterError.onError = previous;
        expect(shown, isEmpty, reason: shown.join('\n'));
        final error = tester.takeException();
        expect(error, isNull, reason: '$error');
        await scene.close();
      }
    },
  );

  group(
    'the checks kept for a trade taken over, against a coordinator that cheats after the take-over (#359, security review of PR 361, C2), in en',
    () {
      const locale = Locale('en');

      /// The watch's reads within its cadence.
      Future<void> reads(WidgetTester tester) async {
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(seconds: 2));
        }
      }

      testWidgets(
        'a seller at 6 whose collateral invoice is not the trade\'s sats: « The amounts … do not add up », nothing asked of the wallet',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            status: 6,
            seller: true,
          );
          final l10n = scene.l10n;
          scene.temple.escrowInvoiceSats = 200000;
          await scene.tapActive();
          expect(find.byType(TradeScreen), findsOneWidget);
          expect(
            find.text(l10n.p2pTradeWarnAmounts('Temple of Sats')),
            findsOneWidget,
          );
          expect(find.text(l10n.p2pPayWithThisWallet), findsNothing);
          scene.expectNoWalletPayment();
          await scene.close();
        },
      );

      testWidgets(
        'a seller at 6 whose collateral invoice the coordinator replaces after the take-over: the new invoice is refused as a breach, the hash pinned at the take-over kept',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            status: 6,
            seller: true,
          );
          final l10n = scene.l10n;
          await scene.tapActive();
          final pinned = (await scene.rows(
            'SELECT escrow_hash FROM trade_trails',
          )).single['escrow_hash'];
          expect(pinned, isA<String>());
          expect(
            find.text(l10n.p2pTradeWarnHashChanged('Temple of Sats')),
            findsNothing,
          );
          // Another invoice for the same step, at the next read.
          scene.temple.escrowInvoice = null;
          await reads(tester);
          expect(
            find.text(l10n.p2pTradeWarnHashChanged('Temple of Sats')),
            findsOneWidget,
          );
          expect(
            (await scene.rows(
              'SELECT escrow_hash, breached FROM trade_trails',
            )).single,
            {'escrow_hash': pinned, 'breached': 1},
          );
          expect(find.text(l10n.p2pPayWithThisWallet), findsNothing);
          scene.expectNoWalletPayment();
          await scene.close();
        },
      );

      testWidgets(
        'a buyer at 9 whose step\'s deadline the coordinator moves back: it is said',
        (tester) async {
          final scene = await _Scene.open(tester, locale: locale, status: 9);
          final l10n = scene.l10n;
          await scene.tapActive();
          expect(
            find.text(l10n.p2pTradeWarnDeadline('Temple of Sats')),
            findsNothing,
          );
          scene.temple.moveDeadline(
            DateTime.utc(2026, 12, 2, 12).add(const Duration(hours: 1)),
          );
          // Said by the read that sees the deadline moved back, the one status it is of: looked for at each step of the watch's cadence.
          final said = find.text(l10n.p2pTradeWarnDeadline('Temple of Sats'));
          for (var i = 0; i < 80 && said.evaluate().isEmpty; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(seconds: 1));
          }
          expect(said, findsOneWidget);
          scene.expectNoWalletPayment();
          await scene.close();
        },
      );

      testWidgets(
        'a buyer at 8 whose payout asked is not the trade\'s sats: « The amounts … do not add up »',
        (tester) async {
          final scene = await _Scene.open(tester, locale: locale, status: 8);
          final l10n = scene.l10n;
          scene.temple.payoutAmountAnswered = 90000;
          await scene.tapActive();
          expect(find.byType(TradeScreen), findsOneWidget);
          expect(
            find.text(l10n.p2pTradeWarnAmounts('Temple of Sats')),
            findsOneWidget,
          );
          scene.expectNoWalletPayment();
          await scene.close();
        },
      );
    },
  );

  group('the wallet pays a trade taken over (#359, PR B, decided on 2026-12-03)', () {
    /// The Bull wallet's price of a bitcoin in EUR that makes temple's 106,900 sats for 100 EUR at +2 % fair.
    final fair = P2pWalletRateRead(91711);
    final now = DateTime.utc(2026, 12, 2, 12);

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    RobotIdentity robot0(_Scene scene) =>
        _Scene.robotOf(scene.key0, 0).identity;

    /// The invoice the screen shows at [status]: the bond of the pre-take, or the seller's escrow.
    Bolt11TestInvoice invoiceOf(_Scene scene, int status) =>
        (status == 3
            ? scene.temple.bondOf(robot0(scene))
            : scene.temple.escrowInvoice) ??
        (throw StateError('no invoice at $status'));

    /// A quote of [invoice] scripted, then « Pay with this wallet »: its confirmation.
    Future<P2pWalletQuote> confirm(
      _Scene scene,
      Bolt11TestInvoice invoice,
    ) async {
      final tester = scene.tester;
      final checked = checkedBolt11InvoiceForTesting(
        bolt11: invoice.text,
        amount: invoice.facts.amount,
        network: _net,
        paymentHash: invoice.facts.paymentHash,
        expiresAt: invoice.facts.createdAt.add(invoice.facts.expiry),
        now: now,
      );
      if (checked == null) fail('not a payable invoice');
      final quote = P2pWalletQuote(
        invoice: checked,
        payin: Sats(checked.amount.value + BigInt.from(300)),
        networkFee: Sats.fromInt(27),
        balance: Sats.fromInt(5000000),
        quotedAt: now,
      );
      scene.wallet.scriptQuote(Ok(quote));
      final offer = find.text(scene.l10n.p2pPayWithThisWallet);
      await tester.ensureVisible(offer);
      await tester.pump();
      await tester.tap(offer);
      await settle(tester);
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

    for (final locale in const [Locale('en'), Locale('fr')]) {
      testWidgets(
        'a buyer and a seller at 3, a seller at 6 and at 7, in ${locale.languageCode}: « Pay with this wallet », the card with the sentence against paying twice above « Go back » and « Pay », visible without scrolling at 360 × 640; two taps on « Pay »: one quote, one payment, of the invoice shown, its exact amount, recorded once; then followed, never offered again',
        (tester) async {
          for (final (status, seller) in [
            (3, false),
            (3, true),
            (6, true),
            (7, true),
          ]) {
            final reason = 'status $status, ${seller ? 'seller' : 'buyer'}';
            final scene = await _Scene.open(
              tester,
              locale: locale,
              status: status,
              seller: seller,
              size: const Size(360, 640),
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
            final quote = await confirm(scene, invoice);
            final sentence = find.byKey(PayConfirmationCard.foundPaidBefore);
            expect(sentence, findsOneWidget, reason: reason);
            expect(
              find.descendant(
                of: sentence,
                matching: find.text(l10n.p2pPayFoundPaidBefore),
              ),
              findsOneWidget,
              reason: reason,
            );
            // Above the buttons, and on the screen with « Pay », with no scroll.
            final pay = payOf(scene, quote);
            expect(pay, findsOneWidget, reason: reason);
            final screen = tester.getRect(find.byType(TradeScreen));
            expect(
              tester.getBottomLeft(sentence).dy,
              lessThan(tester.getTopLeft(pay).dy),
              reason: reason,
            );
            expect(
              tester.getTopLeft(sentence).dy,
              greaterThanOrEqualTo(screen.top),
              reason: reason,
            );
            expect(
              tester.getBottomLeft(pay).dy,
              lessThanOrEqualTo(screen.bottom),
              reason: reason,
            );
            expect(scene.wallet.quoted, hasLength(1), reason: reason);
            expect(
              scene.wallet.quoted.single.paymentHash,
              invoice.facts.paymentHash,
              reason: reason,
            );
            final payment = P2pWalletPayment(
              id: 'swap-found-$status',
              paymentHash: invoice.facts.paymentHash,
            );
            // Where the wallet's records put the payment once it is sent, as the swap service would.
            scene.wallet
              ..scriptPayment(Ok(payment))
              ..setProgress(payment, const Ok(P2pWalletPaymentPending()));
            await tester.tap(pay);
            await tester.tap(pay, warnIfMissed: false);
            await tester.pump();
            await settle(tester);
            scene.wallet.setFound(
              payment.paymentHash,
              P2pWalletPaymentFound(
                payment: payment,
                progress: const P2pWalletPaymentPending(),
              ),
            );
            expect(scene.wallet.paid, hasLength(1), reason: reason);
            final (paidInvoice, paidQuote) = scene.wallet.paid.single;
            expect(paidInvoice.paymentHash, invoice.facts.paymentHash);
            expect(paidInvoice.amount, invoice.facts.amount, reason: reason);
            expect(paidQuote.amount, invoice.facts.amount, reason: reason);
            expect(paidQuote.total, quote.total, reason: reason);
            expect(
              await scene.rows(
                'SELECT step, payment_hash, take FROM trade_payments',
              ),
              [
                {
                  'step': status == 3 ? 'bond' : 'escrow',
                  'payment_hash': invoice.facts.paymentHash,
                  'take': 0,
                },
              ],
              reason: reason,
            );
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

    testWidgets(
      'the invoice replaced between the card and « Pay »: nothing paid',
      (tester) async {
        final scene = await _Scene.open(
          tester,
          locale: const Locale('en'),
          status: 6,
          seller: true,
        );
        scene.wallet.rate = fair;
        await scene.tapActive();
        final quote = await confirm(scene, invoiceOf(scene, 6));
        // Another invoice for the step at the next read, the one « Pay » makes before it pays.
        scene.temple.escrowInvoice = null;
        await tester.tap(payOf(scene, quote));
        await settle(tester);
        expect(scene.wallet.paid, isEmpty);
        expect(await scene.rows('SELECT * FROM trade_payments'), isEmpty);
        await scene.close();
      },
    );

    testWidgets(
      'the coordinator changes the premium after the take-over: the wallet is no longer offered; nor beside an escrow that is not the trade\'s sats',
      (tester) async {
        for (final cheat in ['premium', 'escrow']) {
          final scene = await _Scene.open(
            tester,
            locale: const Locale('en'),
            status: 6,
            seller: true,
          );
          final l10n = scene.l10n;
          scene.wallet.rate = fair;
          if (cheat == 'escrow') scene.temple.escrowInvoiceSats = 200000;
          await scene.tapActive();
          if (cheat == 'premium') {
            expect(find.text(l10n.p2pPayWithThisWallet), findsOneWidget);
            scene.temple.premium = 5;
            final gone = find.text(l10n.p2pTradeWarnTerms);
            for (var i = 0; i < 80 && gone.evaluate().isEmpty; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 20)),
              );
              await tester.pump(const Duration(seconds: 1));
            }
            expect(gone, findsOneWidget);
            // The panel checks the wallet again for the status now shown, through the records.
            await settle(tester);
          }
          expect(
            find.text(l10n.p2pPayWithThisWallet),
            findsNothing,
            reason: cheat,
          );
          expect(scene.wallet.quoted, isEmpty, reason: cheat);
          expect(scene.wallet.paid, isEmpty, reason: cheat);
          await scene.close();
        }
      },
    );

    for (final locale in const [Locale('en'), Locale('fr')]) {
      testWidgets(
        'a payment the wallet already holds for the invoice (begun before the screen opened), in ${locale.languageCode}: followed as a payment made here is (functional review of PR 363, C1): on its way, left signed or kept, said with neither QR code nor copy of the invoice, never offered; refunding, said; ended with nothing sent, the wallet offered again; the screen opened again: the same; the check itself, asked directly, refuses with that payment unless it moved nothing (security review of PR 363, R4)',
        (tester) async {
          for (final (status, seller, progress) in [
            (
              3,
              false,
              const P2pWalletPaymentPending() as P2pWalletPaymentProgress,
            ),
            (3, false, const P2pWalletPaymentPaid()),
            (3, false, const P2pWalletPaymentSigned()),
            (3, false, const P2pWalletPaymentRefundPending()),
            (3, false, const P2pWalletPaymentFailed(P2pWalletFunds.notSent)),
            (6, true, const P2pWalletPaymentPending()),
          ]) {
            final reason = 'status $status, $progress';
            final scene = await _Scene.open(
              tester,
              locale: locale,
              status: status,
              seller: seller,
            );
            final l10n = scene.l10n;
            scene.wallet.rate = fair;
            if (status != 3) {
              // The collateral's invoice is made at the first read of 6: the screen opened once, the wallet holding nothing yet.
              await scene.tapActive();
              await settle(tester);
              await tester.tap(find.byIcon(Icons.arrow_back).first);
              await scene.pumpFor(const Duration(seconds: 2));
            }
            final invoice = invoiceOf(scene, status);
            final payment = P2pWalletPayment(
              id: 'swap-before',
              paymentHash: invoice.facts.paymentHash,
            );
            scene.wallet
              ..setFound(
                invoice.facts.paymentHash,
                P2pWalletPaymentFound(payment: payment, progress: progress),
              )
              ..setProgress(payment, Ok(progress));
            for (var round = 0; round < 2; round++) {
              await scene.tapActive();
              await settle(tester);
              expect(find.byType(TradeScreen), findsOneWidget, reason: reason);
              // Never « already paid » beside a payment the wallet follows, nor of one that moved nothing.
              expect(
                find.text(l10n.p2pPayAlreadyPaid),
                findsNothing,
                reason: reason,
              );
              final again = progress is P2pWalletPaymentFailed;
              expect(
                find.text(l10n.p2pPayWithThisWallet),
                again ? findsOneWidget : findsNothing,
                reason: reason,
              );
              switch (progress) {
                case P2pWalletPaymentPending():
                  expect(
                    find.text(
                      seller
                          ? l10n.p2pPayEscrowSent('Temple of Sats')
                          : l10n.p2pPaySent('Temple of Sats'),
                    ),
                    findsOneWidget,
                    reason: reason,
                  );
                case P2pWalletPaymentPaid():
                  expect(
                    find.text(l10n.p2pPaySettled('Temple of Sats')),
                    findsOneWidget,
                    reason: reason,
                  );
                case P2pWalletPaymentRefundPending():
                  expect(
                    find.text(l10n.p2pPayServiceCouldNotPay),
                    findsOneWidget,
                    reason: reason,
                  );
                case _:
                  break;
              }
              if (progress.fundsMayHaveLeft &&
                  progress is! P2pWalletPaymentRefundPending) {
                // On its way or kept: « Pay with another wallet » closed, with neither the QR code nor the copy of the invoice, nothing to pay it a second time.
                expect(find.byType(QrImageView), findsNothing, reason: reason);
                expect(
                  find.text(l10n.p2pTradeCopyToClipboard),
                  findsNothing,
                  reason: reason,
                );
              }
              // The check behind the offer, asked directly (security review of PR 363, R4): a payment that may have left, or left signed, refused with that payment; one that moved nothing offered.
              if (round == 0 && status == 3) {
                final request = tester
                    .widget<BondPaymentPanel>(find.byType(BondPaymentPanel))
                    .request;
                final checked = await tester.runAsync(
                  () => scene.locator<PayBondFromWalletUsecase>().checkBond(
                    request.record,
                    request.seen,
                  ),
                );
                expect(
                  checked,
                  again
                      ? isA<Ok<Object?, BondPayRefusal>>()
                      : isA<Err<Object?, BondPayRefusal>>().having(
                          (e) => e.failure,
                          'failure',
                          isA<BondPayWalletRefused>().having(
                            (refused) => refused.refusal,
                            'refusal',
                            isA<P2pWalletPaymentExists>().having(
                              (exists) => exists.progress,
                              'progress',
                              progress,
                            ),
                          ),
                        ),
                  reason: reason,
                );
              }
              await tester.tap(find.byIcon(Icons.arrow_back).first);
              await scene.pumpFor(const Duration(seconds: 2));
            }
            expect(scene.wallet.found, contains(invoice.facts.paymentHash));
            expect(scene.wallet.quoted, isEmpty, reason: reason);
            expect(scene.wallet.paid, isEmpty, reason: reason);
            await scene.close();
          }
        },
        timeout: const Timeout(Duration(minutes: 8)),
      );
    }

    testWidgets(
      'the wallet\'s records that cannot be read: « Pay with this wallet » never offered, nothing quoted or paid; the check itself refuses (security review of PR 363, C1)',
      (tester) async {
        final scene = await _Scene.open(
          tester,
          locale: const Locale('en'),
          status: 3,
        );
        final l10n = scene.l10n;
        scene.wallet
          ..rate = fair
          ..findRefusal = const P2pWalletUnavailable();
        await scene.tapActive();
        await settle(tester);
        expect(find.byType(TradeScreen), findsOneWidget);
        expect(find.text(l10n.p2pPayWithThisWallet), findsNothing);
        expect(find.text(l10n.p2pPayAlreadyPaid), findsNothing);
        // The check behind the offer, asked directly: refused with the wallet's own refusal, whatever the follow says.
        final request = tester
            .widget<BondPaymentPanel>(find.byType(BondPaymentPanel))
            .request;
        final checked = await tester.runAsync(
          () => scene.locator<PayBondFromWalletUsecase>().checkBond(
            request.record,
            request.seen,
          ),
        );
        expect(
          checked,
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
        expect(scene.wallet.quoted, isEmpty);
        expect(scene.wallet.paid, isEmpty);
        await scene.close();
      },
    );

    testWidgets(
      'an invoice of the same payment hash and another amount served between the card and « Pay », for a seller taken over at 6: nothing paid (security review of PR 363, R3)',
      (tester) async {
        final scene = await _Scene.open(
          tester,
          locale: const Locale('en'),
          status: 6,
          seller: true,
        );
        scene.wallet.rate = fair;
        await scene.tapActive();
        final shown = invoiceOf(scene, 6);
        final quote = await confirm(scene, shown);
        // The seed that makes the shown invoice's payment hash (`Bolt11TestInvoice`): the same hash, another text and amount, its sats agreed by the read.
        final seed = [
          for (var seed = 0; seed < 4096; seed++)
            if (Bolt11TestInvoice(
                  network: shown.facts.network,
                  sats: 1,
                  seed: seed,
                  createdAt: now,
                ).facts.paymentHash ==
                shown.facts.paymentHash)
              seed,
        ].first;
        final sats = shown.facts.amount.value.toInt() + 5000;
        final other = Bolt11TestInvoice(
          network: shown.facts.network,
          sats: sats,
          seed: seed,
          createdAt: shown.facts.createdAt,
          expiry: shown.facts.expiry,
          description: shown.facts.description,
        );
        expect(other.facts.paymentHash, shown.facts.paymentHash);
        expect(other.text, isNot(shown.text));
        scene.temple.decoder.add(other);
        scene.temple
          ..escrowInvoice = other
          ..tradeSatoshisAnswered = sats;
        await scene.tester.tap(payOf(scene, quote));
        await settle(tester);
        expect(scene.wallet.paid, isEmpty);
        expect(await scene.rows('SELECT * FROM trade_payments'), isEmpty);
        await scene.close();
      },
    );

    for (final (locale, scale, status, seller) in const [
      (Locale('fr'), 2.0, 6, true),
      (Locale('fr'), 3.0, 3, false),
      (Locale('en'), 2.0, 3, false),
    ]) {
      testWidgets(
        '320 × 568 at text ×${scale.toInt()}, in ${locale.languageCode}, ${seller ? 'a seller at' : 'a buyer at'} $status: the card of a trade taken over opens with its sentence at the top of the view, wholly under the header, « Pay » reached (functional review of PR 363, R1)',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            status: status,
            seller: seller,
            size: const Size(320, 568),
            textScale: scale,
          );
          scene.wallet.rate = fair;
          await scene.tapActive();
          final quote = await confirm(scene, invoiceOf(scene, status));
          await settle(tester);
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
          await scene.close();
        },
      );
    }

    testWidgets(
      '320 × 568 at text ×3, in fr: the card of a seller at 6 overflows nowhere; the sentence and « Pay » are reached, the sentence read before « Pay »',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final scene = await _Scene.open(
          tester,
          locale: const Locale('fr'),
          status: 6,
          seller: true,
          size: const Size(320, 568),
          textScale: 3,
        );
        final l10n = scene.l10n;
        scene.wallet.rate = fair;
        final shown = <String>[];
        final previous = FlutterError.onError;
        FlutterError.onError = (details) => shown.add(details.toString());
        await scene.tapActive();
        final quote = await confirm(scene, invoiceOf(scene, 6));
        final sentence = find.text(l10n.p2pPayFoundPaidBefore);
        await tester.ensureVisible(sentence);
        await tester.pump();
        expect(sentence.hitTestable(), findsOneWidget);
        final pay = payOf(scene, quote);
        await tester.ensureVisible(pay);
        await tester.pump();
        expect(pay.hitTestable(), findsOneWidget);
        FlutterError.onError = previous;
        expect(shown, isEmpty, reason: shown.join('\n'));
        // A screen reader reaches the sentence before « Pay », in its traversal order.
        var root = tester.getSemantics(find.byType(TradeScreen));
        for (var up = root.parent; up != null; up = up.parent) {
          root = up;
        }
        final order = <String>[];
        void walk(SemanticsNode node) {
          if (node.label.isNotEmpty) order.add(node.label);
          for (final child in node.debugListChildrenInOrder(
            DebugSemanticsDumpOrder.traversalOrder,
          )) {
            walk(child);
          }
        }

        walk(root);
        final said = order.indexWhere(
          (label) => label.contains(l10n.p2pPayFoundPaidBefore),
        );
        final paid = order.indexWhere(
          (label) => label.contains(
            l10n.p2pPayConfirm(
              P2pFormats(l10n).sats(quote.total.value.toInt()),
            ),
          ),
        );
        expect(said, isNonNegative);
        expect(paid, greaterThan(said));
        await scene.close();
        semantics.dispose();
      },
    );
  });
}
