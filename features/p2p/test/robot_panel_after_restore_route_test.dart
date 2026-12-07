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
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/presentation/garage_cubit.dart';
import 'package:p2p/src/presentation/garage_state.dart';
import 'package:p2p/src/presentation/robot_coordinator_cubit.dart';
import 'package:p2p/src/ui/coordinator_details_dialog.dart';
import 'package:p2p/src/ui/garage/garage_profile.dart';
import 'package:p2p/src/ui/garage/robot_coordinator_panel.dart';
import 'package:p2p/src/ui/widgets/amount_row.dart';
import 'package:p2p/src/ui/widgets/coordinator_avatar.dart';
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

/// The Garage's robot panel after a restore from the note of the words (#345, decided on 2026-12-02), on the app's real composition: `P2pFeature().route` over `setUpP2pForTesting`, relays and coordinators played in memory (never real ones), the keys of the public test phrase « abandon ×11 about » derived by the real package, in English and in French.
///
/// Four states: while the note is read (and its end: the robot found, nothing in the note, the wait of 40 s past); a robot the note places at two coordinators, an alias the list no longer has shown without an image (its read at each coordinator, #349, is `robot_conflict_read_route_test.dart`); a coordinator changed, without and with a trade in progress; a coordinator that does not know a robot the note placed there, without and with a trade in progress. The robot requests are counted per coordinator, and no first contact is ever made.
const _net = RobosatsNetwork.mainnet;

/// The `no_screenshot` plugin behind the Garage's `PrivacyScreen`.
const _privacyChannel = MethodChannel('com.flutterplaza.no_screenshot_methods');

/// The coordinators played in memory: a robot's request goes to [robots] and is kept; the anonymous requests (the book, the information) go to an empty book.
final class _Coordinators implements CoordinatorTransport {
  FakeRobotCoordinators? robots;
  final FakeTransport rest = FakeTransport(network: _net);

  /// Every robot request, in order: the coordinator's onion host and the robot.
  final List<(String, RobotSessionKey)> robotRequests = [];

  /// When set, every robot request waits for it before it is answered.
  Completer<void>? hold;

  @override
  Future<Result<CoordinatorResponse, CoordinatorTransportFailure>> send(
    CoordinatorRequest request,
  ) async {
    final robot = request.robot;
    if (robot == null) return rest.send(request);
    robotRequests.add((request.url.host, robot));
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

/// lake under another onion address than the list's: a coordinator changed since the note was written (the design note's « Rebinding » vector).
WordsNoteCoordinator _changedLake() {
  final lake =
      CoordinatorIdentity.of(_coordinator('lake'), _net) ??
      (throw StateError('no onion'));
  return WordsNoteCoordinator.ofIdentity(
    network: _net,
    alias: 'lake',
    onion: 'http://${'a' * 56}.onion',
    nodeKeys: lake.nodeKeys,
    nostrKey: lake.nostrKey,
  );
}

/// One app over the note of the words [links] (internal Garage Key 0 of the test phrase), the relays answering after [relaysAfter], the coordinators knowing the robots of [known] (index, alias, fields of their answer); the Garage shown on robot 0.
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
    Duration relaysAfter = Duration.zero,
    List<(int, String, Map<String, Object?>)> known = const [],
    bool showGarage = true,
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
        if (relaysAfter > Duration.zero) {
          relays.answers[relay] = (stored, filters) async {
            await Future<void>.delayed(relaysAfter);
            return NostrRelayRead(
              events: FakeNoteRelays.matching(stored, filters),
              complete: true,
              label: 'answered',
            );
          };
        }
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
      for (final (index, alias, fields) in known) {
        final robot = _robotOf(key0, index);
        final pair = pairOf(robot.identity);
        pairs[robot.identity.hashId] = pair;
        robots.keepFor(robot.identity, alias, _net, pair);
        robots.fields[robot.identity.sessionKey] = fields;
      }
    });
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
    if (showGarage) await scene.garage();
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

  /// The robot requests each coordinator received, by short alias.
  Map<String, int> received() {
    final byHost = {
      for (final listed in Federation.robosats.on(_net))
        FakeRobotCoordinators.hostOf(listed.shortAlias, _net):
            listed.shortAlias,
    };
    final counts = <String, int>{};
    for (final (host, _) in transport.robotRequests) {
      counts.update(byHost[host] ?? host, (n) => n + 1, ifAbsent: () => 1);
    }
    return counts;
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

  Finder get toggle => find.byKey(RobotCoordinatorPanel.noteAlertToggle);

  /// The tone of the alert's bold line: orange (`warning`) or red (`alert`), as the order page's alert draws it.
  AmountRowTone get tone => tester
      .widget<AmountRow>(
        find.descendant(
          of: find.byKey(RobotCoordinatorPanel.noteAlert),
          matching: find.byType(AmountRow),
        ),
      )
      .tone;

  /// The panel's title in the singular: one coordinator.
  void expectSingularTitle() {
    expect(find.text(l10n.p2pRobotCoordinatorTitle), findsOneWidget);
    expect(find.text(l10n.p2pRobotCoordinatorsTitle), findsNothing);
  }

  /// [text] inside the robot's panel.
  Finder inPanel(String text) => find.descendant(
    of: find.byType(RobotCoordinatorPanel),
    matching: find.text(text),
  );

  /// The alert's explanation [detail], folded then opened by « Show details », said folded then open to a screen reader, as on the order page (#270).
  Future<void> openDetail(String detail) async {
    expect(find.text(detail), findsNothing);
    expect(
      tester.getSemantics(toggle),
      isSemantics(
        label: l10n.p2pDetailShow,
        isButton: true,
        hasExpandedState: true,
        isExpanded: false,
        hasTapAction: true,
        hasEnabledState: true,
        isEnabled: true,
        isFocusable: true,
      ),
    );
    await tester.ensureVisible(toggle);
    await tester.tap(
      find.descendant(of: toggle, matching: find.byType(TextButton)),
    );
    await pumpFor(const Duration(milliseconds: 500));
    expect(find.text(detail), findsOneWidget);
    expect(
      tester.getSemantics(toggle),
      isSemantics(
        label: l10n.p2pDetailHide,
        isButton: true,
        hasExpandedState: true,
        isExpanded: true,
        hasTapAction: true,
        hasEnabledState: true,
        isEnabled: true,
        isFocusable: true,
      ),
    );
  }

  Future<void> close() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 61));
  }
}

void main() {
  for (final locale in const [Locale('en'), Locale('fr')]) {
    final lang = locale.languageCode;

    group('while the note is read, in $lang', () {
      testWidgets(
        'the robot found: « Reading your robots\' backup… », a bar, no « Select Host », then its coordinator and its active order',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            coordinators: () => [_tagOf('temple')],
            links: () => [
              WordsNoteLink.internal(0, 0, _tagOf('temple'), open: true),
            ],
            relaysAfter: const Duration(seconds: 15),
            known: [
              (0, 'temple', {'active_order_id': 4242}),
            ],
          );
          final l10n = scene.l10n;
          expect(_inPanel(l10n.p2pRobotReadingBackup), findsOneWidget);
          expect(
            find.descendant(
              of: find.byType(RobotCoordinatorPanel),
              matching: find.byType(LinearProgressIndicator),
            ),
            findsOneWidget,
          );
          expect(find.text(l10n.p2pRobotSelectHost), findsNothing);
          expect(find.text(l10n.p2pRobotNoCoordinator), findsNothing);
          expect(scene.received(), isEmpty);
          // Frame by frame, from the reading line to the coordinator: nothing else in between, in particular never the line of a robot bound elsewhere while its binding is being written (review of PR 350, R1).
          var frames = 0;
          while (frames < 800 &&
              find.text(l10n.p2pRobotActiveOrder('4242')).evaluate().isEmpty) {
            await tester.pump(const Duration(milliseconds: 50));
            frames++;
            final reading = _inPanel(l10n.p2pRobotReadingBackup).evaluate();
            final coordinator = scene.inPanel('Temple of Sats').evaluate();
            expect(
              reading.isNotEmpty || coordinator.isNotEmpty,
              isTrue,
              reason:
                  'frame $frames: neither the reading line nor the coordinator',
            );
            for (final other in [
              l10n.p2pRobotBoundElsewhere,
              l10n.p2pRobotNoCoordinator,
              l10n.p2pRobotSelectHost,
            ]) {
              expect(find.text(other), findsNothing, reason: 'frame $frames');
            }
          }
          expect(frames, lessThan(400));
          expect(_inPanel(l10n.p2pRobotReadingBackup), findsNothing);
          expect(find.text('Temple of Sats'), findsWidgets);
          expect(scene.robots.firstContacts, isEmpty);
          await scene.close();
        },
      );

      testWidgets(
        'nothing in the note of this robot: once read, the usual panel with « Select Host », nothing sent',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            coordinators: () => [_tagOf('temple')],
            links: () => [WordsNoteLink.internal(0, 3, _tagOf('temple'))],
            relaysAfter: const Duration(seconds: 15),
          );
          final l10n = scene.l10n;
          expect(_inPanel(l10n.p2pRobotReadingBackup), findsOneWidget);
          expect(find.text(l10n.p2pRobotSelectHost), findsNothing);
          await scene.pumpFor(const Duration(seconds: 12));
          expect(_inPanel(l10n.p2pRobotReadingBackup), findsNothing);
          // The reading ended: nowhere on the screen, the Garage Key card included (#364).
          expect(find.text(l10n.p2pRobotReadingBackup), findsNothing);
          expect(find.text(l10n.p2pRobotNoCoordinator), findsOneWidget);
          expect(find.text(l10n.p2pRobotSelectHost), findsOneWidget);
          expect(await scene.bindings(), [(3, 'temple')]);
          expect(scene.received(), isEmpty);
          await scene.close();
        },
      );

      testWidgets(
        'the wait past (relays that answer after 70 s): after 40 s, while the reading still runs, the robot looked up at every coordinator (#360), then the usual panel',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            coordinators: () => [_tagOf('temple')],
            links: () => [WordsNoteLink.internal(0, 3, _tagOf('temple'))],
            relaysAfter: const Duration(seconds: 70),
          );
          final l10n = scene.l10n;
          expect(_inPanel(l10n.p2pRobotReadingBackup), findsOneWidget);
          // The panel waits 40 s at most from the first time it said so, between 1 s and 9 s after the tab showed; the Garage is shown 9 s in.
          var waited = 0;
          while (waited < 60 &&
              _inPanel(l10n.p2pRobotReadingBackup).evaluate().isNotEmpty) {
            await scene.pumpFor(const Duration(seconds: 1));
            waited++;
          }
          expect(waited, inInclusiveRange(31, 41));
          // Nothing on the device places robot 0 yet: it is looked up at every coordinator, which none knows it (#360, the gate of « Select Host »).
          await scene.pumpFor(const Duration(seconds: 2));
          expect(find.text(l10n.p2pRobotSelectHost), findsOneWidget);
          expect(scene.received(), {
            for (final listed in Federation.robosats.on(_net))
              listed.shortAlias: 1,
          });
          expect(await scene.bindings(), isEmpty, reason: 'still read');
          // The same reading still runs: the panel does not say it again.
          await scene.pumpFor(const Duration(seconds: 5));
          expect(_inPanel(l10n.p2pRobotReadingBackup), findsNothing);
          // The reading ends: robot 3 is bound, robot 0 keeps its usual panel.
          await scene.pumpFor(const Duration(seconds: 30));
          expect(await scene.bindings(), [(3, 'temple')]);
          expect(find.text(l10n.p2pRobotSelectHost), findsOneWidget);
          // Nowhere on the screen, the Garage Key card included (#364).
          expect(find.text(l10n.p2pRobotReadingBackup), findsNothing);
          // The lookup's six requests only: none for robot 3, none more for robot 0.
          expect(scene.received(), {
            for (final listed in Federation.robosats.on(_net))
              listed.shortAlias: 1,
          });
          await scene.close();
        },
      );
    });
    group('« Select Host » after the panel\'s wait, in $lang', () {
      testWidgets(
        'the note, read after the 40 s of the panel, places the robot at temple: a put asked of lake meanwhile sends nothing there but the lookup\'s short request (security review of PR 350, R5; #360)',
        (tester) async {
          // No coordinator answers that it knows robot 0 when it is looked up, after the 40 s (#360): « Select Host » is offered.
          final scene = await _Scene.open(
            tester,
            locale: locale,
            coordinators: () => [_tagOf('temple')],
            links: () => [WordsNoteLink.internal(0, 0, _tagOf('temple'))],
            relaysAfter: const Duration(seconds: 70),
          );
          final l10n = scene.l10n;
          var waited = 0;
          while (waited < 60 &&
              find.text(l10n.p2pRobotSelectHost).evaluate().isEmpty) {
            await scene.pumpFor(const Duration(seconds: 1));
            waited++;
          }
          expect(find.text(l10n.p2pRobotSelectHost), findsOneWidget);
          expect(await scene.bindings(), isEmpty, reason: 'still read');
          // « Select Host », lake, « Continue »: the put waits for the note, then sends nothing to lake.
          final panel = BlocProvider.of<RobotCoordinatorCubit>(
            tester.element(find.byType(RobotCoordinatorPanel)),
          );
          unawaited(panel.putOn(_coordinator('lake')));
          await scene.pumpFor(const Duration(seconds: 45));
          expect(await scene.bindings(), [(0, 'temple')]);
          // lake: the one short request of the lookup, never the put.
          expect(scene.received()['lake'], 1);
          expect(scene.robots.firstContacts, isEmpty);
          await scene.close();
        },
      );
    });

    group('the lookup after the panel\'s wait, in $lang', () {
      testWidgets(
        'temple knows the robot, the note placing it there comes after the 40 s of the panel: the lookup binds it to temple first, the note then agrees; no « Select Host », never a first contact (#360, functional review of PR 362, R5)',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            coordinators: () => [_tagOf('temple')],
            links: () => [WordsNoteLink.internal(0, 0, _tagOf('temple'))],
            relaysAfter: const Duration(seconds: 70),
            known: [
              (0, 'temple', {'last_order_id': 1717}),
            ],
          );
          final l10n = scene.l10n;
          var waited = 0;
          while (waited < 60 &&
              _inPanel(l10n.p2pRobotReadingBackup).evaluate().isNotEmpty) {
            await scene.pumpFor(const Duration(seconds: 1));
            waited++;
          }
          expect(waited, inInclusiveRange(31, 41));
          await scene.pumpFor(const Duration(seconds: 3));
          expect(await scene.bindings(), [(0, 'temple')]);
          expect(find.text(l10n.p2pRobotCoordinatorTitle), findsOneWidget);
          expect(find.text(l10n.p2pRobotSelectHost), findsNothing);
          // One short request at each coordinator, the lookup's (the tab's, #360's second pull request, or the panel's, whichever came first: they share it); temple, which the robot is bound to, then read as any binding.
          expect(scene.received(), {
            for (final listed in Federation.robosats.on(_net))
              listed.shortAlias: listed.shortAlias == 'temple' ? 2 : 1,
          });
          // The note arrives and places the robot at temple: the binding stays the one, no conflict, nothing more sent elsewhere.
          await scene.pumpFor(const Duration(seconds: 40));
          expect(await scene.bindings(), [(0, 'temple')]);
          expect(find.text(l10n.p2pRobotSelectHost), findsNothing);
          expect(find.text(l10n.p2pRobotCoordinatorsTitle), findsNothing);
          expect(scene.received(), {
            for (final listed in Federation.robosats.on(_net))
              listed.shortAlias: listed.shortAlias == 'temple' ? 2 : 1,
          });
          expect(scene.robots.firstContacts, isEmpty);
          await scene.close();
        },
      );
    });

    group('a robot the note places at two coordinators, in $lang', () {
      // The read of such a robot at each coordinator, and its four outcomes (#349): `robot_conflict_read_route_test.dart`.
      testWidgets(
        'an alias the list no longer has: its name as the note gives it, without an image, and no request for it (#349: temple alone is read)',
        (tester) async {
          final gone = WordsNoteCoordinator(alias: 'gone', hash: 'ab' * 32);
          final scene = await _Scene.open(
            tester,
            locale: locale,
            coordinators: () => [_tagOf('temple'), gone],
            links: () => [
              WordsNoteLink.internal(0, 0, _tagOf('temple')),
              WordsNoteLink.internal(0, 0, gone),
            ],
          );
          final l10n = scene.l10n;
          await scene.pumpFor(const Duration(seconds: 2));
          expect(find.text(l10n.p2pRobotCoordinatorsTitle), findsOneWidget);
          expect(find.text('Temple of Sats'), findsOneWidget);
          expect(find.text('gone'), findsOneWidget);
          expect(
            find.descendant(
              of: find.byType(RobotCoordinatorPanel),
              matching: find.byType(CoordinatorAvatar),
            ),
            findsOneWidget,
            reason: 'temple only: gone has no image',
          );
          expect(scene.received(), {'temple': 1});
          expect(scene.robots.firstContacts, isEmpty);
          expect(await scene.bindings(), isEmpty);
          await scene.close();
        },
      );
    });

    group('a coordinator changed since the note was written, in $lang', () {
      testWidgets(
        'no trade in progress: the orange alert, its detail behind « Show details », no button, nothing sent',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            coordinators: () => [_changedLake()],
            links: () => [WordsNoteLink.internal(0, 0, _changedLake())],
          );
          final l10n = scene.l10n;
          await scene.pumpFor(const Duration(seconds: 2));
          expect(find.text(l10n.p2pRobotChangedTitle), findsOneWidget);
          expect(find.text(l10n.p2pRobotNothingSentLine), findsOneWidget);
          expect(scene.tone, AmountRowTone.warning);
          scene.expectSingularTitle();
          expect(find.text(_coordinator('lake').longAlias), findsOneWidget);
          expect(
            find.text(l10n.p2pRobotHostDetails(_coordinator('lake').longAlias)),
            findsNothing,
          );
          expect(find.text(l10n.p2pRobotSelectHost), findsNothing);
          expect(find.text(l10n.p2pCommonRetry), findsNothing);
          await scene.openDetail(l10n.p2pRobotChangedDetail);
          await scene.pumpFor(const Duration(seconds: 65));
          expect(scene.received(), isEmpty);
          await scene.close();
        },
      );

      testWidgets(
        'a trade in progress: the red alert, its detail with the official app, and « Details of {coordinator} » opening its dialog; nothing sent',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            coordinators: () => [_changedLake()],
            links: () => [
              WordsNoteLink.internal(0, 0, _changedLake(), open: true),
            ],
          );
          final l10n = scene.l10n;
          final name = _coordinator('lake').longAlias;
          await scene.pumpFor(const Duration(seconds: 2));
          expect(
            find.text(l10n.p2pRobotChangedInProgressTitle(name)),
            findsOneWidget,
          );
          expect(find.text(l10n.p2pRobotChangedInProgressLine), findsOneWidget);
          expect(find.text(l10n.p2pRobotChangedTitle), findsNothing);
          expect(scene.tone, AmountRowTone.alert);
          scene.expectSingularTitle();
          expect(find.text(l10n.p2pCommonRetry), findsNothing);
          await scene.openDetail(l10n.p2pRobotChangedInProgressDetail(name));
          final details = find.byKey(
            RobotCoordinatorPanel.coordinatorDetailsButton,
          );
          expect(find.text(l10n.p2pRobotHostDetails(name)), findsOneWidget);
          await tester.ensureVisible(details);
          await tester.tap(details);
          await scene.pumpFor(const Duration(seconds: 1));
          expect(find.byType(CoordinatorDetailsDialog), findsOneWidget);
          // The dialog of that very coordinator.
          expect(
            find.descendant(
              of: find.byType(CoordinatorDetailsDialog),
              matching: find.text(name),
            ),
            findsWidgets,
          );
          expect(
            find.descendant(
              of: find.byType(CoordinatorDetailsDialog),
              matching: find.text('Temple of Sats'),
            ),
            findsNothing,
          );
          expect(scene.received(), isEmpty);
          await scene.close();
        },
      );
    });

    group(
      'a coordinator that does not know the robot the note placed there, in $lang',
      () {
        testWidgets(
          'no trade in progress: the orange alert, its detail, no « Retry »; one read there, never again of the app\'s own accord, never a first contact',
          (tester) async {
            final scene = await _Scene.open(
              tester,
              locale: locale,
              coordinators: () => [_tagOf('temple')],
              links: () => [WordsNoteLink.internal(0, 0, _tagOf('temple'))],
            );
            final l10n = scene.l10n;
            await scene.pumpFor(const Duration(seconds: 3));
            expect(find.text(l10n.p2pRobotUnknownTitle), findsOneWidget);
            expect(find.text(l10n.p2pRobotUnknownLine), findsOneWidget);
            expect(scene.tone, AmountRowTone.warning);
            scene.expectSingularTitle();
            expect(find.text('Temple of Sats'), findsWidgets);
            expect(find.text(l10n.p2pCommonRetry), findsNothing);
            expect(
              find.text(l10n.p2pRobotNotCreated('Temple of Sats')),
              findsNothing,
            );
            await scene.openDetail(l10n.p2pRobotUnknownDetail);
            await scene.pumpFor(const Duration(seconds: 65));
            expect(scene.received(), {'temple': 1});
            expect(scene.robots.firstContacts, isEmpty);
            await scene.close();
          },
        );

        testWidgets(
          'a trade in progress: the red alert, its detail, « Retry » reads it there again, never a first contact',
          (tester) async {
            final scene = await _Scene.open(
              tester,
              locale: locale,
              coordinators: () => [_tagOf('temple')],
              links: () => [
                WordsNoteLink.internal(0, 0, _tagOf('temple'), open: true),
              ],
            );
            final l10n = scene.l10n;
            await scene.pumpFor(const Duration(seconds: 3));
            expect(find.text(l10n.p2pRobotUnknownTitle), findsOneWidget);
            expect(
              find.text(l10n.p2pRobotUnknownInProgressLine),
              findsOneWidget,
            );
            expect(scene.tone, AmountRowTone.alert);
            scene.expectSingularTitle();
            expect(
              find.text(l10n.p2pRobotHostDetails('Temple of Sats')),
              findsNothing,
            );
            await scene.openDetail(
              l10n.p2pRobotUnknownInProgressDetail('Temple of Sats'),
            );
            // The background read of a binding set aside sends nothing.
            await scene.pumpFor(const Duration(seconds: 65));
            expect(scene.received(), {'temple': 1});
            final retry = find.text(l10n.p2pCommonRetry);
            await tester.ensureVisible(retry);
            // The coordinator's answer held, so that the panel is seen while it reads: « Looking for orders! », never « Building your robot! ».
            final held = Completer<void>();
            scene.transport.hold = held;
            await tester.tap(retry);
            await scene.pumpFor(const Duration(milliseconds: 500));
            expect(find.text(l10n.p2pRobotLookingForOrders), findsOneWidget);
            expect(find.text(l10n.p2pGarageBuildingRobot), findsNothing);
            scene.transport.hold = null;
            held.complete();
            await scene.pumpFor(const Duration(seconds: 2));
            expect(scene.received(), {'temple': 2});
            expect(find.text(l10n.p2pRobotUnknownTitle), findsOneWidget);
            expect(find.text(l10n.p2pGarageBuildingRobot), findsNothing);
            expect(scene.robots.firstContacts, isEmpty);
            await scene.close();
          },
        );

        testWidgets(
          'a trade in progress and a trade record taken over (#359): still the red alert with « Retry », never the grey of #352, never a key sent',
          (tester) async {
            final scene = await _Scene.open(
              tester,
              locale: locale,
              coordinators: () => [_tagOf('temple')],
              links: () => [
                WordsNoteLink.internal(0, 0, _tagOf('temple'), open: true),
              ],
              showGarage: false,
            );
            final l10n = scene.l10n;
            // The binding the pass of the links writes again, then a record of the robot's trade taken over there, as the take-over records it, and closed.
            for (var i = 0; i < 100 && (await scene.bindings()).isEmpty; i++) {
              await scene.pumpFor(const Duration(milliseconds: 200));
            }
            expect(await scene.bindings(), [(0, 'temple')]);
            // Under the test's clock, as the book's other reads here: the app runs on it.
            final records = scene.locator<TradeRecordRepository>();
            final recovered = switch (await _wait(
              tester,
              () => records.recordRecoveredTrade(
                _Scene._robotOf(scene.key0, 0).slot,
                CoordinatorIdentity.of(_coordinator('temple'), _net) ??
                    (throw StateError('temple without an onion address')),
                orderId: 4242,
                role: TradeRole.buyer,
              ),
            )) {
              Ok(:final value) => value,
              Err(:final failure) => throw StateError('$failure'),
            };
            expect(
              await _wait(tester, () => records.closeTrade(recovered)),
              isA<Ok<Object?, Failure>>(),
            );
            await scene.garage();
            await scene.pumpFor(const Duration(seconds: 3));
            expect(find.text(l10n.p2pRobotUnknownTitle), findsOneWidget);
            expect(
              find.text(l10n.p2pRobotUnknownInProgressLine),
              findsOneWidget,
            );
            expect(scene.tone, AmountRowTone.alert);
            final retry = find.text(l10n.p2pCommonRetry);
            expect(retry, findsOneWidget);
            await tester.ensureVisible(retry);
            await tester.tap(retry);
            await scene.pumpFor(const Duration(seconds: 2));
            expect(scene.tone, AmountRowTone.alert);
            expect(find.text(l10n.p2pCommonRetry), findsOneWidget);
            expect(scene.received().keys, ['temple']);
            expect(scene.robots.firstContacts, isEmpty);
            await scene.close();
          },
        );
      },
    );
  }
}

/// Runs [run] under the test's fake clock, pumping frames until it ends.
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

/// [text] in the robot panel: since #364 the Garage Key card of a key selected by default says « Reading your robots' backup… » too, until the reading ends.
Finder _inPanel(String text) => find.descendant(
  of: find.byType(RobotCoordinatorPanel),
  matching: find.text(text),
);
