import 'dart:async';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/domain/garage_opening.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/opening_robot_lookup.dart';
import 'package:p2p/src/domain/p2p_tor_state.dart';
import 'package:p2p/src/domain/repositories/words_note_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/robot_lookup_memory.dart';
import 'package:p2p/src/domain/usecases/look_up_robot_usecase.dart';
import 'package:p2p/src/domain/words_note_links.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:test/test.dart';

import 'support/note_relays.dart';
import 'support/robot_coordinators.dart';
import 'support/words_note_device.dart';

/// The robot the Garage would open on, looked up at every coordinator at the first showing of the P2P tab of a network in the run, without the Garage (#360, its second pull request), on the feature's real database, repositories and lookup, against coordinators played in memory (never real ones) whose requests are counted per coordinator and header.
///
/// Two seconds after the tab, once per network and run; never while the note of the words is read, nor before Tor is ready; nothing for a robot reserved by a take meanwhile, nor for the robot the next trade of a key the device knows would take; testnet's two coordinators.
///
/// Keys: fixed test bytes standing for internal Garage Key 0 of the words, never a wallet's.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  const network = RobosatsNetwork.mainnet;
  final now = DateTime.utc(2026, 12, 3, 18);

  GarageKey keyOf(int first) => switch (GarageKey.fromBytes(
    Uint8List.fromList(List<int>.generate(32, (i) => i + first)),
  )) {
    Ok(:final value) => value,
    Err(:final failure) => throw StateError('$failure'),
  };
  final internalKey = NetworkGarageKey(network, keyOf(1));
  final externalKey = NetworkGarageKey(network, keyOf(0x41));
  NetworkRobot robotAt(int index, {NetworkGarageKey? key}) =>
      switch ((key ?? internalKey).firstUsableRobot(index)) {
        Ok(:final value) when value.accountIndex == index => value,
        _ => throw StateError('no robot $index'),
      };
  Coordinator coordinator(String alias) =>
      Federation.robosats.byAlias(alias) ?? (throw StateError(alias));
  CoordinatorIdentity identityOf(String alias) =>
      CoordinatorIdentity.of(coordinator(alias), network) ??
      (throw StateError('no onion'));
  String hostOf(String alias, {RobosatsNetwork on = network}) =>
      FakeRobotCoordinators.hostOf(alias, on);

  late FakeRobotCoordinators coordinators;
  final devices = <WordsNoteDevice>[];
  // The page of the tab that shows it.
  final page = Object();

  setUp(() {
    coordinators = FakeRobotCoordinators([
      for (var i = 0; i < 4; i++) robotAt(i).identity,
    ]);
  });

  tearDown(() async {
    for (final device in devices) {
      await device.database.close();
    }
    devices.clear();
  });

  /// The requests each coordinator received, by alias, each `short` (the short header) or `long` (a key pair).
  Map<String, List<String>> received({RobosatsNetwork on = network}) {
    final byHost = {
      for (final listed in Federation.robosats.on(on))
        hostOf(listed.shortAlias, on: on): listed.shortAlias,
    };
    final sent = <String, List<String>>{};
    for (final request in coordinators.requests) {
      final parts = (request.headers['Authorization'] ?? '').split(' | ');
      sent
          .putIfAbsent(byHost[request.url.host] ?? '?', () => [])
          .add(parts.length == 1 ? 'short' : 'long');
    }
    return sent;
  }

  Map<String, List<String>> everyone({RobosatsNetwork on = network}) => {
    for (final listed in Federation.robosats.on(on))
      listed.shortAlias: ['short'],
  };

  Future<WordsNoteDevice> device() async {
    final phone = await WordsNoteDevice(
      P2pDatabase.forTesting(NativeDatabase.memory()),
      coordinators,
      FakeNoteRelays(),
      const {},
      () => throw StateError('no note in this test'),
      now: () => now,
      internalKey: internalKey,
      externalKey: externalKey,
      delay: (_) => Completer<void>().future,
    ).withInternalKey();
    devices.add(phone);
    return phone;
  }

  /// The opening lookup of [phone], over [key] as the key of new trades and no trade records; [waits] records each wait it asks and lets it end when the test says.
  ({OpeningRobotLookup opening, List<(Duration, Completer<void>)> waits})
  openingOf(
    WordsNoteDevice phone, {
    NetworkGarageKey? key,
    Future<void>? Function(RobosatsNetwork network)? noteReading,
    Stream<P2pTorReport> Function()? torReports,
    RobotLookupMemory? memory,
    RobotSlot? noted,
  }) {
    final waits = <(Duration, Completer<void>)>[];
    final lookupMemory = memory ?? RobotLookupMemory();
    final opening = OpeningRobotLookup(
      keyForNewTrade: (network) async => Ok(key ?? internalKey),
      records: (key) => Stream.value(
        Ok(
          GarageRecords(
            inProgress: const [],
            closed: const [],
            fresh: null,
            noted: noted,
          ),
        ),
      ),
      navigation: GarageNavigation(),
      lookUp: () => LookUpRobotUsecase(
        phone.fetch,
        phone.bindingsRepository,
        phone.limiter,
        Federation.robosats,
        lookupMemory,
        standing: phone.records.newTradeStandingOf,
        clock: () => now,
      ),
      noteWait: const Duration(seconds: 40),
      noteReading: noteReading,
      torReports: torReports,
      delay: (wait) {
        final done = Completer<void>();
        waits.add((wait, done));
        return done.future;
      },
    );
    return (opening: opening, waits: waits);
  }

  test(
    'a fresh install: two seconds after the tab, robot 0 of key 0 is looked up at the six coordinators, short header only; a second showing of the tab, and of the other network\'s, asks nothing more of mainnet',
    () async {
      final phone = await device();
      final (:opening, :waits) = openingOf(phone);
      opening.opened(network, page);
      await pumpEventQueue(times: 200);
      expect(waits.single.$1, OpeningRobotLookup.lookupAfter);
      expect(coordinators.requests, isEmpty, reason: 'before two seconds');
      waits.single.$2.complete();
      await pumpEventQueue(times: 400);
      expect(received(), everyone());
      for (final request in coordinators.requests) {
        expect(request.robot, robotAt(0).identity.sessionKey);
      }
      // Shown again: no second wait, no second lookup.
      opening.opened(network, page);
      opening.opened(network, page);
      await pumpEventQueue(times: 200);
      expect(waits, hasLength(1));
      expect(received(), everyone());
      expect(await phone.bindingRows(), isEmpty);
      expect(coordinators.firstContacts, isEmpty);
    },
  );

  test(
    'the tab left before its two seconds: nothing is looked up; shown again, it waits its own two seconds, then the six requests, once (review of PR 366, C1)',
    () async {
      final phone = await device();
      final (:opening, :waits) = openingOf(phone);
      opening.opened(network, page);
      await pumpEventQueue(times: 50);
      opening.left(network, page);
      waits.single.$2.complete();
      await pumpEventQueue(times: 400);
      expect(coordinators.requests, isEmpty);
      // Shown again: a new wait.
      opening.opened(network, page);
      await pumpEventQueue(times: 50);
      expect(waits, hasLength(2));
      waits.last.$2.complete();
      await pumpEventQueue(times: 400);
      expect(received(), everyone());
      // Left and shown again after the lookup: nothing more.
      opening.left(network, page);
      opening.opened(network, page);
      await pumpEventQueue(times: 200);
      expect(waits, hasLength(2));
      expect(received(), everyone());
    },
  );

  test(
    'a page that leaves after the next page showed the tab leaves the next one\'s showing alone: the lookup goes two seconds after the next page showed it, once (review of PR 366, C2)',
    () async {
      final phone = await device();
      final (:opening, :waits) = openingOf(phone);
      final before = Object();
      final next = Object();
      opening.opened(network, before);
      await pumpEventQueue(times: 50);
      // The next page is built before the page leaving is destroyed.
      opening.opened(network, next);
      opening.opened(network, next);
      opening.left(network, before);
      await pumpEventQueue(times: 50);
      expect(waits, hasLength(2));
      // The leaving page's two seconds end: nothing, its showing was replaced.
      waits.first.$2.complete();
      await pumpEventQueue(times: 400);
      expect(coordinators.requests, isEmpty);
      // The next page's two seconds end: the lookup, once.
      waits.last.$2.complete();
      await pumpEventQueue(times: 400);
      expect(received(), everyone());
      opening.left(network, next);
      opening.opened(network, before);
      await pumpEventQueue(times: 200);
      expect(waits, hasLength(2));
      expect(received(), everyone());
    },
  );

  test(
    'the robot the Garage would open on: the robot the key\'s RoboSats note names (robot 2), it alone (review of PR 366, R1)',
    () async {
      final phone = await device();
      final fingerprint = switch (internalKey.fingerprint) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };
      final (:opening, :waits) = openingOf(
        phone,
        noted: RobotSlot(network, fingerprint, 2),
      );
      opening.opened(network, page);
      await pumpEventQueue(times: 200);
      waits.single.$2.complete();
      await pumpEventQueue(times: 400);
      expect(received(), everyone());
      for (final request in coordinators.requests) {
        expect(request.robot, robotAt(2).identity.sessionKey);
      }
    },
  );

  test(
    'an internal Garage Key above 0 selected: its robot 0 is looked up, never key 0\'s (review of PR 366, R1)',
    () async {
      final key1 = NetworkGarageKey(network, keyOf(0x21));
      final robot = robotAt(0, key: key1);
      coordinators = FakeRobotCoordinators([
        robot.identity,
        robotAt(0).identity,
      ]);
      final phone = await device();
      final (:opening, :waits) = openingOf(phone, key: key1);
      opening.opened(network, page);
      await pumpEventQueue(times: 200);
      waits.single.$2.complete();
      await pumpEventQueue(times: 400);
      expect(received(), everyone());
      for (final request in coordinators.requests) {
        expect(request.robot, robot.identity.sessionKey);
      }
    },
  );

  test('one coordinator knows robot 0: bound there, acknowledged', () async {
    final pair = pairOf(robotAt(0).identity);
    coordinators.keepFor(robotAt(0).identity, 'temple', network, pair);
    final phone = await WordsNoteDevice(
      P2pDatabase.forTesting(NativeDatabase.memory()),
      coordinators,
      FakeNoteRelays(),
      {robotAt(0).identity.hashId: pair},
      () => throw StateError('no note in this test'),
      now: () => now,
      internalKey: internalKey,
      externalKey: externalKey,
      delay: (_) => Completer<void>().future,
    ).withInternalKey();
    devices.add(phone);
    final (:opening, :waits) = openingOf(phone);
    opening.opened(network, page);
    await pumpEventQueue(times: 200);
    waits.single.$2.complete();
    await pumpEventQueue(times: 600);
    expect(received(), everyone());
    expect(await phone.bindingRows(), [(0, 'temple', 'acknowledged')]);
  });

  test(
    'a take that reserves robot 0 before the lookup starts wins: nothing is sent',
    () async {
      final phone = await device();
      final (:opening, :waits) = openingOf(phone);
      opening.opened(network, page);
      await pumpEventQueue(times: 200);
      await phone.reserve(robotAt(0), identityOf('temple'));
      waits.single.$2.complete();
      await pumpEventQueue(times: 400);
      expect(coordinators.requests, isEmpty);
      expect(await phone.bindingRows(), [(0, 'temple', 'generated')]);
    },
  );

  test(
    'the robot the next trade of a key the device knows would take is asked of nobody',
    () async {
      final phone = await device();
      // Robot 1 reserved: the device knows the key; the Garage opens on robot 0, the robot of the next trade.
      await phone.reserve(robotAt(1), identityOf('temple'));
      final (:opening, :waits) = openingOf(phone);
      opening.opened(network, page);
      await pumpEventQueue(times: 200);
      waits.single.$2.complete();
      await pumpEventQueue(times: 400);
      expect(coordinators.requests, isEmpty);
    },
  );

  test(
    'while the note of the words is read, nothing is sent; once it is, the lookup goes',
    () async {
      final phone = await device();
      final reading = Completer<void>();
      final (:opening, :waits) = openingOf(
        phone,
        noteReading: (_) => reading.isCompleted ? null : reading.future,
      );
      opening.opened(network, page);
      await pumpEventQueue(times: 200);
      waits.single.$2.complete();
      await pumpEventQueue(times: 400);
      expect(coordinators.requests, isEmpty);
      reading.complete();
      await pumpEventQueue(times: 400);
      expect(received(), everyone());
    },
  );

  test(
    'before Tor is ready, nothing is sent; once it is, the lookup goes',
    () async {
      final phone = await device();
      final tor = StreamController<P2pTorReport>.broadcast();
      addTearDown(tor.close);
      final (:opening, :waits) = openingOf(phone, torReports: () => tor.stream);
      opening.opened(network, page);
      await pumpEventQueue(times: 200);
      waits.single.$2.complete();
      await pumpEventQueue(times: 400);
      expect(coordinators.requests, isEmpty);
      tor.add(P2pTorReport(P2pTorState.ready));
      await pumpEventQueue(times: 400);
      expect(received(), everyone());
    },
  );

  test('on testnet: its two coordinators, one request each', () async {
    final testnetKey = NetworkGarageKey(RobosatsNetwork.testnet, keyOf(1));
    coordinators = FakeRobotCoordinators([
      robotAt(0, key: testnetKey).identity,
    ]);
    final phone = await device();
    final (:opening, :waits) = openingOf(phone, key: testnetKey);
    opening.opened(RobosatsNetwork.testnet, page);
    await pumpEventQueue(times: 200);
    waits.single.$2.complete();
    await pumpEventQueue(times: 400);
    expect(
      received(on: RobosatsNetwork.testnet),
      everyone(on: RobosatsNetwork.testnet),
    );
    expect(received(on: RobosatsNetwork.testnet), hasLength(2));
  });

  test(
    'a robot a link names is asked of nobody, and nothing is kept for it',
    () async {
      final phone = await device();
      final tag =
          WordsNoteLinks.tagOf(identityOf('lake')) ??
          (throw StateError('no tag'));
      await phone.recordLinks([
        WordsNoteLinkRead(
          WordsNoteLink(key: '0', robot: 0, handle: tag.handle),
          tag,
        ),
      ]);
      final memory = RobotLookupMemory();
      final (:opening, :waits) = openingOf(phone, memory: memory);
      opening.opened(network, page);
      await pumpEventQueue(times: 200);
      waits.single.$2.complete();
      await pumpEventQueue(times: 400);
      expect(coordinators.requests, isEmpty);
      expect(memory.answersOf(robotAt(0).slot), isEmpty);
    },
  );
}
