import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/data/robot_binding_repository_impl.dart';
import 'package:p2p/src/data/trade_record_repository_impl.dart';
import 'package:p2p/src/data/trade_trail_repository_impl.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/trade/trade_storable.dart';
import 'package:p2p/src/domain/trade/trade_terms.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:test/test.dart';

import 'support/fakes.dart';
import 'support/robot_bindings.dart';

/// The take-over of a trade found again (schema 14, #354, PR A): its record, the terms of its first read and its first trail written in one transaction by `TradeRecordRepositoryImpl.recordTakeOver`, refused as a recovered trade is refused, and the rules of `found_terms.drift` and of the widened `trade_trails_of_their_trade`, attacked in SQL; then the terms themselves (`TradeTerms.found`, `TradeTerms.restoreFound`), which hold no ceiling.
void main() {
  const testnet = RobosatsNetwork.testnet;
  const mainnet = RobosatsNetwork.mainnet;

  // Fixed test bytes: not keys anyone uses.
  GarageKeyFingerprint fingerprintOf(int first) => switch (GarageKey.fromBytes(
    Uint8List.fromList(List<int>.generate(32, (i) => first + i)),
  )) {
    Ok(value: final key) => switch (GarageKeyFingerprint.of(key)) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    },
    Err(:final failure) => throw StateError('$failure'),
  };
  final fingerprint = fingerprintOf(3);

  CoordinatorIdentity identityOf(String alias, RobosatsNetwork network) =>
      switch (CoordinatorIdentity.of(coordinator(alias), network)) {
        final identity? => identity,
        null => throw StateError('$alias is not on $network'),
      };
  final temple = identityOf('temple', testnet);
  final lake = identityOf('lake', testnet);
  final templeMainnet = identityOf('temple', mainnet);

  Matcher refusedWith<T>() => isA<Err<Object?, P2pFailure>>().having(
    (err) => err.failure,
    'failure',
    isA<T>(),
  );

  late P2pDatabase database;
  late RobotBindingRepositoryImpl bindings;
  late TradeRecordRepositoryImpl trades;
  late TradeTrailRepositoryImpl trails;

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    database = P2pDatabase.forTesting(NativeDatabase.memory());
    bindings = bindingsInMemory(database: database);
    trades = TradeRecordRepositoryImpl(database, clock: () => testNow);
    trails = TradeTrailRepositoryImpl(database);
    expect(
      await bindings.recordAcknowledgedKey(testnet, fingerprint),
      isA<Ok>(),
    );
  });

  tearDown(() => database.close());

  FoundTermsRecord termsOf({
    int orderId = 4242,
    String role = 'buyer',
    String side = 'taker',
    int type = 1,
    double? premium = 2,
    int? explicit,
  }) => FoundTermsRecord(
    version: 1,
    network: 'testnet',
    coordinatorAlias: 'temple',
    orderId: orderId,
    role: role,
    side: side,
    type: type,
    currencyId: 2,
    amount: 100,
    isRange: false,
    premiumPercent: premium,
    explicitSatoshis: explicit,
    bondSizePercent: 3,
    escrowSeconds: 10800,
    readAtMicros: testNow.microsecondsSinceEpoch,
  );

  TradeTrailRecord trailOf({int orderId = 4242, int take = 0}) =>
      TradeTrailRecord(
        version: 1,
        network: 'testnet',
        coordinatorAlias: 'temple',
        orderId: orderId,
        role: 'buyer',
        position: 'chatting',
        readAtMicros: testNow.microsecondsSinceEpoch,
        bondHash: null,
        escrowHash: null,
        deadlineMicros: null,
        bondStepSeenAtMicros: null,
        bondStepDeadlineMicros: null,
        breached: false,
        historyUnknown: true,
        take: take,
      );

  Future<int> countOf(String table) async =>
      (await database
              .customSelect('SELECT COUNT(*) AS n FROM $table')
              .getSingle())
          .read<int>('n');

  Future<List<String>> foundRows() async => [
    for (final row
        in await database
            .customSelect(
              "SELECT robot_index || ':' || order_id || ':' || role || ':' || side || ':' || quote(premium_percent) AS line FROM found_terms ORDER BY robot_index",
            )
            .get())
      row.read<String>('line'),
  ];

  group('the take-over, written', () {
    test(
      'in one transaction: the record recovered, confirmed and open, the terms of the first read and the first trail; read back as the trade\'s history, listed with the histories, and « open » in the note of the words',
      () async {
        final robot = RobotSlot(testnet, fingerprint, 0);
        expect(await bindings.bind(robot, temple), isA<Ok>());
        final written = await trades.recordTakeOver(
          robot,
          temple,
          orderId: 4242,
          role: TradeRole.buyer,
          terms: termsOf(),
          trail: trailOf(),
        );
        final record = switch (written) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        expect(record.origin, TradeOrigin.recovered);
        expect(record.confirmedAt, testNow);
        expect(record.closedAt, isNull);
        expect(await foundRows(), ['0:4242:buyer:taker:2.0']);
        final history = switch (await trails.historyOf(record)) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        expect(history.found, termsOf());
        expect(history.terms, isNull);
        expect(history.trail, trailOf());
        expect(history.unreadable, isFalse);
        final listed = switch (await trails.watchHistories(testnet).first) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        expect(listed[robot], history);
        // The note of the words says the trade is in progress (design note § 4): a second reinstall finds it again.
        final notes = switch (await trades.noteBindingsOf(testnet)) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        expect(
          notes.where((note) => note.robot == robot).single.tradeOpen,
          isTrue,
        );
        // The terms restore as found terms, never as a taker's.
        expect(
          TradeTerms.restoreFound(termsOf()),
          isA<Ok<TradeTerms<FoundSide>, TradeRecordRefusal>>(),
        );
      },
    );

    test(
      'is refused as a recovered trade is, nothing written: no binding, bound elsewhere or on the other network, a robot that already has a record (a robot serves once)',
      () async {
        expect(
          await trades.recordTakeOver(
            RobotSlot(testnet, fingerprint, 0),
            temple,
            orderId: 4242,
            role: TradeRole.buyer,
            terms: termsOf(),
            trail: trailOf(),
          ),
          refusedWith<RobotNotBoundFailure>(),
        );
        final elsewhere = RobotSlot(testnet, fingerprint, 1);
        expect(await bindings.bind(elsewhere, lake), isA<Ok>());
        expect(
          await trades.recordTakeOver(
            elsewhere,
            temple,
            orderId: 4242,
            role: TradeRole.buyer,
            terms: termsOf(),
            trail: trailOf(),
          ),
          refusedWith<RobotBoundToAnotherCoordinatorFailure>(),
        );
        expect(
          await trades.recordTakeOver(
            elsewhere,
            templeMainnet,
            orderId: 4242,
            role: TradeRole.buyer,
            terms: termsOf(),
            trail: trailOf(),
          ),
          refusedWith<RobotBoundToAnotherCoordinatorFailure>(),
        );
        final held = RobotSlot(testnet, fingerprint, 2);
        expect(await bindings.bind(held, temple), isA<Ok>());
        expect(
          await trades.recordRecoveredTrade(
            held,
            temple,
            orderId: 77,
            role: TradeRole.buyer,
          ),
          isA<Ok>(),
        );
        expect(
          await trades.recordTakeOver(
            held,
            temple,
            orderId: 4242,
            role: TradeRole.buyer,
            terms: termsOf(),
            trail: trailOf(),
          ),
          refusedWith<TradeAlreadyRecordedFailure>(),
        );
        expect(await countOf('trades'), 1);
        expect(await countOf('found_terms'), 0);
        expect(await countOf('trade_trails'), 0);
      },
    );

    test(
      'terms or a trail the database refuses undo the record: nothing open is ever left without its terms (the app killed between the tap and the write leaves nothing)',
      () async {
        final robot = RobotSlot(testnet, fingerprint, 0);
        expect(await bindings.bind(robot, temple), isA<Ok>());
        for (final (terms, trail) in [
          // Terms of another order, or of a side not listed.
          (termsOf(orderId: 9), trailOf()),
          (termsOf(side: 'maker', role: 'seller'), trailOf()),
          // A premium missing for an order not priced in sats.
          (termsOf(premium: null), trailOf()),
          // A trail of another order, or at a contract a taker never has.
          (termsOf(), trailOf(orderId: 9)),
          (termsOf(), trailOf(take: 1)),
        ]) {
          expect(
            await trades.recordTakeOver(
              robot,
              temple,
              orderId: 4242,
              role: TradeRole.buyer,
              terms: terms,
              trail: trail,
            ),
            refusedWith<P2pStorageFailure>(),
          );
          expect(await countOf('trades'), 0);
          expect(await countOf('found_terms'), 0);
          expect(await countOf('trade_trails'), 0);
        }
        // Then the same robot is taken over at once, the earlier attempts having left nothing.
        expect(
          await trades.recordTakeOver(
            robot,
            temple,
            orderId: 4242,
            role: TradeRole.buyer,
            terms: termsOf(),
            trail: trailOf(),
          ),
          isA<Ok<TradeRecord, P2pFailure>>(),
        );
      },
    );
  });

  group('the rules of found_terms, in SQL', () {
    const onion = 'http://temple.onion';
    late String key;
    const insert =
        'INTO found_terms (key_fingerprint, robot_index, version, network, coordinator_alias, order_id, role, side, order_type, currency_id, amount, is_range, premium_percent, explicit_satoshis, bond_size_percent, escrow_seconds, read_at) VALUES ';
    String terms(
      int index, {
      int? order,
      String role = 'buyer',
      String side = 'taker',
      int type = 1,
      String premium = '2.0',
      String explicit = 'NULL',
    }) =>
        "('$key', $index, 1, 'testnet', 'temple', ${order ?? 4200 + index}, '$role', '$side', $type, 2, 100.0, 0, $premium, $explicit, 3.0, 10800, 5)";

    // Each robot's order its own, as one order has one open trade.
    Future<void> trade(
      int index, {
      String origin = 'recovered',
      String closed = 'NULL',
      String end = 'NULL',
    }) async {
      final order = 4200 + index;
      await database.customStatement(
        'INSERT INTO robot_bindings (network, key_fingerprint, robot_index, '
        'coordinator_alias, coordinator_onion, coordinator_node_keys, '
        'coordinator_nostr_key, bound_at, provenance) VALUES '
        "('testnet', '$key', $index, 'temple', '$onion', 'k', 'n', 5, 'acknowledged')",
      );
      await database.customStatement(
        'INSERT INTO trades (network, key_fingerprint, robot_index, '
        'coordinator_alias, coordinator_onion, order_id, role, origin, '
        'taken_at, confirmed_at, closed_at, found_end) VALUES '
        "('testnet', '$key', $index, 'temple', '$onion', $order, 'buyer', '$origin', 5, 5, $closed, $end)",
      );
    }

    setUp(() => key = 'ab' * 32);

    test(
      'are written only for an open recovered trade without an end, of the same order and role, as its taker, with a premium unless priced in sats, and without a taker\'s terms',
      () async {
        await trade(0);
        await trade(1, origin: 'takenHere');
        await trade(2, closed: '7');
        await trade(3, closed: '7', end: "'succeeded'");
        await trade(4);
        await trade(5);
        await trade(6);
        await database.customStatement(
          "INSERT INTO trade_terms VALUES ('$key', 6, 1, 'testnet', 'temple', 4206, 'buyer', 1, 2, 100.0, 0, 2.0, NULL, 3.0, 10800, 91234.0, 0.00175)",
        );
        for (final bad in [
          terms(1),
          terms(2),
          terms(3),
          terms(4, order: 9),
          terms(4, role: 'seller', type: 0),
          // A maker's side is listed since schema 15, #359's third pull request (`found_maker_records_test.dart`, `schema15_migration_test.dart`), with the role it implies only: a maker of this sell order who buys, never.
          terms(4, side: 'maker', role: 'buyer', type: 1),
          terms(4, side: 'other'),
          terms(4, type: 0),
          terms(4, premium: 'NULL'),
          terms(4, premium: "'two'"),
          terms(6),
          terms(9),
        ]) {
          await expectLater(
            database.customStatement('INSERT $insert$bad'),
            throwsA(isA<Exception>()),
            reason: bad,
          );
        }
        await database.customStatement('INSERT $insert${terms(0)}');
        // An order priced in sats: no premium.
        await database.customStatement(
          'INSERT $insert${terms(5, premium: 'NULL', explicit: '120000')}',
        );
        expect(await foundRows(), [
          '0:4200:buyer:taker:2.0',
          '5:4205:buyer:taker:NULL',
        ]);
      },
    );

    test(
      'are set once and kept: INSERT, INSERT OR REPLACE, REPLACE INTO, an upsert, UPDATE, UPDATE OR REPLACE, DELETE, recursive triggers off then on',
      () async {
        await database.close();
        for (final recursive in [false, true]) {
          final fresh = P2pDatabase.forTesting(NativeDatabase.memory());
          database = fresh;
          await database.customStatement(
            'PRAGMA recursive_triggers = ${recursive ? 'ON' : 'OFF'}',
          );
          await trade(0);
          await database.customStatement('INSERT $insert${terms(0)}');
          for (final statement in [
            'INSERT $insert${terms(0, premium: '5.0')}',
            'INSERT OR REPLACE $insert${terms(0, premium: '5.0')}',
            'REPLACE $insert${terms(0, premium: '5.0')}',
            'INSERT OR IGNORE $insert${terms(0, premium: '5.0')}',
            'INSERT $insert${terms(0, premium: '5.0')} ON CONFLICT (key_fingerprint, robot_index) DO UPDATE SET premium_percent = excluded.premium_percent',
            'INSERT $insert${terms(0)} ON CONFLICT (key_fingerprint, robot_index) DO UPDATE SET side = \'maker\'',
            'UPDATE found_terms SET premium_percent = 5.0',
            'UPDATE OR REPLACE found_terms SET premium_percent = 5.0',
            'UPDATE OR IGNORE found_terms SET amount = 200.0',
            'DELETE FROM found_terms',
          ]) {
            try {
              await database.customStatement(statement);
            } on Exception {
              // Refused: as it should be.
            }
          }
          expect(
            await foundRows(),
            ['0:4200:buyer:taker:2.0'],
            reason: 'recursive triggers ${recursive ? 'on' : 'off'}',
          );
          await database.close();
        }
        database = P2pDatabase.forTesting(NativeDatabase.memory());
      },
    );

    test(
      'a first trail of a recovered trade needs its terms, a take\'s or a take-over\'s: none without, never at a later contract',
      () async {
        await trade(0);
        await trade(1);
        const trail =
            'INSERT INTO trade_trails (key_fingerprint, robot_index, version, network, coordinator_alias, order_id, role, position, read_at, breached, history_unknown, take) VALUES ';
        await expectLater(
          database.customStatement(
            "$trail('$key', 0, 1, 'testnet', 'temple', 4200, 'buyer', 'chatting', 5, 0, 1, 0)",
          ),
          throwsA(isA<Exception>()),
        );
        await database.customStatement('INSERT $insert${terms(1)}');
        await expectLater(
          database.customStatement(
            "$trail('$key', 1, 1, 'testnet', 'temple', 4201, 'buyer', 'chatting', 5, 0, 1, 1)",
          ),
          throwsA(isA<Exception>()),
        );
        await database.customStatement(
          "$trail('$key', 1, 1, 'testnet', 'temple', 4201, 'buyer', 'chatting', 5, 0, 1, 0)",
        );
        expect(await countOf('trade_trails'), 1);
      },
    );
  });

  group('the terms of a take-over', () {
    test(
      'restore as found terms; never with a side, a role, a premium or a bound out of what the first read gives',
      () {
        for (final bad in [
          termsOf(side: 'maker'),
          termsOf(role: 'seller'),
          termsOf(premium: null),
          FoundTermsRecord(
            version: 2,
            network: 'testnet',
            coordinatorAlias: 'temple',
            orderId: 1,
            role: 'buyer',
            side: 'taker',
            type: 1,
            currencyId: 2,
            amount: 100,
            isRange: false,
            premiumPercent: 2,
            explicitSatoshis: null,
            bondSizePercent: 3,
            escrowSeconds: 10800,
            readAtMicros: 5,
          ),
        ]) {
          expect(
            TradeTerms.restoreFound(bad),
            isA<Err<TradeTerms<FoundSide>, TradeRecordRefusal>>(),
            reason: '$bad',
          );
        }
        final priced = termsOf(premium: null, explicit: 120000);
        final restored = switch (TradeTerms.restoreFound(priced)) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        expect(restored.record, priced);
        expect(restored.readPremium, isNull);
      },
    );

    test(
      'hold no ceiling: a bond or an escrow they would bound is a bug, never a value',
      () {
        final terms = switch (TradeTerms.restoreFound(termsOf())) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        expect(() => terms.bondCeiling, throwsStateError);
        expect(() => terms.expectedBond, throwsStateError);
      },
    );
  });
}
