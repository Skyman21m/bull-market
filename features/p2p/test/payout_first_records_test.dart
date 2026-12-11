import 'package:drift/drift.dart' show Variable;
import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:p2p/src/domain/trade/trade_make.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:primitives/primitives.dart';
import 'package:test/test.dart';

import 'support/make_harness.dart';

/// The largest invoice the payout panel asked at 6 or 8 for each contract of a buyer's trade, kept on the device (schema 16, #285, point c, decided on 2026-12-10), as `TradePayoutRepositoryImpl` writes it and the triggers of `trade_payout_firsts.drift` keep it, whatever the code that writes: once per contract, only raised, never deleted, only for an open trade of a buyer whose trail stands at the contract.
void main() {
  T valueOf<T, F extends Failure>(Result<T, F> result) => switch (result) {
    Ok(:final value) => value,
    Err(:final failure) => throw StateError('$failure'),
  };

  Future<void> read(MakeHarness harness, TradeRecord record) async {
    final run = harness.watchOf(record);
    await harness.settle();
    await run.subscription.cancel();
  }

  /// An order made on a fresh harness ([sell] for a sell order), its bond locked, taken by robot 4: its record at 6.
  Future<(MakeHarness, TradeRecord)> taken({bool sell = false}) async {
    final harness = await MakeHarness.start();
    final made = valueOf(
      await harness.makeOrder(sell ? MakeHarness.request(sell: true) : null),
    );
    final record = (made as MakeStarted).record;
    await read(harness, record);
    harness.coordinator.lockMakerBond(record.orderId);
    await read(harness, record);
    harness.coordinator.take(record.orderId, harness.robot(4));
    await read(harness, record);
    return (harness, record);
  }

  Future<Sats?> keptOf(
    MakeHarness harness,
    TradeRecord record,
    int take,
  ) async => valueOf(await harness.payouts.firstAskedOf(record, take: take));

  /// The robot of [record] as the tables key it, then [more].
  List<Variable<Object>> keyOf(
    TradeRecord record, [
    List<Variable<Object>> more = const [],
  ]) => [
    Variable.withString(record.robot.keyFingerprint.hex),
    Variable.withInt(record.robot.accountIndex),
    ...more,
  ];

  test(
    'none kept at first; a sum kept once, raised by a larger one, never lowered nor kept again by the same or a smaller one; the contract\'s own',
    () async {
      final (harness, record) = await taken();
      expect(await keptOf(harness, record, 0), isNull);
      expect(
        valueOf(
          await harness.payouts.keepFirstAsked(
            record,
            take: 0,
            sats: Sats.fromInt(199950),
          ),
        ),
        isTrue,
      );
      expect(await keptOf(harness, record, 0), Sats.fromInt(199950));
      for (final sats in [199950, 189952, 1]) {
        expect(
          valueOf(
            await harness.payouts.keepFirstAsked(
              record,
              take: 0,
              sats: Sats.fromInt(sats),
            ),
          ),
          isFalse,
          reason: '$sats',
        );
      }
      expect(await keptOf(harness, record, 0), Sats.fromInt(199950));
      expect(
        valueOf(
          await harness.payouts.keepFirstAsked(
            record,
            take: 0,
            sats: Sats.fromInt(199951),
          ),
        ),
        isTrue,
      );
      expect(await keptOf(harness, record, 0), Sats.fromInt(199951));
      // Another contract has none.
      expect(await keptOf(harness, record, 1), isNull);
      // Kept after a restart.
      expect(
        valueOf(await harness.restart().payouts.firstAskedOf(record, take: 0)),
        Sats.fromInt(199951),
      );
    },
  );

  test(
    'refused by the database: a seller\'s trade, a contract its trail is not at; refused before anything is written: no sat, more than 21 million bitcoins',
    () async {
      final (sellerHarness, seller) = await taken(sell: true);
      expect(seller.role, TradeRole.seller);
      expect(
        await sellerHarness.payouts.keepFirstAsked(
          seller,
          take: 0,
          sats: Sats.fromInt(100000),
        ),
        isA<Err<bool, P2pFailure>>(),
      );
      expect(await keptOf(sellerHarness, seller, 0), isNull);
      final (harness, record) = await taken();
      expect(
        await harness.payouts.keepFirstAsked(
          record,
          take: 1,
          sats: Sats.fromInt(100000),
        ),
        isA<Err<bool, P2pFailure>>(),
      );
      expect(await keptOf(harness, record, 1), isNull);
      for (final sats in [
        Sats.zero,
        Sats(BigInt.from(2100000000000001)),
        Sats(BigInt.parse('1${'0' * 30}')),
      ]) {
        expect(
          await harness.payouts.keepFirstAsked(record, take: 0, sats: sats),
          isA<Err<bool, P2pFailure>>(),
          reason: '$sats',
        );
      }
      expect(await keptOf(harness, record, 0), isNull);
    },
  );

  test(
    'two writes of the same contract in flight at once keep the larger, whether the first record or a raise (security review of PR 420, finding 1)',
    () async {
      for (final existing in [null, 100000]) {
        for (final sums in [
          [150000, 199950],
          [199950, 150000],
        ]) {
          final (harness, record) = await taken();
          if (existing != null) {
            expect(
              valueOf(
                await harness.payouts.keepFirstAsked(
                  record,
                  take: 0,
                  sats: Sats.fromInt(existing),
                ),
              ),
              isTrue,
            );
          }
          final written = await Future.wait([
            for (final sats in sums)
              harness.payouts.keepFirstAsked(
                record,
                take: 0,
                sats: Sats.fromInt(sats),
              ),
          ]);
          final reason = 'kept before: $existing, written at once: $sums';
          expect(
            [for (final result in written) valueOf(result)],
            contains(isTrue),
            reason: reason,
          );
          expect(
            await keptOf(harness, record, 0),
            Sats.fromInt(199950),
            reason: reason,
          );
        }
      }
    },
  );

  test(
    'refused by the database once the trade is closed: no first record, no raise of the one kept, whatever the code',
    () async {
      // Closed before anything was kept.
      final (closedHarness, closed) = await taken();
      expect(
        await closedHarness.records.closeTrade(closed),
        isA<Ok<TradeRecord, P2pFailure>>(),
      );
      expect(
        await closedHarness.payouts.keepFirstAsked(
          closed,
          take: 0,
          sats: Sats.fromInt(100000),
        ),
        isA<Err<bool, P2pFailure>>(),
      );
      await expectLater(
        closedHarness.database.customStatement(
          'INSERT INTO trade_payout_firsts VALUES (?, ?, 0, 100000)',
          [for (final variable in keyOf(closed)) variable.value],
        ),
        throwsA(anything),
      );
      expect(await keptOf(closedHarness, closed, 0), isNull);
      // Closed after a sum was kept: it stays as it was.
      final (harness, record) = await taken();
      expect(
        valueOf(
          await harness.payouts.keepFirstAsked(
            record,
            take: 0,
            sats: Sats.fromInt(150000),
          ),
        ),
        isTrue,
      );
      expect(
        await harness.records.closeTrade(record),
        isA<Ok<TradeRecord, P2pFailure>>(),
      );
      expect(
        await harness.payouts.keepFirstAsked(
          record,
          take: 0,
          sats: Sats.fromInt(199950),
        ),
        isA<Err<bool, P2pFailure>>(),
      );
      await expectLater(
        harness.database.customStatement(
          'UPDATE trade_payout_firsts SET sats = 199950 '
          'WHERE key_fingerprint = ? AND robot_index = ? AND take = 0',
          [for (final variable in keyOf(record)) variable.value],
        ),
        throwsA(anything),
      );
      expect(await keptOf(harness, record, 0), Sats.fromInt(150000));
    },
  );

  test(
    'whatever the code: a row is never deleted, never lowered nor left equal by an update, never moved to another contract or robot; a second insert, `INSERT OR REPLACE` included, writes nothing',
    () async {
      final (harness, record) = await taken();
      await harness.payouts.keepFirstAsked(
        record,
        take: 0,
        sats: Sats.fromInt(199950),
      );
      final database = harness.database;
      Future<void> refused(String sql, List<Variable<Object>> variables) =>
          expectLater(
            database.customStatement(sql, [
              for (final variable in variables) variable.value,
            ]),
            throwsA(anything),
            reason: sql,
          );
      const where =
          'WHERE key_fingerprint = ? AND robot_index = ? AND take = 0';
      await refused('DELETE FROM trade_payout_firsts $where', keyOf(record));
      await refused(
        'UPDATE trade_payout_firsts SET sats = 189952 $where',
        keyOf(record),
      );
      await refused(
        'UPDATE trade_payout_firsts SET sats = 199950 $where',
        keyOf(record),
      );
      await refused(
        'UPDATE trade_payout_firsts SET take = 1, sats = 199951 $where',
        keyOf(record),
      );
      await refused(
        'UPDATE trade_payout_firsts SET robot_index = robot_index + 1, sats = 199951 $where',
        keyOf(record),
      );
      await database.customStatement(
        'INSERT OR REPLACE INTO trade_payout_firsts VALUES (?, ?, 0, 1)',
        [for (final variable in keyOf(record)) variable.value],
      );
      await database.customStatement(
        'INSERT INTO trade_payout_firsts VALUES (?, ?, 0, 5)',
        [for (final variable in keyOf(record)) variable.value],
      );
      expect(await keptOf(harness, record, 0), Sats.fromInt(199950));
      // A larger sum by an update of the same row: allowed, the only way it moves.
      await database.customStatement(
        'UPDATE trade_payout_firsts SET sats = 199951 $where',
        [for (final variable in keyOf(record)) variable.value],
      );
      expect(await keptOf(harness, record, 0), Sats.fromInt(199951));
    },
  );
}
