import 'package:drift/drift.dart';
import 'package:primitives/primitives.dart';

import '../domain/p2p_failure.dart';
import '../domain/repositories/trade_payout_repository.dart';
import '../domain/robot_binding.dart';
import '../domain/trade/payout_trace.dart';
import '../domain/trade_record.dart';
import 'p2p_database.dart';

/// The payouts a buyer gave from this device, per trade and contract, in the feature's database (schema 9, #204), and the largest invoice the payout panel asked at 6 or 8 for each contract (schema 16, #285).
///
/// Each write is one statement, which SQLite runs atomically. The triggers of `trade_payouts.drift` refuse, whatever the code, any delete, a second insert of a trade's contract, a record of no open trade of a buyer or of a contract its trail is not at, the mark `unrecorded`, and any update that changes a record's trade or contract, turns it into a mark, or moves its time back.
/// This class is the only writer of the two tables, and opens no transaction. The triggers of `trade_payout_firsts.drift` refuse, whatever the code, any delete, an update that does not raise the sats, and a record of no open trade of a buyer or of a contract its trail is not at.
/// It returns no row of the database: the records only, and a [P2pStorageFailure] for any [Exception] the database throws; an [Error] is a bug (AGENTS.md, rule 11) and is not caught.
final class TradePayoutRepositoryImpl implements TradePayoutRepository {
  /// A later payout of a contract already recorded (or marked `unrecorded` by the step to schema 9): the row comes back only when this call wrote it.
  static const String _replaceSql =
      'UPDATE trade_payouts SET source = ?, kind = ?, submitted_at = ? '
      'WHERE key_fingerprint = ? AND robot_index = ? AND take = ? '
      'RETURNING robot_index';

  /// The first payout of a contract: a second insert writes nothing (the trigger `trade_payouts_inserted_once`), so the row comes back only when this call wrote it.
  static const String _insertSql =
      'INSERT INTO trade_payouts (key_fingerprint, robot_index, take, source, '
      'kind, submitted_at) VALUES (?, ?, ?, ?, ?, ?) '
      'RETURNING robot_index';

  static const String _traceSql =
      'SELECT source, kind, submitted_at FROM trade_payouts '
      'WHERE key_fingerprint = ? AND robot_index = ? AND take = ?';

  /// A larger first invoice of a contract already kept (schema 16, #285): the row comes back only when this call raised it.
  static const String _raiseFirstSql =
      'UPDATE trade_payout_firsts SET sats = ? '
      'WHERE key_fingerprint = ? AND robot_index = ? AND take = ? AND sats < ? '
      'RETURNING robot_index';

  /// The first invoice of a contract: a second insert writes nothing (the trigger `trade_payout_firsts_inserted_once`), so the row comes back only when this call wrote it.
  static const String _insertFirstSql =
      'INSERT INTO trade_payout_firsts (key_fingerprint, robot_index, take, '
      'sats) VALUES (?, ?, ?, ?) '
      'RETURNING robot_index';

  static const String _firstSql =
      'SELECT sats FROM trade_payout_firsts '
      'WHERE key_fingerprint = ? AND robot_index = ? AND take = ?';

  final P2pDatabase _database;

  const TradePayoutRepositoryImpl(this._database);

  @override
  Future<Result<PayoutTrace, P2pFailure>> traceOf(
    TradeRecord trade, {
    required int take,
  }) async {
    final List<QueryRow> rows;
    try {
      rows = await _database
          .customSelect(
            _traceSql,
            variables: [
              ..._robotVariables(trade.robot),
              Variable.withInt(take),
            ],
            readsFrom: {_database.storedTradePayouts},
          )
          .get();
    } on Exception {
      return const Err(P2pStorageFailure());
    }
    if (rows.isEmpty) return const Ok(PayoutNotGivenHere());
    final data = rows.single.data;
    final kind = PayoutTraceKind.values
        .where((value) => value.name == data['kind'])
        .firstOrNull;
    return switch ((data['source'], kind, data['submitted_at'])) {
      ('unrecorded', null, null) => const Ok(PayoutUnrecorded()),
      ('thisWallet', final kind?, final int at) => Ok(
        PayoutFromThisWallet(kind, _time(at)),
      ),
      ('pasted', final kind?, final int at) => Ok(
        PayoutPasted(kind, _time(at)),
      ),
      // A row this code never writes.
      _ => const Err(P2pStorageFailure()),
    };
  }

  @override
  Future<Result<bool, P2pFailure>> recordPayout(
    TradeRecord trade, {
    required int take,
    required PayoutTraceSource source,
    required PayoutTraceKind kind,
    required DateTime at,
  }) async {
    final values = [
      Variable.withString(source.name),
      Variable.withString(kind.name),
      Variable.withInt(at.toUtc().microsecondsSinceEpoch),
    ];
    final key = [..._robotVariables(trade.robot), Variable.withInt(take)];
    try {
      final replaced = await _database.customWriteReturning(
        _replaceSql,
        variables: [...values, ...key],
        updates: {_database.storedTradePayouts},
        updateKind: UpdateKind.update,
      );
      if (replaced.isNotEmpty) return const Ok(true);
      final inserted = await _database.customWriteReturning(
        _insertSql,
        variables: [...key, ...values],
        updates: {_database.storedTradePayouts},
        updateKind: UpdateKind.insert,
      );
      return Ok(inserted.isNotEmpty);
    } on Exception {
      // A closed trade, a seller's, or another contract than the trail's is refused by a trigger that aborts: nothing was written.
      return const Err(P2pStorageFailure());
    }
  }

  @override
  Future<Result<Sats?, P2pFailure>> firstAskedOf(
    TradeRecord trade, {
    required int take,
  }) async {
    final List<QueryRow> rows;
    try {
      rows = await _database
          .customSelect(
            _firstSql,
            variables: [
              ..._robotVariables(trade.robot),
              Variable.withInt(take),
            ],
            readsFrom: {_database.storedTradePayoutFirsts},
          )
          .get();
    } on Exception {
      return const Err(P2pStorageFailure());
    }
    if (rows.isEmpty) return const Ok(null);
    return switch (rows.single.data['sats']) {
      final int sats when sats > 0 => Ok(Sats.fromInt(sats)),
      // A row this code never writes.
      _ => const Err(P2pStorageFailure()),
    };
  }

  @override
  Future<Result<bool, P2pFailure>> keepFirstAsked(
    TradeRecord trade, {
    required int take,
    required Sats sats,
  }) async {
    // The database's bounds (`trade_payout_firsts`): a sum outside them is never one the panel asks, and is refused before anything is written.
    if (sats.value < BigInt.one || sats.value > _maxSats) {
      return const Err(P2pStorageFailure());
    }
    final amount = Variable.withInt(sats.value.toInt());
    final key = [..._robotVariables(trade.robot), Variable.withInt(take)];
    try {
      // The insert first, then the raise: each statement is atomic, and the raise of every call runs once a row exists, so that two calls of the same contract in flight at once keep the larger whatever their order (security review of PR 420, finding 1; the raise first let the first insert win over a larger sum).
      final inserted = await _database.customWriteReturning(
        _insertFirstSql,
        variables: [...key, amount],
        updates: {_database.storedTradePayoutFirsts},
        updateKind: UpdateKind.insert,
      );
      final raised = await _database.customWriteReturning(
        _raiseFirstSql,
        variables: [amount, ...key, amount],
        updates: {_database.storedTradePayoutFirsts},
        updateKind: UpdateKind.update,
      );
      return Ok(inserted.isNotEmpty || raised.isNotEmpty);
    } on Exception {
      // A closed trade, a seller's, or another contract than the trail's is refused by a trigger that aborts: nothing was written.
      return const Err(P2pStorageFailure());
    }
  }

  /// The most sats the table keeps: 21 million bitcoins.
  static final BigInt _maxSats = BigInt.from(2100000000000000);

  static DateTime _time(int micros) =>
      DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: true);

  /// The robot's key fingerprint and index, as the tables key a trade.
  static List<Variable<Object>> _robotVariables(RobotSlot robot) => [
    Variable.withString(robot.keyFingerprint.hex),
    Variable.withInt(robot.accountIndex),
  ];
}
