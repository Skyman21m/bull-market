import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:bull_ui/bull_ui.dart';
import 'package:drift/drift.dart' as drift;
import 'package:drift/native.dart';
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
import 'package:p2p/src/domain/found_order.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:p2p/src/presentation/found_order_cubit.dart';
import 'package:p2p/src/presentation/p2p_formats.dart';
import 'package:p2p/src/domain/repositories/garage_key_repository.dart';
import 'package:p2p/src/domain/repositories/trade_record_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/robot_request_limiter.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/domain/usecases/trade/recover_trade_usecase.dart';
import 'package:p2p/src/presentation/garage_cubit.dart';
import 'package:p2p/src/presentation/garage_state.dart';
import 'package:p2p/src/ui/found_order_screen.dart';
import 'package:p2p/src/ui/garage/garage_profile.dart';
import 'package:p2p/src/ui/garage/robot_coordinator_panel.dart';
import 'package:p2p/src/ui/location_map_dialog.dart';
import 'package:p2p/src/ui/trade/successful_panel.dart';
import 'package:p2p/src/ui/trade/trade_order_details.dart';
import 'package:p2p/src/ui/trade/trade_screen.dart';
import 'package:p2p/src/ui/widgets/amount_row.dart';
import 'package:p2p/src/ui/widgets/big_button.dart';
import 'package:p2p/src/ui/widgets/map_tiles_controls.dart';
import 'package:p2p/src/ui/widgets/trade_button.dart';
import 'package:p2p/testing.dart';
import 'package:primitives/primitives.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/big_buttons.dart';
import 'support/fakes.dart' show FakeTransport;
import 'support/garage_words.dart';
import 'support/harness.dart';
import 'support/note_relays.dart';
import 'support/robot_coordinators.dart';

/// The order of a robot found again, opened read-only from the Garage (#354, decided on 2026-12-02), on the app's real composition: `P2pFeature().route` over `setUpP2pForTesting`, relays and coordinators played in memory (never real ones), the keys of the public test phrase « abandon ×11 about » derived by the real package, in English and in French.
///
/// Robot 0 of internal Garage Key 0 is bound again to temple by the note of the words, with no record on the device; temple names order 1717 as its last order. « Last order #1717 » of the robot panel opens the sheet, which reads the order once, at temple only, with the short header: at an end that leaves nothing due (14, 5, 17, 18) the order is recorded recovered and closed and joins the history with its true end; at 13, 15, cancelled, another order, an order the robot takes no part in, or a status a last order never has, nothing is recorded. The sheet offers no action, no invoice, no QR code; its details say what the order trades.
const _net = RobosatsNetwork.mainnet;

/// The `no_screenshot` plugin behind the Garage's `PrivacyScreen`.
const _privacyChannel = MethodChannel('com.flutterplaza.no_screenshot_methods');

/// The coordinators played in memory: a robot's read of an order goes to [orders]; any other robot request to [robots]; the anonymous requests to an empty book.
final class _Coordinators implements CoordinatorTransport {
  FakeRobotCoordinators? robots;
  final FakeTransport rest = FakeTransport(network: _net);

  /// The answer of each order read, by its number: a status code and a body.
  final Map<int, (int, Object)> orders = {};

  /// Every robot request, in order.
  final List<CoordinatorRequest> robotRequests = [];

  /// When set, every read of an order waits for it before it is answered.
  Completer<void>? holdOrders;

  @override
  Future<Result<CoordinatorResponse, CoordinatorTransportFailure>> send(
    CoordinatorRequest request,
  ) async {
    final robot = request.robot;
    if (robot == null) return rest.send(request);
    robotRequests.add(request);
    if (request.url.path == '/api/order/') {
      if (holdOrders case final hold?) await hold.future;
      final id = int.parse(request.url.queryParameters['order_id'] ?? '0');
      final (status, body) =
          orders[id] ?? (404, {'bad_request': 'Invalid Order Id'});
      return Ok(_json(status, body));
    }
    final known = robots;
    if (known == null) return Ok(_json(400, {'error_code': 7001}));
    try {
      return await known.send(request);
    } on StateError {
      return Ok(_json(400, {'error_code': 7001}));
    }
  }

  /// The reads of an order, in order.
  List<CoordinatorRequest> get orderReads => [
    for (final request in robotRequests)
      if (request.url.path == '/api/order/') request,
  ];

  static CoordinatorResponse _json(int status, Object body) =>
      CoordinatorResponse(
        statusCode: status,
        headers: const {'content-type': 'application/json'},
        body: utf8.encode(jsonEncode(body)),
      );
}

/// What the framework reported while a scene with a large text opened, for the test of a small phone.
final List<String> openErrors = [];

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

/// The taker's summary at 13, 14 and 15, for a buyer taker and a seller maker.
const _summary = <String, Object?>{
  'maker_summary': {
    'trade_fee_percent': 0.00025,
    'bond_size_sats': 3207,
    'bond_size_percent': 3.0,
    'is_buyer': false,
    'sent_sats': 106900,
    'received_fiat': 100.0,
    'trade_fee_sats': 27,
  },
  'taker_summary': {
    'trade_fee_percent': 0.00175,
    'bond_size_sats': 3207,
    'bond_size_percent': 3.0,
    'is_buyer': true,
    'sent_fiat': 100.0,
    'received_sats': 106713,
    'payment_hash':
        'ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff',
    'preimage': 'processing',
    'trade_fee_sats': 187,
  },
  'platform_summary': {
    'contract_exchange_rate': 91234.5,
    'contract_timestamp': '2026-11-20T10:03:00Z',
    'contract_total_time': 1234.5,
    'routing_budget_sats': 0.0,
    'trade_revenue_sats': 214,
  },
};

/// A sell order of 100 EUR by Revolut as [coordinator] describes it to [robot] at [status]: [robot] its taker, who buys, or with [maker] its maker, who sells; [peer] the other side.
Map<String, Object?> _order(
  RobotIdentity robot,
  RobotIdentity peer, {
  required int id,
  required int status,
  bool maker = false,
  Map<String, Object?> extra = const {},
}) {
  final makerRobot = maker ? robot : peer;
  final takerRobot = maker ? peer : robot;
  return {
    'id': id,
    'status': status,
    'created_at': '2026-11-20T09:00:00Z',
    'expires_at': '2026-11-21T09:00:00Z',
    'total_secs_exp': 0,
    'type': 1,
    'currency': 2,
    'amount': '100.00000000',
    'has_range': false,
    'min_amount': null,
    'max_amount': null,
    'payment_method': 'Revolut',
    'is_explicit': false,
    'premium': '2.00',
    'satoshis': null,
    'maker': 7,
    'taker': 8,
    'escrow_duration': 10800,
    'bond_size': '3.00',
    'latitude': null,
    'longitude': null,
    'is_maker': maker,
    'is_taker': !maker,
    'is_participant': true,
    'has_password': false,
    'maker_nick': makerRobot.nickname,
    'maker_hash_id': makerRobot.hashId.hex,
    'maker_nostr_pubkey': 'None',
    'description': null,
    'maker_status': 'Inactive',
    'is_buyer': !maker,
    'is_seller': maker,
    'taker_nick': takerRobot.nickname,
    'taker_hash_id': takerRobot.hashId.hex,
    'taker_nostr_pubkey': 'None',
    'ur_nick': robot.nickname,
    'status_message': 'Some label',
    'is_fiat_sent': false,
    'is_disputed': status >= 16,
    'satoshis_now': 106900,
    'maker_locked': true,
    'taker_locked': true,
    'escrow_locked': status >= 8,
    if ([13, 14, 15].contains(status)) ...{
      'trade_satoshis': maker ? 107087 : 106713,
      ..._summary,
    },
    if (status == 5) ...{'public_duration': 86399, 'expiry_reason': 2},
    ...extra,
  };
}

/// An on-chain address slipped into an answer (a payout field the package reads): never shown by the sheet.
const _address = 'bc1qlot17addressoftestsnevershown000000';

/// An order as temple describes it to [robot] at [status] (#354, the second pull request): of type buy ([buyOrder]) or sell, [robot] its maker ([maker]) or its taker, [peer] the other side; time left 101 s at the test's clock. With [invoices], what a coordinator may slip in: the bond's invoice wherever the package allows one (its maker at 0, its pre-taker at 3), the escrow's to a seller at 6 and 7, and an on-chain address; with [forced], a bond invoice even where the package refuses one. A taker before 3 or a maker at 3 is no answer the package reads: the sheet says it could not read it.
Map<String, Object?> _caseOrder(
  RobotIdentity robot,
  RobotIdentity peer, {
  required int id,
  required int status,
  required bool maker,
  required bool buyOrder,
  bool invoices = false,
  bool forced = false,
  int? tradeSatoshis,
}) {
  final makerRobot = maker ? robot : peer;
  final takerRobot = maker ? peer : robot;
  final buys = maker == buyOrder;
  final taken = status >= 4;
  Bolt11TestInvoice invoice(int sats, int seed) => Bolt11TestInvoice(
    network: Bolt11Network.mainnet,
    sats: sats,
    seed: seed,
    createdAt: DateTime.utc(2026, 12, 2, 11),
    description: 'Lot 17',
  );
  final bondAllowed = (maker && status == 0) || (!maker && status == 3);
  final escrowAllowed = !buys && (status == 6 || status == 7);
  final bond = invoice(3333, 21);
  final escrow = invoice(110187, 22);
  return {
    'id': id,
    'status': status,
    'created_at': '2026-12-02T10:00:00Z',
    'expires_at': '2026-12-02T12:01:41Z',
    'total_secs_exp': 101,
    'type': buyOrder ? 0 : 1,
    'currency': 2,
    'amount': '100.00000000',
    'has_range': false,
    'min_amount': null,
    'max_amount': null,
    'payment_method': 'Revolut',
    'is_explicit': false,
    'premium': '2.00',
    'satoshis': null,
    'maker': 7,
    'taker': taken ? 8 : null,
    'escrow_duration': 10800,
    'bond_size': '3.00',
    'latitude': null,
    'longitude': null,
    'is_maker': maker,
    'is_taker': !maker,
    'is_participant': true,
    'has_password': false,
    'maker_nick': makerRobot.nickname,
    'maker_hash_id': makerRobot.hashId.hex,
    'maker_nostr_pubkey': 'None',
    'description': null,
    'maker_status': 'Active',
    'is_buyer': buys,
    'is_seller': !buys,
    'taker_nick': taken ? takerRobot.nickname : 'None',
    if (taken) 'taker_hash_id': takerRobot.hashId.hex,
    if (taken) 'taker_nostr_pubkey': 'None',
    'ur_nick': robot.nickname,
    'status_message': 'Some label',
    'is_fiat_sent': status == 10,
    'is_disputed': status == 11 || status >= 16,
    'satoshis_now': 106900,
    'maker_locked': status >= 1,
    'taker_locked': status >= 6,
    'escrow_locked': status >= 8,
    if (status == 5) ...{'public_duration': 86399, 'expiry_reason': 2},
    // A summary at every status when [invoices]: the sheet shows one at 13, 14 and 15 only.
    if (invoices || [13, 14, 15].contains(status)) ..._summary,
    'trade_satoshis': ?tradeSatoshis,
    if (status == 3 || (invoices && bondAllowed) || forced) ...{
      'bond_invoice': bond.text,
      'bond_satoshis': 3333,
    },
    if (invoices && escrowAllowed) ...{
      'escrow_invoice': escrow.text,
      'escrow_satoshis': 110187,
    },
    if (invoices) 'address': _address,
  };
}

/// The invoices [_caseOrder] slips in, by their text.
List<String> _caseInvoices() => [
  for (final (sats, seed) in [(3333, 21), (110187, 22)])
    Bolt11TestInvoice(
      network: Bolt11Network.mainnet,
      sats: sats,
      seed: seed,
      createdAt: DateTime.utc(2026, 12, 2, 11),
      description: 'Lot 17',
    ).text,
];

/// One app over the note of the words that binds robot 0 of internal Garage Key 0 again to temple, whose coordinator names [lastOrder] as the robot's last order; the Garage shown on robot 0.
final class _Scene {
  final WidgetTester tester;
  final GetIt locator;
  final _Coordinators transport;
  final FakeRobotCoordinators robots;
  final NetworkGarageKey key0;
  final P2pLocalizations l10n;

  /// Moves the composition's clock forward by a duration (C4 of the functional review of PR 358).
  final void Function(Duration) advance;

  _Scene._(
    this.tester,
    this.locator,
    this.transport,
    this.robots,
    this.key0,
    this.l10n,
    this.advance,
  );

  static Future<_Scene> open(
    WidgetTester tester, {
    required Locale locale,
    int lastOrder = 1717,
    Map<String, Object?>? robotFields,
    bool conflict = false,
    bool takeOverRefused = false,
    Size size = const Size(390, 2600),
    double textScale = 1,
    Map<int, Map<String, Object?>> others = const {},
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
    final now = DateTime.utc(2026, 12, 2, 12);
    var clock = now;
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
          coordinators: [_tagOf('temple'), if (conflict) _tagOf('lake')],
          links: [
            WordsNoteLink.internal(0, 0, _tagOf('temple')),
            if (conflict) WordsNoteLink.internal(0, 0, _tagOf('lake')),
            // The other robots the note binds again to temple (#365), not marked in progress.
            for (final index in others.keys)
              WordsNoteLink.internal(0, index, _tagOf('temple')),
          ],
        ),
        now: now.subtract(const Duration(days: 2)),
        random: Random(7),
      );
      for (final relay in noteRelays) {
        relays.on(relay).add(eventOf(note));
      }
    });
    final transport = _Coordinators();
    final pairs = <RobotHashId, RobotPgpKey>{};
    final vault = Secrets(scratchDirectory: () async => '.').garageKeys();
    final locator = GetIt.asNewInstance();
    addTearDown(locator.reset);
    setUpP2pForTesting(
      locator,
      transport: transport,
      torStates: () => Stream.value(P2pTorState.ready),
      clock: () => clock,
      garageKeys: vault,
      derivedGarageKeys: words,
      robotKeys: PairsByRobot(pairs),
      noteRelays: relays,
      noteCompute: InlineNoteCompute(),
      databaseOpener: takeOverRefused
          ? () => NativeDatabase.memory().interceptWith(_TakeOverRefused())
          : null,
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
    final robots = FakeRobotCoordinators([
      for (var i = 0; i < 6; i++) robotOf(key0, i).identity,
    ]);
    await tester.runAsync(() async {
      final robot = robotOf(key0, 0);
      final pair = pairOf(robot.identity);
      pairs[robot.identity.hashId] = pair;
      robots.keepFor(robot.identity, 'temple', _net, pair);
      if (conflict) robots.keepFor(robot.identity, 'lake', _net, pair);
      robots.fields[robot.identity.sessionKey] =
          robotFields ?? {'last_order_id': lastOrder};
      for (final MapEntry(key: index, value: fields) in others.entries) {
        final other = robotOf(key0, index);
        final otherPair = pairOf(other.identity);
        pairs[other.identity.hashId] = otherPair;
        robots.keepFor(other.identity, 'temple', _net, otherPair);
        robots.fields[other.identity.sessionKey] = fields;
      }
    });
    if (takeOverRefused) {
      // Bound to temple before the note is read: the binding stays, not produced by the note, so the robot is never read in the background; and the database refuses the take-over's write, so that an order in progress keeps its read-only sheet, as for any take-over that cannot be recorded (since #378 a link that places the robot elsewhere no longer keeps the sheet read-only).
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
    transport.robots = robots;
    final router = GoRouter(
      initialLocation: P2pFeature.path,
      routes: [const P2pFeature().route(locator, network: (_) => _net)],
    );
    final previous = FlutterError.onError;
    if (textScale > 1) {
      FlutterError.onError = (details) => openErrors.add(details.toString());
    }
    await tester.pumpWidget(routerHarness(router, locale: locale));
    final scene = _Scene._(
      tester,
      locator,
      transport,
      robots,
      key0,
      lookupP2pLocalizations(locale),
      (by) => clock = clock.add(by),
    );
    await scene.pumpFor(const Duration(seconds: 1));
    await tester.tap(find.text(scene.l10n.p2pNavGarage));
    await scene.pumpFor(const Duration(seconds: 8));
    FlutterError.onError = previous;
    expect(scene.shown(), 0);
    return scene;
  }

  static NetworkRobot robotOf(NetworkGarageKey key, int index) =>
      switch (key.firstUsableRobot(index)) {
        Ok(:final value) when value.accountIndex == index => value,
        _ => throw StateError('no robot $index'),
      };

  RobotIdentity get robot0 => robotOf(key0, 0).identity;
  RobotIdentity get peer => robotOf(key0, 3).identity;
  RobotSlot get slot0 => robotOf(key0, 0).slot;

  int shown() => switch (BlocProvider.of<GarageCubit>(
    tester.element(find.byType(GarageProfile, skipOffstage: false)),
  ).state) {
    GarageWithKey(:final robot) => robot.index,
    final other => throw StateError('$other'),
  };

  Future<void> pumpFor(Duration duration) async {
    final steps = duration.inMilliseconds ~/ 100;
    for (var i = 0; i < steps; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// Temple answers the read of order [id] with [status] and [body].
  void answer(int id, Object body, {int status = 200}) =>
      transport.orders[id] = (status, body);

  Finder get link => find.byKey(RobotCoordinatorPanel.lastOrderLink);

  /// « Last order #N » tapped, the sheet opened and its read answered.
  Future<void> openFromPanel() async {
    await tester.ensureVisible(link);
    await tester.tap(link);
    await pumpFor(const Duration(seconds: 2));
    expect(find.byType(FoundOrderScreen), findsOneWidget);
  }

  Future<void> back() async {
    await tester.tap(find.byIcon(Icons.arrow_back).first);
    await pumpFor(const Duration(seconds: 2));
  }

  /// The rows of the trades, as (robot, order, role, origin, closed, end).
  Future<List<(int, int?, String, String, bool, String?)>> trades() async => [
    for (final row in await _wait(
      tester,
      () => locator<P2pDatabase>()
          .customSelect(
            'SELECT robot_index, order_id, role, origin, closed_at, found_end '
            'FROM trades ORDER BY robot_index',
          )
          .get(),
    ))
      (
        row.read<int>('robot_index'),
        row.read<int?>('order_id'),
        row.read<String>('role'),
        row.read<String>('origin'),
        row.read<int?>('closed_at') != null,
        row.read<String?>('found_end'),
      ),
  ];

  /// How many rows the tables a found order never writes hold.
  Future<int> elsewhere() async {
    var count = 0;
    for (final table in [
      'trade_terms',
      'trade_trails',
      'maker_terms',
      'trade_payments',
      'trade_payouts',
    ]) {
      count += (await _wait(
        tester,
        () => locator<P2pDatabase>()
            .customSelect('SELECT COUNT(*) AS n FROM $table')
            .getSingle(),
      )).read<int>('n');
    }
    return count;
  }

  /// The reads of an order: each to temple, with the robot's short header (no key), never a first contact.
  void expectReads(int count) {
    final reads = transport.orderReads;
    expect(reads, hasLength(count));
    final temple = FakeRobotCoordinators.hostOf('temple', _net);
    for (final read in reads) {
      expect(read.url.host, temple);
      expect(read.method, CoordinatorHttpMethod.get);
      expect(read.headers['Authorization']?.split(' | '), hasLength(1));
    }
    expect(robots.firstContacts, isEmpty);
  }

  /// No button of the sheet but the back arrow, « Retry » when asked, and what the reused parts already offer for information (the summary's tabs and its copy, the details' dialogs of a coordinator or of reversible payments, the read-only map of a face-to-face order's place, #262): no action, no QR code, no wallet.
  void expectNoAction({bool retry = false}) {
    final sheet = find.byType(FoundOrderScreen);
    final tappables = find.descendant(
      of: sheet,
      matching: find.byWidgetPredicate(
        (widget) => switch (widget) {
          InkWell(:final onTap) => onTap != null,
          ButtonStyleButton(:final onPressed) => onPressed != null,
          IconButton(:final onPressed) => onPressed != null,
          GestureDetector(:final onTap) => onTap != null,
          _ => false,
        },
      ),
    );
    bool under(Element element, Finder parent) => find
        .ancestor(
          of: find.byElementPredicate((e) => e == element),
          matching: parent,
        )
        .evaluate()
        .isNotEmpty;
    // In the order's details, the warning of reversible payments only (its row and what it holds); in the summary, its tabs and its export only (security review of PR 358, C1).
    final reversibleWarnings = find.descendant(
      of: find.byType(TradeOrderDetails),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is InkWell &&
            widget.onTap != null &&
            find
                .descendant(
                  of: find.byWidget(widget),
                  matching: find.byIcon(Icons.warning_amber_rounded),
                )
                .evaluate()
                .isNotEmpty,
      ),
    );
    // The map button of a face-to-face order's place, which opens its map read-only (#262).
    final placeMapButton = find.descendant(
      of: find.byType(TradeOrderDetails),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is IconButton && widget.tooltip == l10n.p2pTradeMeetingPoint,
      ),
    );
    bool isOrUnder(Element element, Finder parent) =>
        parent.evaluate().contains(element) || under(element, parent);
    for (final element in tappables.evaluate()) {
      if (under(element, find.byType(BullTopBar)) ||
          under(element, find.byKey(FoundOrderScreen.viewOnlyToggle))) {
        continue;
      }
      if (under(element, find.byType(TradeOrderDetails))) {
        if (isOrUnder(element, reversibleWarnings)) continue;
        if (isOrUnder(element, placeMapButton)) continue;
        fail(
          'a tappable ${element.widget.runtimeType} in the order\'s details',
        );
      }
      if (under(element, find.byType(TradeSummaryCard))) {
        // A tab is an InkWell, which holds its own GestureDetector; the export is an IconButton, whatever it holds.
        if (element.widget is InkWell ||
            (element.widget is GestureDetector &&
                under(
                  element,
                  find.descendant(
                    of: find.byType(TradeSummaryCard),
                    matching: find.byType(InkWell),
                  ),
                )) ||
            isOrUnder(
              element,
              find.byKey(const ValueKey('trade-summary-export')),
            )) {
          continue;
        }
        fail('a tappable ${element.widget.runtimeType} in the summary');
      }
      final isRetry = find
          .descendant(
            of: find.byElementPredicate((e) => e == element),
            matching: find.text(l10n.p2pCommonRetry),
          )
          .evaluate()
          .isNotEmpty;
      if (retry && isRetry) continue;
      fail('a tappable ${element.widget.runtimeType} on the sheet');
    }
    // The summary's three tabs at most, besides its export.
    expect(
      find
          .descendant(
            of: find.byType(TradeSummaryCard),
            matching: find.byWidgetPredicate(
              (widget) => widget is InkWell && widget.onTap != null,
            ),
          )
          .evaluate()
          .where(
            (element) => !under(
              element,
              find.byKey(const ValueKey('trade-summary-export')),
            ),
          ),
      hasLength(lessThanOrEqualTo(3)),
    );
    expect(find.byType(TradeScreen), findsNothing);
    expect(find.byType(QrImageView), findsNothing);
    expect(find.text(l10n.p2pPayWithThisWallet), findsNothing);
  }

  /// The red alert « View only » of an order in progress, its explanation folded, then opened by « Show details » and folded again.
  Future<void> expectViewOnly() async {
    final alert = find.byKey(FoundOrderScreen.viewOnlyAlert);
    expect(alert, findsOneWidget);
    expect(
      find.descendant(
        of: alert,
        matching: find.text(l10n.p2pFoundOrderViewOnly),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: alert,
        matching: find.text(l10n.p2pFoundOrderViewOnlyLine),
      ),
      findsOneWidget,
    );
    expect(
      tester
          .widget<AmountRow>(
            find.descendant(of: alert, matching: find.byType(AmountRow)),
          )
          .tone,
      AmountRowTone.alert,
    );
    expect(find.text(l10n.p2pFoundOrderViewOnlyDetail), findsNothing);
    final toggle = find.byKey(FoundOrderScreen.viewOnlyToggle);
    await tester.ensureVisible(toggle);
    await tester.tap(
      find.descendant(of: toggle, matching: find.byType(TextButton)),
    );
    await pumpFor(const Duration(milliseconds: 300));
    expect(find.byKey(FoundOrderScreen.viewOnlyDetail), findsOneWidget);
    expect(find.text(l10n.p2pFoundOrderViewOnlyDetail), findsOneWidget);
    await tester.tap(
      find.descendant(of: toggle, matching: find.byType(TextButton)),
    );
    await pumpFor(const Duration(milliseconds: 300));
    expect(find.text(l10n.p2pFoundOrderViewOnlyDetail), findsNothing);
  }

  /// Nothing of an invoice or an address the answer slipped in: no QR code, no invoice's text, no sats of a bond or an escrow, no address, no button but the allowed ones.
  /// [shownSats]: the escrow's amount an honest coordinator gives a seller as `trade_satoshis`, which the details say (R1 of the security review of PR 358): not looked for, as text; the bond's and every invoice's text still are.
  void expectNothingOfInvoices(
    List<String> texts, {
    bool retry = false,
    Set<String> shownSats = const {},
  }) {
    expect(find.byType(QrImageView), findsNothing);
    for (final text in [...texts, _address]) {
      expect(
        find.textContaining(text.substring(0, 16)),
        findsNothing,
        reason: text,
      );
    }
    const escrow = [
      '110,187',
      '110 187',
      '110187',
      '110\u202f187',
      '110\u00a0187',
    ];
    for (final sats in [
      if (shownSats.isEmpty) ...escrow,
      '3,333',
      '3 333',
      '3333',
      '3\u202f333',
      '3\u00a0333',
    ]) {
      expect(find.textContaining(sats), findsNothing, reason: sats);
    }
    expectNoAction(retry: retry);
  }

  /// No alert « View only »: a finished order.
  void expectNoViewOnly() =>
      expect(find.byKey(FoundOrderScreen.viewOnlyAlert), findsNothing);

  /// The app gone, the sheet's release of its robot ended before the database is closed.
  Future<void> close() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump(const Duration(seconds: 61));
  }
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

void main() {
  for (final locale in const [Locale('en'), Locale('fr')]) {
    final lang = locale.languageCode;

    group('the history after a restore (#365), in $lang', () {
      testWidgets(
        'the robots the note bound again are read in the background with their last order: the orders at an end join the history with no tap, newest robot first, one read of each robot and of each order, at temple only, short header; the order still in progress is not recorded; the robot shown is left to its panel',
        (tester) async {
          // Robot 0 is shown, read by its panel, and left to « Last order #1717 »; robot 1 bought, 14; robot 2 sold, 5; robot 4, still in progress, 13; robot 5 has no last order.
          final scene = await _Scene.open(
            tester,
            locale: locale,
            others: {
              1: {'last_order_id': 1801},
              2: {'last_order_id': 1802},
              4: {'last_order_id': 1804},
              5: const {},
            },
          );
          final l10n = scene.l10n;
          NetworkRobot robot(int index) => _Scene.robotOf(scene.key0, index);
          scene.answer(
            1801,
            _order(robot(1).identity, scene.peer, id: 1801, status: 14),
          );
          scene.answer(
            1802,
            _order(
              robot(2).identity,
              scene.peer,
              id: 1802,
              status: 5,
              maker: true,
            ),
          );
          scene.answer(
            1804,
            _order(robot(4).identity, scene.peer, id: 1804, status: 13),
          );
          // Five robots chosen (robot 0 skipped once its turn comes, its panel having seen it closed), each after a wait of 40 s at the test's draw.
          await scene.pumpFor(const Duration(seconds: 210));
          expect(await scene.trades(), [
            (1, 1801, 'buyer', 'recovered', true, 'succeeded'),
            (2, 1802, 'seller', 'recovered', true, 'expired'),
          ]);
          expect(await scene.elsewhere(), 0);
          final temple = FakeRobotCoordinators.hostOf('temple', _net);
          for (final index in [1, 2, 4, 5]) {
            final requests = [
              for (final request in scene.transport.robotRequests)
                if (request.robot == robot(index).identity.sessionKey) request,
            ];
            expect(
              [for (final request in requests) request.url.path],
              ['/api/robot/', if (index != 5) '/api/order/'],
              reason: 'robot $index',
            );
            for (final request in requests) {
              expect(request.url.host, temple);
              expect(
                request.headers['Authorization']?.split(' | '),
                hasLength(1),
              );
            }
          }
          // Robot 0, read by its panel before the pass, is not read again: its order waits for its link.
          expect([
            for (final read in scene.transport.orderReads)
              if (read.robot == scene.robot0.sessionKey) read,
          ], isEmpty);
          expect(scene.robots.firstContacts, isEmpty);
          // The history, with no tap but its own: robot 2, then robot 1.
          await tester.ensureVisible(find.text(l10n.p2pHistoryShow));
          await tester.tap(find.text(l10n.p2pHistoryShow));
          await scene.pumpFor(const Duration(seconds: 1));
          final sold = find.text(
            l10n.p2pHistoryRecoveredFacts(l10n.p2pHistorySell),
          );
          final bought = find.text(
            l10n.p2pHistoryRecoveredFacts(l10n.p2pHistoryBuy),
          );
          expect(sold, findsOneWidget);
          expect(bought, findsOneWidget);
          expect(find.text(l10n.p2pHistoryExpired), findsOneWidget);
          expect(find.text(l10n.p2pHistoryTraded), findsOneWidget);
          expect(
            tester.getTopLeft(sold).dy,
            lessThan(tester.getTopLeft(bought).dy),
          );
          await scene.close();
        },
      );
    });

    group('a finished order, in $lang', () {
      testWidgets(
        '14: « Last order #1717 » is a link; the sheet « Order #1717 » reads it once at temple, says « Trade finished! » with the summary and the details, records it recovered and closed, and the history says « Buy · recovered » « Traded »; its line opens the sheet again, which records nothing more',
        (tester) async {
          final scene = await _Scene.open(tester, locale: locale);
          final l10n = scene.l10n;
          scene.answer(
            1717,
            _order(scene.robot0, scene.peer, id: 1717, status: 14),
          );
          expect(scene.link, findsOneWidget);
          expect(
            find.descendant(
              of: scene.link,
              matching: find.text(l10n.p2pRobotLastOrder('1717')),
            ),
            findsOneWidget,
          );
          expect(find.text(l10n.p2pRobotActiveOrder('1717')), findsNothing);
          expect(scene.transport.orderReads, isEmpty);
          await scene.tester.ensureVisible(scene.link);
          await tester.tap(scene.link);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
          expect(find.text(l10n.p2pFoundOrderTitle('1717')), findsOneWidget);
          await scene.pumpFor(const Duration(seconds: 2));
          expect(find.text(l10n.p2pTradeTitleFinished), findsOneWidget);
          expect(find.byType(TradeSummaryCard), findsOneWidget);
          expect(find.byType(TradeOrderDetails), findsOneWidget);
          // The state, then the summary, then the details, for the eye and a screen reader alike.
          final head = tester.getTopLeft(find.text(l10n.p2pTradeTitleFinished));
          final summary = tester.getTopLeft(find.byType(TradeSummaryCard));
          expect(head.dy, lessThan(summary.dy));
          scene.expectReads(1);
          scene.expectNoAction();
          expect(await scene.trades(), [
            (0, 1717, 'buyer', 'recovered', true, 'succeeded'),
          ]);
          expect(await scene.elsewhere(), 0);
          // Never a trade in progress: not in the active trades, not open in the note of the words.
          final records = scene.locator<TradeRecordRepository>();
          expect(
            await _wait(tester, () => records.watchActiveTrades(_net).first),
            isA<Ok<List<TradeRecord>, Failure>>().having(
              (ok) => ok.value,
              'active',
              isEmpty,
            ),
          );
          final noted = switch (await _wait(
            tester,
            () => records.noteBindingsOf(_net),
          )) {
            Ok(:final value) => value,
            Err(:final failure) => throw StateError('$failure'),
          };
          expect(noted.where((binding) => binding.robot.accountIndex == 0), [
            isA<NoteBinding>()
                .having((b) => b.tradeOpen, 'open', isFalse)
                .having((b) => b.tradeClosed, 'closed', isTrue),
          ]);
          await scene.back();
          expect(find.byType(FoundOrderScreen), findsNothing);
          // The history: one line, recovered, with no day, and its true end.
          await tester.ensureVisible(find.text(l10n.p2pHistoryShow));
          await tester.tap(find.text(l10n.p2pHistoryShow));
          await scene.pumpFor(const Duration(seconds: 1));
          expect(
            find.text(l10n.p2pHistoryRecoveredFacts(l10n.p2pHistoryBuy)),
            findsOneWidget,
          );
          expect(find.text(l10n.p2pHistoryTraded), findsOneWidget);
          expect(find.text(l10n.p2pHistoryEndUnknown), findsNothing);
          final line = find.text(
            l10n.p2pHistoryRecoveredFacts(l10n.p2pHistoryBuy),
          );
          await tester.ensureVisible(line);
          await tester.tap(line);
          await scene.pumpFor(const Duration(seconds: 2));
          expect(find.byType(FoundOrderScreen), findsOneWidget);
          expect(find.byType(TradeScreen), findsNothing);
          expect(find.text(l10n.p2pTradeTitleFinished), findsOneWidget);
          scene.expectReads(2);
          expect(await scene.trades(), hasLength(1));
          await scene.back();
          // The panel's link opens it again: still one record.
          await scene.openFromPanel();
          scene.expectReads(3);
          expect(await scene.trades(), [
            (0, 1717, 'buyer', 'recovered', true, 'succeeded'),
          ]);
          await scene.close();
        },
      );

      testWidgets(
        '14 of a face-to-face order: the map button of its place opens the map read-only (#262), and nothing else is offered; a new sheet starts with « Show tiles » off and asks its dialog again',
        (tester) async {
          final scene = await _Scene.open(tester, locale: locale);
          final l10n = scene.l10n;
          scene.answer(
            1717,
            _order(
              scene.robot0,
              scene.peer,
              id: 1717,
              status: 14,
              extra: const {
                'payment_method': 'Cash F2F',
                'latitude': 45.76,
                'longitude': 4.83,
              },
            ),
          );
          await scene.openFromPanel();
          expect(find.text(l10n.p2pTradeTitleFinished), findsOneWidget);
          expect(find.text('45.76, 4.83'), findsOneWidget);
          scene.expectNoAction();
          final button = find.byTooltip(l10n.p2pTradeMeetingPoint);
          await tester.ensureVisible(button);
          await tester.tap(button);
          await scene.pumpFor(const Duration(milliseconds: 500));
          final map = find.byType(LocationMapDialog);
          expect(tester.widget<LocationMapDialog>(map).readOnly, isTrue);
          expect(
            find.descendant(of: map, matching: find.text(l10n.p2pBookViewMap)),
            findsOneWidget,
          );
          expect(find.text(l10n.p2pMapSave), findsNothing);
          // « Show tiles » turned on, then the map closed: the sheet keeps it, as the reference's page keeps its order details.
          final toggle = find.descendant(
            of: find.byType(MapTilesSwitch),
            matching: find.byType(Switch),
          );
          await tester.tap(toggle);
          await scene.pumpFor(const Duration(milliseconds: 500));
          await tester.tap(find.text(l10n.p2pMapTilesAcknowledged));
          await scene.pumpFor(const Duration(milliseconds: 500));
          expect(tester.widget<Switch>(toggle).value, isTrue);
          Future<void> closeMap() async {
            await tester.tap(
              find.descendant(
                of: map,
                matching: find.widgetWithText(
                  TradeButton,
                  l10n.p2pMapTilesClose,
                ),
              ),
            );
            await scene.pumpFor(const Duration(milliseconds: 500));
            expect(map, findsNothing);
          }

          await closeMap();
          scene.expectReads(1);
          // The sheet left and opened again (review C2): a new sheet starts off and asks the reference's dialog again.
          await scene.back();
          await scene.openFromPanel();
          await tester.ensureVisible(button);
          await tester.tap(button);
          await scene.pumpFor(const Duration(milliseconds: 500));
          expect(tester.widget<Switch>(toggle).value, isFalse);
          await tester.tap(toggle);
          await scene.pumpFor(const Duration(milliseconds: 500));
          expect(find.text(l10n.p2pMapTilesTitle), findsOneWidget);
          await tester.tap(find.text(l10n.p2pMapTilesClose).last);
          await scene.pumpFor(const Duration(milliseconds: 500));
          expect(tester.widget<Switch>(toggle).value, isFalse);
          await closeMap();
          scene.expectReads(2);
          await scene.close();
        },
      );

      testWidgets(
        '5: « The order has expired » and its reason; recorded expired, « Expired » in the history',
        (tester) async {
          final scene = await _Scene.open(tester, locale: locale);
          final l10n = scene.l10n;
          scene.answer(
            1717,
            _order(scene.robot0, scene.peer, id: 1717, status: 5),
          );
          await scene.openFromPanel();
          expect(find.text(l10n.p2pOrderExpired), findsOneWidget);
          expect(find.text(l10n.p2pTradeExpiredEscrow), findsOneWidget);
          expect(find.byType(TradeOrderDetails), findsOneWidget);
          scene.expectNoAction();
          expect(await scene.trades(), [
            (0, 1717, 'buyer', 'recovered', true, 'expired'),
          ]);
          await scene.back();
          await tester.ensureVisible(find.text(l10n.p2pHistoryShow));
          await tester.tap(find.text(l10n.p2pHistoryShow));
          await scene.pumpFor(const Duration(seconds: 1));
          expect(find.text(l10n.p2pHistoryExpired), findsOneWidget);
          await scene.close();
        },
      );

      testWidgets(
        'cancelled (1043): the coordinator\'s message alone, and nothing recorded (its answer does not say the robot\'s side)',
        (tester) async {
          final scene = await _Scene.open(tester, locale: locale);
          final l10n = scene.l10n;
          scene.answer(1717, {
            'error_code': 1043,
            'bad_request': 'This order has been cancelled',
          }, status: 400);
          await scene.openFromPanel();
          expect(find.text(l10n.p2pOrderCancelled), findsOneWidget);
          expect(find.byType(TradeOrderDetails), findsNothing);
          scene.expectNoAction();
          scene.expectReads(1);
          expect(await scene.trades(), isEmpty);
          await scene.close();
        },
      );
    });

    group('a last order not finished, in $lang', () {
      for (final (status, title) in [
        (13, (P2pLocalizations l10n) => l10n.p2pOrderStatusSendingSats),
        (15, (P2pLocalizations l10n) => l10n.p2pOrderStatusRoutingFailed),
      ]) {
        testWidgets(
          '$status for the robot that made the order: the reference\'s label of its status, the alert « View only » (its detail folded), the summary and the details, and nothing recorded (a taker\'s is taken over since #354\'s PR A: `take_over_route_test.dart`)',
          (tester) async {
            // Its take-over refused by the database: since #359's third pull request a maker's order in progress is taken over, as a taker's, and since #378 whatever links place the robot elsewhere; the sheet stays when the take-over cannot be recorded.
            final scene = await _Scene.open(
              tester,
              locale: locale,
              takeOverRefused: true,
            );
            final l10n = scene.l10n;
            scene.answer(
              1717,
              _order(
                scene.robot0,
                scene.peer,
                id: 1717,
                status: status,
                maker: true,
                extra: status == 15
                    ? {
                        'retries': 3,
                        'next_retry_time': '2026-12-02T12:00:00Z',
                        'failure_reason':
                            'A non-recoverable error has occurred.',
                      }
                    : const {},
              ),
            );
            await scene.openFromPanel();
            expect(find.text(title(l10n)), findsOneWidget);
            await scene.expectViewOnly();
            expect(find.byType(TradeSummaryCard), findsOneWidget);
            expect(find.byType(TradeOrderDetails), findsOneWidget);
            // No step expires at 13 or 15: no time left under the state.
            expect(find.text(l10n.p2pOrderExpiresIn), findsNothing);
            scene.expectNoAction();
            scene.expectReads(1);
            expect(await scene.trades(), isEmpty);
            await scene.close();
          },
        );
      }
    });
  }

  group('disputes and an order the robot made, in en', () {
    const locale = Locale('en');
    testWidgets(
      '17 for a taker: « You have won the dispute », recorded makerLostDispute, « Dispute » in the history',
      (tester) async {
        final scene = await _Scene.open(tester, locale: locale);
        final l10n = scene.l10n;
        scene.answer(
          1717,
          _order(scene.robot0, scene.peer, id: 1717, status: 17),
        );
        await scene.openFromPanel();
        expect(find.text(l10n.p2pTradeTitleDisputeWon), findsOneWidget);
        scene.expectNoAction();
        expect(await scene.trades(), [
          (0, 1717, 'buyer', 'recovered', true, 'makerLostDispute'),
        ]);
        await scene.back();
        await tester.ensureVisible(find.text(l10n.p2pHistoryShow));
        await tester.tap(find.text(l10n.p2pHistoryShow));
        await scene.pumpFor(const Duration(seconds: 1));
        expect(find.text(l10n.p2pHistoryDispute), findsOneWidget);
        await scene.close();
      },
    );

    testWidgets(
      '18 for the maker, who sells: « You have won the dispute », recorded takerLostDispute as a seller, « Sell · recovered »',
      (tester) async {
        final scene = await _Scene.open(tester, locale: locale);
        final l10n = scene.l10n;
        scene.answer(
          1717,
          _order(scene.robot0, scene.peer, id: 1717, status: 18, maker: true),
        );
        await scene.openFromPanel();
        expect(find.text(l10n.p2pTradeTitleDisputeWon), findsOneWidget);
        expect(await scene.trades(), [
          (0, 1717, 'seller', 'recovered', true, 'takerLostDispute'),
        ]);
        await scene.back();
        await tester.ensureVisible(find.text(l10n.p2pHistoryShow));
        await tester.tap(find.text(l10n.p2pHistoryShow));
        await scene.pumpFor(const Duration(seconds: 1));
        expect(
          find.text(l10n.p2pHistoryRecoveredFacts(l10n.p2pHistorySell)),
          findsOneWidget,
        );
        await scene.close();
      },
    );

    testWidgets('14 for the maker: « Trade finished! », recorded as a seller', (
      tester,
    ) async {
      final scene = await _Scene.open(tester, locale: locale);
      final l10n = scene.l10n;
      scene.answer(
        1717,
        _order(scene.robot0, scene.peer, id: 1717, status: 14, maker: true),
      );
      await scene.openFromPanel();
      expect(find.text(l10n.p2pTradeTitleFinished), findsOneWidget);
      expect(find.byType(TradeSummaryCard), findsOneWidget);
      expect(await scene.trades(), [
        (0, 1717, 'seller', 'recovered', true, 'succeeded'),
      ]);
      await scene.close();
    });
  });

  group('what the coordinator may say wrong, in en', () {
    const locale = Locale('en');
    testWidgets(
      'another order than the one named: the existing words of a bad answer, « Retry », nothing recorded',
      (tester) async {
        final scene = await _Scene.open(tester, locale: locale);
        final l10n = scene.l10n;
        scene.answer(
          1717,
          _order(scene.robot0, scene.peer, id: 1718, status: 14),
        );
        await scene.openFromPanel();
        expect(
          find.text(l10n.p2pRobotBadAnswer('Temple of Sats')),
          findsOneWidget,
        );
        expect(find.text(l10n.p2pCommonRetry), findsOneWidget);
        scene.expectNoAction(retry: true);
        expect(await scene.trades(), isEmpty);
        // « Retry » reads once more, at temple.
        await tester.tap(find.text(l10n.p2pCommonRetry));
        await scene.pumpFor(const Duration(seconds: 2));
        scene.expectReads(2);
        expect(await scene.trades(), isEmpty);
        await scene.close();
      },
    );

    testWidgets(
      'an order the robot takes no part in: « This order is not available », nothing recorded',
      (tester) async {
        final scene = await _Scene.open(tester, locale: locale);
        final l10n = scene.l10n;
        final public = _order(scene.robot0, scene.peer, id: 1717, status: 1)
          ..removeWhere(
            (key, _) => {
              'is_buyer',
              'is_seller',
              'taker_nick',
              'taker_hash_id',
              'taker_nostr_pubkey',
              'ur_nick',
              'status_message',
              'is_fiat_sent',
              'is_disputed',
              'maker_locked',
              'taker_locked',
              'escrow_locked',
            }.contains(key),
          )
          ..['is_maker'] = false
          ..['is_taker'] = false
          ..['is_participant'] = false
          ..['taker'] = null
          ..['maker_hash_id'] = scene.peer.hashId.hex
          ..['maker_nick'] = scene.peer.nickname
          ..['price_now'] = 93000.0
          ..['premium_now'] = 2.0;
        scene.answer(1717, public);
        await scene.openFromPanel();
        expect(find.text(l10n.p2pOrderNotAvailable), findsOneWidget);
        scene.expectNoAction();
        expect(await scene.trades(), isEmpty);
        await scene.close();
      },
    );

    testWidgets(
      'a « Last order » the coordinator shows at 7, with an escrow invoice: the reference\'s label, the alert, the details, nothing of the invoice, nothing recorded',
      (tester) async {
        // Its take-over refused by the database: the sheet stays read-only.
        final scene = await _Scene.open(
          tester,
          locale: locale,
          takeOverRefused: true,
        );
        final l10n = scene.l10n;
        final invoice = Bolt11TestInvoice(
          network: Bolt11Network.mainnet,
          sats: 110187,
          seed: 4,
          createdAt: DateTime.utc(2026, 12, 2, 11),
          description: 'Escrow',
        );
        scene.answer(
          1717,
          _order(
            scene.robot0,
            scene.peer,
            id: 1717,
            status: 7,
            maker: true,
            extra: {
              'expires_at': '2026-12-02T12:01:41Z',
              'escrow_invoice': invoice.text,
              'escrow_satoshis': 110187,
            },
          ),
        );
        await scene.openFromPanel();
        expect(
          find.text(l10n.p2pOrderStatusWaitingForCollateral),
          findsOneWidget,
        );
        await scene.expectViewOnly();
        expect(find.byType(TradeOrderDetails), findsOneWidget);
        scene.expectNothingOfInvoices([invoice.text]);
        expect(await scene.trades(), isEmpty);
        await scene.close();
      },
    );
  });

  group('the read goes to the coordinator of the binding only, in en', () {
    const locale = Locale('en');
    testWidgets(
      'no request for a robot without a binding, of the other network, whose coordinator changed, or set aside after a RobotUnknown',
      (tester) async {
        final scene = await _Scene.open(tester, locale: locale);
        final usecase = scene.locator<RecoverTradeUsecase>();
        final database = scene.locator<P2pDatabase>();
        final owner = RobotCallOwner();
        final before = scene.transport.robotRequests.length;
        // Robot 2: no binding.
        final two = _Scene.robotOf(scene.key0, 2).slot;
        expect(
          await _wait(
            tester,
            () => usecase.read(two, 1717, owner: owner, stillShown: () => true),
          ),
          isA<FoundOrderRefused>(),
        );
        // Robot 1, bound on testnet: read for mainnet.
        final fingerprint = scene.slot0.keyFingerprint.hex;
        final lake = CoordinatorIdentity.of(
          _coordinator('lake'),
          RobosatsNetwork.testnet,
        );
        // The fixture is required: a missing lake on testnet fails the test, never skips this case (functional review of PR 356, R6).
        expect(lake, isNotNull);
        if (lake != null) {
          await _wait(
            tester,
            () => database.customStatement(
              'INSERT INTO robot_bindings (network, key_fingerprint, robot_index, '
              'coordinator_alias, coordinator_onion, coordinator_node_keys, '
              'coordinator_nostr_key, bound_at, provenance) VALUES '
              "('testnet', '$fingerprint', 1, 'lake', '${lake.onion}', "
              "'${lake.nodeKeys.join(',')}', '${lake.nostrKey}', 5, 'acknowledged')",
            ),
          );
          expect(
            await _wait(
              tester,
              () => usecase.read(
                _Scene.robotOf(scene.key0, 1).slot,
                1717,
                owner: owner,
                stillShown: () => true,
              ),
            ),
            isA<FoundOrderRefused>(),
          );
        }
        // Robot 3, bound to temple at an onion address the list no longer gives it: a coordinator changed.
        final temple =
            CoordinatorIdentity.of(_coordinator('temple'), _net) ??
            (throw StateError('temple without an onion address'));
        await _wait(
          tester,
          () => database.customStatement(
            'INSERT INTO robot_bindings (network, key_fingerprint, robot_index, '
            'coordinator_alias, coordinator_onion, coordinator_node_keys, '
            'coordinator_nostr_key, bound_at, provenance) VALUES '
            "('mainnet', '$fingerprint', 3, 'temple', 'http://${'a' * 56}.onion', "
            "'${temple.nodeKeys.join(',')}', '${temple.nostrKey}', 5, 'acknowledged')",
          ),
        );
        expect(
          await _wait(
            tester,
            () => usecase.read(
              _Scene.robotOf(scene.key0, 3).slot,
              1717,
              owner: owner,
              stillShown: () => true,
            ),
          ),
          isA<FoundOrderRefused>(),
        );
        expect(scene.transport.robotRequests.length, before);
        // Robot 0, its binding from the note set aside after a RobotUnknown: said again, nothing sent.
        await _wait(
          tester,
          () => database.customStatement(
            'UPDATE words_note_links SET robot_unknown_at = 9 WHERE robot_index = 0',
          ),
        );
        expect(
          await _wait(
            tester,
            () => usecase.read(
              scene.slot0,
              1717,
              owner: owner,
              stillShown: () => true,
            ),
          ),
          isA<FoundOrderNotRead>().having(
            (read) => read.failure,
            'failure',
            isA<RobotUnknown>(),
          ),
        );
        expect(scene.transport.robotRequests.length, before);
        expect(await scene.trades(), isEmpty);
        await scene.close();
      },
    );

    testWidgets(
      'an order the device holds, taken here: the panel\'s link opens its trade screen, never the sheet, and records nothing',
      (tester) async {
        final scene = await _Scene.open(tester, locale: locale);
        final fingerprint = scene.slot0.keyFingerprint.hex;
        final temple =
            CoordinatorIdentity.of(_coordinator('temple'), _net) ??
            (throw StateError('temple without an onion address'));
        // A take of this robot still open on the device: no « Last order #N » line above shows it, so the panel's link is there.
        final database = scene.locator<P2pDatabase>();
        await _wait(
          tester,
          () => database.customInsert(
            'INSERT INTO trades (network, key_fingerprint, robot_index, '
            'coordinator_alias, coordinator_onion, order_id, role, origin, '
            'taken_at, confirmed_at, closed_at) VALUES '
            "('mainnet', '$fingerprint', 0, 'temple', '${temple.onion}', 1717, "
            "'buyer', 'takenHere', 5, 6, NULL)",
            updates: {database.trades},
          ),
        );
        await scene.pumpFor(const Duration(seconds: 2));
        final held = await _wait(
          tester,
          () => scene.locator<RecoverTradeUsecase>().heldRecordOf(
            scene.slot0,
            1717,
          ),
        );
        expect(
          held,
          isA<Ok<TradeRecord?, Failure>>().having(
            (ok) => ok.value?.origin,
            'origin',
            TradeOrigin.takenHere,
          ),
        );
        final reads = scene.transport.orderReads.length;
        await tester.ensureVisible(scene.link);
        await tester.tap(scene.link);
        await scene.pumpFor(const Duration(seconds: 2));
        expect(find.byType(TradeScreen), findsOneWidget);
        expect(find.byType(FoundOrderScreen), findsNothing);
        expect(await scene.trades(), [
          (0, 1717, 'buyer', 'takenHere', false, null),
        ]);
        // The trade screen reads its own order; the sheet sent none.
        expect(scene.transport.orderReads.length, lessThanOrEqualTo(reads + 1));
        await scene.close();
      },
    );
  });

  group('what the first pull request leaves out, and its guards, in en', () {
    const locale = Locale('en');
    testWidgets(
      '« Active order #N » of a bound robot is a link to its sheet: a red text button with a chevron, one read, the alert, nothing recorded',
      (tester) async {
        final scene = await _Scene.open(
          tester,
          locale: locale,
          robotFields: {'active_order_id': 4242},
          // Its take-over refused by the database: the sheet stays read-only.
          takeOverRefused: true,
        );
        final l10n = scene.l10n;
        scene.answer(
          4242,
          _caseOrder(
            scene.robot0,
            scene.peer,
            id: 4242,
            status: 9,
            maker: true,
            buyOrder: false,
          ),
        );
        final link = find.byKey(RobotCoordinatorPanel.activeOrderLink);
        expect(link, findsOneWidget);
        expect(
          find.descendant(
            of: link,
            matching: find.text(l10n.p2pRobotActiveOrder('4242')),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(of: link, matching: find.byIcon(Icons.chevron_right)),
          findsOneWidget,
        );
        expect(scene.link, findsNothing);
        expect(scene.transport.orderReads, isEmpty);
        await tester.ensureVisible(link);
        await tester.tap(link);
        await scene.pumpFor(const Duration(seconds: 2));
        expect(find.byType(FoundOrderScreen), findsOneWidget);
        expect(find.text(l10n.p2pFoundOrderTitle('4242')), findsOneWidget);
        expect(find.text(l10n.p2pOrderStatusSendingFiat), findsOneWidget);
        await scene.expectViewOnly();
        scene.expectNoAction();
        scene.expectReads(1);
        expect(await scene.trades(), isEmpty);
        await scene.close();
      },
    );

    testWidgets(
      'to a screen reader the alert « View only » is one node, its title first, then its line (functional review of PR 358, C1)',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final scene = await _Scene.open(
          tester,
          locale: locale,
          robotFields: {'active_order_id': 4242},
          // Its take-over refused by the database: the sheet stays read-only.
          takeOverRefused: true,
        );
        final l10n = scene.l10n;
        scene.answer(
          4242,
          _caseOrder(
            scene.robot0,
            scene.peer,
            id: 4242,
            status: 9,
            maker: true,
            buyOrder: false,
          ),
        );
        final link = find.byKey(RobotCoordinatorPanel.activeOrderLink);
        await tester.ensureVisible(link);
        await tester.tap(link);
        await scene.pumpFor(const Duration(seconds: 2));
        expectTitleThenLine(
          tester,
          l10n.p2pFoundOrderViewOnly,
          l10n.p2pFoundOrderViewOnlyLine,
        );
        await scene.close();
        semantics.dispose();
      },
    );

    testWidgets(
      'the time left counts down each second from the clock, with no request; past its end, « The order has expired » alone; never in a live region (functional review of PR 358, C4 and R1)',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final scene = await _Scene.open(
          tester,
          locale: locale,
          robotFields: {'active_order_id': 4242},
          // Its take-over refused by the database: the sheet stays read-only.
          takeOverRefused: true,
        );
        final l10n = scene.l10n;
        final formats = P2pFormats(l10n);
        String line(int seconds) =>
            '${l10n.p2pOrderExpiresIn} ${formats.countdown(Duration(seconds: seconds))}';
        scene.answer(
          4242,
          _caseOrder(
            scene.robot0,
            scene.peer,
            id: 4242,
            status: 9,
            maker: true,
            buyOrder: false,
          ),
        );
        final link = find.byKey(RobotCoordinatorPanel.activeOrderLink);
        await tester.ensureVisible(link);
        await tester.tap(link);
        await scene.pumpFor(const Duration(seconds: 2));
        final timeLeft = find.byKey(FoundOrderScreen.timeLeft);
        expect(find.text(line(101)), findsOneWidget);
        // Neither the time left nor anything above it in the tree is a live region: a screen reader is not told each second.
        for (
          SemanticsNode? node = tester.getSemantics(timeLeft);
          node != null;
          node = node.parent
        ) {
          expect(node, isSemantics(isLiveRegion: false));
        }
        // The clock moves 5 s: the time left says 0h 01m 36s within a second, read from nothing.
        scene.advance(const Duration(seconds: 5));
        await tester.pump(const Duration(seconds: 1));
        expect(find.text(line(96)), findsOneWidget);
        expect(find.text(line(101)), findsNothing);
        // At its end: « The order has expired » alone, without « Expires in », never a negative time.
        scene.advance(const Duration(seconds: 96));
        await tester.pump(const Duration(seconds: 1));
        expect(tester.widget<Text>(timeLeft).data, l10n.p2pOrderExpired);
        scene.advance(const Duration(seconds: 30));
        await tester.pump(const Duration(seconds: 1));
        expect(tester.widget<Text>(timeLeft).data, l10n.p2pOrderExpired);
        scene.expectReads(1);
        await scene.close();
        semantics.dispose();
      },
    );

    testWidgets(
      'the detail of « View only », opened, stays open after a scroll that takes the alert far off the screen and back; never opened by itself (functional review of PR 358, R2)',
      (tester) async {
        final scene = await _Scene.open(
          tester,
          locale: locale,
          robotFields: {'active_order_id': 4242},
          // Its take-over refused by the database: the sheet stays read-only.
          takeOverRefused: true,
          size: const Size(320, 568),
          textScale: 3,
        );
        final l10n = scene.l10n;
        scene.answer(
          4242,
          _caseOrder(
            scene.robot0,
            scene.peer,
            id: 4242,
            status: 9,
            maker: true,
            buyOrder: false,
          ),
        );
        final link = find.byKey(RobotCoordinatorPanel.activeOrderLink);
        await tester.ensureVisible(link);
        await tester.tap(link);
        await scene.pumpFor(const Duration(seconds: 2));
        final toggle = find.byKey(FoundOrderScreen.viewOnlyToggle);
        final list = find.byKey(FoundOrderScreen.list);
        final scrollable = find
            .descendant(of: list, matching: find.byType(Scrollable))
            .first;
        final button = find.descendant(
          of: toggle,
          matching: find.byType(TextButton),
        );
        // Down to the toggle (at text ×3 the alert is under the fold), far down past it, then back up to it.
        Future<void> toToggle(double delta) async {
          await tester.scrollUntilVisible(
            button,
            delta,
            scrollable: scrollable,
          );
          await scene.pumpFor(const Duration(milliseconds: 300));
        }

        Future<void> farDown() async {
          for (var i = 0; i < 20; i++) {
            await tester.drag(list, const Offset(0, -400));
            await scene.pumpFor(const Duration(milliseconds: 200));
          }
          // The alert out of the list's built part on the screen.
          expect(toggle, findsNothing);
        }

        await toToggle(200);
        expect(find.byKey(FoundOrderScreen.viewOnlyDetail), findsNothing);
        await tester.tap(button);
        await scene.pumpFor(const Duration(milliseconds: 300));
        expect(find.byKey(FoundOrderScreen.viewOnlyDetail), findsOneWidget);
        await farDown();
        await toToggle(-200);
        expect(find.text(l10n.p2pFoundOrderViewOnly), findsOneWidget);
        expect(find.byKey(FoundOrderScreen.viewOnlyDetail), findsOneWidget);
        // Folded again by the user, it stays folded after the same scroll.
        await tester.tap(button);
        await scene.pumpFor(const Duration(milliseconds: 300));
        expect(find.byKey(FoundOrderScreen.viewOnlyDetail), findsNothing);
        await farDown();
        await toToggle(-200);
        expect(find.text(l10n.p2pFoundOrderViewOnly), findsOneWidget);
        expect(find.byKey(FoundOrderScreen.viewOnlyDetail), findsNothing);
        await scene.close();
      },
    );

    testWidgets(
      '« Active order #N » of a robot the note places at two coordinators stays text under each: no link, no read of an order',
      (tester) async {
        final scene = await _Scene.open(
          tester,
          locale: locale,
          robotFields: {'active_order_id': 4242},
          conflict: true,
        );
        final l10n = scene.l10n;
        await scene.pumpFor(const Duration(seconds: 4));
        expect(find.text(l10n.p2pRobotCoordinatorsTitle), findsOneWidget);
        final lines = find.text(l10n.p2pRobotActiveOrder('4242'));
        expect(lines, findsWidgets);
        expect(find.byKey(RobotCoordinatorPanel.activeOrderLink), findsNothing);
        expect(scene.link, findsNothing);
        expect(
          find.ancestor(
            of: lines.first,
            matching: find.byType(ButtonStyleButton),
          ),
          findsNothing,
        );
        await tester.tap(lines.first, warnIfMissed: false);
        await scene.pumpFor(const Duration(seconds: 2));
        expect(find.byType(FoundOrderScreen), findsNothing);
        expect(scene.transport.orderReads, isEmpty);
        await scene.close();
      },
    );

    testWidgets(
      'the sheet left during its read: the answer that comes after records nothing',
      (tester) async {
        final scene = await _Scene.open(tester, locale: locale);
        final l10n = scene.l10n;
        scene.answer(
          1717,
          _order(scene.robot0, scene.peer, id: 1717, status: 14),
        );
        final hold = Completer<void>();
        scene.transport.holdOrders = hold;
        await tester.ensureVisible(scene.link);
        await tester.tap(scene.link);
        await scene.pumpFor(const Duration(seconds: 1));
        expect(find.byType(FoundOrderScreen), findsOneWidget);
        expect(
          find.text(l10n.p2pTradeFirstRead('Temple of Sats')),
          findsOneWidget,
        );
        await scene.back();
        expect(find.byType(FoundOrderScreen), findsNothing);
        hold.complete();
        await scene.pumpFor(const Duration(seconds: 2));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)),
        );
        await scene.pumpFor(const Duration(seconds: 1));
        expect(scene.transport.orderReads, hasLength(1));
        expect(await scene.trades(), isEmpty);
        await scene.close();
      },
    );

    testWidgets(
      'the robot that made an order in progress: taken over as its maker since #359\'s third pull request (found terms of the side `maker`, one record, recovered and open); a second read writes nothing more; its take-over refused by the database, its read is shown and nothing is left written',
      (tester) async {
        final scene = await _Scene.open(
          tester,
          locale: locale,
          robotFields: {'active_order_id': 4242},
        );
        Future<FoundOrderRead> read() => _wait(
          tester,
          () => scene.locator<RecoverTradeUsecase>().read(
            scene.slot0,
            4242,
            owner: RobotCallOwner(),
            stillShown: () => true,
          ),
        );
        scene.answer(
          4242,
          _caseOrder(
            scene.robot0,
            scene.peer,
            id: 4242,
            status: 9,
            maker: true,
            buyOrder: true,
          ),
        );
        expect(
          await read(),
          isA<FoundOrderTakenOver>()
              .having((taken) => taken.record.role, 'role', TradeRole.buyer)
              .having(
                (taken) => taken.record.origin,
                'origin',
                TradeOrigin.recovered,
              ),
        );
        expect(await scene.trades(), [
          (0, 4242, 'buyer', 'recovered', false, null),
        ]);
        Future<List<Map<String, Object?>>> rows(String sql) async => [
          for (final row in await _wait(
            tester,
            () => scene.locator<P2pDatabase>().customSelect(sql).get(),
          ))
            row.data,
        ];
        expect(await rows('SELECT side, role, order_type FROM found_terms'), [
          {'side': 'maker', 'role': 'buyer', 'order_type': 0},
        ]);
        expect(await rows('SELECT history_unknown, take FROM trade_trails'), [
          {'history_unknown': 1, 'take': 0},
        ]);
        // A robot serves once: read again, nothing more is written.
        expect(
          await read(),
          isA<FoundOrderShown>()
              .having((shown) => shown.recorded, 'recorded', isNull)
              .having((shown) => shown.recordProblem, 'problem', isNull),
        );
        expect(await rows('SELECT * FROM found_terms'), hasLength(1));
        // The trail of the take-over only: no terms of a take or a make, no payment, no payout.
        expect(await scene.elsewhere(), 1);
        await scene.close();
        // Its take-over refused by the database: read-only, nothing more tried.
        final placed = await _Scene.open(
          tester,
          locale: locale,
          robotFields: {'active_order_id': 4242},
          takeOverRefused: true,
        );
        for (final buyOrder in [true, false]) {
          placed.answer(
            4242,
            _caseOrder(
              placed.robot0,
              placed.peer,
              id: 4242,
              status: 9,
              maker: true,
              buyOrder: buyOrder,
            ),
          );
          final shown = await _wait(
            tester,
            () => placed.locator<RecoverTradeUsecase>().read(
              placed.slot0,
              4242,
              owner: RobotCallOwner(),
              stillShown: () => true,
            ),
          );
          expect(
            shown,
            isA<FoundOrderShown>()
                .having(
                  (shown) => shown.view,
                  'view',
                  isA<FoundOrderInProgress>(),
                )
                .having((shown) => shown.recorded, 'recorded', isNull)
                .having(
                  (shown) => shown.recordProblem,
                  'problem',
                  isA<P2pStorageFailure>(),
                ),
            reason: buyOrder ? 'buy order' : 'sell order',
          );
        }
        // Rolled back whole: no record, no terms, no trail.
        expect(await placed.trades(), isEmpty);
        expect(await placed.elsewhere(), 0);
        await placed.close();
      },
    );

    testWidgets(
      'records that cannot be read: the read sends nothing and says so, with « Retry »',
      (tester) async {
        final scene = await _Scene.open(tester, locale: locale);
        final usecase = RecoverTradeUsecase(
          scene.locator(),
          scene.locator(),
          _UnreadableRecords(),
          scene.locator(),
          scene.locator(),
          scene.locator(),
          Federation.robosats,
        );
        final before = scene.transport.robotRequests.length;
        expect(
          await _wait(
            tester,
            () => usecase.read(
              scene.slot0,
              1717,
              owner: RobotCallOwner(),
              stillShown: () => true,
            ),
          ),
          isA<FoundOrderRefused>().having(
            (read) => read.failure,
            'failure',
            isA<P2pStorageFailure>(),
          ),
        );
        expect(scene.transport.robotRequests.length, before);
        expect(
          const FoundOrderReadDone(
            FoundOrderRefused(P2pStorageFailure()),
          ).mayRetry,
          isTrue,
        );
        await scene.close();
      },
    );

    testWidgets(
      'a found order whose coordinator the list no longer has: its history line says it and opens nothing',
      (tester) async {
        final scene = await _Scene.open(tester, locale: locale);
        final l10n = scene.l10n;
        final database = scene.locator<P2pDatabase>();
        final fingerprint = scene.slot0.keyFingerprint.hex;
        await _wait(
          tester,
          () => database.customStatement(
            'INSERT INTO robot_bindings (network, key_fingerprint, robot_index, '
            'coordinator_alias, coordinator_onion, coordinator_node_keys, '
            'coordinator_nostr_key, bound_at, provenance) VALUES '
            "('mainnet', '$fingerprint', 2, 'gone', 'http://${'b' * 56}.onion', "
            "'k', 'n', 5, 'acknowledged')",
          ),
        );
        await _wait(
          tester,
          () => database.customInsert(
            'INSERT INTO trades (network, key_fingerprint, robot_index, '
            'coordinator_alias, coordinator_onion, order_id, role, origin, '
            'taken_at, confirmed_at, closed_at, found_end) VALUES '
            "('mainnet', '$fingerprint', 2, 'gone', 'http://${'b' * 56}.onion', "
            "1999, 'buyer', 'recovered', 5, 5, 5, 'succeeded')",
            updates: {database.trades},
          ),
        );
        await scene.pumpFor(const Duration(seconds: 2));
        await tester.ensureVisible(find.text(l10n.p2pHistoryShow));
        await tester.tap(find.text(l10n.p2pHistoryShow));
        await scene.pumpFor(const Duration(seconds: 1));
        final title = find.text(l10n.p2pHistoryTitle('1999', 'gone'));
        expect(title, findsOneWidget);
        final row = find.ancestor(of: title, matching: find.byType(InkWell));
        expect(tester.widget<InkWell>(row.first).onTap, isNull);
        await tester.tap(title, warnIfMissed: false);
        await scene.pumpFor(const Duration(seconds: 2));
        expect(find.byType(FoundOrderScreen), findsNothing);
        expect(find.byType(TradeScreen), findsNothing);
        await scene.close();
      },
    );
  });

  for (final locale in const [Locale('en'), Locale('fr')]) {
    testWidgets(
      '« Active order » at each status 0 to 18, maker and taker, of a buy and a sell order, with a bond invoice, an escrow invoice and an address slipped in, in ${locale.languageCode}: the reference\'s label, the time left, the alert for an order in progress; never an invoice, a QR code or a button; nothing recorded but at an end; one read each, at temple',
      (tester) async {
        final scene = await _Scene.open(
          tester,
          locale: locale,
          robotFields: {'active_order_id': 4242},
          // Its take-over refused by the database: since #359's third pull request a maker's order in progress is taken over too; the sheet stays when the take-over cannot be recorded.
          takeOverRefused: true,
        );
        final l10n = scene.l10n;
        final database = scene.locator<P2pDatabase>();
        Future<Map<String, int>> counts() async => {
          for (final table in await _wait(
            tester,
            () => database
                .customSelect(
                  "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
                )
                .get(),
          ))
            table.read<String>('name'): (await _wait(
              tester,
              () => database
                  .customSelect(
                    'SELECT COUNT(*) AS n FROM ${table.read<String>('name')}',
                  )
                  .getSingle(),
            )).read<int>('n'),
        };
        final before = await counts();
        final link = find.byKey(RobotCoordinatorPanel.activeOrderLink);
        String? labelOf(int status) => switch (status) {
          0 => l10n.p2pOrderStatusWaitingForMakerBond,
          1 => l10n.p2pOrderStatusPublic,
          2 => l10n.p2pOrderStatusPaused,
          3 => l10n.p2pOrderStatusWaitingForTakerBond,
          6 => l10n.p2pOrderStatusWaitingForCollateralAndInvoice,
          7 => l10n.p2pOrderStatusWaitingForCollateral,
          8 => l10n.p2pOrderStatusWaitingForInvoice,
          9 => l10n.p2pOrderStatusSendingFiat,
          10 => l10n.p2pOrderStatusFiatSent,
          11 => l10n.p2pOrderStatusInDispute,
          13 => l10n.p2pOrderStatusSendingSats,
          15 => l10n.p2pOrderStatusRoutingFailed,
          16 => l10n.p2pOrderStatusWaitingDisputeResolution,
          _ => null,
        };
        var reads = 0;
        Future<void> open(Map<String, Object?> answer) async {
          scene.answer(4242, answer);
          await tester.ensureVisible(link);
          await tester.tap(link);
          await scene.pumpFor(const Duration(seconds: 2));
          expect(find.byType(FoundOrderScreen), findsOneWidget);
          scene.expectReads(++reads);
        }

        // An honest coordinator at 6 and 7 gives a seller its `trade_satoshis`, the escrow's amount: the order's details say the sats it sends, as the reference's order details do; still nothing of the invoice, no QR code, no button, nothing recorded (security review of PR 358, R1).
        for (final status in [6, 7]) {
          // The robot's maker only: a taker's order in progress is taken over (#354, PR A, `take_over_route_test.dart`).
          for (final (maker, buyOrder) in [(true, false)]) {
            final reason =
                'honest seller at $status, ${maker ? 'maker' : 'taker'}';
            await open(
              _caseOrder(
                scene.robot0,
                scene.peer,
                id: 4242,
                status: status,
                maker: maker,
                buyOrder: buyOrder,
                invoices: true,
                tradeSatoshis: 110187,
              ),
            );
            expect(
              find.text(labelOf(status) ?? ''),
              findsOneWidget,
              reason: reason,
            );
            expect(find.byKey(FoundOrderScreen.viewOnlyAlert), findsOneWidget);
            final details = find.byType(TradeOrderDetails);
            await tester.ensureVisible(details);
            await scene.pumpFor(const Duration(milliseconds: 300));
            expect(
              find.descendant(
                of: details,
                matching: find.textContaining(P2pFormats(l10n).sats(110187)),
              ),
              findsOneWidget,
              reason: reason,
            );
            scene.expectNothingOfInvoices(
              _caseInvoices(),
              shownSats: {P2pFormats(l10n).sats(110187)},
            );
            expect(await counts(), before, reason: reason);
            await scene.back();
          }
        }

        // The orders in progress first, then the ends: nothing may be recorded before an end.
        const ends = {5, 14, 17, 18};
        for (final status in [
          for (var s = 0; s <= 18; s++)
            if (!ends.contains(s)) s,
          ...ends,
        ]) {
          for (final maker in [true, false]) {
            for (final buyOrder in [true, false]) {
              final reason =
                  'status $status, ${maker ? 'maker' : 'taker'}, ${buyOrder ? 'buy' : 'sell'} order';
              final valid = status <= 2
                  ? maker
                  : status == 3
                  ? !maker
                  : true;
              // A taker's order in progress (3, 6 to 11, 13, 15, 16) is taken over since #354's PR A: never opened read-only here (`take_over_route_test.dart`).
              final takenOver =
                  !maker &&
                  valid &&
                  !ends.contains(status) &&
                  status != 4 &&
                  status != 12;
              if (!takenOver) {
                await open(
                  _caseOrder(
                    scene.robot0,
                    scene.peer,
                    id: 4242,
                    status: status,
                    maker: maker,
                    buyOrder: buyOrder,
                    invoices: true,
                  ),
                );
                final label = labelOf(status);
                if (!valid) {
                  expect(
                    find.text(l10n.p2pRobotBadAnswer('Temple of Sats')),
                    findsOneWidget,
                    reason: reason,
                  );
                  scene.expectNoViewOnly();
                } else if (label != null) {
                  expect(find.text(label), findsOneWidget, reason: reason);
                  expect(
                    find.byKey(FoundOrderScreen.viewOnlyAlert),
                    findsOneWidget,
                    reason: reason,
                  );
                  expect(
                    find.text(l10n.p2pFoundOrderViewOnlyDetail),
                    findsNothing,
                    reason: reason,
                  );
                  // The time left under the state, while a step runs (not at 13, 15, 16), « Expires in » and the time one space apart.
                  final timed = !{13, 15, 16}.contains(status);
                  expect(
                    find.byKey(FoundOrderScreen.timeLeft),
                    timed ? findsOneWidget : findsNothing,
                    reason: reason,
                  );
                  expect(
                    find.text(
                      '${l10n.p2pOrderExpiresIn} ${P2pFormats(l10n).countdown(const Duration(seconds: 101))}',
                    ),
                    timed ? findsOneWidget : findsNothing,
                    reason: reason,
                  );
                  // State, time left, alert, then the details: top to bottom, as a screen reader reads them.
                  final head = tester.getTopLeft(find.text(label)).dy;
                  final alert = tester
                      .getTopLeft(find.byKey(FoundOrderScreen.viewOnlyAlert))
                      .dy;
                  expect(head, lessThan(alert), reason: reason);
                  final details = find.byType(TradeOrderDetails);
                  if (details.evaluate().isNotEmpty) {
                    expect(
                      alert,
                      lessThan(tester.getTopLeft(details).dy),
                      reason: reason,
                    );
                  }
                } else if (status == 4 || status == 12) {
                  expect(
                    find.text(l10n.p2pOrderCancelled),
                    findsOneWidget,
                    reason: reason,
                  );
                  scene.expectNoViewOnly();
                } else {
                  // An end: no alert.
                  scene.expectNoViewOnly();
                }
                scene.expectNothingOfInvoices(_caseInvoices(), retry: !valid);
                // The summary the answer slips in at every status, shown at 13, 14 and 15 only.
                if (![13, 14, 15].contains(status)) {
                  expect(
                    find.byType(TradeSummaryCard),
                    findsNothing,
                    reason: reason,
                  );
                }
                if (!ends.contains(status)) {
                  expect(await counts(), before, reason: reason);
                }
                await scene.back();
              }
              // The same with a bond invoice even where the package refuses one: the sheet says it could not read the answer, and shows nothing of it.
              if (status != 3 && !(maker && status == 0)) {
                await open(
                  _caseOrder(
                    scene.robot0,
                    scene.peer,
                    id: 4242,
                    status: status,
                    maker: maker,
                    buyOrder: buyOrder,
                    invoices: true,
                    forced: true,
                  ),
                );
                expect(
                  find.text(l10n.p2pRobotBadAnswer('Temple of Sats')),
                  findsOneWidget,
                  reason: '$reason, forced',
                );
                scene.expectNothingOfInvoices(_caseInvoices(), retry: true);
                if (!ends.contains(status)) {
                  expect(await counts(), before, reason: '$reason, forced');
                }
                await scene.back();
              }
            }
          }
        }
        // At the ends, the first one read recorded the order, once: the first end of the loop, 5 for a maker of a buy order, who buys.
        expect(await scene.trades(), [
          (0, 4242, 'buyer', 'recovered', true, 'expired'),
        ]);
        await scene.close();
      },
      timeout: const Timeout(Duration(minutes: 8)),
    );
  }

  group('a small phone with a large text, in fr', () {
    testWidgets(
      '320 × 568 at text ×3: the panel\'s link and the sheet of a finished order overflow nowhere',
      (tester) async {
        final scene = await _Scene.open(
          tester,
          locale: const Locale('fr'),
          size: const Size(320, 568),
          textScale: 3,
        );
        scene.answer(
          1717,
          _order(scene.robot0, scene.peer, id: 1717, status: 14),
        );
        void noException() {
          final error = tester.takeException();
          expect(
            error,
            isNull,
            reason: error is FlutterError ? error.toStringDeep() : '$error',
          );
        }

        expect(openErrors, isEmpty, reason: openErrors.join('\n'));
        noException();
        // What the framework reports from here on, with the widget that caused it.
        final shown = <String>[];
        final previous = FlutterError.onError;
        FlutterError.onError = (details) => shown.add(details.toString());
        await scene.openFromPanel();
        final list = find.byKey(FoundOrderScreen.list);
        for (var i = 0; i < 12; i++) {
          await tester.drag(list, const Offset(0, -300));
          await scene.pumpFor(const Duration(milliseconds: 300));
        }
        FlutterError.onError = previous;
        expect(shown, isEmpty, reason: shown.join('\n'));
        noException();
        await scene.close();
      },
    );

    testWidgets(
      '320 × 568 at text ×3: a failed read says why first, above the fold and to a screen reader, « Retry » right under it, the host after (functional review of PR 356, R7)',
      (tester) async {
        final scene = await _Scene.open(
          tester,
          locale: const Locale('fr'),
          size: const Size(320, 568),
          textScale: 3,
        );
        final l10n = scene.l10n;
        scene.answer(1717, {'detail': 'boom'}, status: 500);
        await scene.openFromPanel();
        final error = find.text(l10n.p2pRobotBadAnswer('Temple of Sats'));
        final retry = find.text(l10n.p2pCommonRetry);
        expect(error, findsOneWidget);
        expect(retry, findsOneWidget);
        // The failure is the first thing of the sheet, under its title, above the fold; « Retry » follows it at once and is built, so a screen reader reaches both (at text ×3 the message alone may be taller than the screen with the test's font).
        final list = tester.getRect(find.byKey(FoundOrderScreen.list));
        expect(tester.getRect(error).top, lessThan(568));
        expect(tester.getRect(error).top, lessThan(list.top + 40));
        expect(
          tester.getRect(retry).top,
          greaterThan(tester.getRect(error).bottom),
        );
        // « Retry » is built under it (a scroll away at this size with the test's font, whose message alone fills what the top bar leaves).
        expect(retry, findsOneWidget);
        // Built, in a live region a screen reader announces.
        expect(
          find.ancestor(
            of: error,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is Semantics && widget.properties.liveRegion == true,
            ),
          ),
          findsWidgets,
        );
        await scene.close();
      },
    );

    testWidgets(
      '320 × 568 at text ×3: « Retry » of a failed read drawn whole inside its button, taller than Bull\'s 52 points; it reads again (review of PR 376, R1)',
      (tester) async {
        final scene = await _Scene.open(
          tester,
          locale: const Locale('fr'),
          size: const Size(320, 568),
          textScale: 3,
        );
        final l10n = scene.l10n;
        scene.answer(1717, {'detail': 'boom'}, status: 500);
        await scene.openFromPanel();
        final retry = find.ancestor(
          of: find.text(l10n.p2pCommonRetry),
          matching: find.byType(BigButton),
        );
        expect(retry, findsOneWidget);
        await tester.ensureVisible(retry);
        await tester.pump();
        expect(expectBigButtonsWhole(tester, retry, scale: 3), 1);
        final before = scene.transport.orderReads.length;
        await tester.tap(retry);
        await scene.pumpFor(const Duration(seconds: 2));
        scene.expectReads(before + 1);
        await scene.close();
      },
    );
  });

  // The whole sheet as a screen reader reads it (functional review of PR 358, C5): the title, the state, the time left, the alert, its button, then the order's details; the same at the step's end.
  for (final locale in const [Locale('en'), Locale('fr')]) {
    for (final (size, scale, label) in const [
      (Size(360, 640), 1.0, '360 × 640'),
      (Size(320, 568), 2.0, '320 × 568, text ×2'),
    ]) {
      testWidgets(
        'in ${locale.languageCode}, $label: a screen reader reads the title, the state, the time left, the alert, « Show details », then the details; at the end, « The order has expired » in the same place',
        (tester) async {
          final semantics = tester.ensureSemantics();
          final scene = await _Scene.open(
            tester,
            locale: locale,
            robotFields: {'active_order_id': 4242},
            // Its take-over refused by the database: the sheet stays read-only.
            takeOverRefused: true,
            size: size,
            textScale: scale,
          );
          final l10n = scene.l10n;
          scene.answer(
            4242,
            _caseOrder(
              scene.robot0,
              scene.peer,
              id: 4242,
              status: 9,
              maker: true,
              buyOrder: false,
            ),
          );
          final link = find.byKey(RobotCoordinatorPanel.activeOrderLink);
          await tester.ensureVisible(link);
          await tester.tap(link);
          await scene.pumpFor(const Duration(seconds: 2));
          final list = find.byKey(FoundOrderScreen.list);

          Future<void> expectOrder(String time) async {
            final items = <(String, bool Function(String))>[
              (
                'title',
                (text) => text.contains(l10n.p2pFoundOrderTitle('4242')),
              ),
              ('state', (text) => text == l10n.p2pOrderStatusSendingFiat),
              ('time left', (text) => text == time),
              ('alert', (text) => text.startsWith(l10n.p2pFoundOrderViewOnly)),
              ('Show details', (text) => text == l10n.p2pDetailShow),
              ('details', (text) => text.contains('Temple of Sats')),
            ];
            final seen = <String>{};
            // Each view of the list, from the top down to the details (under the fold on a small phone): whatever of the six is in the tree is read in that order.
            for (var i = 0; i < 10 && !seen.contains('details'); i++) {
              final read = readingOrder(tester);
              final positions = [
                for (final (what, test) in items)
                  if (read.indexWhere(test) case final index when index != -1)
                    (what, index),
              ];
              final indexes = [for (final (_, index) in positions) index];
              expect(
                indexes,
                orderedEquals([...indexes]..sort()),
                reason: '$positions in ${read.join(' ‖ ')}',
              );
              expect(indexes.toSet(), hasLength(indexes.length));
              seen.addAll([for (final (what, _) in positions) what]);
              if (i == 0) {
                // At the top, the head and the alert's title are all there.
                expect(
                  seen,
                  containsAll(['title', 'state', 'time left', 'alert']),
                  reason: read.join(' ‖ '),
                );
              }
              await tester.drag(list, const Offset(0, -150));
              await scene.pumpFor(const Duration(milliseconds: 300));
            }
            expect(seen, hasLength(items.length));
            await tester.drag(list, const Offset(0, 3000));
            await scene.pumpFor(const Duration(milliseconds: 300));
          }

          await expectOrder(
            '${l10n.p2pOrderExpiresIn} ${P2pFormats(l10n).countdown(const Duration(seconds: 101))}',
          );
          scene.advance(const Duration(seconds: 101));
          await tester.pump(const Duration(seconds: 1));
          await expectOrder(l10n.p2pOrderExpired);
          await scene.close();
          semantics.dispose();
        },
      );
    }
  }
}

/// Records that cannot be read: every stream gives a [P2pStorageFailure] (functional review of PR 356, R5).
final class _UnreadableRecords implements TradeRecordRepository {
  @override
  Stream<Result<List<TradeRecord>, P2pFailure>> watchTrades(
    RobosatsNetwork network,
  ) => Stream.value(const Err(P2pStorageFailure()));

  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw StateError('not used: ${invocation.memberName}');
}

/// The title [title] and the line [line] of a two-line alert are one node for a screen reader, the title read first (functional review of PR 358, C1).
void expectTitleThenLine(WidgetTester tester, String title, String line) {
  final node = tester.getSemantics(find.text(title));
  expect(node.label, '$title\n$line');
  expect(tester.getSemantics(find.text(line)), same(node));
}

/// The labels of the screen, in the order a screen reader reads them (functional review of PR 358, C5).
List<String> readingOrder(WidgetTester tester) {
  var root = tester.getSemantics(find.byType(FoundOrderScreen));
  for (var up = root.parent; up != null; up = up.parent) {
    root = up;
  }
  final labels = <String>[];
  void visit(SemanticsNode node) {
    if (node.label.isNotEmpty) labels.add(node.label);
    for (final child in node.debugListChildrenInOrder(
      DebugSemanticsDumpOrder.traversalOrder,
    )) {
      visit(child);
    }
  }

  visit(root);
  return labels;
}

/// Refuses the write of a take-over (`TradeRecordRepository.recordTakeOver`, its record of origin `recovered` left open), as a database that cannot write: the take-over is rolled back and the order's sheet stays read-only, as for any take-over that cannot be recorded; every other statement runs.
final class _TakeOverRefused extends drift.QueryInterceptor {
  void _check(String statement) {
    if (statement.startsWith('INSERT INTO trades') &&
        statement.contains("'recovered', ?, ?, NULL")) {
      throw Exception('the take-over refused for the test');
    }
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    drift.QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    _check(statement);
    return super.runSelect(executor, statement, args);
  }

  @override
  Future<int> runInsert(
    drift.QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    _check(statement);
    return super.runInsert(executor, statement, args);
  }
}
