import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:p2p/src/data/garage_recovery_note_repository_impl.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/data/robot_binding_repository_impl.dart';
import 'package:p2p/src/data/trade_record_repository_impl.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/interim_trade_robots.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:p2p/src/domain/p2p_tor_state.dart';
import 'package:p2p/src/domain/recovery_note_sync.dart';
import 'package:p2p/src/domain/repositories/garage_key_repository.dart';
import 'package:p2p/src/domain/repositories/garage_recovery_note_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/domain/trade_robots.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:test/test.dart';

import 'support/garage_words.dart';
import 'support/note_relays.dart';

/// The RoboSats recovery note kept on the coordinators' relays (#81, design note `docs/design/garage-key-from-the-words.md` § 3, « As PR 3 built it »): read at the first showing of the tab and at the first visit of a key, each relay apart, read for good only on the whole answer of a strict majority of the relays (review of #302), its floor kept across restarts and applied to new trades, written after each confirmed trade and at each opening, against relays played in memory. Keys: the public test phrase « abandon ×11 about » only.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  const network = RobosatsNetwork.mainnet;
  final relays = nostrRelaysOfNetwork(Federation.robosats, network);
  final at = DateTime.utc(2026, 11, 27, 10);

  GarageKey parsed(String text) => switch (GarageKey.parse(text)) {
    Ok(:final value) => value,
    Err(:final failure) => throw StateError('$failure'),
  };

  // Internal Garage Keys #0 and #1 of the test words on mainnet, and a key standing for an external one.
  final internal0 = NetworkGarageKey(
    network,
    parsed(abandonMainnet0),
    index: 0,
  );
  final internal1 = NetworkGarageKey(
    network,
    parsed(abandonMainnet1),
    index: 1,
  );
  final external = NetworkGarageKey(network, parsed(abandonMainnet2));

  GarageKeyFingerprint fingerprintOf(NetworkGarageKey key) =>
      switch (key.fingerprint) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };

  late P2pDatabase database;
  late FakeNoteRelays relaysPlayed;
  late InlineNoteCompute compute;
  late _Keys keys;

  setUp(() {
    database = P2pDatabase.forTesting(NativeDatabase.memory());
    relaysPlayed = FakeNoteRelays();
    compute = InlineNoteCompute();
    keys = _Keys([internal0, internal1, external]);
  });

  tearDown(() => database.close());

  TradeRecordRepositoryImpl records() =>
      TradeRecordRepositoryImpl(database, clock: () => at);
  GarageRecoveryNoteRepositoryImpl notes() =>
      GarageRecoveryNoteRepositoryImpl(database, clock: () => at);

  RecoveryNoteSync sync({
    Duration newTradeWait = const Duration(seconds: 5),
    Duration readDeadline = const Duration(seconds: 5),
    Federation federation = Federation.robosats,
    Stream<P2pTorReport> Function()? torReports,
    GarageRecoveryNoteRepository? notesKept,
    DateTime Function()? clock,
    Duration Function()? spreadWait,
    _Timers? timers,
  }) => RecoveryNoteSync(
    relays: relaysPlayed,
    compute: compute,
    notes: notesKept ?? notes(),
    standing: records().newTradeStandingOf,
    keysInUse: records().keysInUse,
    keys: keys,
    federation: federation,
    clock: clock ?? () => at,
    torReports: torReports,
    newTradeWait: newTradeWait,
    readDeadline: readDeadline,
    // No delay for the keys in use at the opening, but where a test of #309 gives one.
    spreadWait: spreadWait ?? () => Duration.zero,
    // The test's own time, where a test of #309 plays the delays.
    startTimer: timers?.start ?? Timer.new,
  );

  Future<GarageNoteStanding> standingOf(NetworkGarageKey key) async =>
      switch (await notes().standingOf(network, fingerprintOf(key))) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };

  Future<NewTradeStanding> tradeStandingOf(NetworkGarageKey key) async =>
      switch (await records().newTradeStandingOf(network, fingerprintOf(key))) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };

  /// The robots [indexes] of [key] bound to a coordinator, as reservations made before this pull request left them.
  Future<void> bind(NetworkGarageKey key, List<int> indexes) async {
    final fingerprint = fingerprintOf(key);
    expect(
      await RobotBindingRepositoryImpl(
        database,
        clock: () => at,
      ).recordGeneratedKey(network, fingerprint),
      isA<Ok>(),
    );
    final coordinator = CoordinatorIdentity.of(
      Federation.robosats.coordinators.first,
      network,
    )!;
    for (final index in indexes) {
      expect(
        await records().reserveForNewTrade(
          RobotSlot(network, fingerprint, index),
          coordinator,
        ),
        isA<Ok<TradeReservation?, P2pFailure>>().having(
          (ok) => ok.value,
          'reservation',
          isNotNull,
        ),
      );
    }
  }

  /// The robot a new trade of [key] would reserve now, through the robot layer the locator builds, the first reading of the note awaited.
  Future<int> nextRobot(
    NetworkGarageKey key,
    RecoveryNoteSync notesSync, {
    int coordinator = 0,
  }) async {
    keys.selected = key;
    final robots = InterimTradeRobots(
      keys,
      records(),
      beforeNewTrade: notesSync.beforeNewTrade,
    );
    return switch (await robots.robotForNewTrade(
      network,
      Federation.robosats.coordinators[coordinator],
    )) {
      Ok(:final value) => value.robot.accountIndex,
      Err(:final failure) => throw StateError('$failure'),
    };
  }

  /// The indexes the notes published for [key] say, one per publication.
  List<int> publishedIndexes(NetworkGarageKey key) => [
    for (final (_, event) in relaysPlayed.published)
      if (GarageRecoveryNote.latestNote(key.key, [event]) case final reading?)
        reading.accountIndex,
  ];

  /// The indexes the notes asked to be published for [key] say, held or not.
  List<int> askedIndexes(NetworkGarageKey key) => [
    for (final (_, event) in relaysPlayed.asked)
      if (GarageRecoveryNote.latestNote(key.key, [event]) case final reading?)
        reading.accountIndex,
  ];

  /// Robot [index] of [key] reserved for a trade, its key already recorded.
  Future<void> reserve(NetworkGarageKey key, int index) async => expect(
    await records().reserveForNewTrade(
      RobotSlot(network, fingerprintOf(key), index),
      CoordinatorIdentity.of(Federation.robosats.coordinators[1], network)!,
    ),
    isA<Ok<TradeReservation?, P2pFailure>>(),
  );

  /// The note [index] of [key] held by every relay of [among], written at [written] (by default the moment of the test).
  void holdNote(
    NetworkGarageKey key,
    int index,
    Iterable<Uri> among, {
    DateTime? written,
  }) {
    for (final relay in among) {
      relaysPlayed
          .on(relay)
          .add(noteOf(key.key.recoveryNostrKeyPair, index, written ?? at));
    }
  }

  group('reading', () {
    test(
      'a first visit reads every coordinator relay of the network apart, for the recovery identity and the legacy one, and keeps the floor across a restart',
      () async {
        relaysPlayed
            .on(relays[2])
            .add(noteOf(internal0.key.recoveryNostrKeyPair, 7, at));
        final first = sync();
        await first.beforeNewTrade(internal0);
        expect(relaysPlayed.reads.map((read) => read.$1), relays);
        for (final (_, filters) in relaysPlayed.reads) {
          expect(filters, [
            for (final filter in GarageRecoveryNote.filters(internal0.key))
              filter.toJson(),
          ]);
        }
        // Each relay that answered events is read apart.
        expect(compute.readings, [1]);
        expect(
          await standingOf(internal0),
          const GarageNoteStanding(floor: 7, read: true),
        );
        // A new run of the app, every relay unreachable: the floor holds, the key read for good makes no trade wait, and the run reads it again once, in the background.
        relaysPlayed
          ..reads.clear()
          ..down.addAll(relays);
        final again = sync(newTradeWait: const Duration(seconds: 3));
        again.visit(internal0);
        final waited = Stopwatch()..start();
        expect(await nextRobot(internal0, again), 8);
        expect(waited.elapsed, lessThan(const Duration(seconds: 2)));
        expect(relaysPlayed.reads, hasLength(relays.length));
      },
    );

    test(
      'internal Garage Key #1 and the external Garage Key are read at their first visit, each under its own fingerprint',
      () async {
        relaysPlayed.on(relays[0]).addAll([
          noteOf(internal1.key.recoveryNostrKeyPair, 4, at),
          noteOf(external.key.recoveryNostrKeyPair, 11, at),
        ]);
        final notesSync = sync();
        await notesSync.beforeNewTrade(internal1);
        await notesSync.beforeNewTrade(external);
        expect(
          await standingOf(internal1),
          const GarageNoteStanding(floor: 4, read: true),
        );
        expect(
          await standingOf(external),
          const GarageNoteStanding(floor: 11, read: true),
        );
        // Key #0 was never visited: nothing read for it.
        expect(
          await standingOf(internal0),
          const GarageNoteStanding(floor: null, read: false),
        );
      },
    );

    test(
      'a note of the legacy identity counts, as in the official client',
      () async {
        relaysPlayed
            .on(relays[1])
            .add(noteOf(internal0.key.legacyRecoveryNostrKeyPair, 5, at));
        await sync().beforeNewTrade(internal0);
        expect((await standingOf(internal0)).floor, 5);
      },
    );

    test(
      'among relays the latest note wins, whatever its index, and the floor never goes down',
      () async {
        relaysPlayed
            .on(relays[0])
            .add(noteOf(internal0.key.recoveryNostrKeyPair, 9, at));
        relaysPlayed
            .on(relays[1])
            .add(
              noteOf(
                internal0.key.recoveryNostrKeyPair,
                3,
                at.subtract(const Duration(days: 2)),
              ),
            );
        await sync().beforeNewTrade(internal0);
        expect((await standingOf(internal0)).floor, 9);
        // A later reading on another network's relays, or a lying relay, giving a smaller index: the floor stays.
        expect(
          await notes().recordReading(
            network,
            fingerprintOf(internal0),
            floor: 2,
            answered: true,
          ),
          isA<Ok>(),
        );
        expect((await standingOf(internal0)).floor, 9);
        expect((await tradeStandingOf(internal0)).noteFloor, 9);
      },
    );

    test(
      'a relay that gives only an older, smaller note cannot take the robots below what the device knows',
      () async {
        await bind(internal0, [0, 1, 2, 3, 4, 5]);
        relaysPlayed
            .on(relays[0])
            .add(noteOf(internal0.key.recoveryNostrKeyPair, 1, at));
        final notesSync = sync();
        expect(await nextRobot(internal0, notesSync), 6);
      },
    );

    test(
      'a note of another Garage Key, addressed to its own identity, moves nothing: nobody without the key can make a note that counts',
      () async {
        final other = parsed(abandonMainnet2);
        // Even when a relay gives it for the filters of this key.
        relaysPlayed.answers[relays[0]] = (stored, filters) async =>
            NostrRelayRead(
              events: [noteOf(other.recoveryNostrKeyPair, 900, at)],
              complete: true,
              label: 'answered',
            );
        await sync().beforeNewTrade(internal0);
        expect(
          await standingOf(internal0),
          const GarageNoteStanding(floor: null, read: true),
        );
      },
    );

    test(
      'a relay that floods a thousand made-up events does not hide the note another relay gives: each relay is read apart',
      () async {
        final identity = internal0.key.recoveryNostrKeyPair.publicKeyHex;
        relaysPlayed.answers[relays[0]] = (stored, filters) async =>
            NostrRelayRead(
              events: [
                for (var i = 0; i < GarageRecoveryNote.maxEvents; i++)
                  jsonEncode({
                    'kind': 1059,
                    'id': '$i',
                    'tags': [
                      ['p', identity],
                    ],
                    'content': 'not a note',
                  }),
              ],
              complete: true,
              label: 'answered',
            );
        relaysPlayed
            .on(relays[1])
            .add(noteOf(internal0.key.recoveryNostrKeyPair, 12, at));
        await sync().beforeNewTrade(internal0);
        expect(compute.readings, [GarageRecoveryNote.maxEvents, 1]);
        expect((await standingOf(internal0)).floor, 12);
      },
    );

    test(
      'one relay with the note is enough when the others answer in full with nothing',
      () async {
        relaysPlayed
            .on(relays[4])
            .add(noteOf(internal0.key.recoveryNostrKeyPair, 6, at));
        await sync().beforeNewTrade(internal0);
        expect(
          await standingOf(internal0),
          const GarageNoteStanding(floor: 6, read: true),
        );
      },
    );

    test(
      'no relay reachable: the key stays unread, the trade goes on from what the device knows, and the next run reads again',
      () async {
        relaysPlayed.down.addAll(relays);
        final first = sync();
        expect(await nextRobot(internal0, first), 0);
        expect(
          await standingOf(internal0),
          const GarageNoteStanding(floor: null, read: false),
        );
        // One reading per run: a second trade of the same run does not read again.
        final reads = relaysPlayed.reads.length;
        expect(await nextRobot(internal0, first, coordinator: 1), 1);
        expect(relaysPlayed.reads, hasLength(reads));
        // The next run reads again.
        relaysPlayed.down.clear();
        relaysPlayed
            .on(relays[0])
            .add(noteOf(internal0.key.recoveryNostrKeyPair, 20, at));
        expect(await nextRobot(internal0, sync(), coordinator: 2), 21);
      },
    );

    test(
      'relays whose answer is cut short (no EOSE, a connection cut, an endless flow stopped at the bound) count for their notes, never as an answer',
      () async {
        for (final relay in relays) {
          relaysPlayed.answers[relay] = (stored, filters) async =>
              NostrRelayRead(
                events: FakeNoteRelays.matching(stored, filters),
                complete: false,
                label: 'timedOut',
              );
        }
        relaysPlayed
            .on(relays[3])
            .add(noteOf(internal0.key.recoveryNostrKeyPair, 8, at));
        await sync().beforeNewTrade(internal0);
        expect(
          await standingOf(internal0),
          const GarageNoteStanding(floor: 8, read: false),
        );
      },
    );

    test('the note of one key never moves the floor of another', () async {
      relaysPlayed
          .on(relays[0])
          .add(noteOf(internal0.key.recoveryNostrKeyPair, 30, at));
      final notesSync = sync();
      await notesSync.beforeNewTrade(internal0);
      await notesSync.beforeNewTrade(internal1);
      expect((await standingOf(internal0)).floor, 30);
      expect(
        await standingOf(internal1),
        const GarageNoteStanding(floor: null, read: true),
      );
      expect(await nextRobot(internal1, notesSync), 0);
      expect(await nextRobot(internal0, notesSync, coordinator: 1), 31);
    });
  });

  group(
    'read for good only on the whole answer of a strict majority of the relays (review of #302)',
    () {
      test(
        'six relays, one answers at once with nothing and five unreachable hold note 7: not read, no floor, nothing written after the trade nor at the opening; the next run, every relay answering, reads 7',
        () async {
          expect(relays, hasLength(6));
          holdNote(internal0, 7, relays.skip(1));
          relaysPlayed.down.addAll(relays.skip(1));
          await bind(internal0, [0]);
          final first = sync();
          expect(await nextRobot(internal0, first, coordinator: 1), 1);
          expect(
            await standingOf(internal0),
            const GarageNoteStanding(floor: null, read: false),
          );
          first.tradeConfirmed(_record(fingerprintOf(internal0), 1));
          first.opened(network);
          await Future<void>.delayed(const Duration(milliseconds: 100));
          expect(relaysPlayed.published, isEmpty);
          // The next run of the app, every relay answering: read for good, above 7.
          relaysPlayed.down.clear();
          final again = sync();
          expect(await nextRobot(internal0, again, coordinator: 2), 8);
          expect(
            await standingOf(internal0),
            const GarageNoteStanding(floor: 7, read: true),
          );
        },
      );

      test(
        'one relay of six holds note 3, the others unreachable: the floor 3 recorded, the key unread, nothing written; the next run reads it again and keeps the floor',
        () async {
          holdNote(internal0, 3, [relays[2]]);
          relaysPlayed.down.addAll([
            for (final relay in relays)
              if (relay != relays[2]) relay,
          ]);
          await bind(internal0, [0]);
          final first = sync();
          expect(await nextRobot(internal0, first, coordinator: 1), 4);
          expect(
            await standingOf(internal0),
            const GarageNoteStanding(floor: 3, read: false),
          );
          first.tradeConfirmed(_record(fingerprintOf(internal0), 4));
          first.opened(network);
          await Future<void>.delayed(const Duration(milliseconds: 100));
          expect(relaysPlayed.published, isEmpty);
          // The next run reads every relay again; the relays now answer with nothing: the floor stays, the key read for good.
          relaysPlayed
            ..down.clear()
            ..stored.clear()
            ..reads.clear();
          await sync().beforeNewTrade(internal0);
          expect(relaysPlayed.reads, hasLength(relays.length));
          expect(
            await standingOf(internal0),
            const GarageNoteStanding(floor: 3, read: true),
          );
        },
      );

      for (final (answering, read) in const [(3, false), (4, true)]) {
        test(
          '$answering relays of six answer in full with nothing, the others unreachable: ${read ? 'read' : 'not read'}',
          () async {
            relaysPlayed.down.addAll(relays.skip(answering));
            await sync().beforeNewTrade(internal0);
            expect(
              await standingOf(internal0),
              GarageNoteStanding(floor: null, read: read),
            );
          },
        );
      }

      test(
        'one relay answers at once with nothing, the five others in full but after the reading\'s deadline: not read',
        () async {
          holdNote(internal0, 7, relays.skip(1));
          for (final relay in relays.skip(1)) {
            relaysPlayed.answers[relay] = (stored, filters) async {
              await Future<void>.delayed(const Duration(milliseconds: 400));
              return NostrRelayRead(
                events: FakeNoteRelays.matching(stored, filters),
                complete: true,
                label: 'answered',
              );
            };
          }
          await sync(
            readDeadline: const Duration(milliseconds: 200),
          ).beforeNewTrade(internal0);
          expect(
            await standingOf(internal0),
            const GarageNoteStanding(floor: null, read: false),
          );
        },
      );

      test(
        'one relay answers at once with nothing, the five others cut short holding note 7: the floor 7 recorded, not read',
        () async {
          holdNote(internal0, 7, relays.skip(1));
          for (final relay in relays.skip(1)) {
            relaysPlayed.answers[relay] = (stored, filters) async =>
                NostrRelayRead(
                  events: FakeNoteRelays.matching(stored, filters),
                  complete: false,
                  label: 'timedOut',
                );
          }
          await sync().beforeNewTrade(internal0);
          expect(
            await standingOf(internal0),
            const GarageNoteStanding(floor: 7, read: false),
          );
        },
      );

      test(
        'a network of one relay: its whole answer reads the key, its silence does not',
        () async {
          final one = Federation([
            Federation.robosats.coordinators.firstWhere(
              (coordinator) => nostrRelaysOfNetwork(
                Federation([coordinator]),
                network,
              ).isNotEmpty,
            ),
          ]);
          final single = nostrRelaysOfNetwork(one, network).single;
          relaysPlayed.down.add(single);
          await sync(federation: one).beforeNewTrade(internal0);
          expect(
            await standingOf(internal0),
            const GarageNoteStanding(floor: null, read: false),
          );
          relaysPlayed.down.clear();
          await sync(federation: one).beforeNewTrade(internal0);
          expect(
            await standingOf(internal0),
            const GarageNoteStanding(floor: null, read: true),
          );
        },
      );
    },
  );

  group('the first showing of the tab (functional review of #302)', () {
    test(
      'reads the key new trades take, with no robot in use, and writes nothing for it',
      () async {
        holdNote(internal1, 6, relays);
        keys.selected = internal1;
        sync().opened(network);
        final waited = Stopwatch()..start();
        while ((await standingOf(internal1)).floor == null &&
            waited.elapsed < const Duration(seconds: 2)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(
          await standingOf(internal1),
          const GarageNoteStanding(floor: 6, read: true),
        );
        expect(relaysPlayed.reads, hasLength(relays.length));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(relaysPlayed.published, isEmpty);
      },
    );

    test(
      'without a key for new trades (no default wallet, a passphrase, a wallet locked, other words): nothing read, nothing written, no error',
      () async {
        final errors = <Object>[];
        await runZonedGuarded(() async {
          sync().opened(network);
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }, (error, _) => errors.add(error));
        expect(errors, isEmpty);
        expect(relaysPlayed.reads, isEmpty);
        expect(relaysPlayed.published, isEmpty);
      },
    );
  });

  group('the floor recorded relay by relay (review of #302, B1)', () {
    /// Relays [among] that answer only once [release] completes, never when it is `null`.
    void lag(Iterable<Uri> among, [Completer<void>? release]) {
      for (final relay in among) {
        relaysPlayed.answers[relay] = (stored, filters) async {
          if (release == null) return Completer<NostrRelayRead>().future;
          await release.future;
          return NostrRelayRead(
            events: FakeNoteRelays.matching(stored, filters),
            complete: true,
            label: 'answered',
          );
        };
      }
    }

    test(
      'five relays give note 7 at once and the sixth never answers: a trade asked a moment later leaves on robot 8, without waiting for the limit',
      () async {
        holdNote(internal0, 7, relays.take(5));
        lag([relays[5]]);
        final notesSync = sync(newTradeWait: const Duration(seconds: 3));
        notesSync.visit(internal0);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        final waited = Stopwatch()..start();
        expect(await nextRobot(internal0, notesSync), 8);
        expect(waited.elapsed, lessThan(const Duration(seconds: 2)));
        expect(
          await standingOf(internal0),
          const GarageNoteStanding(floor: 7, read: true),
        );
      },
    );

    test(
      'a trade asked before any answer waits, then leaves above the floor as soon as a strict majority answered, the sixth relay still silent',
      () async {
        final release = Completer<void>();
        holdNote(internal0, 7, relays.take(5));
        lag(relays.take(5), release);
        lag([relays[5]]);
        final notesSync = sync(newTradeWait: const Duration(seconds: 3));
        var reserved = false;
        final waited = Stopwatch()..start();
        final robot = nextRobot(internal0, notesSync).then((index) {
          reserved = true;
          return index;
        });
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(reserved, isFalse);
        release.complete();
        expect(await robot, 8);
        expect(waited.elapsed, lessThan(const Duration(seconds: 2)));
      },
    );

    test(
      'one relay of six answered with note 7 and the others lag: at the limit the trade leaves above 7, the floor recorded, the key not read',
      () async {
        holdNote(internal0, 7, [relays[0]]);
        lag(relays.skip(1));
        final notesSync = sync(newTradeWait: const Duration(milliseconds: 300));
        expect(await nextRobot(internal0, notesSync), 8);
        expect(
          await standingOf(internal0),
          const GarageNoteStanding(floor: 7, read: false),
        );
      },
    );
  });

  group(
    'a majority without a note waits for the relays left (security review of #302, R9)',
    () {
      /// Relays [among] that answer in full with what they hold after [delay], never when it is `null`.
      void slow(Iterable<Uri> among, Duration? delay) {
        for (final relay in among) {
          relaysPlayed.answers[relay] = (stored, filters) async {
            if (delay == null) return Completer<NostrRelayRead>().future;
            await Future<void>.delayed(delay);
            return NostrRelayRead(
              events: FakeNoteRelays.matching(stored, filters),
              complete: true,
              label: 'answered',
            );
          };
        }
      }

      test(
        'four relays answer at once with nothing, a fifth gives note 7 a moment later, the sixth stays silent: the trade leaves above 7',
        () async {
          holdNote(internal0, 7, [relays[4]]);
          slow([relays[4]], const Duration(milliseconds: 300));
          slow([relays[5]], null);
          final notesSync = sync(newTradeWait: const Duration(seconds: 3));
          final waited = Stopwatch()..start();
          expect(await nextRobot(internal0, notesSync), 8);
          expect(waited.elapsed, lessThan(const Duration(seconds: 2)));
        },
      );

      test(
        'four relays answer at once with nothing, two stay silent: the trade leaves at the limit, the key read for good without a floor',
        () async {
          slow(relays.skip(4), null);
          final notesSync = sync(
            newTradeWait: const Duration(milliseconds: 300),
          );
          final waited = Stopwatch()..start();
          expect(await nextRobot(internal0, notesSync), 0);
          expect(
            waited.elapsed,
            greaterThanOrEqualTo(const Duration(milliseconds: 250)),
          );
          expect(
            await standingOf(internal0),
            const GarageNoteStanding(floor: null, read: true),
          );
        },
      );

      test(
        'a key read for good without a note at an earlier run: four relays answer at once with nothing, two stay silent, and the trade leaves at the majority',
        () async {
          expect(
            await notes().recordReading(
              network,
              fingerprintOf(internal0),
              floor: null,
              answered: true,
            ),
            isA<Ok>(),
          );
          slow(relays.skip(4), null);
          final notesSync = sync(newTradeWait: const Duration(seconds: 3));
          final waited = Stopwatch()..start();
          expect(await nextRobot(internal0, notesSync), 0);
          expect(waited.elapsed, lessThan(const Duration(seconds: 2)));
        },
      );
    },
  );

  group('a reading of the run before every write (review of #302, B2)', () {
    /// [key] recorded read for good at an earlier run, with [floor].
    Future<void> readEarlier(NetworkGarageKey key, int? floor) async => expect(
      await notes().recordReading(
        network,
        fingerprintOf(key),
        floor: floor,
        answered: true,
      ),
      isA<Ok>(),
    );

    test(
      'the device read 7 and holds robot 8; another device then goes to 12, eight days ago; the device started again reads 12, its floor rises to 12, and the note it writes at the opening says 12, never 8',
      () async {
        holdNote(
          internal0,
          7,
          relays,
          written: at.subtract(const Duration(days: 20)),
        );
        await bind(internal0, [8]);
        await sync().beforeNewTrade(internal0);
        expect(
          await standingOf(internal0),
          const GarageNoteStanding(floor: 7, read: true),
        );
        // Another device, or the official client, goes to robot 12 and writes it, later, but more than seven days ago (#309: a fresher note would be left as it is).
        holdNote(
          internal0,
          12,
          relays,
          written: at.subtract(const Duration(days: 8)),
        );
        final again = sync();
        again.opened(network);
        await _settled(relaysPlayed, relays.length);
        expect(publishedIndexes(internal0), List.filled(relays.length, 12));
        expect((await standingOf(internal0)).floor, 12);
      },
    );

    test(
      'a run whose reading reaches no majority writes nothing, even for a key read for good at an earlier run',
      () async {
        await bind(internal0, [0]);
        await readEarlier(internal0, 2);
        relaysPlayed.down.addAll(relays.skip(3));
        final notesSync = sync();
        notesSync.opened(network);
        notesSync.tradeConfirmed(_record(fingerprintOf(internal0), 0));
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(relaysPlayed.reads, hasLength(relays.length));
        expect(relaysPlayed.published, isEmpty);
      },
    );

    test(
      'a trade confirmed just after the start waits for the reading of the run before it writes, and writes the highest of the device and the reading',
      () async {
        await bind(internal0, [3]);
        await readEarlier(internal0, 2);
        holdNote(internal0, 9, relays);
        final release = Completer<void>();
        for (final relay in relays) {
          relaysPlayed.answers[relay] = (stored, filters) async {
            await release.future;
            return NostrRelayRead(
              events: FakeNoteRelays.matching(stored, filters),
              complete: true,
              label: 'answered',
            );
          };
        }
        final notesSync = sync();
        notesSync.tradeConfirmed(_record(fingerprintOf(internal0), 3));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(relaysPlayed.asked, isEmpty);
        release.complete();
        await _settled(relaysPlayed, relays.length);
        expect(publishedIndexes(internal0), List.filled(relays.length, 9));
      },
    );

    test(
      'the device read 7 at an earlier run and holds robot 8; the relays now hold 12: a trade asked at the opening waits for the majority of this run and leaves on robot 13',
      () async {
        await readEarlier(internal0, 7);
        await bind(internal0, [8]);
        holdNote(internal0, 12, relays);
        final release = Completer<void>();
        for (final relay in relays) {
          relaysPlayed.answers[relay] = (stored, filters) async {
            await release.future;
            return NostrRelayRead(
              events: FakeNoteRelays.matching(stored, filters),
              complete: true,
              label: 'answered',
            );
          };
        }
        final notesSync = sync(newTradeWait: const Duration(seconds: 3));
        var reserved = false;
        final robot = nextRobot(internal0, notesSync, coordinator: 1).then((
          index,
        ) {
          reserved = true;
          return index;
        });
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(reserved, isFalse);
        release.complete();
        expect(await robot, 13);
      },
    );

    test(
      'the device read 7 at an earlier run and holds robot 8; the relays stay silent: the trade leaves at the limit, above what the device knows',
      () async {
        await readEarlier(internal0, 7);
        await bind(internal0, [8]);
        for (final relay in relays) {
          relaysPlayed.answers[relay] = (stored, filters) =>
              Completer<NostrRelayRead>().future;
        }
        final notesSync = sync(newTradeWait: const Duration(milliseconds: 300));
        final waited = Stopwatch()..start();
        expect(await nextRobot(internal0, notesSync, coordinator: 1), 9);
        expect(
          waited.elapsed,
          greaterThanOrEqualTo(const Duration(milliseconds: 250)),
        );
        // The reading of the run goes on, in the background.
        expect(relaysPlayed.reads, hasLength(relays.length));
      },
    );

    test(
      'a write more than ten minutes after the reading of the run reads again first: another device wrote 12 meanwhile, the note written says 12, never 8',
      () async {
        var now = at;
        holdNote(internal0, 7, relays);
        await bind(internal0, [8]);
        final notesSync = sync(clock: () => now);
        await notesSync.beforeNewTrade(internal0);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        now = now.add(const Duration(minutes: 20));
        holdNote(internal0, 12, relays);
        notesSync.tradeConfirmed(_record(fingerprintOf(internal0), 8));
        await _settled(relaysPlayed, relays.length);
        expect(relaysPlayed.reads, hasLength(2 * relays.length));
        expect(publishedIndexes(internal0), List.filled(relays.length, 12));
      },
    );

    test(
      'a new trade twenty minutes after the reading of the run reads again first: another device wrote 12 meanwhile, the trade leaves on robot 13',
      () async {
        var now = at;
        holdNote(internal0, 7, relays);
        final notesSync = sync(clock: () => now);
        await notesSync.beforeNewTrade(internal0);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        now = now.add(const Duration(minutes: 20));
        holdNote(internal0, 12, relays);
        expect(await nextRobot(internal0, notesSync), 13);
        expect(relaysPlayed.reads, hasLength(2 * relays.length));
      },
    );

    test(
      'a new trade twenty minutes after the reading of the run, the relays silent at the second reading: it leaves at the limit, above what the device knows',
      () async {
        var now = at;
        holdNote(internal0, 7, relays);
        final notesSync = sync(
          clock: () => now,
          newTradeWait: const Duration(milliseconds: 300),
        );
        await notesSync.beforeNewTrade(internal0);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        now = now.add(const Duration(minutes: 20));
        for (final relay in relays) {
          relaysPlayed.answers[relay] = (stored, filters) =>
              Completer<NostrRelayRead>().future;
        }
        final waited = Stopwatch()..start();
        expect(await nextRobot(internal0, notesSync), 8);
        expect(
          waited.elapsed,
          greaterThanOrEqualTo(const Duration(milliseconds: 250)),
        );
      },
    );

    test(
      'a new trade less than ten minutes after the reading of the run neither reads again nor waits',
      () async {
        var now = at;
        holdNote(internal0, 7, relays);
        final notesSync = sync(
          clock: () => now,
          newTradeWait: const Duration(seconds: 3),
        );
        await notesSync.beforeNewTrade(internal0);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        now = now.add(const Duration(minutes: 5));
        for (final relay in relays) {
          relaysPlayed.answers[relay] = (stored, filters) =>
              Completer<NostrRelayRead>().future;
        }
        final waited = Stopwatch()..start();
        expect(await nextRobot(internal0, notesSync), 8);
        expect(waited.elapsed, lessThan(const Duration(seconds: 2)));
        expect(relaysPlayed.reads, hasLength(relays.length));
      },
    );

    test(
      'a late trade and a late write of the same key wait for one second reading',
      () async {
        var now = at;
        holdNote(internal0, 7, relays);
        await bind(internal0, [8]);
        final notesSync = sync(clock: () => now);
        await notesSync.beforeNewTrade(internal0);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        now = now.add(const Duration(minutes: 20));
        holdNote(internal0, 12, relays);
        notesSync.tradeConfirmed(_record(fingerprintOf(internal0), 8));
        final robot = await nextRobot(internal0, notesSync, coordinator: 1);
        await _settled(relaysPlayed, relays.length);
        expect(robot, 13);
        expect(relaysPlayed.reads, hasLength(2 * relays.length));
        expect(publishedIndexes(internal0), hasLength(relays.length));
        expect(
          publishedIndexes(internal0),
          everyElement(greaterThanOrEqualTo(12)),
        );
      },
    );

    test(
      'a write less than ten minutes after the reading of the run does not read again',
      () async {
        var now = at;
        holdNote(internal0, 7, relays);
        await bind(internal0, [8]);
        final notesSync = sync(clock: () => now);
        await notesSync.beforeNewTrade(internal0);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        now = now.add(const Duration(minutes: 5));
        notesSync.tradeConfirmed(_record(fingerprintOf(internal0), 8));
        await _settled(relaysPlayed, relays.length);
        expect(relaysPlayed.reads, hasLength(relays.length));
        expect(publishedIndexes(internal0), List.filled(relays.length, 8));
      },
    );

    test(
      'the note written carries what the reading of the run gave, even where the floor could not be recorded',
      () async {
        await bind(internal0, [3]);
        holdNote(internal0, 9, relays);
        final notesSync = sync(notesKept: _NoFloor(notes()));
        notesSync.tradeConfirmed(_record(fingerprintOf(internal0), 3));
        await _settled(relaysPlayed, relays.length);
        expect(publishedIndexes(internal0), List.filled(relays.length, 9));
      },
    );
  });

  group('one relay\'s failure stays its own (review of #302, C1)', () {
    test(
      'a bug in the reading of one relay\'s events: reported, that relay counts as not answered, the five others keep their note 7 and their answer, and the note is written',
      () async {
        holdNote(internal0, 7, relays.take(5));
        relaysPlayed.answers[relays[5]] = (stored, filters) async =>
            NostrRelayRead(
              events: const [InlineNoteCompute.failing],
              complete: true,
              label: 'answered',
            );
        await bind(internal0, [0]);
        final errors = <Object>[];
        await runZonedGuarded(() async {
          final notesSync = sync();
          await notesSync.beforeNewTrade(internal0);
          notesSync.tradeConfirmed(_record(fingerprintOf(internal0), 0));
          await _settled(relaysPlayed, relays.length);
        }, (error, _) => errors.add(error));
        expect(errors, [isA<StateError>()]);
        expect(
          await standingOf(internal0),
          const GarageNoteStanding(floor: 7, read: true),
        );
        expect(publishedIndexes(internal0), List.filled(relays.length, 7));
      },
    );
  });

  group('the floor of a new trade', () {
    test(
      'a new trade asked while the first reading runs waits for it, within its limit, then takes a robot above the note',
      () async {
        final release = Completer<void>();
        holdNote(internal0, 14, [relays[0]]);
        for (final relay in relays) {
          relaysPlayed.answers[relay] = (stored, filters) async {
            await release.future;
            return NostrRelayRead(
              events: FakeNoteRelays.matching(stored, filters),
              complete: true,
              label: 'answered',
            );
          };
        }
        final notesSync = sync();
        notesSync.visit(internal0);
        var reserved = false;
        final robot = nextRobot(internal0, notesSync).then((index) {
          reserved = true;
          return index;
        });
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(reserved, isFalse);
        release.complete();
        expect(await robot, 15);
      },
    );

    test(
      'a first reading that does not end within the limit lets the trade go on without the floor, and the key stays unread',
      () async {
        for (final relay in relays) {
          relaysPlayed.answers[relay] = (stored, filters) =>
              Completer<NostrRelayRead>().future;
        }
        final notesSync = sync(newTradeWait: const Duration(milliseconds: 100));
        final waited = Stopwatch()..start();
        expect(await nextRobot(internal0, notesSync), 0);
        expect(waited.elapsed, lessThan(const Duration(seconds: 2)));
        expect((await standingOf(internal0)).read, isFalse);
      },
    );

    test(
      'the robot of a new trade is never at or below the note, nor one the device holds',
      () async {
        await bind(internal0, [0, 1, 9, 10]);
        relaysPlayed
            .on(relays[0])
            .add(noteOf(internal0.key.recoveryNostrKeyPair, 9, at));
        final notesSync = sync();
        expect(await nextRobot(internal0, notesSync), 11);
        expect(await nextRobot(internal0, notesSync, coordinator: 1), 12);
      },
    );

    test(
      'a note at the last index leaves the key no robot for a new trade',
      () async {
        relaysPlayed
            .on(relays[0])
            .add(
              noteOf(
                internal0.key.recoveryNostrKeyPair,
                GarageKey.maxAccountIndex,
                at,
              ),
            );
        final notesSync = sync();
        keys.selected = internal0;
        final robots = InterimTradeRobots(
          keys,
          records(),
          beforeNewTrade: notesSync.beforeNewTrade,
        );
        expect(
          await robots.robotForNewTrade(
            network,
            Federation.robosats.coordinators.first,
          ),
          isA<Err<ReservedRobot, P2pFailure>>(),
        );
      },
    );
  });

  group('the opening writes only a note the relays do not keep fresh (#309)', () {
    /// The identities of [key] as the filters of a read of its note name them.
    bool readOf(NetworkGarageKey key, (Uri, List<String>) read) => read.$2.any(
      (filter) => filter.contains(key.key.recoveryNostrKeyPair.publicKeyHex),
    );

    /// The P2P tab shown with [key] the key of new trades, its robot 3 in use, then the publications settled.
    Future<void> openWith(NetworkGarageKey key) async {
      await bind(key, [3]);
      keys.selected = key;
      sync().opened(network);
      final waited = Stopwatch()..start();
      while (relaysPlayed.reads.length < relays.length &&
          waited.elapsed < const Duration(seconds: 2)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await _settled(relaysPlayed, relays.length);
    }

    for (final days in [0, 3, 6]) {
      test(
        'a note written $days days ago on every relay, at least the index the device would write: read, and not written again',
        () async {
          holdNote(
            internal0,
            5,
            relays,
            written: at.subtract(
              Duration(days: days, hours: days == 6 ? 23 : 0),
            ),
          );
          await openWith(internal0);
          expect(relaysPlayed.reads, hasLength(relays.length));
          expect(relaysPlayed.published, isEmpty);
          expect((await standingOf(internal0)).floor, 5);
        },
      );
    }

    for (final age in [
      const Duration(days: 7),
      const Duration(days: 8),
      const Duration(days: 25),
    ]) {
      test(
        'a note written ${age.inDays} days ago is written again at the opening, with the highest index known',
        () async {
          holdNote(internal0, 5, relays, written: at.subtract(age));
          await openWith(internal0);
          expect(publishedIndexes(internal0), List.filled(relays.length, 5));
        },
      );
    }

    test('no note on the relays: written at the opening, as before', () async {
      await openWith(internal0);
      expect(publishedIndexes(internal0), List.filled(relays.length, 3));
    });

    test(
      'a fresh note below the robot the device holds is written again at the opening, with that robot',
      () async {
        holdNote(
          internal0,
          2,
          relays,
          written: at.subtract(const Duration(days: 1)),
        );
        await openWith(internal0);
        expect(publishedIndexes(internal0), List.filled(relays.length, 3));
      },
    );

    test(
      'a fresh note held by three relays of six only is written again at the opening',
      () async {
        holdNote(
          internal0,
          5,
          relays.take(3),
          written: at.subtract(const Duration(days: 1)),
        );
        holdNote(
          internal0,
          5,
          relays.skip(3),
          written: at.subtract(const Duration(days: 9)),
        );
        await openWith(internal0);
        expect(publishedIndexes(internal0), List.filled(relays.length, 5));
      },
    );

    test(
      'a fresh note on four relays, but a newer and lower one on two (the one the official client keeps): written again at the opening, with the higher',
      () async {
        holdNote(
          internal0,
          5,
          relays,
          written: at.subtract(const Duration(days: 2)),
        );
        holdNote(
          internal0,
          4,
          relays.skip(4),
          written: at.subtract(const Duration(days: 1)),
        );
        await openWith(internal0);
        expect(publishedIndexes(internal0), List.filled(relays.length, 5));
      },
    );

    test(
      'a note dated in the future is written again at the opening',
      () async {
        holdNote(
          internal0,
          5,
          relays,
          written: at.add(const Duration(hours: 1)),
        );
        await openWith(internal0);
        expect(publishedIndexes(internal0), List.filled(relays.length, 5));
      },
    );

    test(
      'a confirmed trade writes, even when the relays keep the note fresh',
      () async {
        await bind(internal0, [5]);
        holdNote(
          internal0,
          5,
          relays,
          written: at.subtract(const Duration(hours: 1)),
        );
        sync().tradeConfirmed(_record(fingerprintOf(internal0), 5));
        await _settled(relaysPlayed, relays.length);
        expect(publishedIndexes(internal0), List.filled(relays.length, 5));
      },
    );

    test(
      'the write of the opening waits for the reading of the run: nothing is asked while the relays have not answered',
      () async {
        final release = Completer<void>();
        for (final relay in relays) {
          relaysPlayed.answers[relay] = (stored, filters) async {
            await release.future;
            return NostrRelayRead(
              events: FakeNoteRelays.matching(stored, filters),
              complete: true,
              label: 'answered',
            );
          };
        }
        await bind(internal0, [3]);
        keys.selected = internal0;
        sync().opened(network);
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(relaysPlayed.reads, hasLength(relays.length));
        expect(relaysPlayed.asked, isEmpty);
        release.complete();
        await _settled(relaysPlayed, relays.length);
        expect(publishedIndexes(internal0), List.filled(relays.length, 3));
      },
    );

    test(
      'a fresh note on four relays of six at the index the device would write, a lower and older one on two: read, and not written again',
      () async {
        holdNote(
          internal0,
          5,
          relays.take(4),
          written: at.subtract(const Duration(days: 1)),
        );
        holdNote(
          internal0,
          4,
          relays.skip(4),
          written: at.subtract(const Duration(days: 2)),
        );
        await openWith(internal0);
        expect(relaysPlayed.reads, hasLength(relays.length));
        expect(relaysPlayed.published, isEmpty);
      },
    );

    test(
      'the latest note on three relays of six only, a fresh but lower one on the three others: the majority holds no note that high, written again at the opening',
      () async {
        holdNote(
          internal0,
          5,
          relays.take(3),
          written: at.subtract(const Duration(days: 1)),
        );
        holdNote(
          internal0,
          4,
          relays.skip(3),
          written: at.subtract(const Duration(days: 2)),
        );
        await openWith(internal0);
        expect(publishedIndexes(internal0), List.filled(relays.length, 5));
      },
    );

    test(
      'the key of new trades is read at once; every other key in use waits a delay of its own, its reading included, then is read and written',
      () async {
        await bind(internal0, [1]);
        await bind(internal1, [2]);
        await bind(external, [4]);
        keys.selected = internal0;
        final timers = _Timers();
        final delays = [
          const Duration(seconds: 12),
          const Duration(seconds: 47),
        ];
        var draws = 0;
        sync(spreadWait: () => delays[draws++], timers: timers).opened(network);
        await _until(
          () =>
              relaysPlayed.published.length == relays.length &&
              timers.started.length == 2,
        );
        // The key of new trades only, read and written at once; a delay drawn for each other key, none run out.
        expect(
          relaysPlayed.reads.where((r) => readOf(internal0, r)),
          hasLength(relays.length),
        );
        expect(relaysPlayed.reads, hasLength(relays.length));
        expect(publishedIndexes(internal0), List.filled(relays.length, 1));
        expect(timers.started.map((timer) => timer.wait), delays);
        // The shorter delay runs out: one more key read and written, the other still waiting.
        timers.started.first.fire();
        await _until(() => relaysPlayed.published.length == 2 * relays.length);
        expect(relaysPlayed.reads, hasLength(2 * relays.length));
        expect(timers.started.last.isActive, isTrue);
        timers.started.last.fire();
        await _until(() => relaysPlayed.published.length == 3 * relays.length);
        expect(relaysPlayed.reads, hasLength(3 * relays.length));
        expect(publishedIndexes(internal1), List.filled(relays.length, 2));
        expect(publishedIndexes(external), List.filled(relays.length, 4));
        // Each key's own reads, one reading each.
        for (final key in [internal0, internal1, external]) {
          expect(
            relaysPlayed.reads.where((r) => readOf(key, r)),
            hasLength(relays.length),
          );
        }
      },
    );

    test(
      'a key whose note the relays keep fresh is read after its delay, and not written again',
      () async {
        await bind(internal0, [1]);
        await bind(external, [4]);
        holdNote(
          external,
          4,
          relays,
          written: at.subtract(const Duration(days: 2)),
        );
        keys.selected = internal0;
        final timers = _Timers();
        sync(
          spreadWait: () => const Duration(seconds: 30),
          timers: timers,
        ).opened(network);
        await _until(
          () =>
              relaysPlayed.published.length == relays.length &&
              timers.started.length == 1,
        );
        timers.started.single.fire();
        await _until(
          () =>
              relaysPlayed.reads.where((r) => readOf(external, r)).length ==
              relays.length,
        );
        await _quiet();
        expect(publishedIndexes(external), isEmpty);
        expect(publishedIndexes(internal0), List.filled(relays.length, 1));
      },
    );

    test(
      'a new trade of a key still waiting its delay reads it at once, the delay still running; the write of the opening then joins that reading',
      () async {
        await bind(internal0, [1]);
        await bind(external, [4]);
        holdNote(
          external,
          6,
          relays,
          written: at.subtract(const Duration(days: 10)),
        );
        keys.selected = internal0;
        final timers = _Timers();
        final notesSync = sync(
          spreadWait: () => const Duration(seconds: 30),
          timers: timers,
        );
        notesSync.opened(network);
        await _until(() => timers.started.length == 1);
        expect(relaysPlayed.reads.where((r) => readOf(external, r)), isEmpty);
        expect(await nextRobot(external, notesSync, coordinator: 1), 7);
        // The trade did not wait for the delay: it still runs.
        expect(timers.started.single.isActive, isTrue);
        expect(
          relaysPlayed.reads.where((r) => readOf(external, r)),
          hasLength(relays.length),
        );
        timers.started.single.fire();
        await _until(() => publishedIndexes(external).length == relays.length);
        // No second reading for the delayed write: the trade's was fresh.
        expect(
          relaysPlayed.reads.where((r) => readOf(external, r)),
          hasLength(relays.length),
        );
        // The robot the trade reserved, 7, above the note's 6.
        expect(publishedIndexes(external), List.filled(relays.length, 7));
      },
    );

    for (final refused in [0, 3, 4]) {
      test(
        refused > 0
            ? 'a trade of a key confirmed during its delay whose note $refused relays of six refused, no strict majority accepting it: the opening writes it again after the delay'
            : 'a trade of a key confirmed during its delay writes its note; the opening writes nothing more after the delay (review of #309)',
        () async {
          await bind(internal0, [1]);
          await bind(external, [4]);
          holdNote(
            external,
            4,
            relays,
            written: at.subtract(const Duration(days: 10)),
          );
          keys.selected = internal0;
          final timers = _Timers();
          final notesSync = sync(
            spreadWait: () => const Duration(seconds: 30),
            timers: timers,
          );
          notesSync.opened(network);
          await _until(
            () =>
                relaysPlayed.published.length == relays.length &&
                timers.started.length == 1,
          );
          if (refused > 0) {
            for (final relay in relays.take(refused)) {
              relaysPlayed.publicationAnswers[relay] =
                  const NostrRelayRefused();
            }
          }
          expect(await nextRobot(external, notesSync, coordinator: 1), 5);
          notesSync.tradeConfirmed(_record(fingerprintOf(external), 5));
          final afterTrade = relays.length + relays.length;
          await _until(() => relaysPlayed.asked.length == afterTrade);
          relaysPlayed.publicationAnswers.clear();
          timers.started.single.fire();
          if (refused > 0) {
            await _until(
              () => relaysPlayed.asked.length == afterTrade + relays.length,
            );
            expect(publishedIndexes(external), [
              ...List.filled(relays.length - refused, 5),
              ...List.filled(relays.length, 5),
            ]);
          } else {
            await _quiet();
            expect(relaysPlayed.asked, hasLength(afterTrade));
            expect(publishedIndexes(external), List.filled(relays.length, 5));
          }
          // One reading of the key in the run, the trade's.
          expect(
            relaysPlayed.reads.where((r) => readOf(external, r)),
            hasLength(relays.length),
          );
        },
      );
    }

    test(
      'a trade of a key confirmed during its delay, then a higher robot reserved: the opening writes the higher one after the delay (delta review of #309)',
      () async {
        await bind(internal0, [1]);
        await bind(external, [4]);
        holdNote(
          external,
          4,
          relays,
          written: at.subtract(const Duration(days: 10)),
        );
        keys.selected = internal0;
        final timers = _Timers();
        final notesSync = sync(
          spreadWait: () => const Duration(seconds: 30),
          timers: timers,
        );
        notesSync.opened(network);
        await _until(
          () =>
              relaysPlayed.published.length == relays.length &&
              timers.started.length == 1,
        );
        expect(await nextRobot(external, notesSync, coordinator: 1), 5);
        notesSync.tradeConfirmed(_record(fingerprintOf(external), 5));
        await _until(() => publishedIndexes(external).length == relays.length);
        // A second trade of the key, its robot reserved, neither confirmed nor failed yet.
        expect(await nextRobot(external, notesSync, coordinator: 2), 6);
        timers.started.single.fire();
        await _until(
          () => publishedIndexes(external).length == 2 * relays.length,
        );
        expect(publishedIndexes(external), [
          ...List.filled(relays.length, 5),
          ...List.filled(relays.length, 6),
        ]);
        // One reading of the key in the run, the first trade's.
        expect(
          relaysPlayed.reads.where((r) => readOf(external, r)),
          hasLength(relays.length),
        );
      },
    );

    test(
      'Tor not ready yet at the opening: nothing is read; the key of new trades is read once Tor is ready, every other key only after its delay counted from then (delta review of #309)',
      () async {
        await bind(internal0, [1]);
        await bind(external, [4]);
        keys.selected = internal0;
        final tor = StreamController<P2pTorReport>.broadcast();
        addTearDown(tor.close);
        var ready = false;
        final timers = _Timers();
        sync(
          spreadWait: () => const Duration(seconds: 30),
          timers: timers,
          // As the app's reports: the state of the moment first, then its changes.
          torReports: () => ready
              ? Stream.value(P2pTorReport(P2pTorState.ready))
              : tor.stream,
        ).opened(network);
        await _quiet();
        // Tor still starting: nothing read, and no delay running yet.
        expect(relaysPlayed.reads, isEmpty);
        expect(timers.started, isEmpty);
        ready = true;
        tor.add(P2pTorReport(P2pTorState.ready));
        await _until(
          () =>
              relaysPlayed.published.length == relays.length &&
              timers.started.length == 1,
        );
        // Tor ready: the key of new trades read and written at once, the other key's delay only starting.
        expect(relaysPlayed.reads, hasLength(relays.length));
        expect(
          relaysPlayed.reads.where((r) => readOf(internal0, r)),
          hasLength(relays.length),
        );
        expect(timers.started.single.wait, const Duration(seconds: 30));
        expect(timers.started.single.isActive, isTrue);
        timers.started.single.fire();
        await _until(() => relaysPlayed.published.length == 2 * relays.length);
        expect(
          relaysPlayed.reads.where((r) => readOf(external, r)),
          hasLength(relays.length),
        );
        expect(publishedIndexes(external), List.filled(relays.length, 4));
      },
    );

    test(
      'the feature lets the notes go while Tor still starts: no delay starts, the key is neither read nor written',
      () async {
        await bind(internal0, [1]);
        await bind(external, [4]);
        keys.selected = internal0;
        final tor = StreamController<P2pTorReport>.broadcast();
        addTearDown(tor.close);
        var ready = false;
        final timers = _Timers();
        final notesSync = sync(
          spreadWait: () => const Duration(seconds: 30),
          timers: timers,
          torReports: () => ready
              ? Stream.value(P2pTorReport(P2pTorState.ready))
              : tor.stream,
        );
        notesSync.opened(network);
        await _quiet();
        notesSync.close();
        ready = true;
        tor.add(P2pTorReport(P2pTorState.ready));
        await _until(() => relaysPlayed.published.length == relays.length);
        await _quiet();
        expect(timers.started, isEmpty);
        expect(relaysPlayed.reads.where((r) => readOf(external, r)), isEmpty);
        expect(publishedIndexes(external), isEmpty);
      },
    );

    test(
      'a delay still pending when the feature lets the notes go is cancelled: the key is neither read nor written',
      () async {
        await bind(internal0, [1]);
        await bind(external, [4]);
        keys.selected = internal0;
        final timers = _Timers();
        final notesSync = sync(
          spreadWait: () => const Duration(seconds: 30),
          timers: timers,
        );
        notesSync.opened(network);
        await _until(
          () =>
              relaysPlayed.published.length == relays.length &&
              timers.started.length == 1,
        );
        notesSync.close();
        expect(timers.started.single.isActive, isFalse);
        timers.started.single.fire();
        await _quiet();
        expect(relaysPlayed.reads.where((r) => readOf(external, r)), isEmpty);
        expect(publishedIndexes(external), isEmpty);
      },
    );

    test(
      'the delay of a key in use, drawn a thousand times: each from ten seconds included to sixty excluded, not all the same',
      () {
        // The tests' composition gives a fixed delay (`setUpP2pForTesting`), never this draw: these are its bounds.
        final delays = [
          for (var i = 0; i < 1000; i++) RecoveryNoteSync.spreadWait(),
        ];
        for (final delay in delays) {
          expect(delay, greaterThanOrEqualTo(const Duration(seconds: 10)));
          expect(delay, lessThan(const Duration(seconds: 60)));
        }
        expect(delays.toSet(), hasLength(greaterThan(1)));
        // Spread over the range: a thousand draws all on one side of the middle come once in 2^999.
        const middle = Duration(seconds: 35);
        expect(delays.where((delay) => delay < middle), isNotEmpty);
        expect(delays.where((delay) => delay >= middle), isNotEmpty);
      },
    );
  });

  group('writing', () {
    test(
      'a confirmed trade writes, on every relay of the network, the highest robot the device knows was used for its key, after reading it',
      () async {
        await bind(internal0, [3, 5]);
        final notesSync = sync();
        notesSync.tradeConfirmed(_record(fingerprintOf(internal0), 3));
        await _settled(relaysPlayed, relays.length);
        expect(relaysPlayed.published.map((p) => p.$1), relays);
        // Two trades in progress, robots 3 and 5: the note says 5, whichever trade was confirmed.
        expect(publishedIndexes(internal0), List.filled(relays.length, 5));
        // Read before written.
        expect(relaysPlayed.reads, hasLength(relays.length));
      },
    );

    test(
      'the note written never goes below the floor read, even when the device used lower robots only',
      () async {
        await bind(internal0, [0, 1]);
        relaysPlayed
            .on(relays[0])
            .add(noteOf(internal0.key.recoveryNostrKeyPair, 40, at));
        sync().opened(network);
        await _settled(relaysPlayed, relays.length);
        expect(publishedIndexes(internal0), List.filled(relays.length, 40));
      },
    );

    test(
      'the first opening after the update writes the note of every key with robots bound before it, once per run',
      () async {
        await bind(internal0, [0, 1, 2]);
        await bind(external, [4]);
        final notesSync = sync();
        notesSync.opened(network);
        await _settled(relaysPlayed, 2 * relays.length);
        expect(publishedIndexes(internal0), List.filled(relays.length, 2));
        expect(publishedIndexes(external), List.filled(relays.length, 4));
        expect(publishedIndexes(internal1), isEmpty);
        notesSync.opened(network);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(relaysPlayed.published, hasLength(2 * relays.length));
      },
    );

    test(
      'two writes of one key asked one after the other: the second starts once the first ended, and says the larger index',
      () async {
        await bind(internal0, [3]);
        final notesSync = sync();
        await notesSync.beforeNewTrade(internal0);
        final hold = Completer<void>();
        relaysPlayed.holdPublications = hold.future;
        notesSync.tradeConfirmed(_record(fingerprintOf(internal0), 3));
        final waited = Stopwatch()..start();
        while (relaysPlayed.asked.length < relays.length &&
            waited.elapsed < const Duration(seconds: 2)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        await reserve(internal0, 5);
        notesSync.tradeConfirmed(_record(fingerprintOf(internal0), 5));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        // The first write held: nothing of the second asked yet.
        expect(askedIndexes(internal0), List.filled(relays.length, 3));
        relaysPlayed.holdPublications = null;
        hold.complete();
        await _settled(relaysPlayed, 2 * relays.length);
        expect(publishedIndexes(internal0), [
          ...List.filled(relays.length, 3),
          ...List.filled(relays.length, 5),
        ]);
      },
    );

    test(
      'a bug in one write of a key does not stop the writes after it: it is reported to the zone, and the next write goes out',
      () async {
        await bind(internal0, [3]);
        final notesSync = sync();
        compute.composeError = StateError('a bug of the work');
        final errors = <Object>[];
        await runZonedGuarded(() async {
          notesSync.tradeConfirmed(_record(fingerprintOf(internal0), 3));
          await Future<void>.delayed(const Duration(milliseconds: 100));
          notesSync.tradeConfirmed(_record(fingerprintOf(internal0), 3));
          await _settled(relaysPlayed, relays.length);
        }, (error, _) => errors.add(error));
        expect(compute.composed, 2);
        expect(publishedIndexes(internal0), List.filled(relays.length, 3));
        expect(errors, [isA<StateError>()]);
      },
    );

    test(
      'Tor reports that end without « ready »: nothing read, the key unread, no error',
      () async {
        final errors = <Object>[];
        await runZonedGuarded(() async {
          for (final reports in <Stream<P2pTorReport> Function()>[
            () => const Stream.empty(),
            () => Stream.value(P2pTorReport(P2pTorState.connecting)),
          ]) {
            await sync(torReports: reports).beforeNewTrade(internal0);
          }
        }, (error, _) => errors.add(error));
        expect(errors, isEmpty);
        expect(relaysPlayed.reads, isEmpty);
        expect(
          await standingOf(internal0),
          const GarageNoteStanding(floor: null, read: false),
        );
      },
    );

    test('nothing is written over a note the device could not read', () async {
      await bind(internal0, [0]);
      for (final relay in relays) {
        relaysPlayed.answers[relay] = (stored, filters) async =>
            const NostrRelayRead.none('unreachable');
      }
      final notesSync = sync();
      notesSync.tradeConfirmed(_record(fingerprintOf(internal0), 0));
      notesSync.opened(network);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(relaysPlayed.published, isEmpty);
    });
  });
}

/// A record of robot [index] of the key of [fingerprint], confirmed.
TradeRecord _record(GarageKeyFingerprint fingerprint, int index) => TradeRecord(
  robot: RobotSlot(RobosatsNetwork.mainnet, fingerprint, index),
  coordinatorAlias: Federation.robosats.coordinators.first.shortAlias,
  coordinatorOnion: 'temple.onion',
  orderId: 1,
  role: TradeRole.buyer,
  origin: TradeOrigin.takenHere,
  takenAt: DateTime.utc(2026, 11, 27),
  confirmedAt: DateTime.utc(2026, 11, 27),
  closedAt: null,
);

/// Waits until [relays] has [count] publications, or a second has passed.
Future<void> _settled(FakeNoteRelays relays, int count) async {
  final waited = Stopwatch()..start();
  while (relays.published.length < count &&
      waited.elapsed < const Duration(seconds: 2)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// Waits until [done], or two seconds have passed: the work of the fake relays and of the database is real, only the delays of the opening are played by [_Timers].
Future<void> _until(bool Function() done) async {
  final waited = Stopwatch()..start();
  while (!done() && waited.elapsed < const Duration(seconds: 2)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Lets the work in flight end, for a test that checks nothing more is sent.
Future<void> _quiet() =>
    Future<void>.delayed(const Duration(milliseconds: 200));

/// The delays of the opening played by the test (#309): each timer started is kept, and runs out only when the test fires it.
final class _Timers {
  final List<_Timer> started = [];

  Timer start(Duration wait, void Function() then) {
    final timer = _Timer(wait, then);
    started.add(timer);
    return timer;
  }
}

final class _Timer implements Timer {
  final Duration wait;
  final void Function() _then;
  bool _active = true;

  _Timer(this.wait, this._then);

  /// The delay runs out, unless it was cancelled.
  void fire() {
    if (!_active) return;
    _active = false;
    _then();
  }

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}

/// The Garage Keys of the test: the key a new trade takes is [selected], and a robot's key is found by its fingerprint, as `GarageKeyRepositoryImpl.ofSlot` finds it.
final class _Keys with KeysFromRead implements GarageKeyRepository {
  final List<NetworkGarageKey> _keys;
  NetworkGarageKey? selected;

  _Keys(this._keys);

  @override
  Future<Result<NetworkGarageKey, P2pFailure>> read(
    RobosatsNetwork network,
  ) async => switch (selected) {
    final key? => Ok(key),
    null => const Err(GarageKeyMissingFailure()),
  };

  @override
  Future<Result<NetworkGarageKey, P2pFailure>> ofSlot(RobotSlot slot) async {
    for (final key in _keys) {
      if (key.fingerprint case Ok(
        :final value,
      ) when value == slot.keyFingerprint) {
        return Ok(key);
      }
    }
    return const Err(TradeKeyMissingFailure());
  }

  @override
  Future<Result<void, P2pFailure>> import(
    RobosatsNetwork network,
    GarageKey key,
  ) => throw UnimplementedError();

  @override
  Future<Result<bool, P2pFailure>> exists(RobosatsNetwork network) =>
      throw UnimplementedError();

  @override
  Future<Result<NetworkRobot, P2pFailure>> firstUsableRobot(
    RobosatsNetwork network,
  ) => throw UnimplementedError();
}

/// The notes of the device, whose floors cannot be recorded: every reading with a floor is refused, as by a storage that fails.
final class _NoFloor implements GarageRecoveryNoteRepository {
  final GarageRecoveryNoteRepository _inner;

  _NoFloor(this._inner);

  @override
  Future<Result<GarageNoteStanding, P2pFailure>> standingOf(
    RobosatsNetwork network,
    GarageKeyFingerprint key,
  ) => _inner.standingOf(network, key);

  @override
  Future<Result<void, P2pFailure>> recordReading(
    RobosatsNetwork network,
    GarageKeyFingerprint key, {
    required int? floor,
    required bool answered,
  }) async {
    if (floor != null) return const Err(P2pStorageFailure());
    return _inner.recordReading(network, key, floor: null, answered: answered);
  }

  @override
  Stream<Result<int?, P2pFailure>> watchFloor(GarageKeyFingerprint key) =>
      _inner.watchFloor(key);
}
