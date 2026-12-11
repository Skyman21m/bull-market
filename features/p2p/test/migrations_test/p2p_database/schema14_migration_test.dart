// Its tests step full files to the current schema; beside the other migration files on a shared machine one went past the default 30 s (security review of PR 361, R5). Three minutes for each test of this file, as `migration_test.dart`.
@Timeout(Duration(minutes: 3))
library;

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:drift_dev/api/migrations_native.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:test/test.dart';

import 'generated/schema_v13.dart' as v13;
import 'generated/schema_v14.dart' as v14;
import 'generated/schema_v8.dart' as v8;
import 'schema14_objects.dart';
import 'schema8_rows.dart';

/// The step from schema 13 to schema 14 of `p2p.sqlite` (#354, PR A, design note `docs/design/garage-key-from-the-words.md` § 7): one new table, the terms of a trade found again and taken over, with its five triggers, and the trigger of the trails' first insert replaced by its widened text; and one column of the selection, whether it is the default of a first opening (#364), added in place. No row of schema 13 copied, changed or deleted, and no row written: the selection recorded keeps its values and reads as a choice. Schema 14 is frozen since the build given out on 2026-12-04: the file is stepped on to the current schema, and what the step to schema 15 changes is checked in `schema15_migration_test.dart`.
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
    final replaced = await triggersOf13();
    final thirteen = v13.DatabaseAtV13(
      NativeDatabase(
        file,
        setup: (raw) {
          for (final statement in [
            ...schema14Removed(replaced),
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
      final oldTerms = await sqlOf(before, 'trade_terms_of_their_trade');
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
      // Stepped on to the current schema: the step from 14 to 15 (#359, third pull request) is checked in `schema15_migration_test.dart`.
      expect(await versionOf(migrated), P2pDatabase.schema);
      await migrated.validateDatabaseSchema();
      for (final MapEntry(key: table, value: rows) in kept.entries) {
        expect(
          await rowsOf(migrated, table),
          table == 'selected_garage_keys'
              // The selection of schema 13 keeps its values, and comes a choice (#364): the column's default.
              ? [for (final row in rows) '$row | integer:0']
              : table == 'maker_terms'
              // A make's terms gain the price the create form showed (schema 16, #282), empty: every order made before keeps its alert measured from the price of the creation.
              ? [for (final row in rows) '$row | null:NULL']
              : rows,
          reason: table,
        );
      }
      expect(kept['selected_garage_keys'], [
        "text:'mainnet' | integer:0 | integer:0",
      ]);
      expect(await rowsOf(migrated, 'found_terms'), isEmpty);
      expect(
        await tablesOf(migrated),
        // The first invoices of each contract (schema 16, #285), empty.
        [...kept.keys, 'found_terms', 'trade_payout_firsts']..sort(),
      );
      final newTrigger = await sqlOf(migrated, 'trade_trails_of_their_trade');
      expect(newTrigger, isNot(oldTrigger));
      expect(newTrigger, contains('found_terms'));
      final fresh = P2pDatabase.forTesting(NativeDatabase.memory());
      expect(await namesOf(migrated), await namesOf(fresh));
      expect(newTrigger, await sqlOf(fresh, 'trade_trails_of_their_trade'));
      // The terms of a take, narrowed (#359): never beside found terms.
      final newTerms = await sqlOf(migrated, 'trade_terms_of_their_trade');
      expect(newTerms, isNot(oldTerms));
      expect(newTerms, contains('found_terms'));
      expect(newTerms, await sqlOf(fresh, 'trade_terms_of_their_trade'));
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
    expect(await versionOf(again), P2pDatabase.schema);
    for (final MapEntry(key: table, value: rows) in once.entries) {
      expect(await rowsOf(again, table), rows, reason: table);
    }
    expect(await namesOf(again), names);
    await again.validateDatabaseSchema();
    await again.close();
  });

  test(
    'on a file of schema 13 migrated as on a new file, the column of the selection takes 0 or 1 only, 1 for key 0 only (#364)',
    () async {
      for (final migrated in [false, true]) {
        final file = migrated ? await schema13File() : null;
        final database = P2pDatabase.forTesting(
          file == null ? NativeDatabase.memory() : NativeDatabase(file),
        );
        final reason = migrated ? 'migrated' : 'new';
        for (final values in [
          "'testnet', 0, 0, 2",
          "'testnet', 0, 0, -1",
          "'testnet', 0, 0, 0.5",
          "'testnet', 0, 0, NULL",
          "'testnet', 1, 1, 1",
          "'testnet', NULL, 0, 1",
        ]) {
          await expectLater(
            database.customStatement(
              'INSERT INTO selected_garage_keys (network, key_index, last_internal_index, by_default) VALUES ($values)',
            ),
            throwsA(isA<Exception>()),
            reason: '$reason: $values',
          );
        }
        await database.customStatement(
          "INSERT INTO selected_garage_keys (network, key_index, last_internal_index, by_default) VALUES ('testnet', 0, 0, 1)",
        );
        expect(
          await rowsOf(database, 'selected_garage_keys'),
          contains("text:'testnet' | integer:0 | integer:0 | integer:1"),
          reason: reason,
        );
        await database.close();
        if (file != null) await file.delete();
      }
    },
  );

  test(
    'a step that stopped after the table, before its triggers, or after the trails\' trigger was dropped, makes what is missing and nothing twice',
    () async {
      // The table as the step to schema 14 makes it, before the column of schema 15 (#359, third pull request).
      final fourteen = v14.DatabaseAtV14(NativeDatabase.memory());
      final table =
          await sqlOf(fourteen, 'found_terms') ??
          (throw StateError('no table in schema 14'));
      await fourteen.close();
      final fresh = P2pDatabase.forTesting(NativeDatabase.memory());
      final names = await namesOf(fresh);
      await fresh.close();
      for (final stop in [
        'table made',
        'terms\' trigger dropped',
        'trails\' trigger dropped',
      ]) {
        final file = await schema13File();
        final halfway = v13.DatabaseAtV13(
          NativeDatabase(
            file,
            setup: (raw) {
              raw.execute(table);
              if (stop != 'table made') {
                raw.execute('DROP TRIGGER trade_terms_of_their_trade');
              }
              if (stop == 'trails\' trigger dropped') {
                raw.execute('DROP TRIGGER trade_trails_of_their_trade');
              }
            },
          ),
        );
        expect(await versionOf(halfway), 13, reason: stop);
        await halfway.close();
        final migrated = P2pDatabase.forTesting(NativeDatabase(file));
        expect(await versionOf(migrated), P2pDatabase.schema, reason: stop);
        await migrated.validateDatabaseSchema();
        expect(await namesOf(migrated), names, reason: stop);
        expect(await rowsOf(migrated, 'found_terms'), isEmpty, reason: stop);
        await migrated.close();
        await file.delete();
      }
    },
  );

  test(
    'on a new file and on a file of schema 13 migrated, recursive triggers off then on: a robot has a take\'s terms or found terms, never both, in either order; a take-over\'s first trail says its history unknown (#359)',
    () async {
      final key = 'ef' * 32;
      const onion = 'http://temple.onion';
      const takeTerms =
          'INSERT INTO trade_terms VALUES (?1, ?2, 1, \'mainnet\', \'temple\', ?3, \'buyer\', 1, 2, 100.0, 0, 2.0, NULL, 3.0, 10800, 91234.0, 0.00175)';
      const foundTerms =
          // The last value, a maker's range's smallest amount (schema 15, #359, third pull request), absent for a taker.
          'INSERT INTO found_terms VALUES (?1, ?2, 1, \'mainnet\', \'temple\', ?3, \'buyer\', \'taker\', 1, 2, 100.0, 0, 2.0, NULL, 3.0, 10800, 5, NULL)';
      const trail =
          'INSERT INTO trade_trails (key_fingerprint, robot_index, version, network, coordinator_alias, order_id, role, position, read_at, breached, history_unknown) VALUES (?1, ?2, 1, \'mainnet\', \'temple\', ?3, \'buyer\', \'chatting\', 5, 0, ?4)';
      Future<int> count(
        GeneratedDatabase database,
        String table,
        int index,
      ) async =>
          (await database
                  .customSelect(
                    'SELECT COUNT(*) AS n FROM $table WHERE key_fingerprint = ? AND robot_index = ?',
                    variables: [
                      Variable.withString(key),
                      Variable.withInt(index),
                    ],
                  )
                  .getSingle())
              .read<int>('n');
      Future<bool> refused(
        GeneratedDatabase database,
        String sql,
        List<Object> values,
      ) async {
        try {
          await database.customStatement(sql, values);
          return false;
        } on Exception {
          return true;
        }
      }

      for (final migrated in [false, true]) {
        for (final recursive in [false, true]) {
          final file = migrated ? await schema13File() : null;
          final database = P2pDatabase.forTesting(
            file == null ? NativeDatabase.memory() : NativeDatabase(file),
          );
          expect(await versionOf(database), P2pDatabase.schema);
          await database.customStatement(
            'PRAGMA recursive_triggers = ${recursive ? 'ON' : 'OFF'}',
          );
          final reason =
              '${migrated ? 'migrated' : 'new'}, recursive $recursive';
          for (var index = 1; index <= 3; index++) {
            await database.customStatement(
              'INSERT INTO robot_bindings VALUES (\'mainnet\', \'$key\', $index, \'temple\', \'$onion\', \'k\', \'n\', 5, \'acknowledged\')',
            );
            await database.customStatement(
              'INSERT INTO trades (network, key_fingerprint, robot_index, coordinator_alias, coordinator_onion, order_id, role, origin, taken_at, confirmed_at, closed_at) VALUES (\'mainnet\', \'$key\', $index, \'temple\', \'$onion\', ${4300 + index}, \'buyer\', \'recovered\', 5, 5, NULL)',
            );
          }
          // Robot 1 taken over: a take's terms after its found terms are refused, by every way of inserting.
          await database.customStatement(foundTerms, [key, 1, 4301]);
          for (final verb in [
            'INSERT',
            'INSERT OR REPLACE',
            'REPLACE',
            'INSERT OR IGNORE',
          ]) {
            await refused(database, takeTerms.replaceFirst('INSERT', verb), [
              key,
              1,
              4301,
            ]);
          }
          expect(await count(database, 'trade_terms', 1), 0, reason: reason);
          // Robot 2 with a take's terms: found terms after them are refused.
          await database.customStatement(takeTerms, [key, 2, 4302]);
          expect(
            await refused(database, foundTerms, [key, 2, 4302]),
            isTrue,
            reason: reason,
          );
          expect(await count(database, 'found_terms', 2), 0, reason: reason);
          // Robot 1's first trail says its history known: refused; unknown: written.
          expect(
            await refused(database, trail, [key, 1, 4301, 0]),
            isTrue,
            reason: reason,
          );
          expect(await count(database, 'trade_trails', 1), 0, reason: reason);
          await database.customStatement(trail, [key, 1, 4301, 1]);
          expect(await count(database, 'trade_trails', 1), 1, reason: reason);
          // A recovered trade with a take's terms keeps its rule: either value.
          await database.customStatement(trail, [key, 2, 4302, 0]);
          expect(await count(database, 'trade_trails', 2), 1, reason: reason);
          await database.close();
          if (file != null) await file.delete();
        }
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
