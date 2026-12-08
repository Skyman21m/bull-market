import 'dart:async';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:p2p/src/domain/repositories/words_note_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/robot_request_limiter.dart';
import 'package:p2p/src/domain/usecases/read_robot_at_named_coordinators_usecase.dart';
import 'package:p2p/src/domain/words_note_links.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:test/test.dart';

import 'support/note_relays.dart';
import 'support/robot_coordinators.dart';
import 'support/words_note_device.dart';

/// The read of a robot the note of the words places at two coordinators, at each of them, without a binding (#349, decided on 2026-12-02), on the feature's real database, repositories and use cases, against coordinators played in memory (never real ones) whose requests are counted per coordinator and header: one read with the short header per coordinator the list gives with the very identity of the note, none with the long header, none to any other coordinator, none for an identity the list does not give; the four outcomes (one knows it, both, neither, one silent), several that know it with one order in progress among them, or two, or none (#378), a pair not proven, a coordinator that does not know the robot where the note says its trade is in progress (that answer read, or kept from before a pass of the note marked its link open), a bound robot, and a crash between the links set aside and the binding.
///
/// Keys: fixed test bytes standing for internal Garage Key 0 of the words, never a wallet's.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  const network = RobosatsNetwork.mainnet;
  final now = DateTime.utc(2026, 12, 2, 12);

  GarageKey keyOf(int first) => switch (GarageKey.fromBytes(
    Uint8List.fromList(List<int>.generate(32, (i) => i + first)),
  )) {
    Ok(:final value) => value,
    Err(:final failure) => throw StateError('$failure'),
  };
  // Fixed test bytes 0x01 to 0x20, standing for internal Garage Key 0; 0x41 to 0x60, for an external key the tests do not use.
  final internalKey = NetworkGarageKey(network, keyOf(1));
  final externalKey = NetworkGarageKey(network, keyOf(0x41));
  NetworkRobot robotAt(int index) =>
      switch (internalKey.firstUsableRobot(index)) {
        Ok(:final value) when value.accountIndex == index => value,
        _ => throw StateError('no robot $index'),
      };

  Coordinator coordinator(String alias) =>
      Federation.robosats.byAlias(alias) ?? (throw StateError(alias));
  CoordinatorIdentity identityOf(String alias) =>
      CoordinatorIdentity.of(coordinator(alias), network) ??
      (throw StateError('no onion'));
  WordsNoteCoordinator tagOf(CoordinatorIdentity identity) =>
      WordsNoteLinks.tagOf(identity) ?? (throw StateError('no tag'));
  WordsNoteCoordinator tag(String alias) => tagOf(identityOf(alias));
  WordsNoteLinkRead linkRead(
    int robot,
    WordsNoteCoordinator tag, {
    bool open = false,
  }) => WordsNoteLinkRead(
    WordsNoteLink(key: '0', robot: robot, handle: tag.handle, open: open),
    tag,
  );
  // lake under another onion address than the list's: an identity changed, or written wrong.
  WordsNoteCoordinator changed(String alias) {
    final listed = identityOf(alias);
    return tagOf(
      CoordinatorIdentity(
        network: network,
        alias: alias,
        onion: 'http://${'a' * 56}.onion',
        nodeKeys: listed.nodeKeys,
        nostrKey: listed.nostrKey,
      ),
    );
  }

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

  String hostOf(String alias) => FakeRobotCoordinators.hostOf(alias, network);

  /// The requests each coordinator received, by alias, each as `short` (the short header, no key) or `long` (a first contact, with a key pair).
  Map<String, List<String>> received() {
    final byHost = {
      for (final listed in Federation.robosats.on(network))
        hostOf(listed.shortAlias): listed.shortAlias,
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

  /// Robot 0 kept by [alias] with its own pair and [fields] in every answer of that coordinator.
  void keptBy(String alias, Map<String, Object?> fields) {
    final robot = robotAt(0);
    coordinators.keepFor(
      robot.identity,
      alias,
      network,
      pairs[robot.identity.hashId] ?? (throw StateError('no pair')),
    );
    coordinators.kept[(hostOf(alias), robot.identity.sessionKey)]?.addAll(
      fields,
    );
  }

  Future<WordsNoteDevice> device({
    P2pDatabase? database,
    bool backgroundReads = false,
  }) async {
    final phone = await WordsNoteDevice(
      database ?? P2pDatabase.forTesting(NativeDatabase.memory()),
      coordinators,
      FakeNoteRelays(),
      pairs,
      () => throw StateError('no note in this test'),
      now: () => now,
      internalKey: internalKey,
      externalKey: externalKey,
      // No background read but where a test asks for one: the reads of these tests alone.
      delay: backgroundReads
          ? (_) => Future<void>.value()
          : (_) => Completer<void>().future,
    ).withInternalKey();
    devices.add(phone);
    return phone;
  }

  /// A device whose note places robot 0 at [tags], its links acting.
  Future<WordsNoteDevice> conflict(
    List<WordsNoteCoordinator> tags, {
    P2pDatabase? database,
    Set<String> open = const {},
    bool backgroundReads = false,
  }) async {
    final phone = await device(
      database: database,
      backgroundReads: backgroundReads,
    );
    await phone.recordLinks([
      for (final each in tags)
        linkRead(0, each, open: open.contains(each.alias)),
    ]);
    await phone.bindings.linksRead(network);
    return phone;
  }

  Future<List<StoredWordsNoteLink>> linksOf(WordsNoteDevice phone) async =>
      switch (await phone.notes.linksNaming(robotAt(0).slot)) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };

  test(
    'one coordinator knows the robot, the other does not: bound there, provenance acknowledged, the other link set aside, one short read each',
    () async {
      keptBy('temple', {'active_order_id': 4242});
      final phone = await conflict([tag('temple'), tag('lake')]);
      expect(await phone.noteLinksOf(robotAt(0)), isA<RobotLinksInConflict>());
      final seen = <String>[];
      final read = await phone.readAtNamed.execute(
        robotAt(0),
        onAnswer: (answer) => seen.add(answer.alias),
      );
      expect(read, isA<RobotConflictBound>());
      final bound = read as RobotConflictBound;
      expect(bound.coordinator.shortAlias, 'temple');
      expect(bound.face.activeOrderId, 4242);
      expect(seen..sort(), ['lake', 'temple']);
      expect(received(), {
        'temple': ['short'],
        'lake': ['short'],
      });
      expect(await phone.bindingRows(), [(0, 'temple', 'acknowledged')]);
      // The link of temple produced the binding; lake's, set aside, produced none.
      final links = await linksOf(phone);
      expect(
        {
          for (final link in links)
            link.coordinator?.alias: (link.restored, link.setAside),
        },
        {'temple': (true, false), 'lake': (false, true)},
      );
      // A robot bound again from the note, no other link placing it elsewhere: the panel of a robot bound; still never taken by a new trade, and never put elsewhere.
      expect(
        await phone.noteLinksOf(robotAt(0)),
        const RobotLinkBound(
          restored: true,
          setAside: false,
          open: false,
          seenClosed: false,
          others: false,
        ),
      );
      expect(await phone.inUse(fingerprintOf(internalKey)), contains(0));
      expect(
        await phone.put.execute(robotAt(0), coordinator('lake')),
        isA<Err<Object?, P2pFailure>>(),
      );
      expect(received()['lake'], ['short'], reason: 'nothing more to lake');
      // A second read finds the robot bound: nothing sent.
      expect(
        await phone.readAtNamed.execute(robotAt(0)),
        isA<RobotConflictNotRead>(),
      );
      expect(received().values.expand((each) => each), hasLength(2));
    },
  );

  group(
    'several coordinators know the robot (#378, decided on 2026-12-08: its trade taken up where a coordinator announces one)',
    () {
      test(
        'both know it, temple alone with an order in progress: bound at temple once both answered, lake\'s link kept and never set aside, the robot then bound with a link elsewhere; nothing more ever sent to lake, the next pass of the links and its background read included',
        () async {
          keptBy('temple', {'active_order_id': 4242});
          keptBy('lake', {'last_order_id': 1717});
          final phone = await conflict([
            tag('temple'),
            tag('lake'),
          ], backgroundReads: true);
          final read = await phone.readAtNamed.execute(robotAt(0));
          expect(read, isA<RobotConflictBound>());
          final bound = read as RobotConflictBound;
          expect(bound.coordinator.shortAlias, 'temple');
          expect(bound.face.activeOrderId, 4242);
          expect(received(), {
            'temple': ['short'],
            'lake': ['short'],
          });
          expect(await phone.bindingRows(), [(0, 'temple', 'acknowledged')]);
          // temple's link produced the binding; lake's, of a coordinator that knows the robot, is never set aside.
          expect(
            {
              for (final link in await linksOf(phone))
                link.coordinator?.alias: (link.restored, link.setAside),
            },
            {'temple': (true, false), 'lake': (false, false)},
          );
          expect(
            await phone.noteLinksOf(robotAt(0)),
            const RobotLinkBound(
              restored: true,
              setAside: false,
              open: false,
              seenClosed: false,
              others: true,
            ),
          );
          // Still never taken by a new trade, never put elsewhere.
          expect(await phone.inUse(fingerprintOf(internalKey)), contains(0));
          expect(
            await phone.put.execute(robotAt(0), coordinator('lake')),
            isA<Err<Object?, P2pFailure>>(),
          );
          // A second display finds it bound: nothing sent.
          expect(
            await phone.readAtNamed.execute(robotAt(0)),
            isA<RobotConflictNotRead>(),
          );
          // The next pass of the links keeps the binding, and its background read goes to temple alone: an order in progress, nothing recorded, never seen closed.
          await phone.bindings.linksRead(network);
          await phone.bindings.backgroundReads();
          expect(await phone.bindingRows(), [(0, 'temple', 'acknowledged')]);
          expect(received(), {
            'temple': ['short', 'short'],
            'lake': ['short'],
          });
          expect(coordinators.orderReads, isEmpty);
          expect([
            for (final link in await linksOf(phone)) link.seenClosed,
          ], everyElement(isFalse));
          // The read of its order, as « Active order #4242 » makes it: at temple alone, with the short header.
          await phone.recover.read(
            robotAt(0).slot,
            4242,
            owner: RobotCallOwner(),
            stillShown: () => true,
          );
          expect(coordinators.orderReads, hasLength(1));
          expect(coordinators.orderReads.single.url.host, hostOf('temple'));
          expect(received()['lake'], ['short'], reason: 'nothing more to lake');
          expect(coordinators.firstContacts, isEmpty);
        },
      );

      test(
        'both know it, lake alone with an order in progress: bound at lake, never at temple',
        () async {
          keptBy('temple', {'last_order_id': 1717});
          keptBy('lake', {'active_order_id': 4242});
          final phone = await conflict([tag('temple'), tag('lake')]);
          final read = await phone.readAtNamed.execute(robotAt(0));
          expect(read, isA<RobotConflictBound>());
          expect((read as RobotConflictBound).coordinator.shortAlias, 'lake');
          expect(await phone.bindingRows(), [(0, 'lake', 'acknowledged')]);
          expect([
            for (final link in await linksOf(phone)) link.setAside,
          ], everyElement(isFalse));
        },
      );

      test(
        'both know it, each with an order in progress: no binding, both answers with their orders, nothing set aside, never taken by a new trade',
        () async {
          keptBy('temple', {'active_order_id': 4242});
          keptBy('lake', {'active_order_id': 1717});
          final phone = await conflict([tag('temple'), tag('lake')]);
          final read = await phone.readAtNamed.execute(robotAt(0));
          expect(read, isA<RobotConflictAnswered>());
          final answered = read as RobotConflictAnswered;
          expect(answered.knownNowhere, isFalse);
          expect(
            [
              for (final answer in answered.answers)
                (
                  answer.alias,
                  answer.knows,
                  switch (answer.shown) {
                    Ok(value: Ok(value: final face)) => (
                      face.activeOrderId,
                      face.lastOrderId,
                    ),
                    _ => null,
                  },
                ),
            ],
            [('temple', true, (4242, null)), ('lake', true, (1717, null))],
          );
          expect(received(), {
            'temple': ['short'],
            'lake': ['short'],
          });
          expect(await phone.bindingRows(), isEmpty);
          expect(await phone.inUse(fingerprintOf(internalKey)), contains(0));
          expect(
            [for (final link in await linksOf(phone)) link.setAside],
            [false, false],
          );
          // « Retry » with what was kept: nothing read again, still nothing bound.
          expect(
            await phone.readAtNamed.execute(robotAt(0), kept: answered.answers),
            isA<RobotConflictAnswered>(),
          );
          expect(await phone.bindingRows(), isEmpty);
          expect(received().values.expand((each) => each), hasLength(2));
        },
      );

      test(
        'both know it, neither with an order in progress: no binding',
        () async {
          keptBy('temple', {'last_order_id': 4242});
          keptBy('lake', {'last_order_id': 1717});
          final phone = await conflict([tag('temple'), tag('lake')]);
          expect(
            await phone.readAtNamed.execute(robotAt(0)),
            isA<RobotConflictAnswered>(),
          );
          expect(await phone.bindingRows(), isEmpty);
        },
      );

      for (final ended in [true, false]) {
        test(
          'temple with an order in progress, lake silent and then failing; « Retry » reads lake, which knows the robot without one, then temple again (#383): never bound on temple\'s answer kept from the first call (review of PR 382, R1), bound on this call\'s answers ${ended ? '(temple\'s order ended since: nothing bound)' : '(temple\'s order still in progress: bound at temple)'}; nothing to lake afterwards',
          () async {
            keptBy('temple', {'active_order_id': 4242});
            final phone = await conflict([tag('temple'), tag('lake')]);
            final silent = Completer<void>();
            coordinators.holdByHost[hostOf('lake')] = silent;
            coordinators.scriptByHost[hostOf('lake')] = [
              RobotReply.unreachable,
            ];
            final seen = <String>[];
            final reading = phone.readAtNamed.execute(
              robotAt(0),
              onAnswer: (answer) => seen.add(answer.alias),
            );
            await pumpEventQueue(times: 200);
            expect(seen, ['temple']);
            expect(await phone.bindingRows(), isEmpty, reason: 'lake silent');
            silent.complete();
            final read = await reading;
            expect(read, isA<RobotConflictAnswered>());
            expect(await phone.bindingRows(), isEmpty, reason: 'lake failed');
            if (ended) {
              // temple's order ended since its answer, which the panel keeps.
              final kept =
                  coordinators.kept[(
                    hostOf('temple'),
                    robotAt(0).identity.sessionKey,
                  )] ??
                  (throw StateError('temple keeps no robot 0'));
              kept
                ..remove('active_order_id')
                ..['last_order_id'] = 4242;
            }
            // lake now knows the robot, without an order in progress.
            keptBy('lake', {'last_order_id': 1717});
            final answers = (read as RobotConflictAnswered).answers;
            // temple's re-read waits until lake's answer is in: lake first, then temple, never together.
            final order = <String>[];
            final again = await phone.readAtNamed.execute(
              robotAt(0),
              kept: answers,
              onAnswer: (answer) => order.add('answer ${answer.alias}'),
              onAskAgain: (alias) => order.add('again $alias'),
            );
            // temple's line told as its read starts (functional review of PR 384, C2).
            expect(order, ['answer lake', 'again temple', 'answer temple']);
            expect(received(), {
              'temple': ['short', 'short'],
              'lake': ['short', 'short'],
            });
            expect([
              for (final link in await linksOf(phone)) link.setAside,
            ], everyElement(isFalse));
            if (ended) {
              expect(again, isA<RobotConflictAnswered>());
              expect(await phone.bindingRows(), isEmpty);
            } else {
              expect(again, isA<RobotConflictBound>());
              expect(
                (again as RobotConflictBound).coordinator.shortAlias,
                'temple',
              );
              expect(await phone.bindingRows(), [
                (0, 'temple', 'acknowledged'),
              ]);
              // Bound: the next display sends nothing.
              expect(
                await phone.readAtNamed.execute(robotAt(0)),
                isA<RobotConflictNotRead>(),
              );
            }
            // The next display reads both again only when nothing is bound.
            if (ended) {
              final next = await phone.readAtNamed.execute(robotAt(0));
              expect(next, isA<RobotConflictAnswered>());
              expect(received(), {
                'temple': ['short', 'short', 'short'],
                'lake': ['short', 'short', 'short'],
              });
            } else {
              expect(received()['lake'], ['short', 'short']);
            }
            expect(coordinators.firstContacts, isEmpty);
          },
        );
      }

      test(
        'three coordinators, temple with an order in progress, bazaar does not know the robot, lake failing then knowing it without one: « Retry » reads lake alone and binds nothing, as bazaar\'s « unknown » was kept from the first call (#383: temple is read again only when that is all the choice lacks); the next display reads all three and binds at temple',
        () async {
          keptBy('temple', {'active_order_id': 4242});
          final phone = await conflict([
            tag('temple'),
            tag('lake'),
            tag('bazaar'),
          ]);
          coordinators.scriptByHost[hostOf('lake')] = [RobotReply.unreachable];
          final read = await phone.readAtNamed.execute(robotAt(0));
          expect(read, isA<RobotConflictAnswered>());
          keptBy('lake', {'last_order_id': 1717});
          final again = await phone.readAtNamed.execute(
            robotAt(0),
            kept: (read as RobotConflictAnswered).answers,
          );
          expect(again, isA<RobotConflictAnswered>());
          expect(await phone.bindingRows(), isEmpty);
          expect(received(), {
            'temple': ['short'],
            'lake': ['short', 'short'],
            'bazaar': ['short'],
          });
          final next = await phone.readAtNamed.execute(robotAt(0));
          expect(next, isA<RobotConflictBound>());
          expect((next as RobotConflictBound).coordinator.shortAlias, 'temple');
          expect(received(), {
            'temple': ['short', 'short'],
            'lake': ['short', 'short', 'short'],
            'bazaar': ['short', 'short'],
          });
        },
      );

      test(
        'temple and lake know it, each with an order in progress, bazaar failing then not knowing it: « Retry » reads bazaar, then temple and lake again; nothing bound, two orders in progress',
        () async {
          keptBy('temple', {'active_order_id': 4242});
          keptBy('lake', {'active_order_id': 1717});
          final phone = await conflict([
            tag('temple'),
            tag('lake'),
            tag('bazaar'),
          ]);
          coordinators.scriptByHost[hostOf('bazaar')] = [
            RobotReply.unreachable,
          ];
          final read = await phone.readAtNamed.execute(robotAt(0));
          expect(read, isA<RobotConflictAnswered>());
          final again = await phone.readAtNamed.execute(
            robotAt(0),
            kept: (read as RobotConflictAnswered).answers,
          );
          expect(again, isA<RobotConflictAnswered>());
          expect(await phone.bindingRows(), isEmpty);
          expect(received(), {
            'temple': ['short', 'short'],
            'lake': ['short', 'short'],
            'bazaar': ['short', 'short'],
          });
          expect([
            for (final link in await linksOf(phone)) link.setAside,
          ], everyElement(isFalse));
        },
      );

      test(
        'one coordinator alone knows the robot: its answer kept from an earlier call still binds it on « Retry », as before #378',
        () async {
          keptBy('temple', {'active_order_id': 4242});
          final phone = await conflict([tag('temple'), tag('lake')]);
          coordinators.scriptByHost[hostOf('lake')] = [RobotReply.unreachable];
          final read = await phone.readAtNamed.execute(robotAt(0));
          expect(read, isA<RobotConflictAnswered>());
          final again = await phone.readAtNamed.execute(
            robotAt(0),
            kept: (read as RobotConflictAnswered).answers,
          );
          expect(again, isA<RobotConflictBound>());
          expect(await phone.bindingRows(), [(0, 'temple', 'acknowledged')]);
          expect(received(), {
            'temple': ['short'],
            'lake': ['short', 'short'],
          });
        },
      );

      test(
        'temple and lake know it, temple with an order in progress, a third coordinator that does not know it where the note says its trade is in progress: nothing bound, nothing set aside',
        () async {
          keptBy('temple', {'active_order_id': 4242});
          keptBy('lake', {'last_order_id': 1717});
          final phone = await conflict(
            [tag('temple'), tag('lake'), tag('bazaar')],
            open: {'bazaar'},
          );
          expect(
            await phone.readAtNamed.execute(robotAt(0)),
            isA<RobotConflictAnswered>(),
          );
          expect(await phone.bindingRows(), isEmpty);
          expect([
            for (final link in await linksOf(phone)) link.setAside,
          ], everyElement(isFalse));
        },
      );

      test(
        'three coordinators: temple with an order in progress, lake knows it without one, bazaar does not know it: bound at temple, bazaar\'s link alone set aside, one short read each',
        () async {
          keptBy('temple', {'active_order_id': 4242});
          keptBy('lake', {'last_order_id': 1717});
          final phone = await conflict([
            tag('temple'),
            tag('lake'),
            tag('bazaar'),
          ]);
          final read = await phone.readAtNamed.execute(robotAt(0));
          expect(read, isA<RobotConflictBound>());
          expect((read as RobotConflictBound).coordinator.shortAlias, 'temple');
          expect(await phone.bindingRows(), [(0, 'temple', 'acknowledged')]);
          expect(
            {
              for (final link in await linksOf(phone))
                link.coordinator?.alias: (link.restored, link.setAside),
            },
            {
              'temple': (true, false),
              'lake': (false, false),
              'bazaar': (false, true),
            },
          );
          expect(received(), {
            'temple': ['short'],
            'lake': ['short'],
            'bazaar': ['short'],
          });
          expect(
            await phone.noteLinksOf(robotAt(0)),
            isA<RobotLinkBound>().having((l) => l.others, 'others', isTrue),
          );
        },
      );

      test(
        'three coordinators: temple and lake each with an order in progress, bazaar does not know it: nothing bound, nothing set aside',
        () async {
          keptBy('temple', {'active_order_id': 4242});
          keptBy('lake', {'active_order_id': 1717});
          final phone = await conflict([
            tag('temple'),
            tag('lake'),
            tag('bazaar'),
          ]);
          expect(
            await phone.readAtNamed.execute(robotAt(0)),
            isA<RobotConflictAnswered>(),
          );
          expect(await phone.bindingRows(), isEmpty);
          expect([
            for (final link in await linksOf(phone)) link.setAside,
          ], everyElement(isFalse));
        },
      );

      test(
        'bound meanwhile, at lake, while temple and lake were read: the binding that won stays, nothing set aside, nothing said bound',
        () async {
          keptBy('temple', {'active_order_id': 4242});
          keptBy('lake', {'last_order_id': 1717});
          final phone = await conflict([tag('temple'), tag('lake')]);
          final held = Completer<void>();
          coordinators.hold = held;
          final reading = phone.readAtNamed.execute(robotAt(0));
          await pumpEventQueue(times: 200);
          expect(
            await phone.notes.restoreBinding(
              robotAt(0).slot,
              identityOf('lake'),
              tag('lake'),
              at: now,
            ),
            isA<Ok<bool, P2pFailure>>().having((ok) => ok.value, 'value', true),
          );
          held.complete();
          expect(await reading, isA<RobotConflictNotRead>());
          expect(await phone.bindingRows(), [(0, 'lake', 'acknowledged')]);
          expect(
            {
              for (final link in await linksOf(phone))
                link.coordinator?.alias: (link.restored, link.setAside),
            },
            {'temple': (false, false), 'lake': (true, false)},
          );
        },
      );
    },
  );

  test(
    'neither knows the robot: no binding, known nowhere, nothing created anywhere',
    () async {
      final phone = await conflict([tag('temple'), tag('lake')]);
      final read = await phone.readAtNamed.execute(robotAt(0));
      expect(read, isA<RobotConflictAnswered>());
      expect((read as RobotConflictAnswered).knownNowhere, isTrue);
      expect(received(), {
        'temple': ['short'],
        'lake': ['short'],
      });
      expect(coordinators.firstContacts, isEmpty);
      expect(await phone.bindingRows(), isEmpty);
      expect(await phone.inUse(fingerprintOf(internalKey)), contains(0));
      // « Select Host » would send nothing: a link places the robot.
      expect(
        await phone.put.execute(robotAt(0), coordinator('bazaar')),
        refusedAsBound,
      );
      expect(received().keys, unorderedEquals(['temple', 'lake']));
    },
  );

  test(
    'one coordinator silent: the other answers first and is not waited for; nothing bound until the silent one answered; « Retry » reads it alone',
    () async {
      keptBy('temple', {'active_order_id': 4242});
      final phone = await conflict([tag('temple'), tag('lake')]);
      final silent = Completer<void>();
      coordinators.holdByHost[hostOf('lake')] = silent;
      coordinators.scriptByHost[hostOf('lake')] = [RobotReply.unreachable];
      final seen = <String>[];
      final reading = phone.readAtNamed.execute(
        robotAt(0),
        onAnswer: (answer) => seen.add(answer.alias),
      );
      await pumpEventQueue(times: 200);
      expect(seen, ['temple'], reason: 'temple answers while lake is silent');
      silent.complete();
      final read = await reading;
      expect(read, isA<RobotConflictAnswered>());
      final answers = (read as RobotConflictAnswered).answers;
      expect([for (final answer in answers) answer.settled], [true, false]);
      expect(await phone.bindingRows(), isEmpty, reason: 'lake did not answer');
      // « Retry »: lake alone is read again, temple's answer kept.
      final again = await phone.readAtNamed.execute(robotAt(0), kept: answers);
      expect(again, isA<RobotConflictBound>());
      expect(received(), {
        'temple': ['short'],
        'lake': ['short', 'short'],
      });
      expect(await phone.bindingRows(), [(0, 'temple', 'acknowledged')]);
    },
  );

  test(
    'a coordinator that answers « known » with a pair the token does not prove is no answer: nothing bound, and it is not asked again on « Retry »',
    () async {
      keptBy('temple', {'active_order_id': 4242});
      // lake describes robot 0 with the pair of robot 1, which robot 0's token does not unlock.
      coordinators.keepFor(
        robotAt(0).identity,
        'lake',
        network,
        pairs[robotAt(1).identity.hashId] ?? (throw StateError('no pair')),
      );
      final phone = await conflict([tag('temple'), tag('lake')]);
      final read = await phone.readAtNamed.execute(robotAt(0));
      expect(read, isA<RobotConflictAnswered>());
      final answers = (read as RobotConflictAnswered).answers;
      final lake = answers.singleWhere((answer) => answer.alias == 'lake');
      expect(lake.knows, isFalse);
      expect(lake.doesNotKnow, isFalse);
      expect(lake.settled, isTrue);
      expect(switch (lake.shown) {
        Ok(value: Err(failure: RobotPgpKeyNotProven())) => true,
        _ => false,
      }, isTrue);
      expect(await phone.bindingRows(), isEmpty);
      expect(
        await phone.readAtNamed.execute(robotAt(0), kept: answers),
        isA<RobotConflictAnswered>(),
      );
      expect(received(), {
        'temple': ['short'],
        'lake': ['short'],
      });
      expect(await phone.bindingRows(), isEmpty);
    },
  );

  group(
    'a name the list does not give with that very identity gets no request',
    () {
      for (final (name, tags, asked) in [
        (
          'an alias forged: temple under another onion',
          () => [changed('temple'), tag('lake')],
          {'lake'},
        ),
        (
          'an identity changed: lake under another onion',
          () => [tag('temple'), changed('lake')],
          {'temple'},
        ),
        (
          'an alias the list does not have',
          () => [
            tag('temple'),
            WordsNoteCoordinator(alias: 'gone', hash: 'ab' * 32),
          ],
          {'temple'},
        ),
      ]) {
        test(name, () async {
          keptBy('temple', {'active_order_id': 4242});
          keptBy('lake', {'last_order_id': 1717});
          final phone = await conflict(tags());
          final read = await phone.readAtNamed.execute(robotAt(0));
          expect(read, isA<RobotConflictAnswered>());
          expect(
            {
              for (final MapEntry(:key, :value) in received().entries)
                key: value,
            },
            {
              for (final alias in asked) alias: ['short'],
            },
          );
          // One answer only, and it is not enough to bind: the other name cannot be asked.
          expect(await phone.bindingRows(), isEmpty);
          expect((read as RobotConflictAnswered).knownNowhere, isFalse);
        });
      }
    },
  );

  test(
    'the read without a binding refuses, before anything leaves, a robot with a binding and a coordinator no link names with its identity',
    () async {
      keptBy('temple', {'active_order_id': 4242});
      final phone = await conflict([tag('temple'), tag('lake')]);
      // A coordinator the links do not name.
      expect(
        await phone.fetch.readWithoutBinding(coordinator('bazaar'), robotAt(0)),
        refusedAsBound,
      );
      // A robot no link names.
      expect(
        await phone.fetch.readWithoutBinding(coordinator('temple'), robotAt(3)),
        refusedAsBound,
      );
      expect(received(), isEmpty);
      // A robot bound meanwhile (here, by the read at both): refused at either coordinator, its binding's included.
      expect(
        await phone.readAtNamed.execute(robotAt(0)),
        isA<RobotConflictBound>(),
      );
      for (final alias in ['temple', 'lake']) {
        expect(
          await phone.fetch.readWithoutBinding(coordinator(alias), robotAt(0)),
          refusedAsBound,
          reason: alias,
        );
      }
      expect(received(), {
        'temple': ['short'],
        'lake': ['short'],
      });
    },
  );

  group(
    'a coordinator that does not know the robot where the note says its trade is in progress (security review of PR 353, C1)',
    () {
      test(
        'its link open: nothing bound, nothing set aside, its answer not settled, « Retry » reads it alone again',
        () async {
          keptBy('lake', {'last_order_id': 1717});
          final phone = await conflict(
            [tag('temple'), tag('lake')],
            open: {'temple'},
          );
          final read = await phone.readAtNamed.execute(robotAt(0));
          expect(read, isA<RobotConflictAnswered>());
          final answered = read as RobotConflictAnswered;
          expect(answered.knownNowhere, isFalse);
          final temple = answered.answers.singleWhere(
            (answer) => answer.alias == 'temple',
          );
          expect(temple.doesNotKnow, isTrue);
          expect(temple.inProgressThere, isTrue);
          expect(temple.settled, isFalse);
          expect(await phone.bindingRows(), isEmpty);
          expect(
            [for (final link in await linksOf(phone)) link.setAside],
            [false, false],
          );
          // « Retry »: temple alone read again, lake's answer kept; still nothing bound.
          expect(
            await phone.readAtNamed.execute(robotAt(0), kept: answered.answers),
            isA<RobotConflictAnswered>(),
          );
          expect(received(), {
            'temple': ['short', 'short'],
            'lake': ['short'],
          });
          expect(await phone.bindingRows(), isEmpty);
          expect(coordinators.firstContacts, isEmpty);
        },
      );

      test(
        'temple with an order in progress and lake know the robot, bazaar does not where the note says its trade is in progress: « Retry » reads bazaar alone, never temple or lake again, as nothing could be bound (security review of PR 384, R1)',
        () async {
          keptBy('temple', {'active_order_id': 4242});
          keptBy('lake', {'last_order_id': 1717});
          final phone = await conflict(
            [tag('temple'), tag('lake'), tag('bazaar')],
            open: {'bazaar'},
          );
          final read = await phone.readAtNamed.execute(robotAt(0));
          expect(read, isA<RobotConflictAnswered>());
          final askedAgain = <String>[];
          final again = await phone.readAtNamed.execute(
            robotAt(0),
            kept: (read as RobotConflictAnswered).answers,
            onAskAgain: askedAgain.add,
          );
          expect(again, isA<RobotConflictAnswered>());
          expect(askedAgain, isEmpty);
          expect(received(), {
            'temple': ['short'],
            'lake': ['short'],
            'bazaar': ['short', 'short'],
          });
          expect(await phone.bindingRows(), isEmpty);
          expect(coordinators.firstContacts, isEmpty);
        },
      );

      test(
        'the link open is the one of the coordinator that knows it: bound there, the other link set aside',
        () async {
          keptBy('lake', {'active_order_id': 4242});
          final phone = await conflict(
            [tag('temple'), tag('lake')],
            open: {'lake'},
          );
          expect(
            await phone.readAtNamed.execute(robotAt(0)),
            isA<RobotConflictBound>(),
          );
          expect(await phone.bindingRows(), [(0, 'lake', 'acknowledged')]);
        },
      );

      test(
        'neither knows it, one link open: not « known nowhere », « Retry » there',
        () async {
          final phone = await conflict(
            [tag('temple'), tag('lake')],
            open: {'temple'},
          );
          final read = await phone.readAtNamed.execute(robotAt(0));
          expect(read, isA<RobotConflictAnswered>());
          expect((read as RobotConflictAnswered).knownNowhere, isFalse);
          expect(
            [for (final answer in read.answers) answer.inProgressThere],
            [true, false],
          );
        },
      );

      test(
        'an « unknown » kept from a read made before a pass of the note marked its link open: read again on « Retry », nothing bound, nothing set aside (security review of PR 353, R7)',
        () async {
          // lake knows the robot, but is offline at the first read.
          keptBy('lake', {'last_order_id': 1717});
          coordinators.scriptByHost[hostOf('lake')] = [RobotReply.unreachable];
          final phone = await conflict([tag('temple'), tag('lake')]);
          final read = await phone.readAtNamed.execute(robotAt(0));
          expect(read, isA<RobotConflictAnswered>());
          final answers = (read as RobotConflictAnswered).answers;
          final temple = answers.singleWhere(
            (answer) => answer.alias == 'temple',
          );
          // An ordinary « unknown », settled: no link said a trade in progress yet.
          expect(temple.doesNotKnow, isTrue);
          expect(temple.inProgressThere, isFalse);
          expect(temple.settled, isTrue);
          // A pass of the note marks temple's link open.
          await phone.recordLinks([
            linkRead(0, tag('temple'), open: true),
            linkRead(0, tag('lake')),
          ]);
          await phone.bindings.linksRead(network);
          expect(
            {
              for (final link in await linksOf(phone))
                link.coordinator?.alias: link.link.open,
            },
            {'temple': true, 'lake': false},
          );
          // « Retry »: lake now knows the robot; temple's kept « unknown » is not taken, it is read again, under the rule.
          final again = await phone.readAtNamed.execute(
            robotAt(0),
            kept: answers,
          );
          expect(again, isA<RobotConflictAnswered>());
          final answered = again as RobotConflictAnswered;
          expect(answered.knownNowhere, isFalse);
          expect(
            [
              for (final answer in answered.answers)
                (answer.alias, answer.knows, answer.inProgressThere),
            ],
            [('temple', false, true), ('lake', true, false)],
          );
          expect(received(), {
            'temple': ['short', 'short'],
            'lake': ['short', 'short'],
          });
          expect(await phone.bindingRows(), isEmpty);
          expect(
            [for (final link in await linksOf(phone)) link.setAside],
            [false, false],
          );
          expect(coordinators.firstContacts, isEmpty);
          expect(await phone.inUse(fingerprintOf(internalKey)), contains(0));
        },
      );
    },
  );

  test(
    'restoreBinding never sets aside the tag it binds, and a tag that names no link of the robot sets nothing aside (security review of PR 353, R4)',
    () async {
      final phone = await conflict([tag('temple'), tag('lake')]);
      expect(
        await phone.notes.restoreBinding(
          robotAt(0).slot,
          identityOf('temple'),
          tag('temple'),
          at: now,
          setAside: [tag('lake'), tag('temple')],
        ),
        isA<Err<Object?, P2pFailure>>(),
      );
      expect(await phone.bindingRows(), isEmpty);
      expect(
        [
          for (final link in await linksOf(phone))
            (link.restored, link.setAside),
        ],
        [(false, false), (false, false)],
      );
      // A foreign tag: the binding written, nothing set aside.
      expect(
        await phone.notes.restoreBinding(
          robotAt(0).slot,
          identityOf('temple'),
          tag('temple'),
          at: now,
          setAside: [tag('bazaar')],
        ),
        isA<Ok<bool, P2pFailure>>().having((ok) => ok.value, 'value', true),
      );
      expect(await phone.bindingRows(), [(0, 'temple', 'acknowledged')]);
      expect(
        {
          for (final link in await linksOf(phone))
            link.coordinator?.alias: (link.restored, link.setAside),
        },
        {'temple': (true, false), 'lake': (false, false)},
      );
    },
  );

  test(
    'a crash between the link set aside and the binding: the transaction leaves nothing, the robot still in conflict, and the next read binds it',
    () async {
      keptBy('temple', {'active_order_id': 4242});
      final crash = _CrashAtRestoredBinding();
      final database = P2pDatabase.forTesting(
        NativeDatabase.memory().interceptWith(crash),
      );
      final phone = await conflict([
        tag('temple'),
        tag('lake'),
      ], database: database);
      final read = await phone.readAtNamed.execute(robotAt(0));
      expect(crash.crashed, isTrue);
      expect(crash.setAsideBefore, isTrue);
      expect(read, isA<RobotConflictUnrecorded>());
      expect(await phone.bindingRows(), isEmpty);
      expect(
        [
          for (final link in await linksOf(phone))
            (link.restored, link.setAside),
        ],
        [(false, false), (false, false)],
        reason: 'the link set aside and the mark rolled back with the binding',
      );
      expect(await phone.noteLinksOf(robotAt(0)), isA<RobotLinksInConflict>());
      // The next display, as after a restart: read again at both, the robot bound.
      final again = await phone.readAtNamed.execute(robotAt(0));
      expect(again, isA<RobotConflictBound>());
      expect(received(), {
        'temple': ['short', 'short'],
        'lake': ['short', 'short'],
      });
      expect(await phone.bindingRows(), [(0, 'temple', 'acknowledged')]);
    },
  );
}

/// A refusal of the feature, nothing sent: the robot is placed elsewhere, or bound.
final refusedAsBound = isA<Err<Object?, P2pFailure>>().having(
  (refused) => refused.failure,
  'failure',
  isA<RobotBoundToAnotherCoordinatorFailure>(),
);

GarageKeyFingerprint fingerprintOf(NetworkGarageKey key) =>
    switch (key.fingerprint) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    };

/// Throws once at the binding written again from the note, after the links were set aside in the same transaction: a crash between the two.
final class _CrashAtRestoredBinding extends QueryInterceptor {
  bool crashed = false;
  bool setAsideBefore = false;

  void _check(String statement) {
    if (statement.startsWith('UPDATE words_note_links SET robot_unknown_at')) {
      setAsideBefore = true;
    }
    if (crashed ||
        !statement.startsWith('INSERT INTO robot_bindings') ||
        !statement.contains("'acknowledged'")) {
      return;
    }
    crashed = true;
    throw Exception('a crash before the binding');
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    _check(statement);
    return super.runSelect(executor, statement, args);
  }

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    _check(statement);
    return super.runUpdate(executor, statement, args);
  }

  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    _check(statement);
    return super.runInsert(executor, statement, args);
  }
}
