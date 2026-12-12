// Its tests step files to the current schema; beside the other migration files on a shared machine some went past the default 30 s (#196). Three minutes for each test of this file, as `migration_test.dart`.
@Timeout(Duration(minutes: 3))
library;

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:drift_dev/api/migrations_native.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:test/test.dart';

import 'generated/schema_v12.dart' as v12;
import 'generated/schema_v8.dart' as v8;
import 'schema14_objects.dart';
import 'schema8_rows.dart';

/// The step from schema 12 to schema 13 of `p2p.sqlite` (#354, design note `docs/design/garage-key-from-the-words.md` § 5, « As step 6 built it »): one column of the trades, the end a found order was recorded with, added empty with its own constraint, and its trigger. No row of schema 12 copied, changed or deleted, and no row written.
///
/// Schema 12 is frozen since the build given out on 2026-12-02: its snapshot and its generated schema are pinned by their bytes, and the step from 11 to 12 is not touched. The file of schema 12 holds a row in each of its sixteen tables: the file of `schema8_rows.dart`, stepped by the app's own steps, with a key of the words, a recovery note, a link of the note of the words and a reading of it, then made a file of schema 12 as an APK of schema 12 leaves it. Every row is compared before and after, value and storage class.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('p2p-schema13-');
  });

  tearDown(() => directory.delete(recursive: true));

  Future<List<String>> tablesOf(GeneratedDatabase database) async => [
    for (final row
        in await database
            .customSelect(
              "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
            )
            .get())
      row.read<String>('name'),
  ];

  Future<List<String>> rowsOf(GeneratedDatabase database, String table) async {
    final columns = [
      for (final row
          in await database
              .customSelect(
                'SELECT name FROM pragma_table_info(?) ORDER BY cid',
                variables: [Variable.withString(table)],
              )
              .get())
        row.read<String>('name'),
    ];
    return [
      for (final row
          in await database
              .customSelect(
                'SELECT ${[for (final column in columns) "typeof($column) || ':' || quote($column)"].join(" || ' | ' || ")} AS line '
                'FROM $table ORDER BY rowid',
              )
              .get())
        row.read<String>('line'),
    ];
  }

  Future<Set<String>> namesOf(GeneratedDatabase database) async => {
    for (final row
        in await database
            .customSelect(
              "SELECT type || ' ' || name AS name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'",
            )
            .get())
      row.read<String>('name'),
  };

  Future<int> versionOf(GeneratedDatabase database) async =>
      (await database.customSelect('PRAGMA user_version').getSingle())
          .read<int>('user_version');

  /// A file of schema 12 holding a row in every table, its objects of schema 13 removed and its version set back to 12; checked against the generated schema 12.
  Future<File> schema12File() async {
    final file = File('${directory.path}/twelve.sqlite');
    final eight = v8.DatabaseAtV8(NativeDatabase(file));
    for (final statement in schema8Rows) {
      await eight.customStatement(statement);
    }
    await eight.close();
    final stepped = P2pDatabase.forTesting(NativeDatabase(file));
    expect(await versionOf(stepped), P2pDatabase.schema);
    final hash = 'ab12${'0' * 60}';
    for (final statement in [
      "INSERT INTO derived_garage_keys (network, key_index, key_fingerprint, activated_at) VALUES ('mainnet', 0, '${'ab' * 32}', 5)",
      "INSERT INTO selected_garage_keys (network, key_index, last_internal_index) VALUES ('mainnet', 0, 0)",
      "INSERT INTO garage_recovery_notes VALUES ('mainnet', '${'ab' * 32}', 4, 100)",
      "INSERT INTO words_note_links VALUES ('mainnet', '0', 5, '${hash.substring(0, 16)}', 'temple', '$hash', 1, 0, NULL, NULL)",
      "INSERT INTO words_note_readings VALUES ('mainnet', 100, 90, 0, 80, '${'cd' * 32}')",
    ]) {
      await stepped.customStatement(statement);
    }
    await stepped.close();
    final replaced = await triggersOf13();
    final twelve = v12.DatabaseAtV12(
      NativeDatabase(
        file,
        setup: (raw) {
          for (final statement in [
            ...schema14Removed(replaced),
            'DROP TRIGGER trades_found_end_once',
            'DROP TRIGGER trades_found_end_known',
            'ALTER TABLE trades DROP COLUMN found_end',
            'PRAGMA user_version = 12',
          ]) {
            raw.execute(statement);
          }
        },
      ),
    );
    expect(await versionOf(twelve), 12);
    await twelve.validateDatabaseSchema();
    await twelve.close();
    return file;
  }

  test(
    'schema 12 is frozen: its snapshot and its generated schema keep their bytes',
    () {
      // The APK given out on 2026-12-02 carries schema 12: any change to these files changes what the step from 12 starts from.
      String digestOf(String path) =>
          sha256.convert(File(path).readAsBytesSync()).toString();
      expect(
        digestOf('lib/src/data/schemas/p2p_database/drift_schema_v12.json'),
        _schema12Snapshot,
      );
      expect(
        digestOf('test/migrations_test/p2p_database/generated/schema_v12.dart'),
        _schema12Generated,
      );
    },
  );

  test(
    'a file of schema 12 with a row in every table keeps every row, value and storage class, and its trades gain the column of a found order\'s end, empty',
    () async {
      final file = await schema12File();
      final before = v12.DatabaseAtV12(NativeDatabase(file));
      final kept = {
        for (final table in await tablesOf(before))
          table: await rowsOf(before, table),
      };
      await before.close();
      expect(kept.keys, hasLength(16));
      for (final MapEntry(key: table, value: rows) in kept.entries) {
        expect(rows, isNotEmpty, reason: table);
      }

      final migrated = P2pDatabase.forTesting(NativeDatabase(file));
      // Stepped on to the current schema: the step from 13 to 14 (#354, PR A) adds the terms of a take-over, empty, checked in `schema14_migration_test.dart`.
      expect(await versionOf(migrated), P2pDatabase.schema);
      await migrated.validateDatabaseSchema();
      for (final MapEntry(key: table, value: rows) in kept.entries) {
        expect(
          await rowsOf(migrated, table),
          // The trades gain one column, empty: no version before this one recorded a found order.
          table == 'trades'
              ? [for (final row in rows) '$row | null:NULL']
              // The selection gains the column of schema 14 that says it is the default of a first opening (#364): a choice.
              : table == 'selected_garage_keys'
              ? [for (final row in rows) '$row | integer:0']
              : table == 'maker_terms'
              // A make's terms gain the price the create form showed (schema 16, #282), empty: every order made before keeps its alert measured from the price of the creation.
              ? [for (final row in rows) '$row | null:NULL']
              : rows,
          reason: table,
        );
      }
      expect(
        await tablesOf(migrated),
        // The first invoices of each contract (schema 16, #285), empty.
        [...kept.keys, 'found_terms', 'trade_payout_firsts']..sort(),
      );
      final fresh = P2pDatabase.forTesting(NativeDatabase.memory());
      expect(await namesOf(migrated), await namesOf(fresh));
      await fresh.close();
      await migrated.close();
    },
  );

  test('the step run again over a file it left changes nothing', () async {
    final file = await schema12File();
    final first = P2pDatabase.forTesting(NativeDatabase(file));
    final once = {
      for (final table in await tablesOf(first))
        table: await rowsOf(first, table),
    };
    await first.close();
    final again = P2pDatabase.forTesting(
      NativeDatabase(
        file,
        setup: (raw) => raw.execute('PRAGMA user_version = 12'),
      ),
    );
    expect(await versionOf(again), P2pDatabase.schema);
    for (final MapEntry(key: table, value: rows) in once.entries) {
      expect(await rowsOf(again, table), rows, reason: table);
    }
    await again.close();
  });

  test(
    'a step that stopped after the column was added, before its trigger, adds nothing twice and makes the trigger',
    () async {
      final file = await schema12File();
      final halfway = v12.DatabaseAtV12(
        NativeDatabase(
          file,
          setup: (raw) => raw.execute(
            "ALTER TABLE trades ADD COLUMN found_end TEXT NULL CHECK (found_end IS NULL OR (typeof(found_end) = 'text' AND origin = 'recovered' AND closed_at IS NOT NULL))",
          ),
        ),
      );
      expect(await versionOf(halfway), 12);
      await halfway.close();
      final migrated = P2pDatabase.forTesting(NativeDatabase(file));
      expect(await versionOf(migrated), P2pDatabase.schema);
      await migrated.validateDatabaseSchema();
      final fresh = P2pDatabase.forTesting(NativeDatabase.memory());
      expect(await namesOf(migrated), await namesOf(fresh));
      await fresh.close();
      await migrated.close();
    },
  );

  group('the end of a found order', () {
    final fingerprint = 'ab' * 32;
    const onion = 'http://temple.onion';
    Future<P2pDatabase> bound() async {
      final database = P2pDatabase.forTesting(NativeDatabase.memory());
      for (var index = 0; index < 3; index++) {
        await database.customStatement(
          'INSERT INTO robot_bindings (network, key_fingerprint, robot_index, '
          'coordinator_alias, coordinator_onion, coordinator_node_keys, '
          'coordinator_nostr_key, bound_at, provenance) VALUES '
          "('mainnet', '$fingerprint', $index, 'temple', '$onion', 'k', 'n', 5, 'acknowledged')",
        );
      }
      return database;
    }

    String trade(
      int index, {
      String origin = 'recovered',
      String closed = '7',
      String end = "'succeeded'",
    }) =>
        "('mainnet', '$fingerprint', $index, 'temple', '$onion', ${1700 + index}, 'buyer', '$origin', 5, 6, $closed, $end)";

    const columns =
        'INSERT INTO trades (network, key_fingerprint, robot_index, coordinator_alias, coordinator_onion, order_id, role, origin, taken_at, confirmed_at, closed_at, found_end) VALUES ';

    test(
      'is written by the insert of a recovered and closed record only, with one of the four ends; never on another origin, an open record, or another word',
      () async {
        final database = await bound();
        for (final end in [
          'succeeded',
          'expired',
          'makerLostDispute',
          'takerLostDispute',
        ]) {
          final again = await bound();
          await again.customStatement('$columns${trade(0, end: "'$end'")}');
          await again.close();
        }
        for (final bad in [
          trade(0, origin: 'takenHere'),
          trade(0, closed: 'NULL'),
          trade(0, end: "'cancelled'"),
          trade(0, end: "'traded'"),
          trade(0, end: "''"),
          trade(0, end: '1'),
        ]) {
          await expectLater(
            database.customStatement('$columns$bad'),
            throwsA(isA<Exception>()),
            reason: bad,
          );
        }
        // A recovered record without an end stays possible (a take-over closed by its trail, later).
        await database.customStatement('$columns${trade(1, end: 'NULL')}');
        expect(await rowsOf(database, 'trades'), hasLength(1));
        await database.close();
      },
    );

    test(
      'no way of writing passes the triggers and the CHECK: INSERT, INSERT OR REPLACE, REPLACE INTO, an upsert, UPDATE OR REPLACE, recursive triggers off then on (security review of PR 356, R5)',
      () async {
        for (final recursive in [false, true]) {
          final database = await bound();
          await database.customStatement(
            'PRAGMA recursive_triggers = ${recursive ? 'ON' : 'OFF'}',
          );
          await database.customStatement('$columns${trade(0)}');
          const insert =
              'INTO trades (network, key_fingerprint, robot_index, coordinator_alias, coordinator_onion, order_id, role, origin, taken_at, confirmed_at, closed_at, found_end) VALUES ';
          for (final statement in [
            // A word the trigger does not know, on a robot without a record, by each way of inserting.
            'INSERT $insert${trade(1, end: "'cancelled'")}',
            'INSERT OR REPLACE $insert${trade(1, end: "'cancelled'")}',
            'REPLACE $insert${trade(1, end: "'cancelled'")}',
            'INSERT OR IGNORE $insert${trade(1, end: "'cancelled'")}',
            'INSERT $insert${trade(1, end: "'cancelled'")} ON CONFLICT DO NOTHING',
            // Not text, or on a record open or not recovered.
            'INSERT $insert${trade(1, end: '1')}',
            'INSERT $insert${trade(1, end: "x'00'")}',
            'INSERT $insert${trade(1, closed: 'NULL')}',
            'INSERT $insert${trade(1, origin: 'takenHere')}',
            // On the robot that has its record: another word, or an upsert that changes its end.
            'INSERT OR REPLACE $insert${trade(0, end: "'expired'")}',
            'REPLACE $insert${trade(0, end: "'cancelled'")}',
            'INSERT $insert${trade(0, end: "'expired'")} ON CONFLICT (key_fingerprint, robot_index) DO UPDATE SET found_end = excluded.found_end',
            'INSERT $insert${trade(0)} ON CONFLICT (key_fingerprint, robot_index) DO UPDATE SET found_end = NULL',
            "UPDATE OR REPLACE trades SET found_end = 'expired' WHERE robot_index = 0",
            'UPDATE OR REPLACE trades SET found_end = NULL WHERE robot_index = 0',
            "UPDATE OR IGNORE trades SET found_end = 'cancelled' WHERE robot_index = 0",
          ]) {
            try {
              await database.customStatement(statement);
            } on Exception {
              // Refused: as it should be.
            }
          }
          expect(
            await rowsOf(database, 'trades'),
            [
              "text:'mainnet' | text:'$fingerprint' | integer:0 | text:'temple' | text:'$onion' | integer:1700 | text:'buyer' | text:'recovered' | integer:5 | integer:6 | integer:7 | text:'succeeded'",
            ],
            reason: 'recursive triggers ${recursive ? 'on' : 'off'}',
          );
          await database.close();
        }
      },
    );

    test(
      'is never set, changed nor cleared by an update, an update that closes an open record included',
      () async {
        final database = await bound();
        await database.customStatement('$columns${trade(0)}');
        await database.customStatement(
          '$columns${trade(1, closed: 'NULL', end: 'NULL')}',
        );
        for (final change in [
          "UPDATE trades SET found_end = 'expired' WHERE robot_index = 0",
          'UPDATE trades SET found_end = NULL WHERE robot_index = 0',
          "UPDATE trades SET closed_at = 9, found_end = 'succeeded' WHERE robot_index = 1",
          "UPDATE trades SET found_end = 'succeeded' WHERE robot_index = 1",
        ]) {
          await expectLater(
            database.customStatement(change),
            throwsA(isA<Exception>()),
            reason: change,
          );
        }
        // Closing the open record without an end is the existing change of a record.
        await database.customStatement(
          'UPDATE trades SET closed_at = 9 WHERE robot_index = 1',
        );
        expect(await rowsOf(database, 'trades'), [
          "text:'mainnet' | text:'$fingerprint' | integer:0 | text:'temple' | text:'$onion' | integer:1700 | text:'buyer' | text:'recovered' | integer:5 | integer:6 | integer:7 | text:'succeeded'",
          "text:'mainnet' | text:'$fingerprint' | integer:1 | text:'temple' | text:'$onion' | integer:1701 | text:'buyer' | text:'recovered' | integer:5 | integer:6 | integer:9 | null:NULL",
        ]);
        await database.close();
      },
    );
  });
}

/// The SHA-256 of `drift_schema_v12.json` as the build of 2026-12-02 carries it.
const _schema12Snapshot =
    '60df02a9c3bef3cbd9fd2c8c0e3d467da3c4a80dde03b9fa0c24b7bf6e656289';

/// The SHA-256 of `generated/schema_v12.dart` as the build of 2026-12-02 carries it.
const _schema12Generated =
    '5ce90d3f8ce52c8add63440fa8ae395b0ee24760cd9c86bd7a76961e156a0943';
