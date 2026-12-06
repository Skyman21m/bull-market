import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/repositories/garage_key_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/usecases/import_garage_key_usecase.dart';
import 'package:p2p/src/presentation/garage_cubit.dart';
import 'package:p2p/src/presentation/garage_state.dart';
import 'package:p2p/src/presentation/robot_coordinator_cubit.dart';
import 'package:p2p/src/ui/garage/garage_profile.dart';
import 'package:p2p/src/ui/garage/robot_coordinator_panel.dart';
import 'package:p2p/testing.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show GarageKeySlot, Secrets;
import 'package:secrets/testing.dart';

import 'support/fakes.dart' show FakeTransport;
import 'support/garage_words.dart';
import 'support/harness.dart';
import 'support/note_relays.dart';
import 'support/robot_coordinators.dart';

/// A reinstall, on the app's real composition (#81, design note `docs/design/garage-key-from-the-words.md` § 4, « What a link does on a device », the second half of step 5): `P2pFeature().route` over `setUpP2pForTesting`, relays and coordinators played in memory (never real ones), the keys of the public test phrase « abandon ×11 about » derived by the real package and an external key of fixed test bytes in the vault.
///
/// The relays hold the note of a first installation: robot 0 of key 0 with a trade in progress at temple, robot 1 of key 0 with a trade ended at lake, and robot 3 of the external key at bazaar. After the first showing of the P2P tab, the three bindings are written again before any request; the robot in progress is read at temple, and there only, in the background; the Garage shows « Active order #N » and « Last order #N » at the right coordinators; each coordinator receives the requests of its own robot only.
const _net = RobosatsNetwork.mainnet;

/// The `no_screenshot` plugin behind the Garage's `PrivacyScreen`.
const _privacyChannel = MethodChannel('com.flutterplaza.no_screenshot_methods');

/// The coordinators played in memory: a robot's request goes to [robots] when it is one of the test's, every other robot's request is answered as unknown and kept; the anonymous requests (the book, the information) go to an empty book.
final class _Coordinators implements CoordinatorTransport {
  FakeRobotCoordinators? robots;
  final FakeTransport rest = FakeTransport(network: _net);

  /// Every robot request, in order: the coordinator's onion host and the robot.
  final List<(String, RobotSessionKey)> robotRequests = [];

  @override
  Future<Result<CoordinatorResponse, CoordinatorTransportFailure>> send(
    CoordinatorRequest request,
  ) async {
    final robot = request.robot;
    if (robot == null) return rest.send(request);
    robotRequests.add((request.url.host, robot));
    final known = robots;
    if (known == null) return Ok(_unknown());
    try {
      return await known.send(request);
    } on StateError {
      // A robot the test does not know: never one this scenario sends.
      return Ok(_unknown());
    }
  }

  static CoordinatorResponse _unknown() => CoordinatorResponse(
    statusCode: 400,
    headers: const {'content-type': 'application/json'},
    body: utf8.encode(jsonEncode({'error_code': 7001, 'bad_request': 'no'})),
  );
}

void main() {
  testWidgets(
    'a reinstall: the three bindings are back before any request, every robot is read at its own coordinator only, its last order with it (#365), and the Garage shows its active and last orders at the right coordinators',
    (tester) async {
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
      Coordinator coordinator(String alias) =>
          Federation.robosats.byAlias(alias) ?? (throw StateError(alias));
      WordsNoteCoordinator tagOf(String alias) {
        final identity =
            CoordinatorIdentity.of(coordinator(alias), _net) ??
            (throw StateError('a coordinator without an onion address'));
        return WordsNoteCoordinator.ofIdentity(
          network: _net,
          alias: identity.alias,
          onion: identity.onion,
          nodeKeys: identity.nodeKeys,
          nostrKey: identity.nostrKey,
        );
      }

      // The external key: fixed test bytes 0x41 to 0x60, not a key anyone uses.
      final externalBytes = Uint8List.fromList(
        List<int>.generate(32, (i) => i + 0x41),
      );
      final externalKey = NetworkGarageKey(_net, switch (GarageKey.fromBytes(
        externalBytes,
      )) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      });
      final externalFingerprint = switch (externalKey.fingerprint) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };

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
            coordinators: [tagOf('temple'), tagOf('lake'), tagOf('bazaar')],
            links: [
              WordsNoteLink.internal(0, 0, tagOf('temple'), open: true),
              WordsNoteLink.internal(0, 1, tagOf('lake')),
              WordsNoteLink.external(
                externalFingerprint.hex,
                3,
                tagOf('bazaar'),
              ),
            ],
          ),
          now: now.subtract(const Duration(days: 2)),
          random: Random(5),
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
      final database = locator<P2pDatabase>();
      // The Garage of the first opening on key 0 of the words, then the external key put back in the vault, as « Import an external Garage Key » does: key 0 stays the key shown.
      expect(
        await _wait(tester, () => locator<GarageKeyRepository>().keyring(_net)),
        isA<Ok<Object?, Failure>>(),
      );
      expect(
        await _wait(
          tester,
          () => vault.import(slot: GarageKeySlot.mainnet, bytes: externalBytes),
        ),
        isA<Ok<Object?, Failure>>(),
      );
      final key0 = switch (await _wait(
        tester,
        () => locator<GarageKeyRepository>().derived(_net, 0),
      )) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };
      NetworkRobot robotOf(NetworkGarageKey key, int index) =>
          switch (key.firstUsableRobot(index)) {
            Ok(:final value) when value.accountIndex == index => value,
            _ => throw StateError('no robot $index'),
          };
      final inProgress = robotOf(key0, 0);
      final ended = robotOf(key0, 1);
      final ofExternal = robotOf(externalKey, 3);
      final robots = FakeRobotCoordinators([
        for (var i = 0; i < 4; i++) robotOf(key0, i).identity,
        for (var i = 0; i < 4; i++) robotOf(externalKey, i).identity,
      ]);
      await tester.runAsync(() async {
        for (final (robot, alias, fields) in [
          (inProgress, 'temple', {'active_order_id': 4242}),
          (ended, 'lake', {'last_order_id': 1717}),
          (ofExternal, 'bazaar', {'last_order_id': 99}),
        ]) {
          final pair = pairOf(robot.identity);
          pairs[robot.identity.hashId] = pair;
          robots.keepFor(robot.identity, alias, _net, pair);
          robots.fields[robot.identity.sessionKey] = fields;
        }
      });
      transport.robots = robots;
      final names = {
        inProgress.identity.sessionKey: 'robot 0',
        ended.identity.sessionKey: 'robot 1',
        robotOf(key0, 2).identity.sessionKey: 'robot 2',
        ofExternal.identity.sessionKey: 'external robot 3',
      };
      final byHost = {
        for (final listed in Federation.robosats.on(_net))
          FakeRobotCoordinators.hostOf(listed.shortAlias, _net):
              listed.shortAlias,
      };
      Map<String, List<String>> received() {
        final sent = <String, List<String>>{};
        for (final (host, robot) in transport.robotRequests) {
          sent
              .putIfAbsent(byHost[host] ?? host, () => [])
              .add(names[robot] ?? 'another robot');
        }
        return sent;
      }

      Future<List<(int, String, String, String)>> bindings() async => [
        for (final row in await _wait(
          tester,
          () => database
              .customSelect(
                'SELECT key_fingerprint, robot_index, coordinator_alias, '
                'provenance FROM robot_bindings ORDER BY coordinator_alias',
              )
              .get(),
        ))
          (
            row.read<int>('robot_index'),
            row.read<String>('coordinator_alias'),
            row.read<String>('provenance'),
            row.read<String>('key_fingerprint') == externalFingerprint.hex
                ? 'external'
                : 'key 0',
          ),
      ];

      // The first showing of the P2P tab: the note is read, its links act.
      final router = GoRouter(
        initialLocation: P2pFeature.path,
        routes: [const P2pFeature().route(locator, network: (_) => _net)],
      );
      await tester.pumpWidget(routerHarness(router));
      var bound = await bindings();
      for (var i = 0; i < 200 && bound.length < 3; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        bound = await bindings();
      }
      // The three bindings are back, before any request of any robot.
      expect(bound, [
        (3, 'bazaar', 'acknowledged', 'external'),
        (1, 'lake', 'acknowledged', 'key 0'),
        (0, 'temple', 'acknowledged', 'key 0'),
      ]);
      expect(received(), isEmpty);
      final produced = await _wait(
        tester,
        () => database
            .customSelect(
              'SELECT count(*) AS n FROM words_note_links '
              'WHERE produced_binding = 1',
            )
            .getSingle(),
      );
      expect(produced.read<int>('n'), 3);

      // Every robot bound again is read in the background at its own coordinator, one at a time, each after its wait (20 s and a share of 40 s), and there only (#365): the robot in progress alone; the two others with their last order right after, which neither coordinator has, so nothing is recorded.
      for (var robot = 0; robot < 3; robot++) {
        await tester.pump(const Duration(seconds: 41));
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }
      expect(received(), {
        'temple': ['robot 0'],
        'lake': ['robot 1', 'robot 1'],
        'bazaar': ['external robot 3', 'external robot 3'],
      });

      // The Garage, on key 0: robot 1 and robot 0, as on a device that kept its records.
      await tester.tap(find.text('Garage'));
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pump(const Duration(seconds: 6));
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      int shown() => switch (BlocProvider.of<GarageCubit>(
        tester.element(find.byType(GarageProfile, skipOffstage: false)),
      ).state) {
        GarageWithKey(:final robot) => robot.index,
        final other => throw StateError('$other'),
      };
      Future<void> moveTo(int index) async {
        for (var i = 0; i < 8 && shown() != index; i++) {
          await tester.tap(
            find.byTooltip(
              shown() > index ? 'Previous account' : 'Next account',
            ),
          );
          for (var j = 0; j < 30; j++) {
            await tester.pump(const Duration(milliseconds: 100));
          }
        }
        expect(shown(), index);
      }

      await moveTo(1);
      expect(find.text('Last order #1717'), findsOneWidget);
      expect(find.text(coordinator('lake').longAlias), findsWidgets);
      await moveTo(0);
      expect(find.text('Active order #4242'), findsOneWidget);
      expect(find.text(coordinator('temple').longAlias), findsWidgets);

      // Each coordinator received its own robot only, and no robot was created anywhere.
      // (robot 0 is read at temple each time the Garage shows it, as the official client reads its robots at each display.)
      expect(received().keys, unorderedEquals(['temple', 'lake', 'bazaar']));
      expect(received()['temple'], everyElement('robot 0'));
      expect(received()['lake'], everyElement('robot 1'));
      expect(received()['bazaar'], everyElement('external robot 3'));
      expect(robots.firstContacts, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 61));
    },
  );

  testWidgets(
    'the Garage opened at once, while the note is read: « Reading your robots\' backup… » and no « Select Host », a put asked meanwhile sends nothing; the panel follows the binding; the external key imported after the reading is bound at once, with no relay read',
    (tester) async {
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
      Coordinator coordinator(String alias) =>
          Federation.robosats.byAlias(alias) ?? (throw StateError(alias));
      WordsNoteCoordinator tagOf(String alias) {
        final identity =
            CoordinatorIdentity.of(coordinator(alias), _net) ??
            (throw StateError('a coordinator without an onion address'));
        return WordsNoteCoordinator.ofIdentity(
          network: _net,
          alias: identity.alias,
          onion: identity.onion,
          nodeKeys: identity.nodeKeys,
          nostrKey: identity.nostrKey,
        );
      }

      // The external key: the public example « abandon ×11 about », key 0 of testnet, pasted into the mainnet slot after the reinstall (never a wallet's).
      final externalKey = NetworkGarageKey(_net, switch (GarageKey.parse(
        abandonTestnet0,
      )) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      });
      final externalFingerprint = switch (externalKey.fingerprint) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };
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
            coordinators: [tagOf('temple'), tagOf('bazaar')],
            links: [
              WordsNoteLink.internal(0, 0, tagOf('temple'), open: true),
              WordsNoteLink.external(
                externalFingerprint.hex,
                3,
                tagOf('bazaar'),
              ),
            ],
          ),
          now: now.subtract(const Duration(days: 2)),
          random: Random(6),
        );
        for (final relay in noteRelays) {
          relays.on(relay).add(eventOf(note));
          // Over Tor, a relay answers after some seconds.
          relays.answers[relay] = (stored, filters) async {
            await Future<void>.delayed(const Duration(seconds: 15));
            return NostrRelayRead(
              events: FakeNoteRelays.matching(stored, filters),
              complete: true,
              label: 'answered',
            );
          };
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
      final database = locator<P2pDatabase>();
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
      NetworkRobot robotOf(NetworkGarageKey key, int index) =>
          switch (key.firstUsableRobot(index)) {
            Ok(:final value) when value.accountIndex == index => value,
            _ => throw StateError('no robot $index'),
          };
      final inProgress = robotOf(key0, 0);
      final ofExternal = robotOf(externalKey, 3);
      final robots = FakeRobotCoordinators([
        for (var i = 0; i < 4; i++) robotOf(key0, i).identity,
        for (var i = 0; i < 4; i++) robotOf(externalKey, i).identity,
      ]);
      await tester.runAsync(() async {
        for (final (robot, alias, fields) in [
          (inProgress, 'temple', {'active_order_id': 4242}),
          (ofExternal, 'bazaar', {'last_order_id': 99}),
        ]) {
          final pair = pairOf(robot.identity);
          pairs[robot.identity.hashId] = pair;
          robots.keepFor(robot.identity, alias, _net, pair);
          robots.fields[robot.identity.sessionKey] = fields;
        }
      });
      transport.robots = robots;
      final byHost = {
        for (final listed in Federation.robosats.on(_net))
          FakeRobotCoordinators.hostOf(listed.shortAlias, _net):
              listed.shortAlias,
      };
      Set<String> coordinatorsReached() => {
        for (final (host, _) in transport.robotRequests) byHost[host] ?? host,
      };
      Future<List<(int, String)>> bindings() async => [
        for (final row in await _wait(
          tester,
          () => database
              .customSelect(
                'SELECT robot_index, coordinator_alias FROM robot_bindings '
                'ORDER BY coordinator_alias',
              )
              .get(),
        ))
          (row.read<int>('robot_index'), row.read<String>('coordinator_alias')),
      ];
      Future<void> pumpFor(Duration duration) async {
        final steps = duration.inMilliseconds ~/ 100;
        for (var i = 0; i < steps; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      // The tab, then the Garage at once: the relays have not answered yet.
      final router = GoRouter(
        initialLocation: P2pFeature.path,
        routes: [const P2pFeature().route(locator, network: (_) => _net)],
      );
      await tester.pumpWidget(routerHarness(router));
      await pumpFor(const Duration(seconds: 1));
      await tester.tap(find.text('Garage'));
      // The vault's empty slot of the external key is settled with its whole budget.
      await pumpFor(const Duration(seconds: 8));
      int shown() => switch (BlocProvider.of<GarageCubit>(
        tester.element(find.byType(GarageProfile, skipOffstage: false)),
      ).state) {
        GarageWithKey(:final robot) => robot.index,
        final other => throw StateError('$other'),
      };
      expect(shown(), 0);
      // While the note is read, robot 0 says so, with a bar and no « Select Host » (#345).
      expect(_inPanel("Reading your robots' backup…"), findsOneWidget);
      expect(find.text('No coordinator knows this robot yet.'), findsNothing);
      expect(find.text('Select Host'), findsNothing);
      // A put asked of the panel meanwhile, as « Select Host », lake, « Continue » asked it before #345: ignored, nothing sent (the put's own wait for the note stays, `words_note_bindings_test.dart`, P6).
      final panel = BlocProvider.of<RobotCoordinatorCubit>(
        tester.element(find.byType(RobotCoordinatorPanel)),
      );
      Future<int> linksKept() async => (await _wait(
        tester,
        () => database
            .customSelect('SELECT count(*) AS n FROM words_note_links')
            .getSingle(),
      )).read<int>('n');
      // The note is not read yet.
      expect(await linksKept(), 0);
      unawaited(panel.putOn(coordinator('lake')));
      await pumpFor(const Duration(seconds: 1));
      expect(find.text('Building your robot!'), findsNothing);
      expect(transport.robotRequests, isEmpty);
      // The relays answer: robot 0 is temple's.
      var waited = 0;
      while (waited < 60 && (await bindings()).isEmpty) {
        await pumpFor(const Duration(seconds: 1));
        waited++;
      }
      expect(waited, lessThan(40));
      await pumpFor(const Duration(seconds: 2));
      expect(await bindings(), [(0, 'temple')]);
      expect(coordinatorsReached(), isNot(contains('lake')));
      expect(robots.firstContacts, isEmpty);
      // The panel followed the pass that bound robot 0: its coordinator, read there, and its order.
      expect(find.text('Active order #4242'), findsOneWidget);
      expect(find.text('Temple of Sats'), findsWidgets);
      expect(_inPanel("Reading your robots' backup…"), findsNothing);
      // The reading ended: nowhere on the screen, the Garage Key card included (#364).
      expect(find.text("Reading your robots' backup…"), findsNothing);

      // The external key imported after the reading, as after a reinstall: its robot 3 is bound at once to bazaar, no relay read again.
      final reads = relays.reads.length;
      expect(
        await _wait(
          tester,
          () => locator<ImportGarageKeyUsecase>().execute(
            _net,
            text: abandonTestnet0,
          ),
        ),
        isA<Ok<Object?, Failure>>(),
      );
      await pumpFor(const Duration(seconds: 2));
      expect(await bindings(), [(3, 'bazaar'), (0, 'temple')]);
      expect(relays.reads.length, reads);

      // The background read of robot 0, at temple only; nothing ever reached lake or created a robot.
      await pumpFor(const Duration(seconds: 45));
      expect(coordinatorsReached(), {'temple'});
      expect(robots.firstContacts, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 61));
    },
  );

  testWidgets(
    'one relay slow (five answer at 15 s, one at 90 s), the Garage opened at once: the links act as soon as the majority answered, and the panel shows the order then, not after the slow relay',
    (tester) async {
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
      Coordinator coordinator(String alias) =>
          Federation.robosats.byAlias(alias) ?? (throw StateError(alias));
      WordsNoteCoordinator tagOf(String alias) {
        final identity =
            CoordinatorIdentity.of(coordinator(alias), _net) ??
            (throw StateError('a coordinator without an onion address'));
        return WordsNoteCoordinator.ofIdentity(
          network: _net,
          alias: identity.alias,
          onion: identity.onion,
          nodeKeys: identity.nodeKeys,
          nostrKey: identity.nostrKey,
        );
      }

      // The external key: the public example « abandon ×11 about », key 0 of testnet, pasted into the mainnet slot after the reinstall (never a wallet's).
      final externalKey = NetworkGarageKey(_net, switch (GarageKey.parse(
        abandonTestnet0,
      )) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      });
      final externalFingerprint = switch (externalKey.fingerprint) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };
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
            coordinators: [tagOf('temple'), tagOf('bazaar')],
            links: [
              WordsNoteLink.internal(0, 0, tagOf('temple'), open: true),
              WordsNoteLink.external(
                externalFingerprint.hex,
                3,
                tagOf('bazaar'),
              ),
            ],
          ),
          now: now.subtract(const Duration(days: 2)),
          random: Random(6),
        );
        for (final (i, relay) in noteRelays.indexed) {
          relays.on(relay).add(eventOf(note));
          // Over Tor, five relays answer after 15 s, the last one after 90 s.
          relays.answers[relay] = (stored, filters) async {
            await Future<void>.delayed(Duration(seconds: i < 5 ? 15 : 90));
            return NostrRelayRead(
              events: FakeNoteRelays.matching(stored, filters),
              complete: true,
              label: 'answered',
            );
          };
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
      final database = locator<P2pDatabase>();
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
      NetworkRobot robotOf(NetworkGarageKey key, int index) =>
          switch (key.firstUsableRobot(index)) {
            Ok(:final value) when value.accountIndex == index => value,
            _ => throw StateError('no robot $index'),
          };
      final inProgress = robotOf(key0, 0);
      final ofExternal = robotOf(externalKey, 3);
      final robots = FakeRobotCoordinators([
        for (var i = 0; i < 4; i++) robotOf(key0, i).identity,
        for (var i = 0; i < 4; i++) robotOf(externalKey, i).identity,
      ]);
      await tester.runAsync(() async {
        for (final (robot, alias, fields) in [
          (inProgress, 'temple', {'active_order_id': 4242}),
          (ofExternal, 'bazaar', {'last_order_id': 99}),
        ]) {
          final pair = pairOf(robot.identity);
          pairs[robot.identity.hashId] = pair;
          robots.keepFor(robot.identity, alias, _net, pair);
          robots.fields[robot.identity.sessionKey] = fields;
        }
      });
      transport.robots = robots;
      final byHost = {
        for (final listed in Federation.robosats.on(_net))
          FakeRobotCoordinators.hostOf(listed.shortAlias, _net):
              listed.shortAlias,
      };
      Set<String> coordinatorsReached() => {
        for (final (host, _) in transport.robotRequests) byHost[host] ?? host,
      };
      Future<List<(int, String)>> bindings() async => [
        for (final row in await _wait(
          tester,
          () => database
              .customSelect(
                'SELECT robot_index, coordinator_alias FROM robot_bindings '
                'ORDER BY coordinator_alias',
              )
              .get(),
        ))
          (row.read<int>('robot_index'), row.read<String>('coordinator_alias')),
      ];
      Future<void> pumpFor(Duration duration) async {
        final steps = duration.inMilliseconds ~/ 100;
        for (var i = 0; i < steps; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      // The tab, then the Garage at once.
      final router = GoRouter(
        initialLocation: P2pFeature.path,
        routes: [const P2pFeature().route(locator, network: (_) => _net)],
      );
      await tester.pumpWidget(routerHarness(router));
      await pumpFor(const Duration(seconds: 1));
      await tester.tap(find.text('Garage'));
      await pumpFor(const Duration(seconds: 8));
      expect(_inPanel("Reading your robots' backup…"), findsOneWidget);
      // The majority answers at 15 s: the links act then, and the panel follows.
      var waited = 0;
      while (waited < 60 &&
          find.text('Active order #4242').evaluate().isEmpty) {
        await pumpFor(const Duration(seconds: 1));
        waited++;
      }
      // About 9 s in when the Garage showed; the order is there well before the slow relay's 90 s.
      expect(waited, lessThan(25));
      expect(find.text('Temple of Sats'), findsWidgets);
      expect(await bindings(), [(0, 'temple')]);
      // The slow relay answers, the reading ends, its links act again: nothing changes, nothing else is reached.
      await pumpFor(const Duration(seconds: 90));
      expect(await bindings(), [(0, 'temple')]);
      expect(coordinatorsReached(), {'temple'});
      expect(robots.firstContacts, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 61));
    },
  );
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
