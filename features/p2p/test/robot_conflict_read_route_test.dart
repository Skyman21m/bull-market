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
import 'package:p2p/src/domain/robot_binding.dart';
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

/// A robot the note of the words places at two coordinators, read at each of them without a binding (#349, decided on 2026-12-02), on the app's real composition: `P2pFeature().route` over `setUpP2pForTesting`, relays and coordinators played in memory (never real ones), the keys of the public test phrase « abandon ×11 about » derived by the real package, in English and in French.
///
/// The four outcomes (one coordinator knows the robot, both, neither, one silent), a pair not proven, names the list does not give with that very identity, and a robot in conflict that the Garage does not show; the robot requests counted per coordinator and per header, the bindings and the robots a new trade never takes checked in each.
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
    if (robot == null) return rest.send(request);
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

/// [alias] under another onion address than the list's: an identity forged under a listed alias, or changed since the note was written (the design note's « Rebinding » vector).
WordsNoteCoordinator _changed(String alias) {
  final listed =
      CoordinatorIdentity.of(_coordinator(alias), _net) ??
      (throw StateError('no onion'));
  return WordsNoteCoordinator.ofIdentity(
    network: _net,
    alias: alias,
    onion: 'http://${'a' * 56}.onion',
    nodeKeys: listed.nodeKeys,
    nostrKey: listed.nostrKey,
  );
}

/// One app over the note of the words [links] (internal Garage Key 0 of the test phrase), the coordinators knowing the robots of [known] (index, alias, fields of that coordinator's answer, and the robot whose pair it holds: the robot's own, or another's for a pair its token does not prove); the Garage shown on robot 0.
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
    required List<WordsNoteLink> Function() links,
    required List<WordsNoteCoordinator> Function() coordinators,
    List<(int, String, Map<String, Object?>, int)> known = const [],
    void Function(FakeRobotCoordinators robots)? before,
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
      await words.precompute([(_net, 0)], noteKeys: [_net]);
      final material = switch (await words.wordsNoteKey(_net)) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };
      final note = WordsNote.compose(
        WordsNoteKeys.fromNoteKey(material.bytes),
        WordsNoteContent(
          index: 0,
          coordinators: coordinators(),
          links: links(),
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
    await tester.pumpWidget(routerHarness(router, locale: locale));
    final scene = _Scene._(
      tester,
      locator,
      transport,
      robots,
      key0,
      lookupP2pLocalizations(locale),
    );
    await scene.garage();
    return scene;
  }

  static NetworkRobot _robotOf(NetworkGarageKey key, int index) =>
      switch (key.firstUsableRobot(index)) {
        Ok(:final value) when value.accountIndex == index => value,
        _ => throw StateError('no robot $index'),
      };

  /// The Garage, a second after the tab: the vault's empty slot of the external key settled with its whole budget.
  Future<void> garage() async {
    await pumpFor(const Duration(seconds: 1));
    await tester.tap(find.text(l10n.p2pNavGarage));
    await pumpFor(const Duration(seconds: 8));
    expect(shown(), 0);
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

  /// The bindings of the book, as (robot, coordinator).
  Future<List<(int, String)>> bindings() async => [
    for (final row in await _wait(
      tester,
      () => locator<P2pDatabase>()
          .customSelect(
            'SELECT robot_index, coordinator_alias FROM robot_bindings '
            'ORDER BY robot_index',
          )
          .get(),
    ))
      (row.read<int>('robot_index'), row.read<String>('coordinator_alias')),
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

  /// Never a first contact, never a button that would send the robot elsewhere.
  void expectNoFirstContact() {
    expect(robots.firstContacts, isEmpty);
    expect(received().values.expand((each) => each), everyElement('short'));
    expect(find.text(l10n.p2pRobotSelectHost), findsNothing);
  }

  Future<void> close() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 61));
  }
}

void main() {
  final temple = _coordinator('temple').longAlias;
  final lake = _coordinator('lake').longAlias;
  for (final locale in const [Locale('en'), Locale('fr')]) {
    final lang = locale.languageCode;

    group('a robot the note places at two coordinators, read at each, in $lang', () {
      testWidgets(
        'one knows it, the other does not: bound there, the panel of a robot bound, one short read each and none after',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            coordinators: () => [_tagOf('temple'), _tagOf('lake')],
            links: () => [
              WordsNoteLink.internal(0, 0, _tagOf('temple'), open: true),
              WordsNoteLink.internal(0, 0, _tagOf('lake')),
            ],
            known: [
              (0, 'temple', {'active_order_id': 4242}, 0),
            ],
          );
          final l10n = scene.l10n;
          await scene.pumpFor(const Duration(seconds: 2));
          scene.expectTitle(plural: false);
          expect(scene.inPanel(temple), findsOneWidget);
          expect(scene.inPanel(lake), findsNothing);
          expect(
            scene.inPanel(l10n.p2pRobotActiveOrder('4242')),
            findsOneWidget,
          );
          expect(await scene.bindings(), [(0, 'temple')]);
          expect(scene.received(), {
            'temple': ['short'],
            'lake': ['short'],
          });
          // The passes of the links, the background reads and the Garage over a minute: nothing more for that robot, and it is never taken by a new trade.
          await scene.pumpFor(const Duration(seconds: 65));
          expect(scene.received(), {
            'temple': ['short'],
            'lake': ['short'],
          });
          scene.expectNoFirstContact();
          expect(await scene.inUse(), contains(0));
          await scene.close();
        },
      );

      testWidgets(
        'both know it: both under the plural title, each with its order, no binding, no button, never taken by a new trade',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            coordinators: () => [_tagOf('temple'), _tagOf('lake')],
            links: () => [
              WordsNoteLink.internal(0, 0, _tagOf('temple'), open: true),
              WordsNoteLink.internal(0, 0, _tagOf('lake')),
            ],
            known: [
              (0, 'temple', {'active_order_id': 4242}, 0),
              (0, 'lake', {'last_order_id': 1717}, 0),
            ],
          );
          final l10n = scene.l10n;
          await scene.pumpFor(const Duration(seconds: 2));
          scene.expectTitle(plural: true);
          scene.expectBelow(lake, temple);
          scene.expectBelow(l10n.p2pRobotActiveOrder('4242'), temple);
          scene.expectBelow(lake, l10n.p2pRobotActiveOrder('4242'));
          scene.expectBelow(l10n.p2pRobotLastOrder('1717'), lake);
          for (final absent in [
            l10n.p2pCommonRetry,
            l10n.p2pRobotBoundElsewhere,
            l10n.p2pRobotNoCoordinator,
            l10n.p2pDetailShow,
          ]) {
            expect(find.text(absent), findsNothing, reason: absent);
          }
          await scene.pumpFor(const Duration(seconds: 65));
          expect(scene.received(), {
            'temple': ['short'],
            'lake': ['short'],
          });
          scene.expectNoFirstContact();
          expect(await scene.bindings(), isEmpty);
          expect(await scene.inUse(), contains(0));
          await scene.close();
        },
      );

      testWidgets(
        'neither knows it: the panel of a robot no coordinator knows, without « Select Host », no binding, never taken by a new trade',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            coordinators: () => [_tagOf('temple'), _tagOf('lake')],
            links: () => [
              WordsNoteLink.internal(0, 0, _tagOf('temple')),
              WordsNoteLink.internal(0, 0, _tagOf('lake')),
            ],
          );
          final l10n = scene.l10n;
          await scene.pumpFor(const Duration(seconds: 2));
          scene.expectTitle(plural: false);
          expect(scene.inPanel(l10n.p2pRobotNoCoordinator), findsOneWidget);
          expect(find.text(l10n.p2pCommonRetry), findsNothing);
          await scene.pumpFor(const Duration(seconds: 65));
          expect(scene.received(), {
            'temple': ['short'],
            'lake': ['short'],
          });
          scene.expectNoFirstContact();
          expect(await scene.bindings(), isEmpty);
          expect(await scene.inUse(), contains(0));
          await scene.close();
        },
      );

      testWidgets(
        'one silent: the other shown without waiting, nothing bound until it answers; « Retry » reads it alone, then the robot is bound',
        (tester) async {
          final silent = Completer<void>();
          final lakeHost = FakeRobotCoordinators.hostOf('lake', _net);
          final scene = await _Scene.open(
            tester,
            locale: locale,
            coordinators: () => [_tagOf('temple'), _tagOf('lake')],
            links: () => [
              WordsNoteLink.internal(0, 0, _tagOf('temple')),
              WordsNoteLink.internal(0, 0, _tagOf('lake')),
            ],
            known: [
              (0, 'temple', {'active_order_id': 4242}, 0),
            ],
            // lake silent from the first display.
            before: (robots) {
              robots.holdByHost[lakeHost] = silent;
              robots.scriptByHost[lakeHost] = [RobotReply.unreachable];
            },
          );
          final l10n = scene.l10n;
          await scene.pumpFor(const Duration(seconds: 2));
          scene.expectTitle(plural: true);
          expect(
            scene.inPanel(l10n.p2pRobotActiveOrder('4242')),
            findsOneWidget,
          );
          expect(scene.inPanel(l10n.p2pRobotLookingForOrders), findsOneWidget);
          scene.expectBelow(l10n.p2pRobotLookingForOrders, lake);
          expect(await scene.bindings(), isEmpty);
          silent.complete();
          await scene.pumpFor(const Duration(seconds: 1));
          expect(find.text(l10n.p2pCommonRetry), findsOneWidget);
          scene.expectBelow(l10n.p2pCommonRetry, lake);
          expect(
            await scene.bindings(),
            isEmpty,
            reason: 'lake did not answer',
          );
          expect(scene.received(), {
            'temple': ['short'],
            'lake': ['short'],
          });
          await tester.ensureVisible(find.text(l10n.p2pCommonRetry));
          await tester.tap(find.text(l10n.p2pCommonRetry));
          await scene.pumpFor(const Duration(seconds: 2));
          expect(scene.received(), {
            'temple': ['short'],
            'lake': ['short', 'short'],
          });
          scene.expectTitle(plural: false);
          expect(
            scene.inPanel(l10n.p2pRobotActiveOrder('4242')),
            findsOneWidget,
          );
          expect(await scene.bindings(), [(0, 'temple')]);
          scene.expectNoFirstContact();
          expect(await scene.inUse(), contains(0));
          await scene.close();
        },
      );

      testWidgets(
        'a coordinator that says it knows the robot with a pair its token does not prove: an error under it, no « Retry », nothing bound',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            coordinators: () => [_tagOf('temple'), _tagOf('lake')],
            links: () => [
              WordsNoteLink.internal(0, 0, _tagOf('temple')),
              WordsNoteLink.internal(0, 0, _tagOf('lake')),
            ],
            known: [
              (0, 'temple', {'active_order_id': 4242}, 0),
              // lake describes robot 0 with the pair of robot 1.
              (0, 'lake', {'active_order_id': 99}, 1),
            ],
          );
          final l10n = scene.l10n;
          await scene.pumpFor(const Duration(seconds: 2));
          scene.expectTitle(plural: true);
          expect(scene.inPanel(l10n.p2pRobotMismatch(lake)), findsOneWidget);
          expect(scene.inPanel(l10n.p2pRobotActiveOrder('99')), findsNothing);
          expect(find.text(l10n.p2pCommonRetry), findsNothing);
          await scene.pumpFor(const Duration(seconds: 65));
          expect(scene.received(), {
            'temple': ['short'],
            'lake': ['short'],
          });
          expect(await scene.bindings(), isEmpty);
          expect(await scene.inUse(), contains(0));
          await scene.close();
        },
      );

      for (final (name, tags, asked) in [
        (
          'an alias forged under temple',
          () => [_changed('temple'), _tagOf('lake')],
          'lake',
        ),
        (
          'lake\'s identity changed',
          () => [_tagOf('temple'), _changed('lake')],
          'temple',
        ),
        (
          'an alias the list does not have',
          () => [
            _tagOf('temple'),
            WordsNoteCoordinator(alias: 'gone', hash: 'ab' * 32),
          ],
          'temple',
        ),
      ]) {
        testWidgets(
          '$name: no request for that name, one short read of the other, nothing bound',
          (tester) async {
            final scene = await _Scene.open(
              tester,
              locale: locale,
              coordinators: tags,
              links: () => [
                for (final tag in tags()) WordsNoteLink.internal(0, 0, tag),
              ],
              known: [
                (0, 'temple', {'active_order_id': 4242}, 0),
                (0, 'lake', {'last_order_id': 1717}, 0),
              ],
            );
            await scene.pumpFor(const Duration(seconds: 2));
            scene.expectTitle(plural: true);
            await scene.pumpFor(const Duration(seconds: 65));
            expect(scene.received(), {
              asked: ['short'],
            });
            scene.expectNoFirstContact();
            expect(await scene.bindings(), isEmpty);
            expect(await scene.inUse(), contains(0));
            await scene.close();
          },
        );
      }

      testWidgets(
        'a robot in conflict that the Garage does not show is read by no one, in the background either',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            coordinators: () => [_tagOf('temple'), _tagOf('lake')],
            links: () => [
              WordsNoteLink.internal(0, 1, _tagOf('temple'), open: true),
              WordsNoteLink.internal(0, 1, _tagOf('lake'), open: true),
            ],
            known: [
              (1, 'temple', {'active_order_id': 4242}, 1),
            ],
          );
          await scene.pumpFor(const Duration(seconds: 65));
          expect(scene.received(), isEmpty);
          expect(await scene.bindings(), isEmpty);
          expect(await scene.inUse(), contains(1));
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
