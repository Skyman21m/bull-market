import 'dart:async';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:p2p/src/domain/repositories/robot_binding_repository.dart';
import 'package:p2p/src/domain/repositories/words_note_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/robot_lookup_memory.dart';
import 'package:p2p/src/domain/robot_request_limiter.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/domain/usecases/look_up_robot_usecase.dart';
import 'package:p2p/src/domain/usecases/fetch_robot_usecase.dart';
import 'package:p2p/src/domain/words_note_links.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:test/test.dart';

import 'support/note_relays.dart';
import 'support/robot_coordinators.dart';
import 'support/words_note_device.dart';

/// The lookup of a robot that nothing on the device places, at every coordinator of its network (#360, step 8 of the design note; decided on 2026-12-01 with no button, and on 2026-12-03: as the reference client does), on the feature's real database, repositories and use cases, against coordinators played in memory (never real ones) whose requests are counted per coordinator and header.
///
/// One request with the short header per coordinator of the network, never the long one; the outcomes (none knows the robot, one, one with another silent, several, a pair not proven); the memory of the run; the robots never looked up (bound, reserved, named by a link, the fresh robot of a key the device knows); the guard read again before each request, and the binding refused to a robot reserved or named meanwhile; testnet.
///
/// Keys: fixed test bytes standing for internal Garage Key 0 of the words, never a wallet's.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  const network = RobosatsNetwork.mainnet;
  final now = DateTime.utc(2026, 12, 3, 12);

  GarageKey keyOf(int first) => switch (GarageKey.fromBytes(
    Uint8List.fromList(List<int>.generate(32, (i) => i + first)),
  )) {
    Ok(:final value) => value,
    Err(:final failure) => throw StateError('$failure'),
  };
  // Fixed test bytes 0x01 to 0x20, standing for internal Garage Key 0; 0x41 to 0x60, for an external key the tests do not use.
  final internalKey = NetworkGarageKey(network, keyOf(1));
  final externalKey = NetworkGarageKey(network, keyOf(0x41));
  NetworkRobot robotAt(int index, {NetworkGarageKey? key}) =>
      switch ((key ?? internalKey).firstUsableRobot(index)) {
        Ok(:final value) when value.accountIndex == index => value,
        _ => throw StateError('no robot $index'),
      };
  GarageKeyFingerprint fingerprintOf(NetworkGarageKey key) =>
      switch (key.fingerprint) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };

  Coordinator coordinator(String alias) =>
      Federation.robosats.byAlias(alias) ?? (throw StateError(alias));
  CoordinatorIdentity identityOf(String alias) =>
      CoordinatorIdentity.of(coordinator(alias), network) ??
      (throw StateError('no onion'));
  WordsNoteCoordinator tag(String alias) =>
      WordsNoteLinks.tagOf(identityOf(alias)) ?? (throw StateError('no tag'));
  final mainnetAliases = [
    for (final listed in Federation.robosats.on(network)) listed.shortAlias,
  ];

  late Map<RobotHashId, RobotPgpKey> pairs;
  setUpAll(() {
    // The pairs the coordinators keep, made once: one S2K of 32 MiB each.
    pairs = {
      for (final robot in [robotAt(0), robotAt(1)])
        robot.identity.hashId: pairOf(robot.identity),
    };
  });

  late FakeRobotCoordinators coordinators;
  final devices = <WordsNoteDevice>[];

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

  String hostOf(String alias, {RobosatsNetwork on = network}) =>
      FakeRobotCoordinators.hostOf(alias, on);

  /// The requests each coordinator received, by alias, each as `short` (the short header, no key) or `long` (a first contact, with a key pair).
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

  /// One short request at each coordinator of the network, times [times].
  Map<String, List<String>> everyone({int times = 1}) => {
    for (final alias in mainnetAliases)
      alias: List<String>.filled(times, 'short'),
  };

  /// Robot [index] kept by [alias] with the pair of robot [pairFrom] (its own by default) and [fields] in every answer of that coordinator.
  void keptBy(
    String alias,
    Map<String, Object?> fields, {
    int index = 0,
    int? pairFrom,
  }) {
    final robot = robotAt(index);
    final owner = robotAt(pairFrom ?? index);
    coordinators.keepFor(
      robot.identity,
      alias,
      network,
      pairs[owner.identity.hashId] ?? (throw StateError('no pair')),
    );
    coordinators.kept[(hostOf(alias), robot.identity.sessionKey)]?.addAll(
      fields,
    );
  }

  Future<WordsNoteDevice> device() async {
    final phone = await WordsNoteDevice(
      P2pDatabase.forTesting(NativeDatabase.memory()),
      coordinators,
      FakeNoteRelays(),
      pairs,
      () => throw StateError('no note in this test'),
      now: () => now,
      internalKey: internalKey,
      externalKey: externalKey,
      // No background read: the requests of these tests alone.
      delay: (_) => Completer<void>().future,
    ).withInternalKey();
    devices.add(phone);
    return phone;
  }

  /// The lookup of [phone], over [memory] (one run of the app) and [bindings] when given.
  LookUpRobotUsecase lookUpOf(
    WordsNoteDevice phone,
    RobotLookupMemory memory, {
    RobotBindingRepository? bindings,
  }) => LookUpRobotUsecase(
    bindings == null
        ? phone.fetch
        : FetchRobotUsecase(
            CoordinatorClient(coordinators, clock: () => now),
            bindings,
            PairsByRobot(pairs),
          ),
    bindings ?? phone.bindingsRepository,
    phone.limiter,
    Federation.robosats,
    memory,
    standing: phone.records.newTradeStandingOf,
    clock: () => now,
  );

  /// What each coordinator said, in the list's order: `knows`, `unknown`, or the failure.
  List<(String, String)> said(RobotLookupRead read) => switch (read) {
    RobotLookupAnswered(:final answers) => [
      for (final answer in answers)
        (
          answer.alias,
          answer.knows
              ? 'knows'
              : answer.doesNotKnow
              ? 'unknown'
              : switch (answer.shown) {
                  Ok(value: Err(:final failure)) => '${failure.runtimeType}',
                  Err(:final failure) => '${failure.runtimeType}',
                  Ok(value: Ok()) => 'face',
                },
        ),
    ],
    _ => throw StateError('not answered: $read'),
  };

  group('a robot nothing places', () {
    test(
      'no coordinator knows it: one short request at each of the six, none long, nothing written; the same run asks nobody again, a new run asks all six',
      () async {
        final phone = await device();
        final memory = RobotLookupMemory();
        final seen = <String>[];
        final read = await lookUpOf(phone, memory).execute(
          internalKey,
          robotAt(0),
          onAnswer: (answer) => seen.add(answer.alias),
        );
        expect(read, isA<RobotLookupAnswered>());
        expect((read as RobotLookupAnswered).knowing, 0);
        expect(said(read), [
          for (final alias in mainnetAliases) (alias, 'unknown'),
        ]);
        expect(seen..sort(), [...mainnetAliases]..sort());
        expect(received(), everyone());
        expect(coordinators.firstContacts, isEmpty);
        expect(await phone.bindingRows(), isEmpty);
        // The robot stays free: robot 0 is still the robot of the next trade.
        expect(await phone.inUse(fingerprintOf(internalKey)), isEmpty);
        // The memory of the run: shown again, nobody asked.
        final again = await lookUpOf(
          phone,
          memory,
        ).execute(internalKey, robotAt(0));
        expect(said(again), said(read));
        expect(received(), everyone());
        // A new run of the app, on the same database: all six again, as the official client at each start.
        await lookUpOf(
          phone,
          RobotLookupMemory(),
        ).execute(internalKey, robotAt(0));
        expect(received(), everyone(times: 2));
        expect(coordinators.firstContacts, isEmpty);
      },
    );

    test(
      'one coordinator knows it: bound there once every request answered, provenance acknowledged, never taken by a new trade; the robot is no longer looked up',
      () async {
        keptBy('temple', {'active_order_id': 4242});
        final phone = await device();
        final memory = RobotLookupMemory();
        final read = await lookUpOf(
          phone,
          memory,
        ).execute(internalKey, robotAt(0));
        expect(read, isA<RobotLookupBound>());
        final bound = read as RobotLookupBound;
        expect(bound.coordinator.shortAlias, 'temple');
        expect(bound.face.activeOrderId, 4242);
        expect(received(), everyone());
        expect(await phone.bindingRows(), [(0, 'temple', 'acknowledged')]);
        expect(await phone.inUse(fingerprintOf(internalKey)), {0});
        expect(await phone.reserved(robotAt(0), identityOf('lake')), isFalse);
        // Bound: not looked up again, in this run or the next; read at its coordinator only, as any binding.
        for (final again in [memory, RobotLookupMemory()]) {
          expect(
            await lookUpOf(phone, again).execute(internalKey, robotAt(0)),
            isA<RobotLookupNotRead>(),
          );
        }
        expect(received(), everyone());
        expect(
          await phone.read.execute(robotAt(0)),
          isA<Ok<Object?, P2pFailure>>(),
        );
        expect(received()['temple'], ['short', 'short']);
        expect(coordinators.firstContacts, isEmpty);
      },
    );

    test(
      'one coordinator knows it while another is silent: nothing bound while it is silent, bound once its request failed, never waiting longer',
      () async {
        keptBy('temple', {'active_order_id': 4242});
        final phone = await device();
        final silent = Completer<void>();
        coordinators.holdByHost[hostOf('lake')] = silent;
        coordinators.scriptByHost[hostOf('lake')] = [RobotReply.unreachable];
        final seen = <String>[];
        final reading = lookUpOf(phone, RobotLookupMemory()).execute(
          internalKey,
          robotAt(0),
          onAnswer: (answer) => seen.add(answer.alias),
        );
        await pumpEventQueue(times: 400);
        expect(seen, hasLength(5), reason: 'all but lake answered');
        expect(
          await phone.bindingRows(),
          isEmpty,
          reason: 'never before every request settled',
        );
        silent.complete();
        final read = await reading;
        expect(read, isA<RobotLookupBound>());
        expect(await phone.bindingRows(), [(0, 'temple', 'acknowledged')]);
        expect(received(), everyone());
      },
    );

    test(
      'two coordinators know it, each with an order in progress: nothing bound, both answers with their orders; the same run asks nobody again',
      () async {
        keptBy('temple', {'active_order_id': 4242});
        keptBy('lake', {'active_order_id': 1717});
        final phone = await device();
        final memory = RobotLookupMemory();
        final read = await lookUpOf(
          phone,
          memory,
        ).execute(internalKey, robotAt(0));
        expect(read, isA<RobotLookupAnswered>());
        expect((read as RobotLookupAnswered).knowing, 2);
        expect(
          [
            for (final answer in read.answers)
              if (answer.knows)
                switch (answer.shown) {
                  Ok(value: Ok(value: final face)) => (
                    answer.alias,
                    face.activeOrderId,
                    face.lastOrderId,
                  ),
                  _ => null,
                },
          ],
          [('temple', 4242, null), ('lake', 1717, null)],
        );
        expect(await phone.bindingRows(), isEmpty);
        // Kept for the run only: not out of new trades beyond it (the decision of 2026-12-03, a known limit).
        expect(await phone.inUse(fingerprintOf(internalKey)), isEmpty);
        expect(
          said(await lookUpOf(phone, memory).execute(internalKey, robotAt(0))),
          said(read),
        );
        expect(received(), everyone());
      },
    );

    test(
      'a coordinator that says it knows the robot with a pair its token does not prove does not know it: nothing bound, and it is not asked again',
      () async {
        // temple describes robot 0 with the pair of robot 1, which robot 0's token does not unlock.
        keptBy('temple', {'active_order_id': 4242}, pairFrom: 1);
        final phone = await device();
        final memory = RobotLookupMemory();
        final read = await lookUpOf(
          phone,
          memory,
        ).execute(internalKey, robotAt(0));
        expect((read as RobotLookupAnswered).knowing, 0);
        expect(said(read).first, ('temple', 'RobotPgpKeyNotProven'));
        expect(await phone.bindingRows(), isEmpty);
        await lookUpOf(phone, memory).execute(internalKey, robotAt(0));
        expect(received(), everyone());
      },
    );

    test(
      'a coordinator whose answer cannot be read fails alone; the next call asks it alone, the others kept',
      () async {
        final phone = await device();
        coordinators.scriptByHost[hostOf('freeport')] = [RobotReply.notJson];
        final memory = RobotLookupMemory();
        final read = await lookUpOf(
          phone,
          memory,
        ).execute(internalKey, robotAt(0));
        expect(said(read).where((each) => each.$2 != 'unknown'), [
          ('freeport', 'CoordinatorNotJson'),
        ]);
        final again = await lookUpOf(
          phone,
          memory,
        ).execute(internalKey, robotAt(0));
        expect(said(again).every((each) => each.$2 == 'unknown'), isTrue);
        expect(received(), {
          ...everyone(),
          'freeport': ['short', 'short'],
        });
      },
    );

    test(
      'on testnet: the two coordinators of testnet, one request each',
      () async {
        final testnetKey = NetworkGarageKey(RobosatsNetwork.testnet, keyOf(1));
        coordinators = FakeRobotCoordinators([
          robotAt(0, key: testnetKey).identity,
        ]);
        final phone = await device();
        final read = await lookUpOf(
          phone,
          RobotLookupMemory(),
        ).execute(testnetKey, robotAt(0, key: testnetKey));
        expect((read as RobotLookupAnswered).answers, hasLength(2));
        final testnetAliases = [
          for (final listed in Federation.robosats.on(RobosatsNetwork.testnet))
            listed.shortAlias,
        ];
        expect(testnetAliases, hasLength(2));
        expect(received(on: RobosatsNetwork.testnet), {
          for (final alias in testnetAliases) alias: ['short'],
        });
      },
    );
  });

  group('robots never looked up', () {
    test(
      'a robot bound, reserved or named by a link: no request, nothing written',
      () async {
        final phone = await device();
        // Robot 0 reserved for a new trade at temple, robot 2 named by a link at lake.
        await phone.reserve(robotAt(0), identityOf('temple'));
        await phone.recordLinks([
          WordsNoteLinkRead(
            WordsNoteLink(key: '0', robot: 2, handle: tag('lake').handle),
            tag('lake'),
          ),
        ]);
        for (final index in [0, 2]) {
          final lookUp = lookUpOf(phone, RobotLookupMemory());
          expect(
            await lookUp.plan(internalKey, robotAt(index)),
            isA<Ok<RobotLookupPlan?, P2pFailure>>().having(
              (plan) => plan.value,
              'plan',
              isNull,
            ),
            reason: 'robot $index',
          );
          expect(
            await lookUp.execute(internalKey, robotAt(index)),
            isA<RobotLookupNotRead>(),
          );
        }
        expect(coordinators.requests, isEmpty);
        // And the request itself, called directly, refuses them all, sending nothing.
        for (final index in [0, 2]) {
          for (final alias in mainnetAliases) {
            expect(
              await phone.fetch.lookUp(coordinator(alias), robotAt(index)),
              isA<Err<Object?, P2pFailure>>().having(
                (refused) => refused.failure,
                'failure',
                isA<RobotBoundToAnotherCoordinatorFailure>(),
              ),
            );
          }
        }
        expect(coordinators.requests, isEmpty);
        expect(await phone.bindingRows(), [(0, 'temple', 'generated')]);
      },
    );

    test(
      'the robot the next trade of a key the device knows would take is never looked up; another robot of that key is, and so is the fresh robot of a key the device knows nothing of',
      () async {
        final phone = await device();
        // Nothing known of the key: robot 0, its fresh robot, is looked up.
        final memory = RobotLookupMemory();
        expect(
          await lookUpOf(phone, memory).plan(internalKey, robotAt(0)),
          isA<Ok<RobotLookupPlan?, P2pFailure>>().having(
            (plan) => plan.value?.coordinators.length,
            'coordinators',
            6,
          ),
        );
        // A link names robot 0 elsewhere: the device knows the key; robot 1 is now the fresh robot, never looked up; robot 2 is.
        await phone.recordLinks([
          WordsNoteLinkRead(
            WordsNoteLink(key: '0', robot: 0, handle: tag('lake').handle),
            tag('lake'),
          ),
        ]);
        expect(
          await lookUpOf(phone, memory).execute(internalKey, robotAt(1)),
          isA<RobotLookupNotRead>(),
        );
        expect(coordinators.requests, isEmpty);
        await lookUpOf(phone, memory).execute(internalKey, robotAt(2));
        expect(received(), everyone());
      },
    );

    test(
      'a coordinator that is not the list\'s, under a listed alias: refused, nothing sent',
      () async {
        final phone = await device();
        final listed = coordinator('lake');
        // lake under another onion address than the list's.
        final forged = Coordinator(
          shortAlias: listed.shortAlias,
          longAlias: listed.longAlias,
          identifier: listed.identifier,
          description: listed.description,
          motto: listed.motto,
          color: listed.color,
          established: listed.established,
          nostrHexPubkey: listed.nostrHexPubkey,
          contact: listed.contact,
          badges: listed.badges,
          policies: listed.policies,
          mainnet: CoordinatorOrigins(onion: 'http://${'a' * 56}.onion'),
          testnet: listed.testnet,
          mainnetNodesPubkeys: listed.mainnetNodesPubkeys,
          testnetNodesPubkeys: listed.testnetNodesPubkeys,
          federated: listed.federated,
        );
        expect(
          await phone.fetch.lookUp(forged, robotAt(0)),
          isA<Err<Object?, P2pFailure>>().having(
            (refused) => refused.failure,
            'failure',
            isA<RobotCoordinatorChangedFailure>(),
          ),
        );
        expect(coordinators.requests, isEmpty);
      },
    );
  });

  group('races', () {
    test(
      'a reservation written while the lookup runs: the requests not sent yet are refused by their guard, nothing is decided, nothing bound by the lookup',
      () async {
        keptBy('temple', {'active_order_id': 4242});
        final phone = await device();
        // The guard is read once by the plan, then before each request: the robot is reserved right after the first request's guard.
        final guarded = _ReservingAfter(phone.bindingsRepository, 2, () async {
          await phone.reserve(robotAt(0), identityOf('bazaar'));
        });
        final read = await lookUpOf(
          phone,
          RobotLookupMemory(),
          bindings: guarded,
        ).execute(internalKey, robotAt(0));
        expect(read, isA<RobotLookupNotRead>());
        expect(received().values.expand((each) => each), ['short']);
        expect(await phone.bindingRows(), [(0, 'bazaar', 'generated')]);
      },
    );

    test(
      'the lookup binds first: a new trade\'s reservation of that robot writes nothing, and the next trade takes another robot',
      () async {
        keptBy('temple', {'active_order_id': 4242});
        final phone = await device();
        expect(
          await lookUpOf(
            phone,
            RobotLookupMemory(),
          ).execute(internalKey, robotAt(0)),
          isA<RobotLookupBound>(),
        );
        expect(await phone.reserved(robotAt(0), identityOf('lake')), isFalse);
        expect(await phone.reserved(robotAt(1), identityOf('lake')), isTrue);
      },
    );

    test(
      'a link recorded while the requests are in flight: the binding the lookup would write is refused in its statement',
      () async {
        keptBy('temple', {'active_order_id': 4242});
        final phone = await device();
        final hold = Completer<void>();
        coordinators.hold = hold;
        final reading = lookUpOf(
          phone,
          RobotLookupMemory(),
        ).execute(internalKey, robotAt(0));
        await pumpEventQueue(times: 400);
        expect(coordinators.requests, hasLength(6));
        await phone.recordLinks([
          WordsNoteLinkRead(
            WordsNoteLink(key: '0', robot: 0, handle: tag('lake').handle),
            tag('lake'),
          ),
        ]);
        hold.complete();
        expect(await reading, isA<RobotLookupNotRead>());
        expect(await phone.bindingRows(), isEmpty);
      },
    );
  });

  group('reviews of PR 362', () {
    test(
      'the guard of one line fails on the phone (records that cannot be read) while another coordinator knows the robot: that coordinator was not asked, nothing is bound (security review, C1)',
      () async {
        keptBy('temple', {'active_order_id': 4242});
        final phone = await device();
        // The plan's read, temple's guard, then lake's guard fails.
        final guarded = _GuardFailingAt(phone.bindingsRepository, 3);
        final read = await lookUpOf(
          phone,
          RobotLookupMemory(),
          bindings: guarded,
        ).execute(internalKey, robotAt(0));
        expect(read, isA<RobotLookupAnswered>());
        final answered = read as RobotLookupAnswered;
        expect(answered.knowing, 1);
        expect([
          for (final answer in answered.answers)
            if (answer.shown case Err(failure: P2pStorageFailure()))
              answer.alias,
        ], hasLength(1));
        expect(await phone.bindingRows(), isEmpty);
        expect(received().values.expand((each) => each), hasLength(5));
      },
    );

    test(
      'a key the device knows by the floor of its RoboSats note alone: the robot its next trade would take is asked of nobody, the next one is (security review, C2)',
      () async {
        final phone = await device();
        // No robot of the key bound, recorded or named; the note's floor at robot 2: the next trade takes robot 3.
        final lookUp = LookUpRobotUsecase(
          phone.fetch,
          phone.bindingsRepository,
          phone.limiter,
          Federation.robosats,
          RobotLookupMemory(),
          standing: (network, key) async =>
              Ok(NewTradeStanding(indexesInUse: const [], noteFloor: 2)),
          clock: () => now,
        );
        expect(
          await lookUp.execute(internalKey, robotAt(3)),
          isA<RobotLookupNotRead>(),
        );
        expect(coordinators.requests, isEmpty);
        expect(
          await lookUp.execute(internalKey, robotAt(2)),
          isA<RobotLookupAnswered>(),
        );
        expect(received(), everyone());
      },
    );

    test(
      'two lookups of the same robot at once (the robot shown again while its requests are in flight): one request per coordinator, both get the answers (reviews, R1)',
      () async {
        keptBy('temple', {'active_order_id': 4242});
        keptBy('lake', {'active_order_id': 1717});
        final phone = await device();
        final memory = RobotLookupMemory();
        final hold = Completer<void>();
        coordinators.hold = hold;
        final first = lookUpOf(phone, memory).execute(internalKey, robotAt(0));
        await pumpEventQueue(times: 200);
        final second = lookUpOf(phone, memory).execute(internalKey, robotAt(0));
        await pumpEventQueue(times: 200);
        hold.complete();
        final reads = await Future.wait([first, second]);
        for (final read in reads) {
          expect((read as RobotLookupAnswered).knowing, 2);
        }
        expect(received(), everyone());
      },
    );
  });

  group(
    '« Retry » while the lookup runs (security re-verification of PR 362, C5)',
    () {
      for (final (name, lakeKnows) in [
        (
          'lake asked again knows the robot too, without an order in progress: bound to temple, every answer of this run of the lookup (#383)',
          true,
        ),
        (
          'lake asked again does not know the robot: bound to temple, only then',
          false,
        ),
      ]) {
        test(
          'lake fails, « Retry » asks it again, temple then answers « knows »: the lookup waits for lake\'s new request; $name',
          () async {
            keptBy('temple', {'active_order_id': 4242});
            if (lakeKnows) keptBy('lake', {'last_order_id': 1717});
            final phone = await device();
            final templeHeld = Completer<void>();
            coordinators.holdByHost[hostOf('temple')] = templeHeld;
            coordinators.scriptByHost[hostOf('lake')] = [
              RobotReply.unreachable,
            ];
            final retries = RobotLookupRetries();
            final seen = <String>[];
            var done = false;
            final reading = lookUpOf(phone, RobotLookupMemory())
                .execute(
                  internalKey,
                  robotAt(0),
                  retries: retries,
                  onAnswer: (answer) => seen.add(answer.alias),
                )
                .whenComplete(() => done = true);
            await pumpEventQueue(times: 400);
            expect(seen, contains('lake'), reason: 'lake failed');
            expect(seen, isNot(contains('temple')), reason: 'temple held');
            // lake asked again, its answer held.
            final lakeHeld = Completer<void>();
            coordinators.holdByHost[hostOf('lake')] = lakeHeld;
            expect(retries.ask('lake'), isTrue);
            await pumpEventQueue(times: 200);
            expect(received()['lake'], ['short', 'short']);
            // temple answers « knows »: the lookup is not over, nothing bound.
            templeHeld.complete();
            await pumpEventQueue(times: 400);
            expect(seen.where((alias) => alias == 'temple'), hasLength(1));
            expect(done, isFalse, reason: 'lake asked again is awaited');
            expect(await phone.bindingRows(), isEmpty);
            lakeHeld.complete();
            final read = await reading;
            expect(read, isA<RobotLookupBound>());
            expect((read as RobotLookupBound).coordinator.shortAlias, 'temple');
            expect(await phone.bindingRows(), [(0, 'temple', 'acknowledged')]);
            expect(retries.ask('lake'), isFalse, reason: 'the lookup is over');
            expect(coordinators.firstContacts, isEmpty);
          },
        );
      }
    },
  );

  group(
    'several coordinators know the robot (#383, decided on 2026-12-08: bound where one alone announces an order in progress, on answers of the same run of the lookup)',
    () {
      for (final (inProgressAt, idleAt) in [
        ('temple', 'lake'),
        ('lake', 'temple'),
      ]) {
        test(
          'temple and lake know it, $inProgressAt alone with an order in progress, every coordinator answered in this run: bound at $inProgressAt, acknowledged, by the lookup\'s own writer; nothing more ever sent to $idleAt, one short request each, never a long one',
          () async {
            keptBy(inProgressAt, {'active_order_id': 4242});
            keptBy(idleAt, {'last_order_id': 1717});
            final phone = await device();
            final memory = RobotLookupMemory();
            final read = await lookUpOf(
              phone,
              memory,
            ).execute(internalKey, robotAt(0));
            expect(read, isA<RobotLookupBound>());
            final bound = read as RobotLookupBound;
            expect(bound.coordinator.shortAlias, inProgressAt);
            expect(bound.face.activeOrderId, 4242);
            expect(received(), everyone());
            expect(await phone.bindingRows(), [
              (0, inProgressAt, 'acknowledged'),
            ]);
            // No link names the robot: nothing set aside, nothing written beside the binding.
            expect(
              await phone.noteLinksOf(robotAt(0)),
              isA<RobotWithoutLink>(),
            );
            expect(await phone.inUse(fingerprintOf(internalKey)), {0});
            expect(
              await phone.reserved(robotAt(0), identityOf(idleAt)),
              isFalse,
            );
            // Bound: never looked up again, in this run or the next; read at its coordinator only, its order too.
            for (final again in [memory, RobotLookupMemory()]) {
              expect(
                await lookUpOf(phone, again).execute(internalKey, robotAt(0)),
                isA<RobotLookupNotRead>(),
              );
            }
            expect(
              await phone.read.execute(robotAt(0)),
              isA<Ok<Object?, P2pFailure>>(),
            );
            await phone.recover.read(
              robotAt(0).slot,
              4242,
              owner: RobotCallOwner(),
              stillShown: () => true,
            );
            expect(coordinators.orderReads, hasLength(1));
            expect(
              coordinators.orderReads.single.url.host,
              hostOf(inProgressAt),
            );
            expect(received()[inProgressAt], everyElement('short'));
            expect(
              {
                for (final MapEntry(:key, :value) in received().entries)
                  if (key != inProgressAt) key: value,
              },
              {
                for (final MapEntry(:key, :value) in everyone().entries)
                  if (key != inProgressAt) key: value,
              },
              reason: 'nothing more to $idleAt or to any other',
            );
            expect(coordinators.firstContacts, isEmpty);
          },
        );
      }

      test(
        'temple and lake know it, neither with an order in progress: nothing bound',
        () async {
          keptBy('temple', {'last_order_id': 4242});
          keptBy('lake', {'last_order_id': 1717});
          final phone = await device();
          final read = await lookUpOf(
            phone,
            RobotLookupMemory(),
          ).execute(internalKey, robotAt(0));
          expect((read as RobotLookupAnswered).knowing, 2);
          expect(await phone.bindingRows(), isEmpty);
          expect(received(), everyone());
        },
      );

      for (final (name, reply) in [
        ('cannot be reached', RobotReply.unreachable),
        ('answers a page that is not JSON', RobotReply.notJson),
      ]) {
        test(
          'temple alone with an order in progress, lake knows it without one, freeport $name: nothing bound, nothing written',
          () async {
            keptBy('temple', {'active_order_id': 4242});
            keptBy('lake', {'last_order_id': 1717});
            final phone = await device();
            coordinators.scriptByHost[hostOf('freeport')] = [reply];
            final read = await lookUpOf(
              phone,
              RobotLookupMemory(),
            ).execute(internalKey, robotAt(0));
            expect((read as RobotLookupAnswered).knowing, 2);
            expect(await phone.bindingRows(), isEmpty);
            expect(received(), everyone());
          },
        );
      }

      test(
        'temple alone with an order in progress, lake knows it without one, bazaar describes it with a pair its token does not prove: nothing bound',
        () async {
          keptBy('temple', {'active_order_id': 4242});
          keptBy('lake', {'last_order_id': 1717});
          keptBy('bazaar', {'active_order_id': 99}, pairFrom: 1);
          final phone = await device();
          final read = await lookUpOf(
            phone,
            RobotLookupMemory(),
          ).execute(internalKey, robotAt(0));
          expect((read as RobotLookupAnswered).knowing, 2);
          expect(await phone.bindingRows(), isEmpty);
        },
      );

      for (final ended in [true, false]) {
        test(
          'temple alone with an order in progress, lake knows it without one, freeport failing: nothing bound; the robot shown again in the run asks freeport alone, which does not know it: still nothing bound on temple\'s and lake\'s kept answers (${ended ? 'temple\'s order ended since' : 'temple\'s order still in progress'}); the next run asks all six again and binds ${ended ? 'nothing' : 'at temple'}',
          () async {
            keptBy('temple', {'active_order_id': 4242});
            keptBy('lake', {'last_order_id': 1717});
            final phone = await device();
            coordinators.scriptByHost[hostOf('freeport')] = [
              RobotReply.unreachable,
            ];
            final memory = RobotLookupMemory();
            final first = await lookUpOf(
              phone,
              memory,
            ).execute(internalKey, robotAt(0));
            expect((first as RobotLookupAnswered).knowing, 2);
            expect(await phone.bindingRows(), isEmpty);
            if (ended) {
              coordinators.kept[(
                  hostOf('temple'),
                  robotAt(0).identity.sessionKey,
                )]
                ?..remove('active_order_id')
                ..['last_order_id'] = 4242;
            }
            final again = await lookUpOf(
              phone,
              memory,
            ).execute(internalKey, robotAt(0));
            expect((again as RobotLookupAnswered).knowing, 2);
            expect(
              await phone.bindingRows(),
              isEmpty,
              reason: 'temple\'s and lake\'s answers kept from the first run',
            );
            expect(received(), {
              ...everyone(),
              'freeport': ['short', 'short'],
            });
            // A new run of the app: every coordinator asked again, the choice made on those answers alone.
            final next = await lookUpOf(
              phone,
              RobotLookupMemory(),
            ).execute(internalKey, robotAt(0));
            expect(received(), {
              ...everyone(times: 2),
              'freeport': ['short', 'short', 'short'],
            });
            if (ended) {
              expect(next, isA<RobotLookupAnswered>());
              expect(await phone.bindingRows(), isEmpty);
            } else {
              expect(next, isA<RobotLookupBound>());
              expect(await phone.bindingRows(), [
                (0, 'temple', 'acknowledged'),
              ]);
            }
            expect(coordinators.firstContacts, isEmpty);
          },
        );
      }

      test(
        'temple and lake failing at the first lookup, the four others answering « unknown »; the robot shown again in the run asks temple and lake alone, temple alone with an order in progress: nothing bound on the four « unknown » kept from the first lookup (security review of PR 384, C1)',
        () async {
          keptBy('temple', {'active_order_id': 4242});
          keptBy('lake', {'last_order_id': 1717});
          final phone = await device();
          coordinators.scriptByHost[hostOf('temple')] = [
            RobotReply.unreachable,
          ];
          coordinators.scriptByHost[hostOf('lake')] = [RobotReply.unreachable];
          final memory = RobotLookupMemory();
          final first = await lookUpOf(
            phone,
            memory,
          ).execute(internalKey, robotAt(0));
          expect((first as RobotLookupAnswered).knowing, 0);
          final again = await lookUpOf(
            phone,
            memory,
          ).execute(internalKey, robotAt(0));
          expect((again as RobotLookupAnswered).knowing, 2);
          expect(await phone.bindingRows(), isEmpty);
          expect(received(), {
            ...everyone(),
            'temple': ['short', 'short'],
            'lake': ['short', 'short'],
          });
          expect(coordinators.firstContacts, isEmpty);
        },
      );

      for (final ended in [false, true]) {
        test(
          '« Retry » once the lookup ended (functional review of PR 384, C1): temple alone with an order in progress, lake knows it without one, freeport failing; « Retry » asks freeport, which does not know it, then temple and lake again, once, the three others never: ${ended ? 'temple\'s order ended since: nothing bound' : 'bound at temple'}',
          () async {
            keptBy('temple', {'active_order_id': 4242});
            keptBy('lake', {'last_order_id': 1717});
            final phone = await device();
            coordinators.scriptByHost[hostOf('freeport')] = [
              RobotReply.unreachable,
            ];
            final memory = RobotLookupMemory();
            final first = await lookUpOf(
              phone,
              memory,
            ).execute(internalKey, robotAt(0));
            expect((first as RobotLookupAnswered).knowing, 2);
            expect(received(), everyone());
            if (ended) {
              coordinators.kept[(
                  hostOf('temple'),
                  robotAt(0).identity.sessionKey,
                )]
                ?..remove('active_order_id')
                ..['last_order_id'] = 4242;
            }
            final askedAgain = <String>[];
            final answered = <String>[];
            final again = await lookUpOf(phone, memory).execute(
              internalKey,
              robotAt(0),
              retry: true,
              onAskAgain: askedAgain.add,
              onAnswer: (answer) => answered.add(answer.alias),
            );
            expect(askedAgain.toSet(), {'temple', 'lake'});
            expect(askedAgain, hasLength(2));
            expect(answered.first, 'freeport', reason: 'the others after it');
            expect(answered.skip(1).toSet(), {'temple', 'lake'});
            expect(answered, hasLength(3));
            expect(received(), {
              ...everyone(),
              'temple': ['short', 'short'],
              'lake': ['short', 'short'],
              'freeport': ['short', 'short'],
            });
            if (ended) {
              expect((again as RobotLookupAnswered).knowing, 2);
              expect(await phone.bindingRows(), isEmpty);
            } else {
              expect(again, isA<RobotLookupBound>());
              expect(
                (again as RobotLookupBound).coordinator.shortAlias,
                'temple',
              );
              expect(again.face.activeOrderId, 4242);
              expect(await phone.bindingRows(), [
                (0, 'temple', 'acknowledged'),
              ]);
            }
            expect(coordinators.firstContacts, isEmpty);
          },
        );
      }

      test(
        '« Retry » once the lookup ended, freeport and bazaar failing, bazaar still failing: temple and lake not asked again, nothing bound; the robot shown again with no « Retry » asks freeport and bazaar, which do not know it: nothing asked again, nothing bound',
        () async {
          keptBy('temple', {'active_order_id': 4242});
          keptBy('lake', {'last_order_id': 1717});
          final phone = await device();
          coordinators.scriptByHost[hostOf('freeport')] = [
            RobotReply.unreachable,
          ];
          coordinators.scriptByHost[hostOf('bazaar')] = [
            RobotReply.unreachable,
            RobotReply.unreachable,
          ];
          final memory = RobotLookupMemory();
          await lookUpOf(phone, memory).execute(internalKey, robotAt(0));
          coordinators.scriptByHost[hostOf('freeport')] = [
            RobotReply.unreachable,
          ];
          final askedAgain = <String>[];
          final again = await lookUpOf(phone, memory).execute(
            internalKey,
            robotAt(0),
            retry: true,
            onAskAgain: askedAgain.add,
          );
          expect((again as RobotLookupAnswered).knowing, 2);
          expect(askedAgain, isEmpty);
          expect(received(), {
            ...everyone(),
            'freeport': ['short', 'short'],
            'bazaar': ['short', 'short'],
          });
          // The robot shown again, no « Retry »: freeport and bazaar answer « unknown » in this call, the others' answers kept.
          final elsewhere = await lookUpOf(
            phone,
            memory,
          ).execute(internalKey, robotAt(0), onAskAgain: askedAgain.add);
          expect((elsewhere as RobotLookupAnswered).knowing, 2);
          expect(askedAgain, isEmpty);
          expect(await phone.bindingRows(), isEmpty);
          expect(received(), {
            ...everyone(),
            'freeport': ['short', 'short', 'short'],
            'bazaar': ['short', 'short', 'short'],
          });
          expect(coordinators.firstContacts, isEmpty);
        },
      );

      test(
        '« Retry » once the lookup ended, temple and lake both with an order in progress, freeport failing: freeport asked, then temple and lake again, once; still two orders in progress: nothing bound',
        () async {
          keptBy('temple', {'active_order_id': 4242});
          keptBy('lake', {'active_order_id': 1717});
          final phone = await device();
          coordinators.scriptByHost[hostOf('freeport')] = [
            RobotReply.unreachable,
          ];
          final memory = RobotLookupMemory();
          await lookUpOf(phone, memory).execute(internalKey, robotAt(0));
          final again = await lookUpOf(
            phone,
            memory,
          ).execute(internalKey, robotAt(0), retry: true);
          expect((again as RobotLookupAnswered).knowing, 2);
          expect(await phone.bindingRows(), isEmpty);
          expect(received(), {
            ...everyone(),
            'temple': ['short', 'short'],
            'lake': ['short', 'short'],
            'freeport': ['short', 'short'],
          });
        },
      );

      test(
        'temple alone with an order in progress, lake knows it without one, the binding at temple cannot be written: unrecorded; « Retry » decides on the answers kept of coordinators that know the robot only: nothing bound, nothing sent (security review of PR 384, re-verification, RV-C1)',
        () async {
          keptBy('temple', {'active_order_id': 4242});
          keptBy('lake', {'last_order_id': 1717});
          final phone = await device();
          final memory = RobotLookupMemory();
          final failing = _BindFailingOnce(phone.bindingsRepository);
          final first = await lookUpOf(
            phone,
            memory,
            bindings: failing,
          ).execute(internalKey, robotAt(0));
          expect(first, isA<RobotLookupUnrecorded>());
          final askedAgain = <String>[];
          final again = await lookUpOf(phone, memory, bindings: failing)
              .execute(
                internalKey,
                robotAt(0),
                retry: true,
                onAskAgain: askedAgain.add,
              );
          expect(again, isA<RobotLookupAnswered>());
          expect(askedAgain, isEmpty);
          expect(await phone.bindingRows(), isEmpty);
          expect(failing.binds, 1);
          expect(received(), everyone());
          expect(coordinators.firstContacts, isEmpty);
        },
      );

      test(
        'known limit: on « Retry », a kept « unknown » counts: bazaar said « unknown », then got the robot from another device holding the same key, with an order in progress; « Retry » after freeport failed never asks bazaar again and binds at temple, although two coordinators now have an order in progress',
        () async {
          keptBy('temple', {'active_order_id': 4242});
          keptBy('lake', {'last_order_id': 1717});
          final phone = await device();
          coordinators.scriptByHost[hostOf('freeport')] = [
            RobotReply.unreachable,
          ];
          final memory = RobotLookupMemory();
          final first = await lookUpOf(
            phone,
            memory,
          ).execute(internalKey, robotAt(0));
          expect((first as RobotLookupAnswered).knowing, 2);
          // The robot created at bazaar since, with an order in progress there.
          keptBy('bazaar', {'active_order_id': 777});
          final again = await lookUpOf(
            phone,
            memory,
          ).execute(internalKey, robotAt(0), retry: true);
          expect(again, isA<RobotLookupBound>());
          expect((again as RobotLookupBound).coordinator.shortAlias, 'temple');
          expect(received()['bazaar'], ['short']);
          expect(received()['temple'], ['short', 'short']);
          expect(coordinators.firstContacts, isEmpty);
        },
      );

      test(
        'two lookups of the robot at once, temple alone with an order in progress: one request per coordinator, the answers awaited by the second count as of its run; bound once, at temple',
        () async {
          keptBy('temple', {'active_order_id': 4242});
          keptBy('lake', {'last_order_id': 1717});
          final phone = await device();
          final memory = RobotLookupMemory();
          final hold = Completer<void>();
          coordinators.hold = hold;
          final first = lookUpOf(
            phone,
            memory,
          ).execute(internalKey, robotAt(0));
          await pumpEventQueue(times: 200);
          final second = lookUpOf(
            phone,
            memory,
          ).execute(internalKey, robotAt(0));
          await pumpEventQueue(times: 200);
          hold.complete();
          final reads = await Future.wait([first, second]);
          expect(reads.whereType<RobotLookupBound>(), hasLength(1));
          expect(
            reads.whereType<RobotLookupBound>().single.coordinator.shortAlias,
            'temple',
          );
          expect(reads.whereType<RobotLookupNotRead>(), hasLength(1));
          expect(await phone.bindingRows(), [(0, 'temple', 'acknowledged')]);
          expect(received(), everyone());
        },
      );
    },
  );

  group('the binding of a robot found', () {
    test(
      'written once, acknowledged, refused to a robot bound or named, whatever the network of the binding',
      () async {
        final phone = await device();
        final bindings = phone.bindingsRepository;
        expect(await bindings.unboundAndUnnamed(robotAt(0).slot), okOf(true));
        expect(
          await bindings.bindFound(
            robotAt(0).slot,
            identityOf('temple'),
            at: now,
          ),
          okOf(true),
        );
        expect(await bindings.unboundAndUnnamed(robotAt(0).slot), okOf(false));
        expect(
          await bindings.bindFound(
            robotAt(0).slot,
            identityOf('lake'),
            at: now,
          ),
          okOf(false),
        );
        // A robot named by a link.
        await phone.recordLinks([
          WordsNoteLinkRead(
            WordsNoteLink(key: '0', robot: 1, handle: tag('lake').handle),
            tag('lake'),
          ),
        ]);
        expect(await bindings.unboundAndUnnamed(robotAt(1).slot), okOf(false));
        expect(
          await bindings.bindFound(
            robotAt(1).slot,
            identityOf('temple'),
            at: now,
          ),
          okOf(false),
        );
        // The same index on testnet: bound whatever the network.
        final testnetKey = NetworkGarageKey(RobosatsNetwork.testnet, keyOf(1));
        expect(
          await bindings.unboundAndUnnamed(robotAt(0, key: testnetKey).slot),
          okOf(false),
        );
        // A coordinator of another network than the robot's: refused, nothing written.
        expect(
          await bindings.bindFound(
            robotAt(2).slot,
            CoordinatorIdentity.of(
                  Federation.robosats.on(RobosatsNetwork.testnet).first,
                  RobosatsNetwork.testnet,
                ) ??
                (throw StateError('no onion')),
            at: now,
          ),
          isA<Err<bool, P2pFailure>>(),
        );
        expect(await phone.bindingRows(), [(0, 'temple', 'acknowledged')]);
      },
    );
  });
}

/// Bindings whose guard of the lookup fails (records that cannot be read) at its [at]-th read only.
/// Bindings whose first `bindFound` fails (records that cannot be written), the later ones written.
final class _BindFailingOnce extends _ReservingAfter {
  int binds = 0;

  _BindFailingOnce(RobotBindingRepository bindings)
    : super(bindings, 1 << 30, () async {});

  @override
  Future<Result<bool, P2pFailure>> bindFound(
    RobotSlot robot,
    CoordinatorIdentity coordinator, {
    required DateTime at,
  }) async {
    binds++;
    if (binds == 1) return const Err(P2pStorageFailure());
    return super.bindFound(robot, coordinator, at: at);
  }
}

final class _GuardFailingAt extends _ReservingAfter {
  final int at;
  int _guards = 0;

  _GuardFailingAt(RobotBindingRepository bindings, this.at)
    : super(bindings, 1 << 30, () async {});

  @override
  Future<Result<bool, P2pFailure>> unboundAndUnnamed(RobotSlot robot) async {
    _guards++;
    if (_guards == at) return const Err(P2pStorageFailure());
    return super.unboundAndUnnamed(robot);
  }
}

/// An [Ok] of [value].
Matcher okOf(bool value) =>
    isA<Ok<bool, P2pFailure>>().having((ok) => ok.value, 'value', value);

/// Bindings whose guard of the lookup turns false from its [after]-th read on, once [then] ran: a robot reserved between two requests of a lookup.
final class _ReservingAfter implements RobotBindingRepository {
  final RobotBindingRepository _bindings;
  final int after;
  final Future<void> Function() then;
  int _reads = 0;

  Future<void>? _reserving;

  _ReservingAfter(this._bindings, this.after, this.then);

  @override
  Future<Result<bool, P2pFailure>> unboundAndUnnamed(RobotSlot robot) async {
    _reads++;
    // Every read from that one on waits for the reservation, as reads that come after its commit.
    if (_reads > after) await (_reserving ??= then());
    return _bindings.unboundAndUnnamed(robot);
  }

  @override
  Future<Result<bool, P2pFailure>> bindFound(
    RobotSlot robot,
    CoordinatorIdentity coordinator, {
    required DateTime at,
  }) => _bindings.bindFound(robot, coordinator, at: at);

  @override
  Future<Result<void, P2pFailure>> bind(
    RobotSlot robot,
    CoordinatorIdentity coordinator,
  ) => _bindings.bind(robot, coordinator);

  @override
  Future<Result<void, P2pFailure>> recordGeneratedKey(
    RobosatsNetwork network,
    GarageKeyFingerprint key,
  ) => _bindings.recordGeneratedKey(network, key);

  @override
  Future<Result<void, P2pFailure>> recordImportedKey(
    RobosatsNetwork network,
    GarageKeyFingerprint key,
  ) => _bindings.recordImportedKey(network, key);

  @override
  Future<Result<void, P2pFailure>> recordAcknowledgedKey(
    RobosatsNetwork network,
    GarageKeyFingerprint key,
  ) => _bindings.recordAcknowledgedKey(network, key);

  @override
  Future<Result<GarageKeyExposure, P2pFailure>> exposureOf(
    RobosatsNetwork network,
    GarageKeyFingerprint key,
  ) => _bindings.exposureOf(network, key);

  @override
  Future<Result<RobotStanding, P2pFailure>> standingOf(RobotSlot robot) =>
      _bindings.standingOf(robot);

  @override
  Future<Result<List<WordsNoteCoordinator>, P2pFailure>> tagsNamingUnbound(
    RobotSlot robot,
  ) => _bindings.tagsNamingUnbound(robot);
}
