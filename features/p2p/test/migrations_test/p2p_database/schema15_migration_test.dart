// Its tests step full files to the current schema, as those of `schema14_migration_test.dart`: three minutes for each test of this file.
@Timeout(Duration(minutes: 3))
library;

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:drift_dev/api/migrations_native.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:test/test.dart';

import 'generated/schema_v14.dart' as v14;
import 'generated/schema_v8.dart' as v8;
import 'schema15_objects.dart';
import 'schema8_rows.dart';

/// The four triggers the step to schema 15 replaces by their texts of the side, each refusing what it refused and taking a maker taken over.
const _replaced = [
  'found_terms_side_known',
  'trade_trails_of_their_trade',
  'trade_trails_forward',
  'trade_payments_of_their_trade',
];

/// The step from schema 14 to schema 15 of `p2p.sqlite` (#359, third pull request; design note `docs/design/garage-key-from-the-words.md` § 7): a maker's trade found again and taken over, its records only. One column of the terms of a take-over, a maker's range's smallest amount, added in place with its own constraints; the trigger of the sides made again with the maker listed, and the insert's `IGNORE` after it; the trails' first insert, the trails' updates and the payments' inserts made again with their texts of the side. No row of schema 14 copied, changed or deleted, and no row written.
///
/// Schema 14 is frozen since the build given out on 2026-12-04: its snapshot and its generated schema are pinned by their bytes, and the step from 13 to 14 is not touched. The file of schema 14 holds a row in each of its seventeen tables, orders made here (`schema8_rows.dart`) and a trade taken over as its taker, with its found terms, its first trail and a payment, among them: the file of `schema8_rows.dart`, stepped by the app's own steps, with those rows, then made a file of schema 14 as an APK of schema 14 leaves it. Every row is compared before and after, value and storage class.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('p2p-schema15-');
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

  /// A file stepped to the current schema holding a row in every table: the rows of `schema8_rows.dart` (orders made here among them), a key of the words, a recovery note, a link of the note of the words and a reading of it, a found order recorded recovered and closed with its end, and a trade taken over as its taker, with its found terms, its first trail, its history unknown, and a payment of its bond.
  Future<File> steppedFile(String name) async {
    final file = File('${directory.path}/$name.sqlite');
    final eight = v8.DatabaseAtV8(NativeDatabase(file));
    for (final statement in schema8Rows) {
      await eight.customStatement(statement);
    }
    await eight.close();
    final stepped = P2pDatabase.forTesting(NativeDatabase(file));
    expect(await versionOf(stepped), P2pDatabase.schema);
    final hash = 'ab12${'0' * 60}';
    final found = 'ef' * 32;
    final takenOver = '12' * 32;
    for (final statement in [
      "INSERT INTO derived_garage_keys (network, key_index, key_fingerprint, activated_at) VALUES ('mainnet', 0, '${'ab' * 32}', 5)",
      "INSERT INTO selected_garage_keys (network, key_index, last_internal_index, by_default) VALUES ('mainnet', 0, 0, 1)",
      "INSERT INTO garage_recovery_notes VALUES ('mainnet', '${'ab' * 32}', 4, 100)",
      "INSERT INTO words_note_links VALUES ('mainnet', '0', 5, '${hash.substring(0, 16)}', 'temple', '$hash', 1, 0, NULL, NULL)",
      "INSERT INTO words_note_readings VALUES ('mainnet', 100, 90, 0, 80, '${'cd' * 32}')",
      "INSERT INTO robot_bindings VALUES ('mainnet', '$found', 0, 'temple', 'http://temple.onion', 'k', 'n', 5, 'acknowledged')",
      "INSERT INTO trades (network, key_fingerprint, robot_index, coordinator_alias, coordinator_onion, order_id, role, origin, taken_at, confirmed_at, closed_at, found_end) VALUES ('mainnet', '$found', 0, 'temple', 'http://temple.onion', 1717, 'buyer', 'recovered', 6, 6, 6, 'succeeded')",
      // A trade taken over as its taker (schema 14, #354, PR A), the buyer of a sell order, with its terms, its first trail and a payment.
      "INSERT INTO robot_bindings VALUES ('mainnet', '$takenOver', 0, 'temple', 'http://temple.onion', 'k', 'n', 5, 'acknowledged')",
      "INSERT INTO trades (network, key_fingerprint, robot_index, coordinator_alias, coordinator_onion, order_id, role, origin, taken_at, confirmed_at, closed_at) VALUES ('mainnet', '$takenOver', 0, 'temple', 'http://temple.onion', 1818, 'buyer', 'recovered', 7, 7, NULL)",
      "INSERT INTO found_terms (key_fingerprint, robot_index, version, network, coordinator_alias, order_id, role, side, order_type, currency_id, amount, is_range, premium_percent, explicit_satoshis, bond_size_percent, escrow_seconds, read_at) VALUES ('$takenOver', 0, 1, 'mainnet', 'temple', 1818, 'buyer', 'taker', 1, 2, 100.0, 0, 2.0, NULL, 3.0, 10800, 8)",
      "INSERT INTO trade_trails (key_fingerprint, robot_index, version, network, coordinator_alias, order_id, role, position, read_at, breached, history_unknown) VALUES ('$takenOver', 0, 1, 'mainnet', 'temple', 1818, 'buyer', 'chatting', 8, 0, 1)",
      "INSERT INTO trade_payments (key_fingerprint, robot_index, step, payment_hash, started_at, take, confirmed_sats) VALUES ('$takenOver', 0, 'escrow', '${'7' * 64}', 9, 0, 1000)",
    ]) {
      await stepped.customStatement(statement);
    }
    await stepped.close();
    return file;
  }

  /// [steppedFile] made a file of schema 14 again (its column and triggers of schema 15 removed, its version set back to 14), checked against the generated schema 14.
  Future<File> schema14File() async {
    final file = await steppedFile('fourteen');
    final replaced = await triggersOf14();
    final fourteen = v14.DatabaseAtV14(
      NativeDatabase(
        file,
        setup: (raw) {
          for (final statement in [
            ...schema15Removed(replaced),
            'PRAGMA user_version = 14',
          ]) {
            raw.execute(statement);
          }
        },
      ),
    );
    expect(await versionOf(fourteen), 14);
    await fourteen.validateDatabaseSchema();
    await fourteen.close();
    return file;
  }

  test(
    'schema 14 is frozen: its snapshot and its generated schema keep their bytes',
    () {
      // The APK given out on 2026-12-04 carries schema 14: any change to these files changes what the step from 14 starts from.
      String digestOf(String path) =>
          sha256.convert(File(path).readAsBytesSync()).toString();
      expect(
        digestOf('lib/src/data/schemas/p2p_database/drift_schema_v14.json'),
        _schema14Snapshot,
      );
      expect(
        digestOf('test/migrations_test/p2p_database/generated/schema_v14.dart'),
        _schema14Generated,
      );
    },
  );

  test(
    'a file of schema 14 with a row in every table, orders made here and a trade taken over as its taker included, keeps every row, value and storage class; the terms of a take-over gain the column of a maker\'s range, empty',
    () async {
      final file = await schema14File();
      final before = v14.DatabaseAtV14(NativeDatabase(file));
      final kept = {
        for (final table in await tablesOf(before))
          table: await rowsOf(before, table),
      };
      await before.close();
      expect(kept.keys, hasLength(17));
      for (final MapEntry(key: table, value: rows) in kept.entries) {
        expect(rows, isNotEmpty, reason: table);
      }
      expect(kept['found_terms'], [contains("text:'taker'")]);
      expect(kept['trades'], contains(contains("text:'madeHere'")));
      expect(kept['maker_terms'], isNotEmpty);

      final migrated = P2pDatabase.forTesting(NativeDatabase(file));
      // Stepped on to the current schema: the step from 15 to 16 (#282, #285) is checked in `schema16_migration_test.dart`.
      expect(await versionOf(migrated), P2pDatabase.schema);
      await migrated.validateDatabaseSchema();
      for (final MapEntry(key: table, value: rows) in kept.entries) {
        expect(
          await rowsOf(migrated, table),
          table == 'found_terms'
              // The terms of a taker keep their values, without a range's smallest amount.
              ? [for (final row in rows) '$row | null:NULL']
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
        [...kept.keys, 'trade_payout_firsts']..sort(),
      );
      final fresh = P2pDatabase.forTesting(NativeDatabase.memory());
      expect(await namesOf(migrated), await namesOf(fresh));
      await fresh.close();
      await migrated.close();
    },
  );

  test('the step run again over a file it left changes nothing', () async {
    final file = await schema14File();
    final first = P2pDatabase.forTesting(NativeDatabase(file));
    final once = {
      for (final table in await tablesOf(first))
        table: await rowsOf(first, table),
    };
    final names = await namesOf(first);
    final texts = {
      for (final name in names) name: await sqlOf(first, name.split(' ').last),
    };
    await first.close();
    final again = P2pDatabase.forTesting(
      NativeDatabase(
        file,
        setup: (raw) => raw.execute('PRAGMA user_version = 14'),
      ),
    );
    expect(await versionOf(again), P2pDatabase.schema);
    for (final MapEntry(key: table, value: rows) in once.entries) {
      expect(await rowsOf(again, table), rows, reason: table);
    }
    expect(await namesOf(again), names);
    for (final MapEntry(key: name, value: text) in texts.entries) {
      expect(await sqlOf(again, name.split(' ').last), text, reason: name);
    }
    await again.validateDatabaseSchema();
    await again.close();
  });

  test(
    'a step that stopped after the column, or after any trigger it replaces was dropped, makes what is missing and nothing twice',
    () async {
      final fresh = P2pDatabase.forTesting(NativeDatabase.memory());
      final names = await namesOf(fresh);
      final texts = {
        for (final name in _replaced) name: await sqlOf(fresh, name),
      };
      await fresh.close();
      final replaced = await triggersOf14();
      for (final stop in [
        'column added',
        'sides\' trigger dropped',
        'insert\'s IGNORE dropped',
        'trails\' first dropped',
        'trails\' update dropped',
        'payments\' trigger dropped',
      ]) {
        final file = await steppedFile('halfway');
        final dropped = switch (stop) {
          'sides\' trigger dropped' => ['found_terms_side_known'],
          'insert\'s IGNORE dropped' => [
            'found_terms_side_known',
            'found_terms_inserted_once',
          ],
          'trails\' first dropped' => [
            'found_terms_side_known',
            'found_terms_inserted_once',
            'trade_trails_of_their_trade',
          ],
          'trails\' update dropped' => [
            'found_terms_side_known',
            'found_terms_inserted_once',
            'trade_trails_of_their_trade',
            'trade_trails_forward',
          ],
          'payments\' trigger dropped' => [
            'found_terms_side_known',
            'found_terms_inserted_once',
            'trade_trails_of_their_trade',
            'trade_trails_forward',
            'trade_payments_of_their_trade',
          ],
          _ => <String>[],
        };
        // The file of schema 14 with its column of schema 15 kept (the step's first write), then the triggers the step had dropped when it stopped; the objects of schema 16 removed (`schema16Removed`).
        final halfway = v14.DatabaseAtV14(
          NativeDatabase(
            file,
            setup: (raw) {
              for (final statement in [
                ...schema15Removed(
                  replaced,
                ).where((statement) => statement != schema15Column),
                for (final name in dropped) 'DROP TRIGGER $name',
                'PRAGMA user_version = 14',
              ]) {
                raw.execute(statement);
              }
            },
          ),
        );
        expect(await versionOf(halfway), 14, reason: stop);
        await halfway.close();
        final migrated = P2pDatabase.forTesting(NativeDatabase(file));
        expect(await versionOf(migrated), P2pDatabase.schema, reason: stop);
        await migrated.validateDatabaseSchema();
        expect(await namesOf(migrated), names, reason: stop);
        for (final MapEntry(key: name, value: text) in texts.entries) {
          expect(await sqlOf(migrated, name), text, reason: '$stop: $name');
        }
        expect(await rowsOf(migrated, 'found_terms'), [
          endsWith('| null:NULL'),
        ], reason: stop);
        await migrated.close();
        await file.delete();
      }
    },
  );

  test(
    'the sides of found terms, the trails\' first and update triggers and the payments\' insert trigger: made again by the step with the new file\'s texts, in its order, table by table',
    () async {
      final file = await schema14File();
      final before = v14.DatabaseAtV14(NativeDatabase(file));
      final old = {
        for (final name in _replaced) name: await sqlOf(before, name),
      };
      await before.close();
      final migrated = P2pDatabase.forTesting(NativeDatabase(file));
      final fresh = P2pDatabase.forTesting(NativeDatabase.memory());
      for (final name in _replaced) {
        final text = await sqlOf(migrated, name);
        expect(text, await sqlOf(fresh, name), reason: name);
        expect(text, isNot(old[name]), reason: name);
        expect(
          text,
          contains(
            name == 'found_terms_side_known'
                ? "NEW.side IS NOT 'maker'"
                : "found_terms.side = 'maker'",
          ),
          reason: name,
        );
      }
      // The insert's `IGNORE` of the terms of a take-over, made again with its own text, after the sides'.
      expect(
        await sqlOf(migrated, 'found_terms_inserted_once'),
        await sqlOf(fresh, 'found_terms_inserted_once'),
      );
      // The order SQLite fires the triggers of one event in, newest first: a migrated file's, table by table, is a new file's.
      Future<List<String>> objectsOf(GeneratedDatabase database) async => [
        for (final row
            in await database
                .customSelect(
                  "SELECT tbl_name || ' ' || name AS name FROM sqlite_master WHERE sql IS NOT NULL AND name NOT LIKE 'sqlite_%' AND tbl_name IN ('trade_trails', 'trade_payments', 'found_terms') ORDER BY tbl_name, rowid",
                )
                .get())
          row.read<String>('name'),
      ];
      expect(await objectsOf(migrated), await objectsOf(fresh));
      await fresh.close();
      await migrated.close();
    },
  );

  test(
    'on a new file and on a file of schema 14 migrated, recursive triggers off then on: the four triggers take a recovered trade taken over as its maker, and refuse all they refused, a taker taken over included',
    () async {
      final key = 'ef' * 32;
      const onion = 'http://temple.onion';
      final taker = 'ab' * 32;
      final next = 'cd' * 32;
      Future<bool> refused(GeneratedDatabase database, String sql) async {
        try {
          await database.customStatement(sql);
          return false;
        } on Exception {
          return true;
        }
      }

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
      String found(
        int index, {
        String role = 'seller',
        String side = 'maker',
        int type = 1,
        String amount = '200.0',
        int range = 1,
        String min = '50.0',
      }) =>
          "INSERT INTO found_terms (key_fingerprint, robot_index, version, network, coordinator_alias, order_id, role, side, order_type, currency_id, amount, is_range, min_amount, premium_percent, explicit_satoshis, bond_size_percent, escrow_seconds, read_at) VALUES ('$key', $index, 1, 'mainnet', 'temple', ${4300 + index}, '$role', '$side', $type, 2, $amount, $range, $min, 2.0, NULL, 3.0, 10800, 5)";
      String firstTrail(
        int index, {
        required String role,
        int unknown = 1,
        String position = 'public',
        String deadline = 'NULL',
        String takerHash = 'NULL',
        String taken = 'NULL',
        int take = 0,
      }) =>
          "INSERT INTO trade_trails (key_fingerprint, robot_index, version, network, coordinator_alias, order_id, role, position, read_at, breached, history_unknown, take, take_deadline, taker_hash_id, taken_amount) VALUES ('$key', $index, 1, 'mainnet', 'temple', ${4300 + index}, '$role', '$position', 5, 0, $unknown, $take, $deadline, $takerHash, $taken)";
      String payment(int index, int take, String hash) =>
          "INSERT INTO trade_payments (key_fingerprint, robot_index, step, payment_hash, started_at, take, confirmed_sats) VALUES ('$key', $index, 'escrow', '$hash', 7, $take, 1000)";
      // The contract a maker's step opens, written with `take` unchanged: its deadline, its taker, the amount it took.
      String opened(int index) =>
          "UPDATE trade_trails SET position = 'waitingForEscrow', read_at = 6, take_deadline = 100, taker_hash_id = '$taker', taken_amount = 120.0 WHERE key_fingerprint = '$key' AND robot_index = $index";
      // The next contract, after a return to the book: `take` + 1, a later deadline, another taker.
      String nextContract(int index) =>
          "UPDATE trade_trails SET position = 'waitingForEscrow', read_at = 7, take = 1, take_deadline = 200, taker_hash_id = '$next', taken_amount = 150.0 WHERE key_fingerprint = '$key' AND robot_index = $index";

      for (final migrated in [false, true]) {
        for (final recursive in [false, true]) {
          final file = migrated ? await schema14File() : null;
          final database = P2pDatabase.forTesting(
            file == null ? NativeDatabase.memory() : NativeDatabase(file),
          );
          expect(await versionOf(database), P2pDatabase.schema);
          await database.customStatement(
            'PRAGMA recursive_triggers = ${recursive ? 'ON' : 'OFF'}',
          );
          final reason =
              '${migrated ? 'migrated' : 'new'}, recursive $recursive';
          for (var index = 1; index <= 7; index++) {
            await database.customStatement(
              "INSERT INTO robot_bindings VALUES ('mainnet', '$key', $index, 'temple', '$onion', 'k', 'n', 5, 'acknowledged')",
            );
          }
          // 1: recovered, taken over as the maker who sells (a sell order of 50 to 200). 2: recovered, taken over as the taker who buys. 3: taken here, a buyer. 4: recovered with a take's terms (« already taken by this robot »), a buyer. 5: made here, a seller. 6: recovered, for the found terms refused. 7: recovered, taken over as a maker who buys a fixed amount.
          for (final (index, role, origin) in [
            (1, 'seller', 'recovered'),
            (2, 'buyer', 'recovered'),
            (3, 'buyer', 'takenHere'),
            (4, 'buyer', 'recovered'),
            (6, 'seller', 'recovered'),
            (7, 'buyer', 'recovered'),
          ]) {
            await database.customStatement(
              "INSERT INTO trades (network, key_fingerprint, robot_index, coordinator_alias, coordinator_onion, order_id, role, origin, taken_at, confirmed_at, closed_at) VALUES ('mainnet', '$key', $index, 'temple', '$onion', ${4300 + index}, '$role', '$origin', 5, 5, NULL)",
            );
          }
          await database.customStatement(
            "INSERT INTO trades (network, key_fingerprint, robot_index, coordinator_alias, coordinator_onion, order_id, role, origin, taken_at, confirmed_at, closed_at) VALUES ('mainnet', '$key', 5, 'temple', '$onion', NULL, 'seller', 'madeHere', 5, NULL, NULL)",
          );
          await database.customStatement(
            "INSERT INTO maker_terms VALUES ('$key', 5, 1, 'mainnet', 'temple', 'seller', 1, 2, 100.0, NULL, NULL, 2.0, 'Revolut', 3.0, 86340, 10800, NULL, 0, NULL, NULL, 91711.15, 0.00025, NULL)",
          );
          await database.customStatement(
            "UPDATE trades SET order_id = 4305, confirmed_at = 6 WHERE key_fingerprint = '$key' AND robot_index = 5",
          );
          for (final (index, role) in [(3, 'buyer'), (4, 'buyer')]) {
            await database.customStatement(
              "INSERT INTO trade_terms VALUES ('$key', $index, 1, 'mainnet', 'temple', ${4300 + index}, '$role', 1, 2, 100.0, 0, 2.0, NULL, 3.0, 10800, 91234.0, 0.00175)",
            );
          }

          // `found_terms_side_known` and the table's CHECKs: a maker's side, with a range's smallest amount exactly for a maker's range, and the role a maker's side implies; nothing else.
          await database.customStatement(found(1));
          await database.customStatement(
            found(
              2,
              role: 'buyer',
              side: 'taker',
              amount: '120.0',
              min: 'NULL',
            ),
          );
          for (final bad in [
            found(6, side: 'other'),
            found(6, side: 'makers'),
            found(6, type: 0),
            found(6, min: 'NULL'),
            found(6, min: '250.0'),
            found(6, min: '0.0'),
            found(6, range: 0),
            found(6, side: 'taker', type: 0, min: '50.0'),
            "INSERT INTO found_terms (key_fingerprint, robot_index, version, network, coordinator_alias, order_id, role, side, order_type, currency_id, amount, is_range, min_amount, premium_percent, explicit_satoshis, bond_size_percent, escrow_seconds, read_at) VALUES ('$key', 6, 1, 'mainnet', 'temple', 4306, 'seller', NULL, 1, 2, 200.0, 1, 50.0, 2.0, NULL, 3.0, 10800, 5)",
            "INSERT INTO found_terms (key_fingerprint, robot_index, version, network, coordinator_alias, order_id, role, side, order_type, currency_id, amount, is_range, min_amount, premium_percent, explicit_satoshis, bond_size_percent, escrow_seconds, read_at) VALUES ('$key', 6, 1, 'mainnet', 'temple', 4306, 'seller', 'maker', 1, 2, 200.0, 1, x'3530', 2.0, NULL, 3.0, 10800, 5)",
          ]) {
            expect(
              await refused(database, bad),
              isTrue,
              reason: '$reason: $bad',
            );
          }
          expect(await count(database, 'found_terms', 6), 0, reason: reason);
          await database.customStatement(
            found(
              7,
              role: 'buyer',
              type: 0,
              amount: '100.0',
              range: 0,
              min: 'NULL',
            ),
          );

          // `trade_trails_of_their_trade`: a maker taken over may hold its first read's contract, its history unknown, at the first contract seen; a taker taken over, a take, a recovered take, never.
          for (final bad in [
            firstTrail(
              1,
              role: 'seller',
              unknown: 0,
              position: 'waitingForEscrow',
              deadline: '100',
              takerHash: "'$taker'",
              taken: '120.0',
            ),
            firstTrail(
              1,
              role: 'seller',
              position: 'waitingForEscrow',
              deadline: '100',
              takerHash: "'$taker'",
              taken: '120.0',
              take: 1,
            ),
            firstTrail(
              2,
              role: 'buyer',
              position: 'waitingForPayout',
              deadline: '100',
            ),
            firstTrail(
              2,
              role: 'buyer',
              position: 'chatting',
              takerHash: "'$taker'",
            ),
            firstTrail(2, role: 'buyer', position: 'chatting', taken: '120.0'),
            firstTrail(
              3,
              role: 'buyer',
              unknown: 0,
              position: 'waitingForPayout',
              deadline: '100',
            ),
            firstTrail(
              4,
              role: 'buyer',
              position: 'chatting',
              takerHash: "'$taker'",
            ),
          ]) {
            expect(
              await refused(database, bad),
              isTrue,
              reason: '$reason: $bad',
            );
          }
          for (final index in [1, 2, 3, 4]) {
            expect(
              await count(database, 'trade_trails', index),
              0,
              reason: reason,
            );
          }
          await database.customStatement(
            firstTrail(
              7,
              role: 'buyer',
              position: 'chatting',
              deadline: '100',
              takerHash: "'$taker'",
            ),
          );
          expect(await count(database, 'trade_trails', 7), 1, reason: reason);
          await database.customStatement(firstTrail(1, role: 'seller'));
          await database.customStatement(
            firstTrail(2, role: 'buyer', position: 'waitingForPayout'),
          );
          await database.customStatement(
            firstTrail(
              3,
              role: 'buyer',
              unknown: 0,
              position: 'waitingForPayout',
            ),
          );
          await database.customStatement(
            firstTrail(
              4,
              role: 'buyer',
              unknown: 0,
              position: 'waitingForPayout',
            ),
          );
          await database.customStatement(
            firstTrail(5, role: 'seller', unknown: 0),
          );

          // `trade_trails_forward`: the contract's columns written, then the next contract, for a maker taken over as for an order made here; a contract never written on a taker's trail, whatever its origin.
          for (final index in [2, 3, 4]) {
            expect(
              await refused(database, opened(index)),
              isTrue,
              reason: '$reason: robot $index',
            );
            final row = await database
                .customSelect(
                  'SELECT take, take_deadline, taker_hash_id, taken_amount FROM trade_trails WHERE key_fingerprint = ? AND robot_index = ?',
                  variables: [
                    Variable.withString(key),
                    Variable.withInt(index),
                  ],
                )
                .getSingle();
            expect(
              [
                row.read<int>('take'),
                row.read<int?>('take_deadline'),
                row.read<String?>('taker_hash_id'),
                row.read<double?>('taken_amount'),
              ],
              [0, null, null, null],
              reason: '$reason: robot $index',
            );
          }
          for (final index in [1, 5]) {
            await database.customStatement(opened(index));
            await database.customStatement(nextContract(index));
          }

          // `trade_payments_of_their_trade`: a payment of a later contract for a maker taken over as for an order made here; for a taker's trade, never, even with its trail written at a later contract past the trails' triggers (dropped for that write only, then made again as they were).
          await database.customStatement(payment(2, 0, '2${'0' * 63}'));
          final forward =
              await sqlOf(database, 'trade_trails_forward') ??
              (throw StateError('no trade_trails_forward'));
          await database.customStatement('DROP TRIGGER trade_trails_forward');
          for (final index in [2, 3, 4]) {
            await database.customStatement(
              "UPDATE trade_trails SET take = 1, take_deadline = 200 WHERE key_fingerprint = '$key' AND robot_index = $index",
            );
          }
          await database.customStatement(forward);
          for (final index in [2, 3, 4]) {
            expect(
              await refused(database, payment(index, 1, '0$index${'0' * 62}')),
              isTrue,
              reason: '$reason: robot $index',
            );
          }
          await database.customStatement(payment(1, 1, '1${'0' * 63}'));
          await database.customStatement(payment(5, 1, '5${'0' * 63}'));
          for (final (index, payments) in [
            (1, 1),
            (2, 1),
            (3, 0),
            (4, 0),
            (5, 1),
          ]) {
            expect(
              await count(database, 'trade_payments', index),
              payments,
              reason: '$reason: robot $index',
            );
          }
          await database.close();
          if (file != null) await file.delete();
        }
      }
    },
  );
}

/// The SHA-256 of `drift_schema_v14.json` as the build of 2026-12-04 carries it.
const _schema14Snapshot =
    'e61c7aecc3b49bff30abd494988264ff4484f13020ae529d800b57d4215f19cf';

/// The SHA-256 of `generated/schema_v14.dart` as the build of 2026-12-04 carries it.
const _schema14Generated =
    'c8be6134c37a829652b44e814ddeeaaccf985f6e4595fb7cccd2f8a14ff97447';
