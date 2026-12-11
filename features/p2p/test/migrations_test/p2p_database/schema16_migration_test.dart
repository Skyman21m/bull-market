// Its tests step full files to the current schema, as those of `schema15_migration_test.dart`: three minutes for each test of this file.
@Timeout(Duration(minutes: 3))
library;

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:drift_dev/api/migrations_native.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:test/test.dart';

import 'generated/schema_v15.dart' as v15;
import 'generated/schema_v8.dart' as v8;
import 'schema16_objects.dart';
import 'schema8_rows.dart';

/// The step from schema 15 to schema 16 of `p2p.sqlite` (#282 option 2 and #285 point c, both decided on 2026-12-10; design note `docs/design/phase-3-making-an-order.md` § 3.3 bis): two references of the payment rule kept on the device, by additions only. One column of a make's terms, the price the create form showed (`maker_terms.shown_price`), added in place with its own constraint; one new table, the largest invoice the payout panel asked at 6 or 8 for each contract of a buyer's trade (`trade_payout_firsts`), with its four triggers. No row copied, changed or deleted; no object of schema 15 replaced.
///
/// Schema 15 is not changed: its snapshot and its generated schema are pinned by their bytes, and the step from 14 to 15 is not touched. The file of schema 15 holds a row in each of its seventeen tables, orders made here (`schema8_rows.dart`, with their terms) and a trade taken over as its taker among them: the file of `schema15_migration_test.dart`, stepped to the current schema, its objects of schema 16 removed (`schema16_objects.dart`).
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('p2p-schema16-');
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

  /// [steppedFile] made a file of schema 15 again (its objects of schema 16 removed, its version set back to 15), checked against the generated schema 15.
  Future<File> schema15File([List<String>? removed]) async {
    final file = await steppedFile('fifteen');
    final fifteen = v15.DatabaseAtV15(
      NativeDatabase(
        file,
        setup: (raw) {
          for (final statement in [
            ...(removed ?? schema16Removed),
            'PRAGMA user_version = 15',
          ]) {
            raw.execute(statement);
          }
        },
      ),
    );
    expect(await versionOf(fifteen), 15);
    if (removed == null) {
      await fifteen.validateDatabaseSchema();
    }
    await fifteen.close();
    return file;
  }

  test(
    'schema 15 is not changed: its snapshot and its generated schema keep their bytes',
    () {
      // Any change to these files changes what the step from 15 starts from.
      String digestOf(String path) =>
          sha256.convert(File(path).readAsBytesSync()).toString();
      expect(
        digestOf('lib/src/data/schemas/p2p_database/drift_schema_v15.json'),
        _schema15Snapshot,
      );
      expect(
        digestOf('test/migrations_test/p2p_database/generated/schema_v15.dart'),
        _schema15Generated,
      );
    },
  );

  test(
    'a file of schema 15 with a row in every table, orders made here with their terms included, keeps every row, value and storage class; a make\'s terms gain the price the create form showed, empty; the first invoices of each contract are a new table, empty',
    () async {
      final file = await schema15File();
      final before = v15.DatabaseAtV15(NativeDatabase(file));
      final kept = {
        for (final table in await tablesOf(before))
          table: await rowsOf(before, table),
      };
      final termsBefore =
          await sqlOf(before, 'maker_terms') ?? fail('no terms');
      await before.close();
      expect(kept.keys, hasLength(17));
      for (final MapEntry(key: table, value: rows) in kept.entries) {
        expect(rows, isNotEmpty, reason: table);
      }
      expect(kept['maker_terms'], isNotEmpty);
      expect(kept.keys, isNot(contains('trade_payout_firsts')));

      final migrated = P2pDatabase.forTesting(NativeDatabase(file));
      expect(await versionOf(migrated), 16);
      await migrated.validateDatabaseSchema();
      for (final MapEntry(key: table, value: rows) in kept.entries) {
        expect(
          await rowsOf(migrated, table),
          table == 'maker_terms'
              // Every order made before keeps its terms, without the price shown: its alert measured from the price of the creation, as before.
              ? [for (final row in rows) '$row | null:NULL']
              : rows,
          reason: table,
        );
      }
      expect(await rowsOf(migrated, 'trade_payout_firsts'), isEmpty);
      expect(
        await tablesOf(migrated),
        [...kept.keys, 'trade_payout_firsts']..sort(),
      );
      final fresh = P2pDatabase.forTesting(NativeDatabase.memory());
      expect(await namesOf(migrated), await namesOf(fresh));
      // The new table is checked by `validateDatabaseSchema` (drift's runtime and its versioned schema write its text differently); its triggers are the `.drift` file's, as a new file holds them.
      for (final name in schema16Triggers) {
        expect(
          await sqlOf(migrated, name),
          await sqlOf(fresh, name),
          reason: name,
        );
      }
      // The terms' table is schema 15's, the column added after its last column, before its constraints, with its own CHECK, as a new file writes it.
      expect(', PRIMARY KEY'.allMatches(termsBefore), hasLength(1));
      expect(
        await sqlOf(migrated, 'maker_terms'),
        termsBefore.replaceFirst(
          ', PRIMARY KEY',
          ', $_shownPriceColumn, PRIMARY KEY',
        ),
      );
      expect(await sqlOf(fresh, 'maker_terms'), contains(_shownPriceColumn));
      await fresh.close();
      await migrated.close();
    },
  );

  test('the step run again over a file it left changes nothing', () async {
    final file = await schema15File();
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
        setup: (raw) => raw.execute('PRAGMA user_version = 15'),
      ),
    );
    expect(await versionOf(again), 16);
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
    'a step that stopped after the column, after the table, or after any of its triggers, makes what is missing and nothing twice',
    () async {
      // What a step that ran whole leaves.
      final whole = await schema15File();
      final once = P2pDatabase.forTesting(NativeDatabase(whole));
      final names = await namesOf(once);
      final texts = {
        for (final name in names) name: await sqlOf(once, name.split(' ').last),
      };
      await once.close();
      await whole.delete();
      final fresh = P2pDatabase.forTesting(NativeDatabase.memory());
      expect(names, await namesOf(fresh));
      await fresh.close();
      // What the step had made when it stopped: the column, then the table, then its triggers one by one; the rest removed.
      for (var made = 1; made <= 1 + 1 + schema16Triggers.length; made++) {
        final removed = [
          for (final name in schema16Triggers.skip((made - 2).clamp(0, 4)))
            'DROP TRIGGER $name',
          if (made < 2) 'DROP TABLE trade_payout_firsts',
        ];
        final file = await schema15File(removed);
        final migrated = P2pDatabase.forTesting(NativeDatabase(file));
        expect(await versionOf(migrated), 16, reason: '$made');
        await migrated.validateDatabaseSchema();
        expect(await namesOf(migrated), names, reason: '$made');
        for (final MapEntry(key: name, value: text) in texts.entries) {
          expect(
            await sqlOf(migrated, name.split(' ').last),
            text,
            reason: '$made: $name',
          );
        }
        await migrated.close();
        await file.delete();
      }
    },
  );

  test(
    'on a file of schema 15 migrated, recursive triggers off then on: a first invoice is kept for an open buyer\'s trade at its trail\'s contract only, raised only and no longer once the trade is closed, never deleted, inserted once',
    () async {
      for (final recursive in [false, true]) {
        final file = await schema15File();
        final database = P2pDatabase.forTesting(NativeDatabase(file));
        expect(await versionOf(database), 16);
        await database.customStatement(
          'PRAGMA recursive_triggers = ${recursive ? 'ON' : 'OFF'}',
        );
        final reason = 'recursive triggers ${recursive ? 'on' : 'off'}';
        // The trade taken over as its taker in the file: a buyer's, open, its trail at contract 0.
        final buyer = '12' * 32;
        Future<List<String>> kept() => rowsOf(database, 'trade_payout_firsts');
        await database.customStatement(
          "INSERT INTO trade_payout_firsts VALUES ('$buyer', 0, 0, 1000)",
        );
        expect(await kept(), [
          "text:'$buyer' | integer:0 | integer:0 | integer:1000",
        ], reason: reason);
        for (final statement in [
          "INSERT INTO trade_payout_firsts VALUES ('$buyer', 0, 1, 1000)",
          "UPDATE trade_payout_firsts SET sats = 999 WHERE key_fingerprint = '$buyer'",
          "UPDATE trade_payout_firsts SET sats = 1000 WHERE key_fingerprint = '$buyer'",
          "DELETE FROM trade_payout_firsts WHERE key_fingerprint = '$buyer'",
          // Raised, but past every bitcoin: refused by the column's CHECK.
          "UPDATE trade_payout_firsts SET sats = 2100000000000001 WHERE key_fingerprint = '$buyer'",
        ]) {
          await expectLater(
            database.customStatement(statement),
            throwsA(isA<Exception>()),
            reason: '$reason: $statement',
          );
        }
        await database.customStatement(
          "INSERT OR REPLACE INTO trade_payout_firsts VALUES ('$buyer', 0, 0, 5)",
        );
        await database.customStatement(
          "UPDATE trade_payout_firsts SET sats = 1001 WHERE key_fingerprint = '$buyer'",
        );
        expect(await kept(), [
          "text:'$buyer' | integer:0 | integer:0 | integer:1001",
        ], reason: reason);
        // The trade closed: its first invoice is no longer raised.
        await database.customStatement(
          "UPDATE trades SET closed_at = 10 WHERE key_fingerprint = '$buyer'",
        );
        await expectLater(
          database.customStatement(
            "UPDATE trade_payout_firsts SET sats = 2000 WHERE key_fingerprint = '$buyer'",
          ),
          throwsA(isA<Exception>()),
          reason: '$reason: closed',
        );
        expect(await kept(), [
          "text:'$buyer' | integer:0 | integer:0 | integer:1001",
        ], reason: reason);
        await database.close();
        await file.delete();
      }
    },
  );
}

/// The sha-256 of `drift_schema_v15.json`, as merged with schema 15 (#369).
const _schema15Snapshot =
    '47d99c53838af9c35c0fe2141f71694d7839e8e3d3d3ff89f634375a937f4341';

/// The sha-256 of `generated/schema_v15.dart`, as merged with schema 15 (#369).
const _schema15Generated =
    '21918aa9faea6417891cb74a58f86ebca7321296905b2e2cf30cf762f082b4ea';

/// The column of the price the create form showed (#282), as SQLite keeps it in the table's text.
const _shownPriceColumn =
    '"shown_price" REAL NULL CHECK (shown_price IS NULL OR (typeof(shown_price) = \'real\' AND shown_price > 0 AND shown_price < 1000000000000000))';
