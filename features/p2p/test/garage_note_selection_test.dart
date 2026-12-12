import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/src/data/garage_key_book_repository_impl.dart';
import 'package:p2p/src/data/garage_key_repository_impl.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/data/robot_binding_repository_impl.dart';
import 'package:p2p/src/data/trade_record_repository_impl.dart';
import 'package:p2p/src/data/words_note_key_reader.dart';
import 'package:p2p/src/data/words_note_repository_impl.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/garage_keyring.dart';
import 'package:p2p/src/domain/interim_trade_robots.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:p2p/src/domain/repositories/garage_key_book_repository.dart';
import 'package:p2p/src/domain/repositories/garage_key_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/domain/trade_robots.dart';
import 'package:p2p/src/domain/usecases/delete_garage_key_usecase.dart';
import 'package:p2p/src/domain/usecases/import_garage_key_usecase.dart';
import 'package:p2p/src/domain/usecases/needs_pin_to_delete_garage_key_usecase.dart';
import 'package:p2p/src/domain/usecases/new_garage_key_usecase.dart';
import 'package:p2p/src/domain/usecases/read_garage_key_usecase.dart';
import 'package:p2p/src/domain/words_note_sync.dart';
import 'package:p2p/src/presentation/garage_cubit.dart';
import 'package:p2p/src/presentation/garage_state.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show GarageKeySlot, GarageKeys, Secrets;
import 'package:secrets/testing.dart';

import 'support/garage_words.dart';
import 'support/note_relays.dart';

/// The key the note of the words gives after a restore (#364, decided on 2026-12-03), through the real repositories, the real vault of `package:secrets` over its in-memory keystore, the real derivation of the public test phrase « abandon ×11 about » (never a wallet's), the real database and the synchronisation of the note over relays played in memory (never real ones).
///
/// The rules: key 0 of a first opening without a key in the vault is a default; the first reading that reaches a majority ends it, moved first to the key its note gives when that very key is activated and no trade was started on this device; every gesture of the user is a choice, which no note moves; a reading without a majority leaves the default.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  const mainnet = RobosatsNetwork.mainnet;
  const testnet = RobosatsNetwork.testnet;
  const slow = Timeout(Duration(seconds: 180));
  final at = DateTime.utc(2026, 12, 3, 12);

  // Fixed test bytes, 0x41 to 0x60: the external key of these tests, not a key anyone uses.
  final externalKey = switch (GarageKey.fromBytes(
    Uint8List.fromList(List<int>.generate(32, (i) => i + 0x41)),
  )) {
    Ok(:final value) => value,
    Err(:final failure) => throw StateError('$failure'),
  };

  late TestWordsPort words;

  setUpAll(() async {
    FakeSecureStoragePlatform().install();
    words = TestWordsPort(noteKey: true);
    // Mainnet up to the bound of one reading above key 0, for the note that gives a key above it.
    await words.precompute([
      for (var index = 0; index <= maxKeysActivatedAtOnce; index++)
        (mainnet, index),
      for (var index = 0; index < 4; index++) (testnet, index),
    ], noteKeys: RobosatsNetwork.values);
  });

  late FakeSecureStoragePlatform storage;
  late _Device device;

  setUp(() {
    storage = FakeSecureStoragePlatform()..install();
    device = _Device(words, at);
    addTearDown(device.database.close);
  });

  /// The note of a first installation whose last internal Garage Key is [index], held by every relay of [network] but those of [down], which do not answer.
  Future<FakeNoteRelays> relaysHolding(
    RobosatsNetwork network,
    int? index, {
    bool noMajority = false,
    FakeNoteRelays? into,
    int seed = 3,
    bool later = false,
  }) async {
    final relays = into ?? FakeNoteRelays();
    final all = nostrRelaysOfNetwork(Federation.robosats, network);
    if (index != null) {
      final material = switch (await words.wordsNoteKey(network)) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };
      final event = eventOf(
        WordsNote.compose(
          WordsNoteKeys.fromNoteKey(material.bytes),
          WordsNoteContent(index: index),
          // A note written two days before the restore; [later], one written now by another device, which a reading since the last one still reaches (a wrap is dated back two days at most).
          now: later ? at : at.subtract(const Duration(days: 2)),
          random: Random(seed),
        ),
      );
      for (final relay in all) {
        relays.on(relay).add(event);
      }
    }
    // Half the relays down, rounded up: the others are no strict majority.
    relays.down
      ..clear()
      ..addAll(all.take(noMajority ? all.length - all.length ~/ 2 : 0));
    return relays;
  }

  /// One reading of [network] by a new run of the app, to its end: whether it reached a majority.
  Future<bool> readOnce(
    FakeNoteRelays relays,
    RobosatsNetwork network, {
    List<RobosatsNetwork>? changed,
  }) async {
    final sync = device.sync(relays);
    final heard = sync.keysChanged.listen(changed?.add);
    await sync.beforeNewTrade(network);
    final majority = await sync.readingEnded(network) ?? false;
    await Future<void>.delayed(Duration.zero);
    await heard.cancel();
    return majority;
  }

  group('the selection by default and the note', () {
    test(
      'a restore: the first opening selects key 0 by default; the note gives key 1, which is selected and chosen from then on',
      () async {
        final opened = await device.repository.keyring(mainnet);
        expect(
          opened,
          isA<Ok<GarageKeyring, Failure>>()
              .having(
                (ok) => ok.value.selected,
                'selected',
                const SelectedWordsKey(0),
              )
              .having((ok) => ok.value.selectedByDefault, 'by default', true),
        );
        expect(await device.selection(mainnet), (0, 1));
        final changed = <RobosatsNetwork>[];
        expect(
          await readOnce(
            await relaysHolding(mainnet, 1),
            mainnet,
            changed: changed,
          ),
          isTrue,
        );
        expect(await device.selection(mainnet), (1, 0));
        expect(await device.highest(mainnet), 1);
        expect(changed, [mainnet]);
        // New trades take key 1, as the Garage shows it.
        expect(
          await device.repository.forNewTrade(mainnet),
          isA<Ok<NetworkGarageKey, Failure>>().having(
            (ok) => ok.value.index,
            'index',
            1,
          ),
        );
        // A later note of another device moves nothing: the default ended.
        expect(
          await readOnce(
            await relaysHolding(mainnet, 3, seed: 4, later: true),
            mainnet,
          ),
          isTrue,
        );
        expect(await device.highest(mainnet), 3);
        expect(await device.selection(mainnet), (1, 0));
      },
      timeout: slow,
    );

    test(
      'the default is written only while nothing is selected: a choice written meanwhile stays',
      () async {
        expect(await device.activate(mainnet, 1), 1);
        expect(
          await device.book.select(mainnet, const SelectedWordsKey(1)),
          isA<Ok<bool, Failure>>().having((ok) => ok.value, 'written', true),
        );
        expect(
          await device.book.selectDefault(mainnet),
          isA<Ok<bool, Failure>>().having((ok) => ok.value, 'written', false),
        );
        expect(await device.selection(mainnet), (1, 0));
      },
    );

    final gestures = <String, Future<void> Function(_Device device)>{
      'an arrow': (device) async {
        expect(
          await device.repository.select(mainnet, const SelectedWordsKey(0)),
          isA<Ok<void, Failure>>(),
        );
      },
      '« New internal Garage Key »': (device) async {
        expect(
          await NewGarageKeyUsecase(
            device.repository,
          ).execute(mainnet, after: 0),
          isA<Ok<int, Failure>>(),
        );
      },
      'the import of an external Garage Key': (device) async {
        expect(
          await device.repository.import(mainnet, externalKey),
          isA<Ok<void, Failure>>(),
        );
      },
      'the external Garage Key, then back to the internal ones':
          (device) async {
            expect(
              await device.repository.import(mainnet, externalKey),
              isA<Ok<void, Failure>>(),
            );
            expect(
              await device.repository.selectInternal(mainnet),
              isA<Ok<void, Failure>>(),
            );
          },
      'the delete of the external Garage Key': (device) async {
        expect(
          await device.repository.import(mainnet, externalKey),
          isA<Ok<void, Failure>>(),
        );
        expect(
          await device.repository.delete(mainnet),
          isA<Ok<void, Failure>>(),
        );
      },
    };
    for (final MapEntry(key: gesture, value: act) in gestures.entries) {
      test(
        'a selection chosen by $gesture is never moved by the note, whose keys are activated',
        () async {
          await device.firstOpening(mainnet);
          expect(await device.selection(mainnet), (0, 1));
          await act(device);
          final chosen = await device.selection(mainnet);
          expect(chosen.$2, 0);
          expect(
            await readOnce(await relaysHolding(mainnet, 3), mainnet),
            isTrue,
          );
          expect(await device.highest(mainnet), 3);
          expect(await device.selection(mainnet), chosen);
        },
        timeout: slow,
      );
    }

    test(
      'an external Garage Key in the vault at the first opening: chosen, the note moves nothing',
      () async {
        expect(
          await device.vault.import(
            slot: GarageKeySlot.mainnet,
            bytes: externalKey.revealBytes(),
          ),
          isA<Ok<Object?, Failure>>(),
        );
        expect(
          await device.repository.keyring(mainnet),
          isA<Ok<GarageKeyring, Failure>>()
              .having(
                (ok) => ok.value.selected,
                'selected',
                const SelectedExternalKey(),
              )
              .having((ok) => ok.value.selectedByDefault, 'by default', false),
        );
        expect(await device.selection(mainnet), (null, 0));
        expect(
          await readOnce(await relaysHolding(mainnet, 1), mainnet),
          isTrue,
        );
        expect(await device.highest(mainnet), 1);
        expect(await device.selection(mainnet), (null, 0));
      },
      timeout: slow,
    );

    for (final pending in [false, true]) {
      test(
        pending
            ? 'a trade recorded with key 0 before the reading ends: nothing moves, and the default ends'
            : 'a robot of key 0 reserved for a new trade before the reading ends: nothing moves, and the default ends',
        () async {
          await device.firstOpening(mainnet);
          await device.reserveRobot0(mainnet, pending: pending);
          expect(
            await readOnce(await relaysHolding(mainnet, 1), mainnet),
            isTrue,
          );
          expect(await device.highest(mainnet), 1);
          expect(await device.selection(mainnet), (0, 0));
        },
        timeout: slow,
      );
    }

    test(
      'a trade taken over on this device before the reading ends (a recovered trade, its robot bound again from a link, no reservation): nothing moves, and the default ends',
      () async {
        await device.firstOpening(mainnet);
        final key = 'ef' * 32;
        for (final statement in [
          "INSERT INTO robot_bindings VALUES ('mainnet', '$key', 0, 'temple', 'http://temple.onion', 'k', 'n', 5, 'acknowledged')",
          "INSERT INTO trades (network, key_fingerprint, robot_index, coordinator_alias, coordinator_onion, order_id, role, origin, taken_at, confirmed_at, closed_at) VALUES ('mainnet', '$key', 0, 'temple', 'http://temple.onion', 1717, 'buyer', 'recovered', 6, 6, NULL)",
        ]) {
          await device.database.customStatement(statement);
        }
        expect(
          await readOnce(await relaysHolding(mainnet, 1), mainnet),
          isTrue,
        );
        expect(await device.highest(mainnet), 1);
        expect(await device.selection(mainnet), (0, 0));
      },
      timeout: slow,
    );

    test(
      'a reading with a majority and no note ends the default; a note another device writes later, key 3, is activated and moves nothing',
      () async {
        await device.firstOpening(mainnet);
        final changed = <RobosatsNetwork>[];
        expect(
          await readOnce(
            await relaysHolding(mainnet, null),
            mainnet,
            changed: changed,
          ),
          isTrue,
        );
        expect(await device.selection(mainnet), (0, 0));
        expect(changed, isEmpty);
        expect(
          await readOnce(await relaysHolding(mainnet, 3, later: true), mainnet),
          isTrue,
        );
        expect(await device.highest(mainnet), 3);
        expect(await device.selection(mainnet), (0, 0));
      },
      timeout: slow,
    );

    test(
      'a reading without a majority leaves the default, its note\'s keys activated; the next reading, with a majority, moves the selection to key 1',
      () async {
        await device.firstOpening(mainnet);
        final relays = await relaysHolding(mainnet, 1, noMajority: true);
        expect(await readOnce(relays, mainnet), isFalse);
        expect(await device.highest(mainnet), 1);
        expect(await device.selection(mainnet), (0, 1));
        relays.down.clear();
        expect(await readOnce(relays, mainnet), isTrue);
        expect(await device.selection(mainnet), (1, 0));
      },
      timeout: slow,
    );

    test(
      'a note that gives a key above the bound of a reading: the keys up to the bound are activated, the selection does not move, and the default ends',
      () async {
        await device.firstOpening(mainnet);
        expect(
          await readOnce(await relaysHolding(mainnet, 40), mainnet),
          isTrue,
        );
        expect(await device.highest(mainnet), maxKeysActivatedAtOnce);
        expect(await device.selection(mainnet), (0, 0));
      },
      timeout: slow,
    );

    test(
      'a reading that ends before any selection is written moves nothing; the default written after it is ended by the next reading with a majority (a known limit)',
      () async {
        final relays = await relaysHolding(mainnet, 1, later: true);
        expect(await readOnce(relays, mainnet), isTrue);
        expect(await device.highest(mainnet), 1);
        expect(
          await device.database
              .customSelect('SELECT 1 FROM selected_garage_keys')
              .get(),
          isEmpty,
        );
        expect(
          await device.book.selectDefault(mainnet),
          isA<Ok<bool, Failure>>().having((ok) => ok.value, 'written', true),
        );
        expect(await device.selection(mainnet), (0, 1));
        expect(await readOnce(relays, mainnet), isTrue);
        expect(await device.selection(mainnet), (1, 0));
      },
      timeout: slow,
    );

    test(
      'an index activated on the other network only: the selection does not move, and the default ends (security review of PR 367, R4)',
      () async {
        await device.firstOpening(mainnet);
        await device.firstOpening(testnet);
        expect(await device.activate(testnet, 2), 2);
        expect(await device.highest(mainnet), 0);
        expect(
          await device.book.selectFromNote(mainnet, index: 2),
          isA<Ok<bool, Failure>>().having((ok) => ok.value, 'moved', false),
        );
        expect(await device.selection(mainnet), (0, 0));
        expect(await device.selection(testnet), (0, 1));
      },
    );

    test(
      'a book that records neither the default nor a selection: the keyring is read again once, then says the database cannot be read (security review of PR 367, R2)',
      () async {
        final repository = GarageKeyRepositoryImpl(
          device.vault,
          words,
          _RecordsNoDefault(device.book),
        );
        expect(
          await repository.keyring(mainnet),
          isA<Err<GarageKeyring, P2pFailure>>().having(
            (err) => err.failure,
            'failure',
            isA<P2pStorageFailure>(),
          ),
        );
        expect(
          await device.database
              .customSelect('SELECT 1 FROM selected_garage_keys')
              .get(),
          isEmpty,
        );
      },
      timeout: slow,
    );

    test('the statement never selects a key that is not activated', () async {
      await device.firstOpening(mainnet);
      expect(
        await device.book.selectFromNote(mainnet, index: 2),
        isA<Ok<bool, Failure>>().having((ok) => ok.value, 'moved', false),
      );
      expect(await device.selection(mainnet), (0, 0));
      // A choice is never touched again.
      expect(await device.activate(mainnet, 2), 2);
      expect(
        await device.book.selectFromNote(mainnet, index: 2),
        isA<Ok<bool, Failure>>().having((ok) => ok.value, 'moved', false),
      );
      expect(await device.selection(mainnet), (0, 0));
    });

    test(
      'two networks: each its own default, its own note and its own end',
      () async {
        await device.firstOpening(mainnet);
        await device.firstOpening(testnet);
        expect(
          await readOnce(await relaysHolding(mainnet, 1), mainnet),
          isTrue,
        );
        expect(await device.selection(mainnet), (1, 0));
        expect(await device.selection(testnet), (0, 1));
        expect(await device.highest(testnet), 0);
        expect(
          await readOnce(await relaysHolding(testnet, 2), testnet),
          isTrue,
        );
        expect(await device.selection(testnet), (2, 0));
        expect(await device.selection(mainnet), (1, 0));
      },
      timeout: slow,
    );

    test('in SQL, the column takes 0 or 1 only, and 1 for key 0 only', () async {
      expect(await device.activate(mainnet, 1), 1);
      for (final statement in [
        "INSERT INTO selected_garage_keys (network, key_index, last_internal_index, by_default) VALUES ('mainnet', 0, 0, 2)",
        "INSERT INTO selected_garage_keys (network, key_index, last_internal_index, by_default) VALUES ('mainnet', 1, 1, 1)",
        "INSERT INTO selected_garage_keys (network, key_index, last_internal_index, by_default) VALUES ('mainnet', NULL, 0, 1)",
        "INSERT INTO selected_garage_keys (network, key_index, last_internal_index, by_default) VALUES ('mainnet', 0, 0, 0.5)",
        "INSERT INTO selected_garage_keys (network, key_index, last_internal_index, by_default) VALUES ('mainnet', 0, 0, NULL)",
      ]) {
        await expectLater(
          device.database.customStatement(statement),
          throwsA(isA<Exception>()),
          reason: statement,
        );
      }
      await device.database.customStatement(
        "INSERT INTO selected_garage_keys (network, key_index, last_internal_index) VALUES ('mainnet', 1, 1)",
      );
      expect(await device.selection(mainnet), (1, 0));
    });
  });

  test(
    'four statements write the selection, all in the book: three on a gesture or at a first opening, one after a reading of the note',
    () {
      final writers =
          <String, String>{
            for (final file in Directory('lib').listSync(recursive: true))
              if (file is File &&
                  file.path.endsWith('.dart') &&
                  !file.path.endsWith('.g.dart') &&
                  !file.path.endsWith('.steps.dart'))
                file.path: file.readAsStringSync(),
          }..removeWhere(
            (_, source) =>
                !source.contains('INTO selected_garage_keys') &&
                !source.contains('UPDATE selected_garage_keys'),
          );
      expect(writers.keys, [
        'lib/src/data/garage_key_book_repository_impl.dart',
      ]);
      final book = writers.values.single;
      expect('INSERT INTO selected_garage_keys'.allMatches(book), hasLength(3));
      expect('UPDATE selected_garage_keys'.allMatches(book), hasLength(1));
      expect('INTO selected_garage_keys'.allMatches(book), hasLength(3));
    },
  );

  group('a trade started while the note is read', () {
    test(
      'keeps the key the Garage showed when it started: the robot of key 0, reserved after the reading moved the selection to key 1',
      () async {
        await device.firstOpening(mainnet);
        final relays = await relaysHolding(mainnet, 1);
        final sync = device.sync(relays);
        final robots = InterimTradeRobots(
          device.repository,
          device.records,
          // The wait of the notes before the robot is chosen: the reading of the note of the words runs to its end meanwhile, and moves the selection.
          beforeNewTrade: (key) async {
            await sync.beforeNewTrade(key.network);
            await sync.readingEnded(key.network);
          },
        );
        final coordinator = Federation.robosats.on(mainnet).first;
        final reserved = await robots.robotForNewTrade(mainnet, coordinator);
        final key0 = await device.key(mainnet, 0);
        expect(
          reserved,
          isA<Ok<ReservedRobot, Failure>>().having(
            (ok) => ok.value.robot.slot,
            'robot',
            RobotSlot(mainnet, key0, 0),
          ),
        );
        // The selection moved before the reservation was written: the trade goes on with key 0, the Garage shows key 1 and the trade on its line of another key (a known limit, #364).
        expect(await device.selection(mainnet), (1, 0));
        // A trade started from then on takes key 1, the key the Garage shows.
        final next = await robots.robotForNewTrade(mainnet, coordinator);
        expect(
          next,
          isA<Ok<ReservedRobot, Failure>>().having(
            (ok) => ok.value.robot.slot.keyFingerprint,
            'key',
            await device.key(mainnet, 1),
          ),
        );
      },
      timeout: slow,
    );
  });

  group('the Garage shown (GarageCubit)', () {
    test(
      'a reading that activated keys while an action of the user runs: the keys are read again once the action ends (functional review of PR 367, R3)',
      () async {
        final changes = StreamController<RobosatsNetwork>.broadcast();
        addTearDown(changes.close);
        await device.firstOpening(mainnet);
        expect(
          await device.repository.import(mainnet, externalKey),
          isA<Ok<void, Failure>>(),
        );
        final cubit = device.cubit(
          noteReading: (network) => null,
          noteKeysChanged: changes.stream,
        );
        addTearDown(cubit.close);
        await cubit.load();
        expect((cubit.state as GarageWithKey).isExternal, isTrue);
        expect((cubit.state as GarageWithKey).highest, 0);
        // « Delete the external Garage Key », its PIN asked and not answered yet: an action running.
        final pin = Completer<bool>();
        var asked = false;
        final deleting = cubit.delete(
          reauthenticate: () {
            asked = true;
            return pin.future;
          },
        );
        await _until(() => asked);
        expect(await device.activate(mainnet, 2), 2);
        changes.add(mainnet);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect((cubit.state as GarageWithKey).highest, 0);
        // The PIN left: nothing deleted, and the action reads nothing itself; the keys are read again after it.
        pin.complete(false);
        await deleting;
        await _until(() => (cubit.state as GarageWithKey).highest == 2);
        expect((cubit.state as GarageWithKey).isExternal, isTrue);
        // The same key and robot: the same panel, read as it was (#425).
        expect((cubit.state as GarageWithKey).movedByItself, isFalse);
      },
      timeout: slow,
    );

    test(
      'on the default, the card says the note is read; a reading that moved the selection is read again with no navigation and no wait in between',
      () async {
        final reading = Completer<void>();
        final changes = StreamController<RobosatsNetwork>.broadcast();
        addTearDown(changes.close);
        final cubit = device.cubit(
          noteReading: (network) => reading.isCompleted ? null : reading.future,
          noteKeysChanged: changes.stream,
        );
        addTearDown(cubit.close);
        await cubit.load();
        final first = cubit.state as GarageWithKey;
        expect(first.key.index, 0);
        expect(first.highest, 0);
        expect(first.noteReading, isTrue);
        final states = <GarageState>[];
        final listening = cubit.stream.listen(states.add);
        addTearDown(listening.cancel);
        // The reading activates key 1 and moves the selection, then says so.
        expect(
          await device.repository.activateUpTo(mainnet, 1),
          isA<Ok<int, Failure>>(),
        );
        expect(
          await device.book.selectFromNote(mainnet, index: 1),
          isA<Ok<bool, Failure>>().having((ok) => ok.value, 'moved', true),
        );
        changes.add(testnet);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(states, isEmpty);
        changes.add(mainnet);
        await _until(() => (cubit.state as GarageWithKey).key.index == 1);
        final moved = cubit.state as GarageWithKey;
        expect(moved.highest, 1);
        expect(moved.noteReading, isFalse);
        // Another panel than the one shown: read 2 to 8 seconds later, as after a move by itself (#425, follow-up of #275); the opening's, at once.
        expect(first.movedByItself, isFalse);
        expect(moved.movedByItself, isTrue);
        expect(
          moved.robot.hashId,
          (await device.robotOf(mainnet, 1, 0)).identity.hashId.hex,
        );
        expect(states, everyElement(isA<GarageWithKey>()));
        reading.complete();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(cubit.state, same(moved));
      },
      timeout: slow,
    );

    test(
      'an opening that crosses the end of a reading: the panel of the key the reading gives, shown after the opening\'s, waits as after a move by itself (#425, review of PR 427)',
      () async {
        final changes = StreamController<RobosatsNetwork>.broadcast();
        addTearDown(changes.close);
        final reads = _OrderedKeyring(device.repository);
        final cubit = device.cubit(
          noteReading: (network) => null,
          noteKeysChanged: changes.stream,
          reads: reads,
        );
        addTearDown(cubit.close);
        final opening = reads.holdAfter(0);
        final reading = reads.holdAfter(1);
        unawaited(cubit.load());
        await _until(() => reads.read.contains(0));
        // The reading activates key 1 and moves the selection, then says so, while the opening has read key 0.
        expect(
          await device.repository.activateUpTo(mainnet, 1),
          isA<Ok<int, Failure>>(),
        );
        expect(
          await device.book.selectFromNote(mainnet, index: 1),
          isA<Ok<bool, Failure>>().having((ok) => ok.value, 'moved', true),
        );
        changes.add(mainnet);
        await _until(() => reads.read.contains(1));
        // The opening shows key 0 first, read at once.
        opening.complete();
        await _until(() => cubit.state is GarageWithKey);
        final opened = cubit.state as GarageWithKey;
        expect(opened.key.index, 0);
        expect(opened.movedByItself, isFalse);
        // Then the key the reading gives: another panel, which waits.
        reading.complete();
        await _until(() => (cubit.state as GarageWithKey).key.index == 1);
        expect((cubit.state as GarageWithKey).movedByItself, isTrue);
      },
      timeout: slow,
    );

    test(
      'a gesture on the keys while the keys are read again for a reading: its panel is read at once, never with the wait of a move by itself (#425, review of PR 427)',
      () async {
        final changes = StreamController<RobosatsNetwork>.broadcast();
        addTearDown(changes.close);
        await device.firstOpening(mainnet);
        expect(
          await device.repository.activateUpTo(mainnet, 1),
          isA<Ok<int, Failure>>(),
        );
        expect(
          await device.repository.select(mainnet, const SelectedWordsKey(0)),
          isA<Ok<void, Failure>>(),
        );
        final reads = _OrderedKeyring(device.repository);
        final cubit = device.cubit(
          noteReading: (network) => null,
          noteKeysChanged: changes.stream,
          reads: reads,
        );
        addTearDown(cubit.close);
        await cubit.load();
        expect((cubit.state as GarageWithKey).key.index, 0);
        expect((cubit.state as GarageWithKey).highest, 1);
        final states = <GarageState>[];
        final listening = cubit.stream.listen(states.add);
        addTearDown(listening.cancel);
        // A reading asks the keys read again; that read waits.
        final reading = reads.holdBefore(1);
        changes.add(mainnet);
        await _until(() => reads.started == 2);
        // « › » meanwhile: key 1 selected, its read held after it.
        final gesture = reads.holdAfter(2);
        final next = cubit.nextKey();
        await _until(() => reads.read.contains(2));
        expect(cubit.state, isA<GarageWorking>());
        // The reading's read shows key 1 while the gesture's still waits, then the gesture's.
        reading.complete();
        await _until(() => cubit.state is GarageWithKey);
        expect((cubit.state as GarageWithKey).key.index, 1);
        gesture.complete();
        await next;
        expect((cubit.state as GarageWithKey).key.index, 1);
        final shown = states.whereType<GarageWithKey>().toList();
        expect(shown, isNotEmpty);
        expect(
          shown.map((state) => state.movedByItself),
          everyElement(isFalse),
        );
      },
      timeout: slow,
    );

    test(
      'a Garage that showed no robot: the panel that a read of the keys asked by a reading then shows is read at once (#425, review of PR 427)',
      () async {
        final changes = StreamController<RobosatsNetwork>.broadcast();
        addTearDown(changes.close);
        final reads = _OrderedKeyring(device.repository)..fail(0);
        final cubit = device.cubit(
          noteReading: (network) => null,
          noteKeysChanged: changes.stream,
          reads: reads,
        );
        addTearDown(cubit.close);
        await cubit.load();
        expect(cubit.state, isA<GarageUnknown>());
        changes.add(mainnet);
        await _until(() => cubit.state is GarageWithKey);
        expect((cubit.state as GarageWithKey).movedByItself, isFalse);
      },
      timeout: slow,
    );

    test(
      'a reading that ends with nothing to change: the card says nothing more, and the vault is not read again',
      () async {
        final reading = Completer<void>();
        final cubit = device.cubit(
          noteReading: (network) => reading.isCompleted ? null : reading.future,
          noteKeysChanged: const Stream.empty(),
        );
        addTearDown(cubit.close);
        await cubit.load();
        expect((cubit.state as GarageWithKey).noteReading, isTrue);
        final reads = storage.reads;
        reading.complete();
        await _until(() => !(cubit.state as GarageWithKey).noteReading);
        expect((cubit.state as GarageWithKey).key.index, 0);
        expect(storage.reads, reads);
      },
      timeout: slow,
    );

    test(
      'a key chosen: nothing on the card while the note is read; the keys the reading activated are reached by the arrows',
      () async {
        final changes = StreamController<RobosatsNetwork>.broadcast();
        addTearDown(changes.close);
        await device.firstOpening(mainnet);
        expect(
          await device.repository.select(mainnet, const SelectedWordsKey(0)),
          isA<Ok<void, Failure>>(),
        );
        final cubit = device.cubit(
          noteReading: (network) => Completer<void>().future,
          noteKeysChanged: changes.stream,
        );
        addTearDown(cubit.close);
        await cubit.load();
        expect((cubit.state as GarageWithKey).noteReading, isFalse);
        expect(
          await device.repository.activateUpTo(mainnet, 2),
          isA<Ok<int, Failure>>(),
        );
        changes.add(mainnet);
        await _until(() => (cubit.state as GarageWithKey).highest == 2);
        expect((cubit.state as GarageWithKey).key.index, 0);
        await cubit.nextKey();
        expect((cubit.state as GarageWithKey).key.index, 1);
      },
      timeout: slow,
    );
  });
}

/// Waits until [done] holds, within ten seconds.
Future<void> _until(bool Function() done) async {
  for (var i = 0; i < 200 && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  expect(done(), isTrue);
}

/// One device: its database, its vault, its repositories, and a run of the synchronisation of the note of the words over relays.
final class _Device {
  final P2pDatabase database = P2pDatabase.forTesting(NativeDatabase.memory());
  final TestWordsPort words;
  final DateTime at;
  final GarageKeys vault = Secrets(
    scratchDirectory: () async => '.',
  ).garageKeys();
  late final GarageKeyBookRepositoryImpl book = GarageKeyBookRepositoryImpl(
    database,
    clock: () => at,
  );
  late final GarageKeyRepositoryImpl repository = GarageKeyRepositoryImpl(
    vault,
    words,
    book,
  );
  late final TradeRecordRepositoryImpl records = TradeRecordRepositoryImpl(
    database,
    clock: () => at,
  );

  _Device(this.words, this.at);

  /// A new run of the synchronisation, its keys activated and its selection ended as the composition does.
  WordsNoteSync sync(FakeNoteRelays relays) => WordsNoteSync(
    relays: relays,
    compute: InlineNoteCompute(),
    keys: WordsNoteKeyReader(words),
    notes: WordsNoteRepositoryImpl(database),
    bindings: records.noteBindingsOf,
    activated: book.activatedKeys,
    activateUpTo: repository.activateUpTo,
    selectFromNote: book.selectFromNote,
    federation: Federation.robosats,
    clock: () => at,
    readDeadline: const Duration(seconds: 5),
    relayReadLimit: const Duration(seconds: 2),
    newTradeWait: const Duration(seconds: 5),
  );

  /// The first opening of the Garage of [network] without a key in the vault, as `keyring` writes it, without the vault's budget of an empty slot: key 0 activated, then selected by default.
  Future<void> firstOpening(RobosatsNetwork network) async {
    expect(await activate(network, 0), 0);
    expect(
      await book.selectDefault(network),
      isA<Ok<bool, Failure>>().having((ok) => ok.value, 'written', true),
    );
  }

  /// The keys of the words activated up to [index] on [network], as a reading of the note activates them; the highest.
  Future<int> activate(RobosatsNetwork network, int index) async =>
      switch (await repository.activateUpTo(network, index)) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };

  Future<int> highest(RobosatsNetwork network) async =>
      switch (await book.activatedKeys(network)) {
        Ok(value: [..., final last]) => last.index,
        Ok() => -1,
        Err(:final failure) => throw StateError('$failure'),
      };

  /// The selection recorded on [network]: its index (`null` for the external Garage Key) and `by_default`.
  Future<(int?, int)> selection(RobosatsNetwork network) async {
    final row = await database
        .customSelect(
          'SELECT key_index, by_default FROM selected_garage_keys WHERE network = ?',
          variables: [Variable.withString(network.name)],
        )
        .getSingle();
    return (row.read<int?>('key_index'), row.read<int>('by_default'));
  }

  Future<GarageKeyFingerprint> key(RobosatsNetwork network, int index) async =>
      switch (await repository.derived(network, index)) {
        Ok(value: final key) => switch (key.fingerprint) {
          Ok(:final value) => value,
          Err(:final failure) => throw StateError('$failure'),
        },
        Err(:final failure) => throw StateError('$failure'),
      };

  Future<NetworkRobot> robotOf(
    RobosatsNetwork network,
    int key,
    int robot,
  ) async => switch (await repository.derived(network, key)) {
    Ok(value: final garageKey) => switch (garageKey.firstUsableRobot(robot)) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    },
    Err(:final failure) => throw StateError('$failure'),
  };

  /// Robot 0 of key 0 reserved for a new trade at the first coordinator of [network], with a pending take when [pending].
  Future<void> reserveRobot0(
    RobosatsNetwork network, {
    required bool pending,
  }) async {
    final robot = await robotOf(network, 0, 0);
    final coordinator =
        CoordinatorIdentity.of(
          Federation.robosats.on(network).first,
          network,
        ) ??
        (throw StateError('a coordinator without an onion address'));
    final reservation = switch (await records.reserveForNewTrade(
      robot.slot,
      coordinator,
    )) {
      Ok(value: final value?) => value,
      final other => throw StateError('not reserved: $other'),
    };
    if (!pending) return;
    expect(
      await records.recordPendingTake(
        reservation,
        orderId: 1000,
        role: TradeRole.buyer,
      ),
      isA<Ok<Object?, Failure>>(),
    );
  }

  /// The Garage of mainnet over this device, following [noteReading] and [noteKeysChanged].
  GarageCubit cubit({
    required Future<void>? Function(RobosatsNetwork network) noteReading,
    required Stream<RobosatsNetwork> noteKeysChanged,
    GarageKeyRepository? reads,
  }) {
    final bindings = RobotBindingRepositoryImpl(database, clock: () => at);
    return GarageCubit(
      RobosatsNetwork.mainnet,
      ReadGarageKeyUsecase(reads ?? repository),
      NewGarageKeyUsecase(repository),
      ImportGarageKeyUsecase(repository, bindings),
      DeleteGarageKeyUsecase(repository),
      NeedsPinToDeleteGarageKeyUsecase(bindings),
      noteReading: noteReading,
      noteKeysChanged: noteKeysChanged,
    );
  }
}

/// The book of the device, but for its default, which it never records and says it did not write: a selection that is never there.
final class _RecordsNoDefault implements GarageKeyBookRepository {
  final GarageKeyBookRepository _book;

  _RecordsNoDefault(this._book);

  @override
  Future<Result<bool, P2pFailure>> selectDefault(
    RobosatsNetwork network,
  ) async => const Ok(false);

  @override
  Future<Result<List<ActivatedGarageKey>, P2pFailure>> activatedKeys(
    RobosatsNetwork network,
  ) => _book.activatedKeys(network);

  @override
  Future<Result<bool, P2pFailure>> activate(
    RobosatsNetwork network,
    int index,
    GarageKeyFingerprint fingerprint,
  ) => _book.activate(network, index, fingerprint);

  @override
  Future<Result<GarageKeySelection?, P2pFailure>> selected(
    RobosatsNetwork network,
  ) => _book.selected(network);

  @override
  Future<Result<bool, P2pFailure>> selectedByDefault(RobosatsNetwork network) =>
      _book.selectedByDefault(network);

  @override
  Future<Result<int?, P2pFailure>> lastInternal(RobosatsNetwork network) =>
      _book.lastInternal(network);

  @override
  Future<Result<bool, P2pFailure>> externalNoticeDue() =>
      _book.externalNoticeDue();

  @override
  Future<Result<void, P2pFailure>> externalNoticeShown() =>
      _book.externalNoticeShown();

  @override
  Future<Result<bool, P2pFailure>> selectFromNote(
    RobosatsNetwork network, {
    required int? index,
  }) => _book.selectFromNote(network, index: index);

  @override
  Future<Result<bool, P2pFailure>> select(
    RobosatsNetwork network,
    GarageKeySelection selection,
  ) => _book.select(network, selection);
}

/// The device's repository, whose reads of the keyring the test orders: each call by its number, from 0, held [before] its read, or after it until the test lets it go, or answered with a failure; the others as the repository answers.
final class _OrderedKeyring implements GarageKeyRepository {
  final GarageKeyRepository _inner;

  /// The calls of [keyring] started, and those whose read of the repository is done.
  int started = 0;
  final Set<int> read = {};

  final Map<int, Completer<void>> _before = {};
  final Map<int, Completer<void>> _after = {};
  final Set<int> _failing = {};

  _OrderedKeyring(this._inner);

  /// Holds call [n] before its read; completing the result lets it read.
  Completer<void> holdBefore(int n) => _before[n] = Completer<void>();

  /// Holds call [n] after its read; completing the result lets it answer.
  Completer<void> holdAfter(int n) => _after[n] = Completer<void>();

  /// Call [n] answers that the keys cannot be read.
  void fail(int n) => _failing.add(n);

  @override
  Future<Result<GarageKeyring, P2pFailure>> keyring(
    RobosatsNetwork network,
  ) async {
    final n = started++;
    await _before[n]?.future;
    final result = _failing.contains(n)
        ? const Err<GarageKeyring, P2pFailure>(P2pStorageFailure())
        : await _inner.keyring(network);
    read.add(n);
    await _after[n]?.future;
    return result;
  }

  @override
  Future<Result<NetworkGarageKey, P2pFailure>> read(RobosatsNetwork network) =>
      _inner.read(network);

  @override
  Future<Result<NetworkGarageKey, P2pFailure>> external(
    RobosatsNetwork network,
  ) => _inner.external(network);

  @override
  Future<Result<NetworkGarageKey, P2pFailure>> derived(
    RobosatsNetwork network,
    int index,
  ) => _inner.derived(network, index);

  @override
  Future<Result<NetworkGarageKey, P2pFailure>> forNewTrade(
    RobosatsNetwork network,
  ) => _inner.forNewTrade(network);

  @override
  Future<Result<NetworkGarageKey, P2pFailure>> ofSlot(RobotSlot slot) =>
      _inner.ofSlot(slot);

  @override
  Future<Result<int, P2pFailure>> activateNext(
    RobosatsNetwork network, {
    required int after,
  }) => _inner.activateNext(network, after: after);

  @override
  Future<Result<int, P2pFailure>> activateUpTo(
    RobosatsNetwork network,
    int index,
  ) => _inner.activateUpTo(network, index);

  @override
  Future<Result<void, P2pFailure>> selectInternal(RobosatsNetwork network) =>
      _inner.selectInternal(network);

  @override
  Future<Result<int?, P2pFailure>> internalIndexOf(
    RobosatsNetwork network,
    GarageKeyFingerprint fingerprint,
  ) => _inner.internalIndexOf(network, fingerprint);

  @override
  Future<Result<void, P2pFailure>> externalNoticeShown() =>
      _inner.externalNoticeShown();

  @override
  Future<Result<void, P2pFailure>> select(
    RobosatsNetwork network,
    GarageKeySelection selection,
  ) => _inner.select(network, selection);

  @override
  Future<Result<bool, P2pFailure>> exists(RobosatsNetwork network) =>
      _inner.exists(network);

  @override
  Future<Result<NetworkRobot, P2pFailure>> firstUsableRobot(
    RobosatsNetwork network,
  ) => _inner.firstUsableRobot(network);

  @override
  Future<Result<void, P2pFailure>> import(
    RobosatsNetwork network,
    GarageKey key,
  ) => _inner.import(network, key);

  @override
  Future<Result<void, P2pFailure>> delete(RobosatsNetwork network) =>
      _inner.delete(network);
}
