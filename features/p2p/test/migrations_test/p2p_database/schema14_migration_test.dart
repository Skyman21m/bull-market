import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:drift_dev/api/migrations_native.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:test/test.dart';

import 'generated/schema_v13.dart' as v13;
import 'generated/schema_v8.dart' as v8;
import 'schema8_rows.dart';

/// The step from schema 13 to schema 14 of `p2p.sqlite` (#354, PR A, design note `docs/design/garage-key-from-the-words.md` § 7): one new table, the terms of a trade found again and taken over, with its five triggers, and the trigger of the trails' first insert replaced by its widened text. No row of schema 13 copied, changed or deleted, and no row written.
///
/// Schema 13 is frozen since the build given out on 2026-12-03: its snapshot and its generated schema are pinned by their bytes, and the step from 12 to 13 is not touched. The file of schema 13 holds a row in each of its sixteen tables, a found order recorded recovered and closed with its end (step 6) among its trades: the file of `schema8_rows.dart`, stepped by the app's own steps, with a key of the words, a recovery note, a link of the note of the words and a reading of it, then made a file of schema 13 as an APK of schema 13 leaves it. Every row is compared before and after, value and storage class.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('p2p-schema14-');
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

  Future<String?> sqlOf(GeneratedDatabase database, String name) async =>
      (await database
              .customSelect(
                'SELECT sql FROM sqlite_master WHERE name = ?',
                variables: [Variable.withString(name)],
              )
              .getSingleOrNull())
          ?.read<String>('sql');

  Future<int> versionOf(GeneratedDatabase database) async =>
      (await database.customSelect('PRAGMA user_version').getSingle())
          .read<int>('user_version');

  /// The text of the trails' first trigger in a file of schema 13, as the generated schema 13 makes it.
  Future<String> trailTriggerOf13() async {
    final thirteen = v13.DatabaseAtV13(NativeDatabase.memory());
    final sql =
        await sqlOf(thirteen, 'trade_trails_of_their_trade') ??
        (throw StateError('no trigger in schema 13'));
    await thirteen.close();
    return sql;
  }

  /// A file of schema 13 holding a row in every table, a found order of step 6 among its trades, its objects of schema 14 removed and its version set back to 13; checked against the generated schema 13.
  Future<File> schema13File() async {
    final file = File('${directory.path}/thirteen.sqlite');
    final eight = v8.DatabaseAtV8(NativeDatabase(file));
    for (final statement in schema8Rows) {
      await eight.customStatement(statement);
    }
    await eight.close();
    final stepped = P2pDatabase.forTesting(NativeDatabase(file));
    expect(await versionOf(stepped), P2pDatabase.schema);
    final hash = 'ab12${'0' * 60}';
    final found = 'ef' * 32;
    for (final statement in [
      "INSERT INTO derived_garage_keys (network, key_index, key_fingerprint, activated_at) VALUES ('mainnet', 0, '${'ab' * 32}', 5)",
      "INSERT INTO selected_garage_keys (network, key_index, last_internal_index) VALUES ('mainnet', 0, 0)",
      "INSERT INTO garage_recovery_notes VALUES ('mainnet', '${'ab' * 32}', 4, 100)",
      "INSERT INTO words_note_links VALUES ('mainnet', '0', 5, '${hash.substring(0, 16)}', 'temple', '$hash', 1, 0, NULL, NULL)",
      "INSERT INTO words_note_readings VALUES ('mainnet', 100, 90, 0, 80, '${'cd' * 32}')",
      // A found order recorded recovered and closed by step 6 (#354), with its end.
      "INSERT INTO robot_bindings VALUES ('mainnet', '$found', 0, 'temple', 'http://temple.onion', 'k', 'n', 5, 'acknowledged')",
      "INSERT INTO trades (network, key_fingerprint, robot_index, coordinator_alias, coordinator_onion, order_id, role, origin, taken_at, confirmed_at, closed_at, found_end) VALUES ('mainnet', '$found', 0, 'temple', 'http://temple.onion', 1717, 'buyer', 'recovered', 6, 6, 6, 'succeeded')",
    ]) {
      await stepped.customStatement(statement);
    }
    await stepped.close();
    final old = await trailTriggerOf13();
    final thirteen = v13.DatabaseAtV13(
      NativeDatabase(
        file,
        setup: (raw) {
          for (final statement in [
            'DROP TRIGGER found_terms_never_deleted',
            'DROP TRIGGER found_terms_set_once',
            'DROP TRIGGER found_terms_side_known',
            'DROP TRIGGER found_terms_of_their_trade',
            'DROP TRIGGER found_terms_inserted_once',
            'DROP TABLE found_terms',
            'DROP TRIGGER trade_trails_of_their_trade',
            old,
            'PRAGMA user_version = 13',
          ]) {
            raw.execute(statement);
          }
        },
      ),
    );
    expect(await versionOf(thirteen), 13);
    await thirteen.validateDatabaseSchema();
    await thirteen.close();
    return file;
  }

  test(
    'schema 13 is frozen: its snapshot and its generated schema keep their bytes',
    () {
      // The APK given out on 2026-12-03 carries schema 13: any change to these files changes what the step from 13 starts from.
      String digestOf(String path) =>
          sha256.convert(File(path).readAsBytesSync()).toString();
      expect(
        digestOf('lib/src/data/schemas/p2p_database/drift_schema_v13.json'),
        _schema13Snapshot,
      );
      expect(
        digestOf('test/migrations_test/p2p_database/generated/schema_v13.dart'),
        _schema13Generated,
      );
    },
  );

  test(
    'a file of schema 13 with a row in every table, a found order of step 6 included, keeps every row, value and storage class; the terms of a take-over come empty, and the trails\' first trigger takes them',
    () async {
      final file = await schema13File();
      final before = v13.DatabaseAtV13(NativeDatabase(file));
      final kept = {
        for (final table in await tablesOf(before))
          table: await rowsOf(before, table),
      };
      final oldTrigger = await sqlOf(before, 'trade_trails_of_their_trade');
      await before.close();
      expect(kept.keys, hasLength(16));
      for (final MapEntry(key: table, value: rows) in kept.entries) {
        expect(rows, isNotEmpty, reason: table);
      }
      expect(
        kept['trades'],
        contains(
          endsWith(
            "text:'recovered' | integer:6 | integer:6 | integer:6 | text:'succeeded'",
          ),
        ),
      );

      final migrated = P2pDatabase.forTesting(NativeDatabase(file));
      expect(await versionOf(migrated), 14);
      await migrated.validateDatabaseSchema();
      for (final MapEntry(key: table, value: rows) in kept.entries) {
        expect(await rowsOf(migrated, table), rows, reason: table);
      }
      expect(await rowsOf(migrated, 'found_terms'), isEmpty);
      expect(await tablesOf(migrated), [...kept.keys, 'found_terms']..sort());
      final newTrigger = await sqlOf(migrated, 'trade_trails_of_their_trade');
      expect(newTrigger, isNot(oldTrigger));
      expect(newTrigger, contains('found_terms'));
      final fresh = P2pDatabase.forTesting(NativeDatabase.memory());
      expect(await namesOf(migrated), await namesOf(fresh));
      expect(newTrigger, await sqlOf(fresh, 'trade_trails_of_their_trade'));
      await fresh.close();
      await migrated.close();
    },
  );

  test('the step run again over a file it left changes nothing', () async {
    final file = await schema13File();
    final first = P2pDatabase.forTesting(NativeDatabase(file));
    final once = {
      for (final table in await tablesOf(first))
        table: await rowsOf(first, table),
    };
    final names = await namesOf(first);
    await first.close();
    final again = P2pDatabase.forTesting(
      NativeDatabase(
        file,
        setup: (raw) => raw.execute('PRAGMA user_version = 13'),
      ),
    );
    expect(await versionOf(again), 14);
    for (final MapEntry(key: table, value: rows) in once.entries) {
      expect(await rowsOf(again, table), rows, reason: table);
    }
    expect(await namesOf(again), names);
    await again.validateDatabaseSchema();
    await again.close();
  });

  test(
    'a step that stopped after the table, before its triggers, or after the trails\' trigger was dropped, makes what is missing and nothing twice',
    () async {
      final fresh = P2pDatabase.forTesting(NativeDatabase.memory());
      final table =
          await sqlOf(fresh, 'found_terms') ??
          (throw StateError('no table in schema 14'));
      final names = await namesOf(fresh);
      await fresh.close();
      for (final stop in ['table made', 'trails\' trigger dropped']) {
        final file = await schema13File();
        final halfway = v13.DatabaseAtV13(
          NativeDatabase(
            file,
            setup: (raw) {
              raw.execute(table);
              if (stop != 'table made') {
                raw.execute('DROP TRIGGER trade_trails_of_their_trade');
              }
            },
          ),
        );
        expect(await versionOf(halfway), 13, reason: stop);
        await halfway.close();
        final migrated = P2pDatabase.forTesting(NativeDatabase(file));
        expect(await versionOf(migrated), 14, reason: stop);
        await migrated.validateDatabaseSchema();
        expect(await namesOf(migrated), names, reason: stop);
        expect(await rowsOf(migrated, 'found_terms'), isEmpty, reason: stop);
        await migrated.close();
        await file.delete();
      }
    },
  );
}

/// The SHA-256 of `drift_schema_v13.json` as the build of 2026-12-03 carries it.
const _schema13Snapshot =
    'bd1555f68e2b2e581c09d02a5e8a42c9ab10de2d24d608010cada151b50a6675';

/// The SHA-256 of `generated/schema_v13.dart` as the build of 2026-12-03 carries it.
const _schema13Generated =
    '71bd7a162bd221887b411bebdfb10a5148812c71788f5c993addda4784301fd3';
