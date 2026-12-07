import 'dart:async';
import 'dart:math';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:p2p/src/domain/p2p_tor_state.dart';
import 'package:p2p/src/domain/repositories/words_note_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/usecases/put_robot_on_coordinator_usecase.dart';
import 'package:p2p/src/domain/words_note_links.dart';
import 'package:p2p/src/domain/words_note_sync.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:test/test.dart';

import 'support/note_relays.dart';
import 'support/robot_coordinators.dart';
import 'support/words_note_device.dart';

/// What the links of the note of the words do on a device (#81, design note `docs/design/garage-key-from-the-words.md` § 4, « What a link does on a device », the second half of step 5), on the feature's real database, repositories and robot use cases, against coordinators played in memory (`FakeRobotCoordinators`, never a real one) whose requests are counted per coordinator and robot: the four cases a link binds nothing in, the binding written again before any request, `RobotUnknown` and the binding set aside, a robot seen without an active order, keys the device has or not, two devices on the same words, and the robot of a link never taken by a new trade.
///
/// Keys: fixed test bytes standing for internal Garage Key 0 of the words and for an external key, never a wallet's; N of the public test phrase « abandon ×11 about » on mainnet for the notes.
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
  // Fixed test bytes 0x01 to 0x20, standing for internal Garage Key 0; 0x41 to 0x60, for the external key.
  final internalKey = NetworkGarageKey(network, keyOf(1));
  final externalKey = NetworkGarageKey(network, keyOf(0x41));
  GarageKeyFingerprint fingerprintOf(NetworkGarageKey key) =>
      switch (key.fingerprint) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };
  final internal = fingerprintOf(internalKey);
  final external = fingerprintOf(externalKey);

  NetworkRobot robotOf(NetworkGarageKey key, int index) =>
      switch (key.firstUsableRobot(index)) {
        Ok(:final value) when value.accountIndex == index => value,
        _ => throw StateError('no robot $index'),
      };
  NetworkRobot robotAt(int index) => robotOf(internalKey, index);

  Coordinator coordinator(String alias) =>
      Federation.robosats.byAlias(alias) ?? (throw StateError(alias));
  CoordinatorIdentity identityOf(String alias) =>
      CoordinatorIdentity.of(coordinator(alias), network) ??
      (throw StateError('no onion'));
  WordsNoteCoordinator tagOf(CoordinatorIdentity identity) =>
      WordsNoteLinks.tagOf(identity) ?? (throw StateError('no tag'));
  WordsNoteCoordinator tag(String alias) => tagOf(identityOf(alias));

  // N of « abandon ×11 about » on mainnet, the design note's vector (§ 4, « Its keys »).
  const noteKeyHex =
      '727734121e7914c7ed554b37e15e4f6bb0887c9a7a61f0b01756b066a3e958cd';
  final noteKey = [
    for (var i = 0; i < 64; i += 2)
      int.parse(noteKeyHex.substring(i, i + 2), radix: 16),
  ];
  WordsNoteKeys keysOfWords() => WordsNoteKeys.fromNoteKey(noteKey);

  late Map<RobotHashId, RobotPgpKey> pairs;
  setUpAll(() {
    // The pairs the coordinators keep, made once: one S2K of 32 MiB each.
    pairs = {
      for (final robot in [robotAt(1), robotAt(2), robotOf(externalKey, 1)])
        robot.identity.hashId: pairOf(robot.identity),
    };
  });

  late FakeRobotCoordinators coordinators;
  late FakeNoteRelays relays;
  final devices = <WordsNoteDevice>[];

  setUp(() {
    coordinators = FakeRobotCoordinators([
      for (var i = 0; i < 8; i++) robotAt(i).identity,
      for (var i = 0; i < 4; i++) robotOf(externalKey, i).identity,
    ]);
    relays = FakeNoteRelays();
  });

  tearDown(() async {
    for (final device in devices) {
      await device.database.close();
    }
    devices.clear();
  });

  /// The robots each coordinator received a request for, by alias, in order: `i<n>` for robot n of the internal key, `x<n>` of the external one.
  Map<String, List<String>> received() {
    final names = {
      for (var i = 0; i < 8; i++) robotAt(i).identity.sessionKey: 'i$i',
      for (var i = 0; i < 4; i++)
        robotOf(externalKey, i).identity.sessionKey: 'x$i',
    };
    final byHost = {
      for (final listed in Federation.robosats.on(network))
        FakeRobotCoordinators.hostOf(listed.shortAlias, network):
            listed.shortAlias,
    };
    final sent = <String, List<String>>{};
    for (final request in coordinators.requests) {
      sent
          .putIfAbsent(byHost[request.url.host] ?? '?', () => [])
          .add(names[request.robot] ?? '?');
    }
    return sent;
  }

  /// [robot] kept by [alias], as after its first contact there from another installation, with [fields] in every answer.
  void keptBy(NetworkRobot robot, String alias, Map<String, Object?> fields) {
    coordinators.keepFor(
      robot.identity,
      alias,
      network,
      pairs[robot.identity.hashId] ?? (throw StateError('no pair')),
    );
    coordinators.fields[robot.identity.sessionKey] = fields;
  }

  WordsNoteDevice device({
    Future<void> Function(Duration)? delay,
    Future<void> Function(RobosatsNetwork)? noteRead,
    Stream<P2pTorReport> Function()? torReports,
    P2pDatabase? database,
    bool close = true,
  }) {
    final made = WordsNoteDevice(
      database ?? P2pDatabase.forTesting(NativeDatabase.memory()),
      coordinators,
      relays,
      pairs,
      keysOfWords,
      now: () => now,
      internalKey: internalKey,
      externalKey: externalKey,
      delay: delay,
      noteRead: noteRead,
      torReports: torReports,
    );
    if (close) devices.add(made);
    return made;
  }

  Matcher refusedAsElsewhere() => isA<Err<Object?, P2pFailure>>().having(
    (err) => err.failure,
    'failure',
    isA<RobotBoundToAnotherCoordinatorFailure>(),
  );
  Matcher answeredUnknown() =>
      isA<Ok<Result<Object?, CoordinatorFailure>, P2pFailure>>().having(
        (ok) => ok.value,
        'answer',
        isA<Err<Object?, CoordinatorFailure>>().having(
          (err) => err.failure,
          'failure',
          isA<RobotUnknown>(),
        ),
      );

  /// A note of [links] at the coordinators of [tags], as the first installation wrote it.
  String noteOfLinks(
    List<WordsNoteLink> links,
    List<WordsNoteCoordinator> tags,
  ) => eventOf(
    WordsNote.compose(
      keysOfWords(),
      WordsNoteContent(index: 0, coordinators: tags, links: links),
      now: now.subtract(const Duration(days: 1)),
      random: Random(links.length),
    ),
  );

  WordsNoteLinkRead linkRead(
    String key,
    int robot,
    WordsNoteCoordinator? coordinator, {
    bool open = false,
    String? handle,
  }) => WordsNoteLinkRead(
    WordsNoteLink(
      key: key,
      robot: robot,
      handle: handle ?? coordinator?.handle ?? (throw StateError('no handle')),
      open: open,
    ),
    coordinator,
  );

  group('the four cases a link binds nothing in', () {
    test(
      'a conflict, a handle without identity, an alias the list no longer has, lake under another onion: nothing bound, nothing sent, and none taken by a new trade',
      () async {
        final phone = await device().withInternalKey();
        // Robot 5, bound on this device to temple for a trade before the note was read.
        await phone.reserve(robotAt(5), identityOf('temple'));
        final lake = identityOf('lake');
        // `lake` given another onion by the list: the design note's « Rebinding » vector.
        final otherLake = CoordinatorIdentity(
          network: network,
          alias: 'lake',
          onion: 'http://${'a' * 56}.onion',
          nodeKeys: lake.nodeKeys,
          nostrKey: lake.nostrKey,
        );
        await phone.recordLinks([
          linkRead('0', 1, tag('temple'), open: true),
          linkRead('0', 1, tag('lake'), open: true),
          linkRead('0', 2, null, handle: '0123456789abcdef', open: true),
          linkRead(
            '0',
            3,
            WordsNoteCoordinator(alias: 'gone', hash: 'ab' * 32),
            open: true,
          ),
          linkRead('0', 4, tagOf(otherLake), open: true),
          linkRead('0', 5, tag('lake'), open: true),
        ]);

        await phone.bindings.linksRead(network);
        await phone.bindings.backgroundReads();

        expect(
          await phone.bindingRows(),
          [(5, 'temple', 'generated')],
          reason: 'robot 5 keeps its binding; nothing else is bound',
        );
        expect(received(), isEmpty);
        expect(
          await phone.noteLinksOf(robotAt(1)),
          // The coordinators of the conflict, in the order of their handles (temple's starts with 6, lake's with e), each the very identity of the list, for the panel (#345).
          RobotLinksInConflict([
            RobotNamedIdentity('temple', coordinator('temple')),
            RobotNamedIdentity('lake', coordinator('lake')),
          ]),
        );
        expect(
          await phone.noteLinksOf(robotAt(2)),
          const RobotLinkWithoutIdentity(),
        );
        expect(
          await phone.noteLinksOf(robotAt(3)),
          const RobotLinkCoordinatorGone('gone', open: true),
        );
        expect(
          await phone.noteLinksOf(robotAt(4)),
          RobotLinkCoordinatorChanged('lake', coordinator('lake'), open: true),
        );
        expect(
          await phone.noteLinksOf(robotAt(5)),
          const RobotLinkBound(
            restored: false,
            setAside: false,
            open: false,
            seenClosed: false,
            others: true,
          ),
        );
        // No read of the app's own accord, and no put either: nothing leaves for any of the four.
        for (final index in [1, 2, 3, 4]) {
          expect(
            await phone.read.execute(robotAt(index)),
            isA<Err<Object?, P2pFailure>>().having(
              (err) => err.failure,
              'failure',
              isA<RobotNotBoundFailure>(),
            ),
          );
          for (final alias in ['temple', 'lake']) {
            expect(
              await phone.put.execute(robotAt(index), coordinator(alias)),
              isA<Err<Object?, P2pFailure>>().having(
                (err) => err.failure,
                'failure',
                isA<RobotBoundToAnotherCoordinatorFailure>(),
              ),
            );
          }
        }
        expect(received(), isEmpty);
        // Robot 5 is read at temple, the coordinator of its binding, and only there.
        await phone.read.execute(robotAt(5));
        expect(received(), {
          'temple': ['i5'],
        });
        // And none of them is taken by a new trade.
        expect(await phone.inUse(internal), containsAll([1, 2, 3, 4, 5]));
        for (final index in [1, 2, 3, 4, 5]) {
          expect(await phone.reserved(robotAt(index), lake), isFalse);
        }
        expect(await phone.reserved(robotAt(0), lake), isTrue);
      },
    );
  });

  group('a link that binds', () {
    test(
      'the binding is written before any request, acknowledged, produced; the open robot is read at its coordinator only; RobotUnknown sets it aside for good',
      () async {
        final gate = Completer<void>();
        final waits = <Duration>[];
        final phone = await device(
          delay: (wait) {
            waits.add(wait);
            return gate.future;
          },
        ).withInternalKey();
        await phone.recordLinks([linkRead('0', 0, tag('temple'), open: true)]);
        // Before the links act, the robot is already in use for a new trade.
        expect(await phone.inUse(internal), contains(0));

        await phone.bindings.linksRead(network);

        // Bound again, before any request: nothing has left yet.
        expect(await phone.bindingRows(), [(0, 'temple', 'acknowledged')]);
        expect(received(), isEmpty);
        expect(
          await phone.noteLinksOf(robotAt(0)),
          const RobotLinkBound(
            restored: true,
            setAside: false,
            open: true,
            seenClosed: false,
            others: false,
          ),
        );
        // The read waits 20 s and a share of 40 s drawn at random.
        expect(waits, [const Duration(seconds: 20)]);
        gate.complete();
        await phone.bindings.backgroundReads();

        // temple does not know it: read once, there only, and set aside.
        expect(received(), {
          'temple': ['i0'],
        });
        expect(
          await phone.noteLinksOf(robotAt(0)),
          const RobotLinkBound(
            restored: true,
            setAside: true,
            open: true,
            seenClosed: false,
            others: false,
          ),
        );
        // No more automatic read: the Garage's read answers the RobotUnknown recorded, and nothing leaves.
        expect(
          await phone.read.execute(robotAt(0)),
          isA<Ok<Result<Object?, CoordinatorFailure>, P2pFailure>>().having(
            (ok) => ok.value,
            'answer',
            isA<Err<Object?, CoordinatorFailure>>().having(
              (err) => err.failure,
              'failure',
              isA<RobotUnknown>(),
            ),
          ),
        );
        await phone.bindings.linksRead(network);
        await phone.bindings.backgroundReads();
        expect(received(), {
          'temple': ['i0'],
        });
        // « Retry », the user's: read back again at temple, never a first contact, and never another coordinator.
        expect(
          await phone.put.execute(robotAt(0), coordinator('temple')),
          isA<Ok<Result<Object?, CoordinatorFailure>, P2pFailure>>().having(
            (ok) => ok.value,
            'answer',
            isA<Err<Object?, CoordinatorFailure>>().having(
              (err) => err.failure,
              'failure',
              isA<RobotUnknown>(),
            ),
          ),
        );
        expect(
          await phone.put.execute(robotAt(0), coordinator('lake')),
          isA<Err<Object?, P2pFailure>>().having(
            (err) => err.failure,
            'failure',
            isA<RobotBoundToAnotherCoordinatorFailure>(),
          ),
        );
        expect(coordinators.firstContacts, isEmpty);
        expect(received(), {
          'temple': ['i0', 'i0'],
        });
        // And never taken by a new trade.
        expect(await phone.reserved(robotAt(0), identityOf('lake')), isFalse);
        expect(await phone.inUse(internal), contains(0));
      },
    );

    test(
      'a robot seen without an active order is seen closed, and the note it writes no longer says open',
      () async {
        final phone = await device().withInternalKey();
        keptBy(robotAt(1), 'lake', {'last_order_id': 77});
        keptBy(robotAt(2), 'temple', {'active_order_id': 88});
        await phone.recordLinks([
          linkRead('0', 1, tag('lake'), open: true),
          linkRead('0', 2, tag('temple'), open: true),
        ]);

        await phone.bindings.linksRead(network);
        await phone.bindings.backgroundReads();

        // Robot 1, without an active order, has its last order read right after it, at the same coordinator (#365): lake does not have order 77, so nothing is recorded and the robot is seen closed.
        expect(received().map((alias, robots) => MapEntry(alias, robots)), {
          'lake': ['i1', 'i1'],
          'temple': ['i2'],
        });
        expect(coordinators.orderReads, hasLength(1));
        expect(
          await phone.noteLinksOf(robotAt(1)),
          isA<RobotLinkBound>().having(
            (l) => l.seenClosed,
            'seen closed',
            true,
          ),
        );
        expect(
          await phone.noteLinksOf(robotAt(2)),
          isA<RobotLinkBound>().having(
            (l) => l.seenClosed,
            'seen closed',
            false,
          ),
        );
        // The next read of robot 1, by the Garage, records nothing more: `closed_seen_at` is set once.
        await phone.read.execute(robotAt(1));

        phone.sync().opened(network);
        await phone.settled();
        final written = relays.published.isEmpty
            ? throw StateError('nothing written')
            : WordsNote.read(keysOfWords(), relays.published.last.$2);
        expect(
          switch (written) {
            Ok(:final value) => {
              for (final link in value.links) (link.robot, link.open),
            },
            Err(:final failure) => throw StateError('$failure'),
          },
          {(1, false), (2, true)},
        );
      },
    );
  });

  group('which keys a link names', () {
    test(
      'a key the device does not have: nothing; an x link whose prefix is an internal key\'s binds that key\'s robot; the external key\'s robots too',
      () async {
        final phone = await device().withInternalKey();
        await phone.recordLinks([
          // Internal key 7, never activated here.
          linkRead('7', 0, tag('temple'), open: true),
          // An external key this device does not have.
          linkRead('x${'0' * 16}', 0, tag('temple'), open: true),
          // The internal key 0, named by `x` and its fingerprint's start: an imported key that became internal.
          linkRead('x${internal.hex.substring(0, 16)}', 3, tag('temple')),
          // The external key of the vault.
          linkRead('x${external.hex.substring(0, 16)}', 1, tag('bazaar')),
        ]);
        expect(await phone.inUse(internal), {3});
        expect(await phone.inUse(external), {1});

        await phone.bindings.linksRead(network);
        await phone.bindings.backgroundReads();

        expect(await phone.bindingRows(), [
          (1, 'bazaar', 'acknowledged'),
          (3, 'temple', 'acknowledged'),
        ]);
        // Every robot bound again is read in the background, open or not (#365): each at its own coordinator, which does not know it.
        expect(received(), {
          'temple': ['i3'],
          'bazaar': ['x1'],
        });
        expect(
          await phone.noteLinksOf(robotAt(3)),
          isA<RobotLinkBound>().having((l) => l.restored, 'restored', true),
        );
        expect(await phone.noteLinksOf(robotAt(0)), const RobotWithoutLink());
        expect(await phone.reserved(robotAt(0), identityOf('lake')), isTrue);
      },
    );
  });

  test(
    'two devices on the same words: one binds again what the other wrote, then writes the union; nothing loops',
    () async {
      final first = await device().withInternalKey();
      await first.reserve(robotAt(0), identityOf('temple'), open: true);
      await first.reserve(robotAt(1), identityOf('lake'));
      first.sync().opened(network);
      await first.settled();
      expect(relays.published, isNotEmpty);

      // The second phone, on a new book: it binds robots 0 and 1 again, and writes them.
      final second = await device().withInternalKey();
      final secondRun = second.sync();
      secondRun.opened(network);
      await second.settled();
      expect(await second.bindingRows(), [
        (0, 'temple', 'acknowledged'),
        (1, 'lake', 'acknowledged'),
      ]);
      // Its new trade takes robot 2, at bazaar, and its note carries the union.
      expect(await second.reserved(robotAt(2), identityOf('bazaar')), isTrue);
      secondRun.keyActivated(network);
      await second.settled();
      expect(_robotsOf(relays.published.last.$2, keysOfWords()), {0, 1, 2});

      // The first phone, at its next run, binds robot 2 again and writes the union once.
      final before = relays.published.length;
      first.sync().opened(network);
      await first.settled();
      expect(await first.bindingRows(), [
        (0, 'temple', 'generated'),
        (1, 'lake', 'generated'),
        (2, 'bazaar', 'acknowledged'),
      ]);
      expect(relays.published.length, before + 6);

      // Then nothing moves: the second phone reads the first's last note once (robot 2 comes back to it as a link of its own binding, written already), and from then on no opening writes, and no link or binding is added: a binding bound again is not a new link.
      for (final phone in [first, second]) {
        phone.sync().opened(network);
        await phone.settled();
      }
      final settled = relays.published.length;
      final links = [
        for (final phone in [first, second]) (await phone.links()).length,
      ];
      for (var round = 0; round < 2; round++) {
        for (final phone in [first, second]) {
          phone.sync().opened(network);
          await phone.settled();
        }
      }
      expect(relays.published.length, settled);
      expect([
        for (final phone in [first, second]) (await phone.links()).length,
      ], links);
      expect(await first.bindingRows(), hasLength(3));
      expect(await second.bindingRows(), hasLength(3));
      // Each robot went to its own coordinator only: robots 1 and 2, bound again on one phone, are read there in the background too (#365).
      expect(
        received().keys.toSet(),
        everyElement(isIn({'temple', 'lake', 'bazaar'})),
      );
      expect(received()['temple'] ?? const [], everyElement('i0'));
      expect(received()['lake'] ?? const [], everyElement('i1'));
      expect(received()['bazaar'] ?? const [], everyElement('i2'));
    },
  );

  group('the guards of the review of PR 342', () {
    test(
      '« Select Host » while the note is read waits for it, and sends nothing to the coordinator chosen when the note places the robot elsewhere (P6)',
      () async {
        final note = Completer<void>();
        final phone = await device(
          noteRead: (_) => note.future,
        ).withInternalKey();
        // The user's put of robot 0 at lake, while the note is still being read.
        final put = phone.put.execute(robotAt(0), coordinator('lake'));
        await pumpEventQueue();
        expect(received(), isEmpty);
        // The note arrives: robot 0 at temple, bound again.
        await phone.recordLinks([linkRead('0', 0, tag('temple'), open: true)]);
        await phone.bindings.linksRead(network);
        note.complete();
        expect(await put, refusedAsElsewhere());
        await phone.bindings.backgroundReads();
        expect(coordinators.firstContacts, isEmpty);
        // Robot 0 is read at temple in the background, as a binding bound again; lake receives nothing.
        expect(received(), {
          'temple': ['i0'],
        });
        expect(await phone.bindingRows(), [(0, 'temple', 'acknowledged')]);
      },
    );

    test(
      'a link recorded between the put\'s look at the links and the binding still stops the first contact: the statement that binds refuses it (U5)',
      () async {
        final phone = await device().withInternalKey();
        expect(
          await phone.bindingsRepository.recordGeneratedKey(network, internal),
          isA<Ok<Object?, Failure>>(),
        );
        // A put that does not look at the links stands for the one whose look came before the link was recorded.
        final blind = PutRobotOnCoordinatorUsecase(
          phone.fetch,
          phone.bindingsRepository,
          phone.limiter,
        );
        await phone.recordLinks([
          linkRead('0', 3, tag('temple')),
          linkRead('0', 3, tag('lake')),
        ]);
        expect(
          await blind.execute(robotAt(3), coordinator('lake')),
          refusedAsElsewhere(),
        );
        expect(received(), isEmpty);
        expect(await phone.bindingRows(), isEmpty);
        // Robot 1, which no link names, goes: the guard is the links', not the put's.
        expect(
          await blind.execute(robotAt(1), coordinator('lake')),
          isA<Ok<Object?, P2pFailure>>(),
        );
        expect(received(), {
          'lake': ['i1'],
        });
      },
    );

    test(
      'a robot bound here that a link places at another coordinator never gets a first contact: « Retry » reads it back only',
      () async {
        final phone = await device().withInternalKey();
        // Reserved here at temple, its first request never sent; a note of another phone places it at lake, in progress.
        await phone.reserve(robotAt(5), identityOf('temple'));
        await phone.recordLinks([linkRead('0', 5, tag('lake'), open: true)]);
        await phone.bindings.linksRead(network);
        await phone.bindings.backgroundReads();
        expect(
          await phone.put.execute(robotAt(5), coordinator('temple')),
          answeredUnknown(),
        );
        expect(coordinators.firstContacts, isEmpty);
        expect(received(), {
          'temple': ['i5'],
        });
      },
    );

    test(
      'a link of the other network only, at a coordinator that changed: the put of the unbound robot is refused, nothing sent',
      () async {
        final phone = await device().withInternalKey();
        final temple = CoordinatorIdentity.of(
          coordinator('temple'),
          RobosatsNetwork.testnet,
        );
        if (temple == null) fail('no testnet temple');
        final changed = CoordinatorIdentity(
          network: RobosatsNetwork.testnet,
          alias: 'temple',
          onion: 'http://${'b' * 56}.onion',
          nodeKeys: temple.nodeKeys,
          nostrKey: temple.nostrKey,
        );
        expect(
          await phone.notes.recordLinks(RobosatsNetwork.testnet, [
            linkRead('x${internal.hex.substring(0, 16)}', 6, tagOf(changed)),
          ]),
          isA<Ok<Object?, Failure>>(),
        );
        for (final alias in ['temple', 'lake']) {
          expect(
            await phone.put.execute(robotAt(6), coordinator(alias)),
            refusedAsElsewhere(),
          );
        }
        expect(received(), isEmpty);
        expect(await phone.inUse(internal), contains(6));
      },
    );

    test(
      'a crash between the two writes of a binding bound again leaves no binding without its mark, and no mark without its binding: after the restart, no first contact',
      () async {
        final crash = _CrashBetweenRestoreWrites();
        final database = P2pDatabase.forTesting(
          NativeDatabase.memory().interceptWith(crash),
        );
        final first = await device(database: database).withInternalKey();
        await first.recordLinks([linkRead('0', 0, tag('temple'), open: true)]);
        await first.bindings.linksRead(network);
        expect(crash.crashed, isTrue);
        // The binding failed after the links were marked: the one transaction of `restoreBinding` rolled the mark back with it (security review of PR 350, R8, #352).
        expect(await first.bindingRows(), isEmpty);
        expect(
          [for (final link in await first.links()) link.restored],
          [false],
        );
        // The restart: the same book, new objects, a new run.
        final second = device(database: database, close: false);
        await second.bindings.linksRead(network);
        await second.bindings.backgroundReads();
        expect(await second.bindingRows(), [(0, 'temple', 'acknowledged')]);
        expect(
          await second.put.execute(robotAt(0), coordinator('temple')),
          answeredUnknown(),
        );
        expect(coordinators.firstContacts, isEmpty);
        expect(received().keys, ['temple']);
      },
    );

    test(
      'a note that comes while the links of the majority are written is recorded before a new trade goes (U6)',
      () async {
        final phone = await device().withInternalKey();
        final relaysOfNet = nostrRelaysOfNetwork(Federation.robosats, network);
        final early = noteOfLinks(
          [WordsNoteLink.internal(0, 1, tag('lake'))],
          [tag('lake')],
        );
        final late = noteOfLinks(
          [WordsNoteLink.internal(0, 0, tag('temple'), open: true)],
          [tag('temple')],
        );
        final fifth = Completer<void>();
        final last = Completer<void>();
        for (final (i, relay) in relaysOfNet.indexed) {
          relays.on(relay).add(i < 4 ? early : late);
          if (i >= 4) {
            relays.answers[relay] = (stored, filters) async {
              await (i == 4 ? fifth.future : last.future);
              return NostrRelayRead(
                events: FakeNoteRelays.matching(stored, filters),
                complete: true,
                label: 'answered',
              );
            };
          }
        }
        final gated = _GatedNotes(phone.notes);
        final sync = WordsNoteSync(
          relays: relays,
          compute: InlineNoteCompute(),
          keys: TestWordsNoteKeys(keysOfWords),
          notes: gated,
          bindings: phone.records.noteBindingsOf,
          activated: phone.book.activatedKeys,
          activateUpTo: (network, index) async => const Ok(0),
          federation: Federation.robosats,
          clock: () => now,
          readDeadline: const Duration(seconds: 5),
          relayReadLimit: const Duration(seconds: 2),
          newTradeWait: const Duration(seconds: 5),
        );
        final trade = sync.beforeNewTrade(network);
        // Four relays answered: the links of their notes are being written.
        await gated.entered.future;
        // The fifth relay's note comes meanwhile.
        fifth.complete();
        await pumpEventQueue();
        gated.gate.complete();
        await trade;
        expect(await phone.inUse(internal), containsAll([0, 1]));
        expect(await phone.reserved(robotAt(0), identityOf('lake')), isFalse);
        last.complete();
        await sync.readingEnded(network);
      },
    );

    test(
      'the links act as soon as the majority answered; a contrary link the slow relay gives later changes nothing, and its coordinator receives nothing',
      () async {
        final phone = await device().withInternalKey();
        keptBy(robotAt(2), 'temple', {'active_order_id': 88});
        final relaysOfNet = nostrRelaysOfNetwork(Federation.robosats, network);
        final first = noteOfLinks(
          [WordsNoteLink.internal(0, 2, tag('temple'), open: true)],
          [tag('temple')],
        );
        final contrary = noteOfLinks(
          [WordsNoteLink.internal(0, 2, tag('lake'), open: true)],
          [tag('lake')],
        );
        final slow = Completer<void>();
        for (final (i, relay) in relaysOfNet.indexed) {
          relays.on(relay).add(i < 5 ? first : contrary);
          if (i == 5) {
            relays.answers[relay] = (stored, filters) async {
              await slow.future;
              return NostrRelayRead(
                events: FakeNoteRelays.matching(stored, filters),
                complete: true,
                label: 'answered',
              );
            };
          }
        }
        final sync = WordsNoteSync(
          relays: relays,
          compute: InlineNoteCompute(),
          keys: TestWordsNoteKeys(keysOfWords),
          notes: phone.notes,
          bindings: phone.records.noteBindingsOf,
          activated: phone.book.activatedKeys,
          activateUpTo: (network, index) async => const Ok(0),
          linksRead: phone.bindings.linksRead,
          federation: Federation.robosats,
          clock: () => now,
          readDeadline: const Duration(seconds: 5),
          relayReadLimit: const Duration(seconds: 2),
          newTradeWait: const Duration(seconds: 5),
        );
        final pass = phone.bindings.passes.first;
        unawaited(sync.beforeNewTrade(network));
        // The majority answered, the slow relay not yet: robot 2 is bound again to temple, and read there.
        await pass;
        expect(slow.isCompleted, isFalse);
        expect(await phone.bindingRows(), [(2, 'temple', 'acknowledged')]);
        await phone.bindings.backgroundReads();
        expect(received(), {
          'temple': ['i2'],
        });
        // The slow relay gives the contrary link: the binding stays, lake receives nothing.
        slow.complete();
        await sync.readingEnded(network);
        await phone.bindings.backgroundReads();
        expect(await phone.bindingRows(), [(2, 'temple', 'acknowledged')]);
        expect(
          await phone.noteLinksOf(robotAt(2)),
          isA<RobotLinkBound>().having((l) => l.others, 'others', isTrue),
        );
        expect(received(), {
          'temple': ['i2'],
        });
        expect(coordinators.firstContacts, isEmpty);
      },
    );

    test(
      'the external key imported after the note was read: its links act at once, with no relay read',
      () async {
        final phone = await device().withInternalKey();
        phone.externalStored = false;
        await phone.recordLinks([
          linkRead('x${external.hex.substring(0, 16)}', 1, tag('bazaar')),
        ]);
        await phone.bindings.linksRead(network);
        expect(await phone.bindingRows(), isEmpty);
        phone.externalStored = true;
        final pass = phone.bindings.passes.first;
        phone.bindings.keysChanged(network);
        expect(await pass, network);
        expect(await phone.bindingRows(), [(1, 'bazaar', 'acknowledged')]);
        expect(relays.reads, isEmpty);
        // And the robot bound again is read in the background, at its coordinator only (#365).
        await phone.bindings.backgroundReads();
        expect(received(), {
          'bazaar': ['x1'],
        });
      },
    );

    test(
      'Tor not ready: the bindings are written at once, and the background reads wait for Tor',
      () async {
        final tor = StreamController<P2pTorReport>.broadcast();
        addTearDown(tor.close);
        final phone = await device(
          torReports: () => tor.stream,
        ).withInternalKey();
        keptBy(robotAt(2), 'temple', {'active_order_id': 88});
        await phone.recordLinks([linkRead('0', 2, tag('temple'), open: true)]);
        await phone.bindings.linksRead(network);
        expect(await phone.bindingRows(), [(2, 'temple', 'acknowledged')]);
        await pumpEventQueue();
        tor.add(P2pTorReport(P2pTorState.connecting));
        await pumpEventQueue();
        expect(received(), isEmpty);
        tor.add(P2pTorReport(P2pTorState.ready));
        await phone.bindings.backgroundReads();
        expect(received(), {
          'temple': ['i2'],
        });
      },
    );

    test(
      'Tor not ready when the note would be read: the links already kept act all the same, from the book alone',
      () async {
        final phone = await device().withInternalKey();
        await phone.recordLinks([linkRead('0', 0, tag('temple'))]);
        final sync = WordsNoteSync(
          relays: relays,
          compute: InlineNoteCompute(),
          keys: TestWordsNoteKeys(keysOfWords),
          notes: phone.notes,
          bindings: phone.records.noteBindingsOf,
          activated: phone.book.activatedKeys,
          activateUpTo: (network, index) async => const Ok(0),
          linksRead: phone.bindings.linksRead,
          federation: Federation.robosats,
          clock: () => now,
          torReports: () => const Stream<P2pTorReport>.empty(),
          readDeadline: const Duration(seconds: 5),
          relayReadLimit: const Duration(seconds: 2),
          newTradeWait: const Duration(seconds: 5),
        );
        final pass = phone.bindings.passes.first;
        sync.opened(network);
        await pass;
        expect(relays.reads, isEmpty);
        expect(await phone.bindingRows(), [(0, 'temple', 'acknowledged')]);
        await sync.readingEnded(network);
        // The robot bound again is read in the background, at its coordinator only (#365).
        await phone.bindings.backgroundReads();
        expect(received(), {
          'temple': ['i0'],
        });
      },
    );
  });
}

/// The robots the note [event] links.
Set<int> _robotsOf(String event, WordsNoteKeys keys) =>
    switch (WordsNote.read(keys, event)) {
      Ok(:final value) => {for (final link in value.links) link.robot},
      Err(:final failure) => throw StateError('$failure'),
    };

/// Throws at the second of the two writes of a binding bound again from a link (the mark of its links, and the binding), whichever comes second, once: a crash between them.
final class _CrashBetweenRestoreWrites extends QueryInterceptor {
  int _seen = 0;
  bool crashed = false;

  bool _ofRestore(String statement) =>
      statement.startsWith('UPDATE words_note_links SET produced_binding') ||
      (statement.startsWith('INSERT INTO robot_bindings') &&
          statement.contains("'acknowledged'"));

  void _check(String statement) {
    if (crashed || !_ofRestore(statement)) return;
    if (++_seen == 2) {
      crashed = true;
      throw Exception('a crash between the two writes');
    }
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

  @override
  Future<void> runCustom(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    _check(statement);
    return super.runCustom(executor, statement, args);
  }
}

/// The book of the note of the words whose first record of links waits for [gate], [entered] completed when it starts: the write of the links of the majority, held.
final class _GatedNotes implements WordsNoteRepository {
  final WordsNoteRepository _inner;
  final Completer<void> entered = Completer<void>();
  final Completer<void> gate = Completer<void>();
  var _first = true;

  _GatedNotes(this._inner);

  @override
  Future<Result<void, P2pFailure>> recordLinks(
    RobosatsNetwork network,
    Iterable<WordsNoteLinkRead> links,
  ) async {
    if (_first) {
      _first = false;
      entered.complete();
      await gate.future;
    }
    return _inner.recordLinks(network, links);
  }

  @override
  Future<Result<WordsNoteStanding, P2pFailure>> standingOf(
    RobosatsNetwork network,
  ) => _inner.standingOf(network);

  @override
  Future<Result<void, P2pFailure>> recordKeyIndex(
    RobosatsNetwork network,
    int index,
  ) => _inner.recordKeyIndex(network, index);

  @override
  Future<Result<void, P2pFailure>> recordReading(
    RobosatsNetwork network, {
    required DateTime at,
    required bool full,
  }) => _inner.recordReading(network, at: at, full: full);

  @override
  Future<Result<void, P2pFailure>> recordDeposit(
    RobosatsNetwork network, {
    required DateTime at,
    required String digest,
  }) => _inner.recordDeposit(network, at: at, digest: digest);

  @override
  Future<Result<List<WordsNoteLinkRead>, P2pFailure>> linksOf(
    RobosatsNetwork network,
  ) => _inner.linksOf(network);

  @override
  Future<Result<List<StoredWordsNoteLink>, P2pFailure>> allLinks() =>
      _inner.allLinks();

  @override
  Future<Result<List<StoredWordsNoteLink>, P2pFailure>> linksNaming(
    RobotSlot robot,
  ) => _inner.linksNaming(robot);

  @override
  Future<Result<bool, P2pFailure>> restoreBinding(
    RobotSlot robot,
    CoordinatorIdentity coordinator,
    WordsNoteCoordinator tag, {
    required DateTime at,
    Iterable<WordsNoteCoordinator> setAside = const [],
  }) => _inner.restoreBinding(
    robot,
    coordinator,
    tag,
    at: at,
    setAside: setAside,
  );

  @override
  Future<Result<void, P2pFailure>> recordRobotUnknown(
    RobotSlot robot,
    WordsNoteCoordinator tag, {
    required DateTime at,
  }) => _inner.recordRobotUnknown(robot, tag, at: at);

  @override
  Future<Result<void, P2pFailure>> recordSeenClosed(
    RobotSlot robot,
    WordsNoteCoordinator tag, {
    required DateTime at,
  }) => _inner.recordSeenClosed(robot, tag, at: at);
}
