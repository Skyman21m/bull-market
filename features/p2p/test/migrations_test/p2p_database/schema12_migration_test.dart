// Its tests step files to the current schema; beside the other migration files on a shared machine some went past the default 30 s (#196). Three minutes for each test of this file, as `migration_test.dart`.
@Timeout(Duration(minutes: 3))
library;

import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:drift_dev/api/migrations_native.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:test/test.dart';

import 'generated/schema_v11.dart' as v11;
import 'generated/schema_v8.dart' as v8;
import 'schema14_objects.dart';
import 'schema8_rows.dart';

/// The step from schema 11 to schema 12 of `p2p.sqlite` (#81, design note `docs/design/garage-key-from-the-words.md` § 4 and § 9, step 5): two new tables, the links of the note of the words read and what was read and written per network, their triggers, and the trigger R-5 of #297 on the keys of the words; and (#273, completed before any build of schema 12 was given out) the column of the trails that says whether a take's bond never locked, added empty, with its trigger. No row of schema 11 copied, changed or deleted, and no row written.
///
/// The file of schema 11 holds a row in each of its fourteen tables: the file of `schema8_rows.dart`, stepped by the app's own steps, with a key of the words activated and selected and a recovery note read, then made a file of schema 11 as an APK of schema 11 leaves it. Every row is compared before and after, value and storage class.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('p2p-schema12-');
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

  /// A file of schema 11 holding a row in every table, its objects of schema 12 removed and its version set back to 11; checked against the generated schema 11.
  Future<File> schema11File() async {
    final file = File('${directory.path}/eleven.sqlite');
    final eight = v8.DatabaseAtV8(NativeDatabase(file));
    for (final statement in schema8Rows) {
      await eight.customStatement(statement);
    }
    await eight.close();
    final stepped = P2pDatabase.forTesting(NativeDatabase(file));
    expect(await versionOf(stepped), P2pDatabase.schema);
    for (final statement in [
      "INSERT INTO derived_garage_keys (network, key_index, key_fingerprint, activated_at) VALUES ('mainnet', 0, '${'ab' * 32}', 5)",
      "INSERT INTO selected_garage_keys (network, key_index, last_internal_index) VALUES ('mainnet', 0, 0)",
      "INSERT INTO garage_recovery_notes VALUES ('mainnet', '${'ab' * 32}', 4, 100)",
    ]) {
      await stepped.customStatement(statement);
    }
    await stepped.close();
    final replaced = await triggersOf13();
    final eleven = v11.DatabaseAtV11(
      NativeDatabase(
        file,
        setup: (raw) {
          for (final statement in [
            ...schema14Removed(replaced),
            'DROP TRIGGER words_note_links_never_deleted',
            'DROP TRIGGER words_note_links_inserted_once',
            'DROP TRIGGER words_note_links_forward',
            'DROP TRIGGER words_note_readings_never_deleted',
            'DROP TRIGGER words_note_readings_inserted_once',
            'DROP TRIGGER words_note_readings_forward',
            'DROP TRIGGER derived_garage_keys_fingerprint_once',
            'DROP TRIGGER trade_trails_bond_never_locked',
            'ALTER TABLE trade_trails DROP COLUMN bond_never_locked',
            'DROP TRIGGER trades_found_end_once',
            'DROP TRIGGER trades_found_end_known',
            'ALTER TABLE trades DROP COLUMN found_end',
            'DROP TABLE words_note_links',
            'DROP TABLE words_note_readings',
            'PRAGMA user_version = 11',
          ]) {
            raw.execute(statement);
          }
        },
      ),
    );
    expect(await versionOf(eleven), 11);
    await eleven.validateDatabaseSchema();
    await eleven.close();
    return file;
  }

  test(
    'a file of schema 11 with a row in every table keeps every row, value and storage class, and gains the tables and triggers of a new file, empty',
    () async {
      final file = await schema11File();
      final before = v11.DatabaseAtV11(NativeDatabase(file));
      final kept = {
        for (final table in await tablesOf(before))
          table: await rowsOf(before, table),
      };
      await before.close();
      expect(kept.keys, hasLength(14));
      for (final MapEntry(key: table, value: rows) in kept.entries) {
        expect(rows, isNotEmpty, reason: table);
      }

      final migrated = P2pDatabase.forTesting(NativeDatabase(file));
      // Stepped on to the current schema: the step from 12 to 13 (#354) adds one column to the trades, empty, checked in `schema13_migration_test.dart`.
      expect(await versionOf(migrated), P2pDatabase.schema);
      await migrated.validateDatabaseSchema();
      for (final MapEntry(key: table, value: rows) in kept.entries) {
        expect(
          await rowsOf(migrated, table),
          // The trails gain one column, empty (#273): every end of schema 11 reads « End unknown »; the trades gain the end of a found order (schema 13), empty.
          table == 'trade_trails' || table == 'trades'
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
      expect(kept['trade_trails'], isNotEmpty);
      expect(await rowsOf(migrated, 'words_note_links'), isEmpty);
      expect(await rowsOf(migrated, 'words_note_readings'), isEmpty);
      expect(
        await tablesOf(migrated),
        [
          ...kept.keys,
          // The first invoices of each contract (schema 16, #285), empty.
          'trade_payout_firsts',
          'words_note_links',
          'words_note_readings',
          // The terms of a take-over (schema 14, #354), empty.
          'found_terms',
        ]..sort(),
      );
      final fresh = P2pDatabase.forTesting(NativeDatabase.memory());
      expect(await namesOf(migrated), await namesOf(fresh));
      await fresh.close();
      await migrated.close();
    },
  );

  test('the step run again over a file it left changes nothing', () async {
    final file = await schema11File();
    final first = P2pDatabase.forTesting(NativeDatabase(file));
    final once = {
      for (final table in await tablesOf(first))
        table: await rowsOf(first, table),
    };
    await first.close();
    final again = P2pDatabase.forTesting(
      NativeDatabase(
        file,
        setup: (raw) => raw.execute('PRAGMA user_version = 11'),
      ),
    );
    expect(await versionOf(again), P2pDatabase.schema);
    for (final MapEntry(key: table, value: rows) in once.entries) {
      expect(await rowsOf(again, table), rows, reason: table);
    }
    await again.close();
  });

  test(
    'a step that stopped after the column of the trails was added, before its trigger, adds nothing twice and makes the trigger (#273)',
    () async {
      final file = await schema11File();
      final halfway = v11.DatabaseAtV11(
        NativeDatabase(
          file,
          setup: (raw) => raw.execute(
            "ALTER TABLE trade_trails ADD COLUMN bond_never_locked INTEGER NULL CHECK (bond_never_locked IS NULL OR (typeof(bond_never_locked) = 'integer' AND bond_never_locked IN (0, 1) AND position IN ('publicAgain', 'notAvailable')))",
          ),
        ),
      );
      expect(await versionOf(halfway), 11);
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

  group('the links read', () {
    final hash = 'ab12${'0' * 60}';
    final handle = hash.substring(0, 16);
    String row({
      String key = '2',
      int robot = 5,
      String alias = 'temple',
      String? hashOf,
      int open = 0,
    }) =>
        "('mainnet', '$key', $robot, '$handle', '$alias', '${hashOf ?? hash}', $open, 0, NULL, NULL)";

    test(
      'are never deleted, written once even by INSERT OR REPLACE, and never moved; a binding produced stays, a RobotUnknown and a robot seen without an active order are set once; open may change',
      () async {
        final database = P2pDatabase.forTesting(NativeDatabase.memory());
        await database.customStatement(
          'INSERT INTO words_note_links VALUES ${row()}',
        );
        for (final insert in [
          'INSERT OR REPLACE INTO',
          'REPLACE INTO',
          'INSERT OR IGNORE INTO',
          'INSERT INTO',
        ]) {
          await database.customStatement(
            '$insert words_note_links VALUES ${row(open: 1)}',
          );
        }
        for (final change in [
          "network = 'testnet'",
          "key_ref = '3'",
          'robot_index = 6',
          "handle = '${'1' * 16}'",
          "coordinator_alias = 'lake'",
          "coordinator_hash = '$handle${'1' * 48}'",
        ]) {
          await expectLater(
            database.customStatement('UPDATE words_note_links SET $change'),
            throwsA(isA<Exception>()),
            reason: change,
          );
        }
        await database.customStatement(
          'UPDATE words_note_links SET open = 1, produced_binding = 1, robot_unknown_at = 7, closed_seen_at = 9',
        );
        for (final change in [
          'produced_binding = 0',
          'robot_unknown_at = NULL',
          'robot_unknown_at = 8',
          'closed_seen_at = NULL',
          'closed_seen_at = 10',
        ]) {
          await expectLater(
            database.customStatement('UPDATE words_note_links SET $change'),
            throwsA(isA<Exception>()),
            reason: change,
          );
        }
        await database.customStatement('UPDATE words_note_links SET open = 0');
        await expectLater(
          database.customStatement('DELETE FROM words_note_links'),
          throwsA(isA<Exception>()),
        );
        expect(await rowsOf(database, 'words_note_links'), [
          "text:'mainnet' | text:'2' | integer:5 | text:'$handle' | text:'temple' | text:'$hash' | integer:0 | integer:1 | integer:7 | integer:9",
        ]);
        await database.close();
      },
    );

    test(
      'two identities of one handle are two rows; a link without identity has both empty; malformed rows are refused',
      () async {
        final database = P2pDatabase.forTesting(NativeDatabase.memory());
        await database.customStatement(
          'INSERT INTO words_note_links VALUES ${row()}, ${row(hashOf: '$handle${'f' * 48}')}, ${row(alias: '', hashOf: '')}, ${row(key: 'x1df8c2da915a1a13')}',
        );
        expect(await rowsOf(database, 'words_note_links'), hasLength(4));
        for (final bad in [
          row(key: '02'),
          row(key: '2147483648'),
          row(key: 'x1DF8C2DA915A1A13'),
          row(key: 'x1df8c2da915a1a1'),
          row(robot: -1),
          row(robot: 2147483648),
          row(alias: '', hashOf: hash),
          row(alias: 'tem ple'),
          row(alias: 'tem"ple'),
          row(hashOf: 'f' * 64),
          row(robot: 9, open: 2),
          "('signet', '2', 5, '$handle', 'temple', '$hash', 0, 0, NULL, NULL)",
          "('mainnet', '2', 7, '$handle', 'temple', '$hash', 0, 0, NULL, -1)",
        ]) {
          await expectLater(
            database.customStatement(
              'INSERT INTO words_note_links VALUES $bad',
            ),
            throwsA(isA<Exception>()),
            reason: bad,
          );
        }
        await database.close();
      },
    );
  });

  test(
    'what was read and written per network: never deleted, written once, the key number only up, a time or the digest never cleared',
    () async {
      final database = P2pDatabase.forTesting(NativeDatabase.memory());
      final digest = 'cd' * 32;
      await database.customStatement(
        "INSERT INTO words_note_readings VALUES ('mainnet', 100, 90, 5, 80, '$digest')",
      );
      for (final insert in ['INSERT OR REPLACE INTO', 'INSERT INTO']) {
        await database.customStatement(
          "$insert words_note_readings VALUES ('mainnet', NULL, NULL, NULL, NULL, NULL)",
        );
      }
      for (final change in [
        'key_index = 4',
        'key_index = NULL',
        'read_at = NULL',
        'full_read_at = NULL',
        'deposited_at = NULL, deposit_digest = NULL',
        "network = 'testnet'",
        'deposited_at = 81, deposit_digest = NULL',
      ]) {
        await expectLater(
          database.customStatement('UPDATE words_note_readings SET $change'),
          throwsA(isA<Exception>()),
          reason: change,
        );
      }
      // T may come back down (a clock that was ahead, corrected).
      await database.customStatement(
        'UPDATE words_note_readings SET read_at = 50, key_index = 9',
      );
      await expectLater(
        database.customStatement('DELETE FROM words_note_readings'),
        throwsA(isA<Exception>()),
      );
      expect(await rowsOf(database, 'words_note_readings'), [
        "text:'mainnet' | integer:50 | integer:90 | integer:9 | integer:80 | text:'$digest'",
      ]);
      await database.close();
    },
  );

  test(
    'R-5 of #297: a fingerprint is recorded once per network, so INSERT OR REPLACE cannot delete a key through the unique constraint',
    () async {
      final database = P2pDatabase.forTesting(NativeDatabase.memory());
      final first = 'ab' * 32;
      await database.customStatement(
        "INSERT INTO derived_garage_keys VALUES ('mainnet', 0, '$first', 5)",
      );
      await database.customStatement(
        "INSERT INTO derived_garage_keys VALUES ('mainnet', 1, '${'cd' * 32}', 6)",
      );
      for (final insert in [
        'INSERT OR REPLACE INTO',
        'REPLACE INTO',
        'INSERT INTO',
      ]) {
        await expectLater(
          database.customStatement(
            "$insert derived_garage_keys VALUES ('mainnet', 2, '$first', 7)",
          ),
          throwsA(isA<Exception>()),
          reason: insert,
        );
      }
      // The same index again still writes nothing, as before; the same fingerprint on the other network is another key.
      await database.customStatement(
        "INSERT OR REPLACE INTO derived_garage_keys VALUES ('mainnet', 0, '$first', 9)",
      );
      await database.customStatement(
        "INSERT INTO derived_garage_keys VALUES ('testnet', 0, '$first', 9)",
      );
      expect(await rowsOf(database, 'derived_garage_keys'), [
        "text:'mainnet' | integer:0 | text:'$first' | integer:5",
        "text:'mainnet' | integer:1 | text:'${'cd' * 32}' | integer:6",
        "text:'testnet' | integer:0 | text:'$first' | integer:9",
      ]);
      await database.close();
    },
  );
}
