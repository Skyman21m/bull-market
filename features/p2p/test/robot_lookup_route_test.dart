import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/repositories/garage_key_repository.dart';
import 'package:p2p/src/domain/repositories/trade_record_repository.dart';
import 'package:p2p/src/presentation/garage_cubit.dart';
import 'package:p2p/src/presentation/garage_state.dart';
import 'package:p2p/src/ui/garage/garage_profile.dart';
import 'package:p2p/src/ui/garage/robot_coordinator_panel.dart';
import 'package:p2p/testing.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/fakes.dart' show FakeTransport;
import 'support/garage_words.dart';
import 'support/harness.dart';
import 'support/note_relays.dart';
import 'support/robot_coordinators.dart';

/// A robot nothing on the device places, looked up at every coordinator of its network once it has been shown two seconds (#360, step 8 of the design note; decided on 2026-12-01 with no button, and on 2026-12-03: as the reference client does), on the app's real composition: `P2pFeature().route` over `setUpP2pForTesting`, relays and coordinators played in memory (never real ones), the keys of the public test phrase « abandon ×11 about » derived by the real package, in English and in French.
///
/// After a reinstall whose note of the words names no robot: robot 0 of key 0 shown, nothing sent before two seconds, then one request with the short header at each of the six coordinators; none knows it (the panel of today, and « Select Host » that puts it on one coordinator only), one (bound there, its order a link, read at that coordinator only afterwards), two (nothing bound, shown again with no request in the run); the robot requests counted per coordinator and per header, the bindings checked in each.
const _net = RobosatsNetwork.mainnet;

/// The `no_screenshot` plugin behind the Garage's `PrivacyScreen`.
const _privacyChannel = MethodChannel('com.flutterplaza.no_screenshot_methods');

/// The coordinators played in memory: a robot's request goes to [robots] and is kept; the anonymous requests (the book, the information) go to an empty book.
final class _Coordinators implements CoordinatorTransport {
  FakeRobotCoordinators? robots;
  final FakeTransport rest = FakeTransport(network: _net);

  /// Every robot request, in order: the coordinator's onion host, the robot, and whether it carried the short header (no key).
  final List<(String, RobotSessionKey, bool)> robotRequests = [];

  /// When set, every robot request waits for it before it is answered.
  Completer<void>? hold;

  @override
  Future<Result<CoordinatorResponse, CoordinatorTransportFailure>> send(
    CoordinatorRequest request,
  ) async {
    final robot = request.robot;
    if (robot == null) {
      // The other network's coordinators (#360, its second pull request: a network changed in the page) answer an empty book.
      try {
        return await rest.send(request);
      } on StateError {
        return Ok(
          CoordinatorResponse(
            statusCode: 404,
            headers: const {'content-type': 'application/json'},
            body: utf8.encode(jsonEncode({'not_found': 'No orders found'})),
          ),
        );
      }
    }
    robotRequests.add((
      request.url.host,
      robot,
      (request.headers['Authorization'] ?? '').split(' | ').length == 1,
    ));
    if (hold case final hold?) await hold.future;
    final known = robots;
    if (known == null) return Ok(_unknown());
    try {
      return await known.send(request);
    } on StateError {
      return Ok(_unknown());
    }
  }

  static CoordinatorResponse _unknown() => CoordinatorResponse(
    statusCode: 400,
    headers: const {'content-type': 'application/json'},
    body: utf8.encode(jsonEncode({'error_code': 7001, 'bad_request': 'no'})),
  );
}

Coordinator _coordinator(String alias) =>
    Federation.robosats.byAlias(alias) ?? (throw StateError(alias));

/// One app over a note of the words that names no robot (internal Garage Key 0 of the test phrase), the coordinators knowing the robots of [known] (index, alias, fields of that coordinator's answer, and the robot whose pair it holds); the Garage tapped, not yet waited for.
final class _Scene {
  final WidgetTester tester;
  final GetIt locator;
  final _Coordinators transport;
  final FakeRobotCoordinators robots;
  final NetworkGarageKey key0;
  final P2pLocalizations l10n;

  _Scene._(
    this.tester,
    this.locator,
    this.transport,
    this.robots,
    this.key0,
    this.l10n,
  );

  static Future<_Scene> open(
    WidgetTester tester, {
    required Locale locale,
    List<(int, String, Map<String, Object?>, int)> known = const [],
    void Function(FakeRobotCoordinators robots)? before,
    bool pairOfRobot0 = false,
    bool garage = true,
    bool showTab = true,
    bool testnet = false,
  }) async {
    tester.view
      ..physicalSize = const Size(390 * 3, 2600 * 3)
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_privacyChannel, (call) async => true);
    addTearDown(
      () => messenger.setMockMethodCallHandler(_privacyChannel, null),
    );
    FakeSecureStoragePlatform().install();
    final now = DateTime.utc(2026, 12, 2, 12);
    final words = TestWordsPort(noteKey: true);
    final relays = FakeNoteRelays();
    final noteRelays = nostrRelaysOfNetwork(Federation.robosats, _net);
    await tester.runAsync(() async {
      await words.precompute(
        [(_net, 0), if (testnet) (RobosatsNetwork.testnet, 0)],
        noteKeys: [_net, if (testnet) RobosatsNetwork.testnet],
      );
      final material = switch (await words.wordsNoteKey(_net)) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };
      final note = WordsNote.compose(
        WordsNoteKeys.fromNoteKey(material.bytes),
        WordsNoteContent(index: 0, coordinators: const [], links: const []),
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
      clock: () => now,
      garageKeys: vault,
      derivedGarageKeys: words,
      robotKeys: PairsByRobot(pairs),
      noteRelays: relays,
      noteCompute: InlineNoteCompute(),
    );
    expect(
      await _wait(tester, () => locator<GarageKeyRepository>().keyring(_net)),
      isA<Ok<Object?, Failure>>(),
    );
    if (testnet) {
      expect(
        await _wait(
          tester,
          () => locator<GarageKeyRepository>().keyring(RobosatsNetwork.testnet),
        ),
        isA<Ok<Object?, Failure>>(),
      );
    }
    final key0 = switch (await _wait(
      tester,
      () => locator<GarageKeyRepository>().derived(_net, 0),
    )) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    };
    final robots = FakeRobotCoordinators([
      for (var i = 0; i < 4; i++) _robotOf(key0, i).identity,
    ]);
    await tester.runAsync(() async {
      // The pair a first contact of robot 0 sends, for « Select Host ».
      if (pairOfRobot0) {
        final robot = _robotOf(key0, 0).identity;
        pairs[robot.hashId] ??= pairOf(robot);
      }
      for (final (index, alias, fields, pairFrom) in known) {
        final robot = _robotOf(key0, index);
        final owner = _robotOf(key0, pairFrom);
        final pair = pairs[owner.identity.hashId] ??= pairOf(owner.identity);
        robots.keepFor(robot.identity, alias, _net, pair);
        robots
            .kept[(
              FakeRobotCoordinators.hostOf(alias, _net),
              robot.identity.sessionKey,
            )]
            ?.addAll(fields);
      }
    });
    before?.call(robots);
    transport.robots = robots;
    final router = GoRouter(
      initialLocation: P2pFeature.path,
      routes: [const P2pFeature().route(locator, network: (_) => _net)],
    );
    // The composition set up, the tab never shown: nothing of it runs.
    if (!showTab) {
      await tester.pumpWidget(const SizedBox.shrink());
    } else {
      await tester.pumpWidget(routerHarness(router, locale: locale));
    }
    final scene = _Scene._(
      tester,
      locator,
      transport,
      robots,
      key0,
      lookupP2pLocalizations(locale),
    );
    if (!showTab || !garage) return scene;
    await scene.pumpFor(const Duration(seconds: 1));
    await tester.tap(find.text(scene.l10n.p2pNavGarage));
    return scene;
  }

  static NetworkRobot _robotOf(NetworkGarageKey key, int index) =>
      switch (key.firstUsableRobot(index)) {
        Ok(:final value) when value.accountIndex == index => value,
        _ => throw StateError('no robot $index'),
      };

  /// Pumps until the robot panel of the Garage shows its title, in the singular or the plural, ten seconds at most: the robot shown, its lookup, the tab's (#360, its second pull request), running or done.
  Future<void> lookupShown() async {
    for (var i = 0; i < 100; i++) {
      if (inPanel(l10n.p2pRobotCoordinatorsTitle).evaluate().isNotEmpty ||
          inPanel(l10n.p2pRobotCoordinatorTitle).evaluate().isNotEmpty) {
        return;
      }
      await tester.pump(const Duration(milliseconds: 100));
    }
    fail('the robot panel was never shown');
  }

  /// The robot of the next or the previous index, by its arrow.
  Future<void> arrow({required bool next}) async {
    final button = find.byTooltip(
      next ? l10n.p2pGarageNextAccount : l10n.p2pGaragePreviousAccount,
    );
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pump(const Duration(milliseconds: 100));
  }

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

  /// The robot requests each coordinator received, by short alias, each `short` (the short header, no key) or `long` (a first contact, with a key pair), for [robot] when given.
  Map<String, List<String>> received({int? robot}) {
    final byHost = {
      for (final listed in Federation.robosats.on(_net))
        FakeRobotCoordinators.hostOf(listed.shortAlias, _net):
            listed.shortAlias,
    };
    final only = robot == null
        ? null
        : _robotOf(key0, robot).identity.sessionKey;
    final sent = <String, List<String>>{};
    for (final (host, key, short) in transport.robotRequests) {
      if (only != null && key != only) continue;
      sent
          .putIfAbsent(byHost[host] ?? host, () => [])
          .add(short ? 'short' : 'long');
    }
    return sent;
  }

  /// The bindings of the book, as (robot, coordinator, provenance).
  Future<List<(int, String, String)>> bindings() async => [
    for (final row in await _wait(
      tester,
      () => locator<P2pDatabase>()
          .customSelect(
            'SELECT robot_index, coordinator_alias, provenance FROM robot_bindings '
            'ORDER BY robot_index',
          )
          .get(),
    ))
      (
        row.read<int>('robot_index'),
        row.read<String>('coordinator_alias'),
        row.read<String>('provenance'),
      ),
  ];

  /// The robot indexes of key 0 a new trade never takes.
  Future<Set<int>> inUse() async => switch (await _wait(
    tester,
    () => locator<TradeRecordRepository>().newTradeStandingOf(
      _net,
      switch (key0.fingerprint) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      },
    ),
  )) {
    Ok(:final value) => value.indexesInUse,
    Err(:final failure) => throw StateError('$failure'),
  };

  /// The panel's title in the singular (one coordinator), or the reference's plural.
  void expectTitle({required bool plural}) {
    expect(
      find.text(l10n.p2pRobotCoordinatorsTitle),
      plural ? findsOneWidget : findsNothing,
    );
    expect(
      find.text(l10n.p2pRobotCoordinatorTitle),
      plural ? findsNothing : findsOneWidget,
    );
  }

  /// [text] inside the robot's panel.
  Finder inPanel(String text) => find.descendant(
    of: find.byType(RobotCoordinatorPanel),
    matching: find.text(text),
  );

  /// Whether [text] is drawn below [above] in the panel.
  void expectBelow(String text, String above) => expect(
    tester.getTopLeft(inPanel(text)).dy,
    greaterThan(tester.getTopLeft(inPanel(above)).dy),
    reason: '$text below $above',
  );

  /// One request with the short header at each of the six coordinators, for robot [robot] when given.
  Map<String, List<String>> everyone([int times = 1]) => {
    for (final listed in Federation.robosats.on(_net))
      listed.shortAlias: List<String>.filled(times, 'short'),
  };

  Future<void> close() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 61));
  }
}

void main() {
  String nameOf(String alias) => _coordinator(alias).longAlias;
  for (final locale in const [Locale('en'), Locale('fr')]) {
    final lang = locale.languageCode;

    group('a robot nothing places, looked up at every coordinator, in $lang', () {
      testWidgets(
        'no coordinator knows it: nothing sent before two seconds, then one short request each; the panel of today; « Select Host » puts it on the coordinator chosen only',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            pairOfRobot0: true,
          );
          final l10n = scene.l10n;
          await scene.lookupShown();
          expect(scene.inPanel(l10n.p2pRobotSelectHost), findsNothing);
          await scene.pumpFor(const Duration(seconds: 4));
          expect(scene.shown(), 0);
          expect(scene.received(robot: 0), scene.everyone());
          scene.expectTitle(plural: false);
          expect(scene.inPanel(l10n.p2pRobotNoCoordinator), findsOneWidget);
          final selectHost = scene.inPanel(l10n.p2pRobotSelectHost);
          expect(selectHost, findsOneWidget);
          expect(await scene.bindings(), isEmpty);
          expect(scene.robots.firstContacts, isEmpty);
          // « Select Host », temple, « Continue »: the first contact, at temple only.
          await tester.ensureVisible(selectHost);
          await tester.tap(selectHost);
          await scene.pumpFor(const Duration(seconds: 1));
          await tester.tap(find.text(nameOf('temple')).last);
          await scene.pumpFor(const Duration(seconds: 1));
          await tester.tap(find.text(l10n.p2pCommonContinue));
          await scene.pumpFor(const Duration(seconds: 3));
          expect(scene.received(robot: 0), {
            ...scene.everyone(),
            'temple': ['short', 'long'],
          });
          expect((await scene.bindings()).single.$2, 'temple');
          await scene.close();
        },
      );

      testWidgets(
        'one coordinator knows it: bound there, provenance acknowledged, its active order a link; shown again, read at that coordinator only, and the fresh robot of the key now known is asked of nobody',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            known: [
              (0, 'temple', {'active_order_id': 4242}, 0),
            ],
          );
          final l10n = scene.l10n;
          await scene.lookupShown();
          await scene.pumpFor(const Duration(seconds: 4));
          scene.expectTitle(plural: false);
          expect(scene.inPanel(nameOf('temple')), findsOneWidget);
          expect(scene.inPanel(nameOf('lake')), findsNothing);
          expect(
            find.byKey(RobotCoordinatorPanel.activeOrderLink),
            findsOneWidget,
          );
          expect(await scene.bindings(), [(0, 'temple', 'acknowledged')]);
          // The tab's lookup bound it (#360, its second pull request), before the Garage was shown: the panel then reads it at temple, as any binding.
          expect(scene.received(robot: 0), {
            ...scene.everyone(),
            'temple': ['short', 'short'],
          });
          // Robot 1, now the fresh robot of a key the device knows: asked of nobody.
          await scene.arrow(next: true);
          await scene.pumpFor(const Duration(seconds: 5));
          expect(scene.shown(), 1);
          expect(scene.received(robot: 1), isEmpty);
          expect(scene.inPanel(l10n.p2pRobotSelectHost), findsOneWidget);
          // Back to robot 0: read at temple only.
          await scene.arrow(next: false);
          await scene.pumpFor(const Duration(seconds: 4));
          expect(scene.received(robot: 0), {
            ...scene.everyone(),
            'temple': ['short', 'short', 'short'],
          });
          expect(scene.robots.firstContacts, isEmpty);
          await scene.close();
        },
      );

      testWidgets(
        'two coordinators know it, neither with an order in progress (#383: one alone with an order in progress would bind it): their lines with their orders, nothing bound; robot 1 looked up in turn; back to robot 0, nothing more sent for it in the run',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            known: [
              (0, 'temple', {'last_order_id': 4241}, 0),
              (0, 'lake', {'last_order_id': 1717}, 0),
            ],
          );
          final l10n = scene.l10n;
          await scene.lookupShown();
          await scene.pumpFor(const Duration(seconds: 4));
          scene.expectTitle(plural: true);
          scene.expectBelow(l10n.p2pRobotLastOrder('4241'), nameOf('temple'));
          scene.expectBelow(l10n.p2pRobotLastOrder('1717'), nameOf('lake'));
          expect(scene.inPanel(l10n.p2pRobotUsedInTrade), findsOneWidget);
          expect(scene.inPanel(l10n.p2pRobotSelectHost), findsNothing);
          expect(await scene.bindings(), isEmpty);
          // Robot 1 shown two seconds: looked up in turn (not the fresh robot: the device knows nothing of the key).
          await scene.arrow(next: true);
          await scene.pumpFor(const Duration(seconds: 4));
          expect(scene.received(robot: 1), scene.everyone());
          await scene.arrow(next: false);
          await scene.pumpFor(const Duration(seconds: 4));
          expect(scene.received(robot: 0), scene.everyone());
          expect(scene.inPanel(l10n.p2pRobotLastOrder('1717')), findsOneWidget);
          expect(scene.robots.firstContacts, isEmpty);
          await scene.close();
        },
      );

      testWidgets(
        'a coordinator that answers with a pair the token does not prove, none other knowing the robot: the lines alone, without « No coordinator knows this robot yet. », « Select Host » or « Retry », nothing bound (decided on 2026-12-03)',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            // temple holds robot 0 with robot 1's pair.
            known: [
              (0, 'temple', {'active_order_id': 4242}, 1),
            ],
          );
          final l10n = scene.l10n;
          await scene.lookupShown();
          await scene.pumpFor(const Duration(seconds: 4));
          scene.expectTitle(plural: true);
          expect(scene.inPanel(nameOf('temple')), findsOneWidget);
          expect(scene.inPanel(l10n.p2pRobotUnknownTitle), findsNWidgets(5));
          for (final absent in [
            l10n.p2pRobotNoCoordinator,
            l10n.p2pRobotSelectHost,
            l10n.p2pCommonRetry,
            l10n.p2pRobotActiveOrder('4242'),
          ]) {
            expect(scene.inPanel(absent), findsNothing, reason: absent);
          }
          expect(await scene.bindings(), isEmpty);
          expect(scene.received(robot: 0), scene.everyone());
          expect(scene.robots.firstContacts, isEmpty);
          await scene.close();
        },
      );

      testWidgets(
        'a robot left before two seconds is asked of nobody (robot 1; robot 0, the robot the Garage opens on, is the tab\'s)',
        (tester) async {
          final scene = await _Scene.open(tester, locale: locale);
          await scene.lookupShown();
          await scene.arrow(next: true);
          await scene.pumpFor(const Duration(milliseconds: 800));
          expect(scene.shown(), 1);
          await scene.arrow(next: true);
          await scene.pumpFor(const Duration(seconds: 4));
          expect(scene.shown(), 2);
          expect(scene.received(robot: 1), isEmpty);
          expect(scene.received(robot: 0), scene.everyone());
          await scene.close();
        },
      );

      testWidgets(
        'the tab shown, the Garage never opened: two seconds later robot 0, which the Garage opens on, is looked up at the six coordinators, short header only; the Garage opened afterwards shows what was found, with no request (#360, its second pull request)',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            garage: false,
          );
          final l10n = scene.l10n;
          await scene.pumpFor(const Duration(milliseconds: 1500));
          expect(scene.received(), isEmpty, reason: 'before two seconds');
          await scene.pumpFor(const Duration(seconds: 3));
          expect(scene.received(robot: 0), scene.everyone());
          expect(scene.received(), scene.everyone());
          await tester.tap(find.text(l10n.p2pNavGarage));
          await scene.pumpFor(const Duration(seconds: 8));
          expect(scene.shown(), 0);
          expect(scene.inPanel(l10n.p2pRobotNoCoordinator), findsOneWidget);
          expect(scene.inPanel(l10n.p2pRobotSelectHost), findsOneWidget);
          expect(scene.received(), scene.everyone());
          expect(scene.robots.firstContacts, isEmpty);
          await scene.close();
        },
      );

      testWidgets(
        'the tab shown again in the run: one lookup only, the coordinator that failed is not asked again (#360, its second pull request)',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            garage: false,
            before: (robots) =>
                robots.scriptByHost[FakeRobotCoordinators.hostOf(
                  'freeport',
                  _net,
                )] = [
                  RobotReply.notJson,
                ],
          );
          await scene.pumpFor(const Duration(seconds: 5));
          expect(scene.received(), scene.everyone());
          for (var i = 0; i < 2; i++) {
            await tester.pumpWidget(const SizedBox.shrink());
            await scene.pumpFor(const Duration(seconds: 1));
            await tester.pumpWidget(
              routerHarness(
                GoRouter(
                  initialLocation: P2pFeature.path,
                  routes: [
                    const P2pFeature().route(
                      scene.locator,
                      network: (_) => _net,
                    ),
                  ],
                ),
                locale: locale,
              ),
            );
            await scene.pumpFor(const Duration(seconds: 5));
          }
          expect(scene.received(), scene.everyone());
          await scene.close();
        },
      );

      testWidgets(
        'the tab left before its two seconds: nothing sent; shown again, two seconds later the six requests, once (review of PR 366, C1)',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            garage: false,
          );
          await scene.pumpFor(const Duration(milliseconds: 900));
          await tester.pumpWidget(const SizedBox.shrink());
          await scene.pumpFor(const Duration(seconds: 5));
          expect(scene.received(), isEmpty);
          await tester.pumpWidget(
            routerHarness(
              GoRouter(
                initialLocation: P2pFeature.path,
                routes: [
                  const P2pFeature().route(scene.locator, network: (_) => _net),
                ],
              ),
              locale: locale,
            ),
          );
          await scene.pumpFor(const Duration(milliseconds: 1500));
          expect(scene.received(), isEmpty, reason: 'before two seconds');
          await scene.pumpFor(const Duration(seconds: 3));
          expect(scene.received(robot: 0), scene.everyone());
          expect(scene.received(), scene.everyone());
          await scene.close();
        },
      );

      testWidgets(
        'with the shell\'s own navigation, the tab left and shown again quickly (P2P, wallet at 0.5 s, P2P at 1 s, wallet at 1.5 s, P2P at 2 s, kept): the lookup goes two seconds after the last showing, once (review of PR 366, C2)',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            showTab: false,
          );
          final router = GoRouter(
            initialLocation: P2pFeature.path,
            routes: [
              ShellRoute(
                builder: (context, state, child) => child,
                routes: [
                  GoRoute(
                    path: '/wallet',
                    builder: (context, state) => const SizedBox.shrink(),
                  ),
                  const P2pFeature().route(scene.locator, network: (_) => _net),
                ],
              ),
            ],
          );
          addTearDown(router.dispose);
          await tester.pumpWidget(routerHarness(router, locale: locale));
          for (final to in [
            '/wallet',
            P2pFeature.path,
            '/wallet',
            P2pFeature.path,
          ]) {
            await scene.pumpFor(const Duration(milliseconds: 500));
            router.go(to);
          }
          await scene.pumpFor(const Duration(milliseconds: 1500));
          expect(
            scene.received(),
            isEmpty,
            reason: 'within two seconds of the last showing',
          );
          await scene.pumpFor(const Duration(seconds: 4));
          expect(scene.received(robot: 0), scene.everyone());
          expect(scene.received(), scene.everyone());
          await scene.close();
        },
      );

      testWidgets(
        'mainnet shown, then testnet in the same page before two seconds: nothing for mainnet; testnet\'s two coordinators two seconds after it is shown (review of PR 366, R5)',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            showTab: false,
            testnet: true,
          );
          final shown = ValueNotifier(_net);
          addTearDown(shown.dispose);
          await tester.pumpWidget(
            _NetworkShown(
              notifier: shown,
              child: routerHarness(
                GoRouter(
                  initialLocation: P2pFeature.path,
                  routes: [
                    const P2pFeature().route(
                      scene.locator,
                      network: _NetworkShown.of,
                    ),
                  ],
                ),
                locale: locale,
              ),
            ),
          );
          await scene.pumpFor(const Duration(seconds: 1));
          shown.value = RobosatsNetwork.testnet;
          await scene.pumpFor(const Duration(milliseconds: 1500));
          expect(scene.transport.robotRequests, isEmpty);
          await scene.pumpFor(const Duration(seconds: 5));
          final testnetHosts = {
            for (final listed in Federation.robosats.on(
              RobosatsNetwork.testnet,
            ))
              FakeRobotCoordinators.hostOf(
                listed.shortAlias,
                RobosatsNetwork.testnet,
              ),
          };
          final hosts = [
            for (final (host, _, short) in scene.transport.robotRequests)
              if (short) host,
          ];
          expect(scene.transport.robotRequests, hasLength(2));
          expect(hosts.toSet(), testnetHosts);
          final mainnetHosts = {
            for (final listed in Federation.robosats.on(_net))
              FakeRobotCoordinators.hostOf(listed.shortAlias, _net),
          };
          expect(
            [
              for (final (host, _, _) in scene.transport.robotRequests)
                if (mainnetHosts.contains(host)) host,
            ],
            isEmpty,
            reason: 'nothing to mainnet',
          );
          await scene.close();
        },
      );

      testWidgets(
        'the composition set up, the tab never shown: nothing sent (#360, its second pull request)',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            showTab: false,
          );
          await scene.pumpFor(const Duration(seconds: 10));
          expect(scene.received(), isEmpty);
          await scene.close();
        },
      );
    });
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

/// The network the test's page shows, which a test changes (#360, its second pull request: the network changed in the page).
final class _NetworkShown
    extends InheritedNotifier<ValueNotifier<RobosatsNetwork>> {
  const _NetworkShown({required super.notifier, required super.child});

  static RobosatsNetwork of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<_NetworkShown>()
          ?.notifier
          ?.value ??
      _net;
}
