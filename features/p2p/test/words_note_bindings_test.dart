import 'dart:async';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:p2p/src/data/garage_key_book_repository_impl.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/data/robot_binding_repository_impl.dart';
import 'package:p2p/src/data/trade_record_repository_impl.dart';
import 'package:p2p/src/data/words_note_repository_impl.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:p2p/src/domain/repositories/words_note_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/robot_request_limiter.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/domain/usecases/close_robot_sessions_usecase.dart';
import 'package:p2p/src/domain/usecases/fetch_robot_usecase.dart';
import 'package:p2p/src/domain/usecases/put_robot_on_coordinator_usecase.dart';
import 'package:p2p/src/domain/usecases/read_robot_on_coordinator_usecase.dart';
import 'package:p2p/src/domain/usecases/read_robot_standing_usecase.dart';
import 'package:p2p/src/domain/usecases/release_robot_usecase.dart';
import 'package:p2p/src/domain/words_note_bindings.dart';
import 'package:p2p/src/domain/words_note_key_source.dart';
import 'package:p2p/src/domain/words_note_links.dart';
import 'package:p2p/src/domain/words_note_sync.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:test/test.dart';

import 'support/note_relays.dart';
import 'support/robot_coordinators.dart';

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
  final devices = <_Device>[];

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

  _Device device({Future<void> Function(Duration)? delay}) {
    final made = _Device(
      P2pDatabase.forTesting(NativeDatabase.memory()),
      coordinators,
      relays,
      pairs,
      keysOfWords,
      now: () => now,
      internalKey: internalKey,
      externalKey: externalKey,
      delay: delay,
    );
    devices.add(made);
    return made;
  }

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
          const RobotLinksInConflict(),
        );
        expect(
          await phone.noteLinksOf(robotAt(2)),
          const RobotLinkWithoutIdentity(),
        );
        expect(
          await phone.noteLinksOf(robotAt(3)),
          const RobotLinkCoordinatorGone('gone'),
        );
        expect(
          await phone.noteLinksOf(robotAt(4)),
          RobotLinkCoordinatorChanged('lake', coordinator('lake')),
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

        expect(received().map((alias, robots) => MapEntry(alias, robots)), {
          'lake': ['i1'],
          'temple': ['i2'],
        });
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
        expect(received(), isEmpty, reason: 'no link is open');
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
      // Each robot went to its own coordinator only.
      expect(received().keys.toSet(), isNot(contains('lake')));
      expect(received()['temple'] ?? const [], everyElement('i0'));
    },
  );
}

/// The robots the note [event] links.
Set<int> _robotsOf(String event, WordsNoteKeys keys) =>
    switch (WordsNote.read(keys, event)) {
      Ok(:final value) => {for (final link in value.links) link.robot},
      Err(:final failure) => throw StateError('$failure'),
    };

/// One device: its book, its repositories, its robot use cases and what the links do, over coordinators and relays shared with the other devices of the test.
final class _Device {
  final P2pDatabase database;
  final FakeRobotCoordinators coordinators;
  final FakeNoteRelays relays;
  final WordsNoteKeys Function() keys;
  final DateTime Function() now;
  final NetworkGarageKey internalKey;
  final NetworkGarageKey externalKey;
  final RobotRequestLimiter limiter = RobotRequestLimiter(
    elapsed: () => Duration.zero,
    delay: (_) => Future<void>.value(),
    random: () => 0.5,
  );
  late final RobotBindingRepositoryImpl bindingsRepository;
  late final TradeRecordRepositoryImpl records;
  late final WordsNoteRepositoryImpl notes;
  late final GarageKeyBookRepositoryImpl book;
  late final ReadRobotOnCoordinatorUsecase read;
  late final PutRobotOnCoordinatorUsecase put;
  late final ReadRobotStandingUsecase standing;
  late final WordsNoteBindings bindings;
  final List<Future<void>> _waits = [];

  _Device(
    this.database,
    this.coordinators,
    this.relays,
    Map<RobotHashId, RobotPgpKey> pairs,
    this.keys, {
    required this.now,
    required this.internalKey,
    required this.externalKey,
    Future<void> Function(Duration)? delay,
  }) {
    bindingsRepository = RobotBindingRepositoryImpl(database, clock: now);
    records = TradeRecordRepositoryImpl(database, clock: now);
    notes = WordsNoteRepositoryImpl(database);
    book = GarageKeyBookRepositoryImpl(database, clock: now);
    final fetch = FetchRobotUsecase(
      CoordinatorClient(coordinators, clock: now),
      bindingsRepository,
      PairsByRobot(pairs),
    );
    read = ReadRobotOnCoordinatorUsecase(
      fetch,
      bindingsRepository,
      limiter,
      Federation.robosats,
      notes: notes,
      clock: now,
    );
    put = PutRobotOnCoordinatorUsecase(
      fetch,
      bindingsRepository,
      limiter,
      notes: notes,
      clock: now,
    );
    standing = ReadRobotStandingUsecase(bindingsRepository, notes: notes);
    bindings = WordsNoteBindings(
      notes: notes,
      activated: book.activatedKeys,
      external: (network) async => Ok(
        network == RobosatsNetwork.mainnet ? _fingerprint(externalKey) : null,
      ),
      bindings: records.noteBindingsOf,
      robotOf: (slot) async {
        for (final key in [internalKey, externalKey]) {
          if (_fingerprint(key) == slot.keyFingerprint) {
            return key.firstUsableRobot(slot.accountIndex);
          }
        }
        return const Err(TradeKeyMissingFailure());
      },
      read: read,
      release: ReleaseRobotUsecase(
        limiter,
        CloseRobotSessionsUsecase(RecordingSessions()),
      ),
      federation: Federation.robosats,
      clock: now,
      delay: delay ?? (_) => Future<void>.value(),
      random: () => 0,
    );
  }

  static GarageKeyFingerprint _fingerprint(NetworkGarageKey key) =>
      switch (key.fingerprint) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };

  /// Internal Garage Key 0 activated with the fingerprint of [internalKey].
  Future<_Device> withInternalKey() async {
    expect(
      await book.activate(
        RobosatsNetwork.mainnet,
        0,
        _fingerprint(internalKey),
      ),
      isA<Ok<Object?, Failure>>(),
    );
    return this;
  }

  /// [robot] reserved for a new trade at [coordinator], with a pending take when [open].
  Future<void> reserve(
    NetworkRobot robot,
    CoordinatorIdentity coordinator, {
    bool open = false,
  }) async {
    final reservation = switch (await records.reserveForNewTrade(
      robot.slot,
      coordinator,
    )) {
      Ok(value: final value?) => value,
      final other => throw StateError('not reserved: $other'),
    };
    if (!open) return;
    expect(
      await records.recordPendingTake(
        reservation,
        orderId: 1000 + robot.accountIndex,
        role: TradeRole.buyer,
      ),
      isA<Ok<Object?, Failure>>(),
    );
  }

  /// Whether a new trade's reservation of [robot] at [coordinator] binds it.
  Future<bool> reserved(
    NetworkRobot robot,
    CoordinatorIdentity coordinator,
  ) async =>
      switch (await records.reserveForNewTrade(robot.slot, coordinator)) {
        Ok(:final value) => value != null,
        Err(:final failure) => throw StateError('$failure'),
      };

  Future<Set<int>> inUse(GarageKeyFingerprint key) async =>
      switch (await records.newTradeStandingOf(RobosatsNetwork.mainnet, key)) {
        Ok(:final value) => value.indexesInUse,
        Err(:final failure) => throw StateError('$failure'),
      };

  Future<void> recordLinks(List<WordsNoteLinkRead> links) async => expect(
    await notes.recordLinks(RobosatsNetwork.mainnet, links),
    isA<Ok<Object?, Failure>>(),
  );

  Future<List<StoredWordsNoteLink>> links() async =>
      switch (await notes.allLinks()) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };

  Future<RobotNoteLinks> noteLinksOf(NetworkRobot robot) async =>
      switch (await standing.execute(robot)) {
        Ok(:final value) => value.noteLinks,
        Err(:final failure) => throw StateError('$failure'),
      };

  /// The bindings of the book, by robot index: the coordinator's alias and the provenance.
  Future<List<(int, String, String)>> bindingRows() async => [
    for (final row
        in await database
            .customSelect(
              'SELECT robot_index, coordinator_alias, provenance FROM robot_bindings '
              'ORDER BY robot_index',
            )
            .get())
      (
        row.read<int>('robot_index'),
        row.read<String>('coordinator_alias'),
        row.read<String>('provenance'),
      ),
  ];

  /// A new run of the app's note of the words on this device, its links acting.
  WordsNoteSync sync() {
    final sync = WordsNoteSync(
      relays: relays,
      compute: InlineNoteCompute(),
      keys: _Keys(keys),
      notes: notes,
      bindings: records.noteBindingsOf,
      activated: book.activatedKeys,
      activateUpTo: (network, index) async => const Ok(0),
      linksRead: (network) async {
        await bindings.linksRead(network);
        _waits.add(bindings.backgroundReads());
      },
      federation: Federation.robosats,
      clock: now,
      readDeadline: const Duration(seconds: 5),
      relayReadLimit: const Duration(seconds: 2),
      newTradeWait: const Duration(seconds: 5),
    );
    _last = sync;
    return sync;
  }

  WordsNoteSync? _last;

  /// The last run's reading and writes ended, and the background reads they started.
  Future<void> settled() async {
    final sync = _last;
    if (sync != null) {
      await sync.readingEnded(RobosatsNetwork.mainnet);
      // The writes run after the reading, one after the other: their end is a reading that never starts again, so wait for their outcome on the relays.
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    await Future.wait(_waits);
    _waits.clear();
  }
}

final class _Keys implements WordsNoteKeySource {
  final WordsNoteKeys Function() _derive;

  _Keys(this._derive);

  @override
  Future<Result<WordsNoteKeys, P2pFailure>> keysOf(
    RobosatsNetwork network,
  ) async => Ok(_derive());
}
