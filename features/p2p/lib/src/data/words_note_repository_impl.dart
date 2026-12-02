import 'package:drift/drift.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart'
    show RobosatsNetwork, WordsNoteCoordinator, WordsNoteLink;

import '../domain/p2p_failure.dart';
import '../domain/repositories/words_note_repository.dart';
import 'p2p_database.dart';

/// What this device read and wrote of the note of the words, in the feature's database (schema 12, #81).
///
/// Every statement commits on its own, synced to disk, before its future completes; no transaction is opened (none in the feature). A [P2pStorageFailure] for any [Exception] the database throws, or for a row this code never writes.
/// The triggers of `words_notes.drift` refuse, whatever the code, any delete, a second insert of a row (`INSERT OR REPLACE` included), a row moved, a key number lowered or cleared, and a time or the digest cleared.
/// It never touches `robot_bindings`: the links read are kept apart, and bind nothing in this step.
final class WordsNoteRepositoryImpl implements WordsNoteRepository {
  /// The row of a network made when missing; when it exists, `words_note_readings_inserted_once` makes it write nothing.
  static const String _ensureSql =
      'INSERT INTO words_note_readings (network) VALUES (?)';

  static const String _standingSql =
      'SELECT read_at, full_read_at, key_index, deposited_at, deposit_digest '
      'FROM words_note_readings WHERE network = ?';

  /// The key number raised when the new one is above, never lowered.
  static const String _keyIndexSql =
      'UPDATE words_note_readings SET key_index = '
      'CASE WHEN key_index IS NULL THEN ?1 ELSE max(key_index, ?1) END '
      'WHERE network = ?2';

  /// T, and the time of the last full reading when the reading was full.
  static const String _readingSql =
      'UPDATE words_note_readings SET read_at = ?1, '
      'full_read_at = CASE WHEN ?2 = 1 THEN ?1 ELSE full_read_at END '
      'WHERE network = ?3';

  static const String _depositSql =
      'UPDATE words_note_readings SET deposited_at = ?1, deposit_digest = ?2 '
      'WHERE network = ?3';

  /// The start of an insert of links, followed by as many rows of [_linkRow] as one statement takes.
  static const String _insertLinksSql =
      'INSERT INTO words_note_links (network, key_ref, robot_index, handle, '
      'coordinator_alias, coordinator_hash, open, produced_binding, '
      'robot_unknown_at, closed_seen_at) VALUES ';
  static const String _linkRow = '(?, ?, ?, ?, ?, ?, ?, 0, NULL, NULL)';

  /// The mark `open` set on a link read again as open; never cleared here.
  static const String _openSql =
      'UPDATE words_note_links SET open = 1 WHERE open = 0 AND network = ? '
      'AND key_ref = ? AND robot_index = ? AND handle = ? '
      'AND coordinator_alias = ? AND coordinator_hash = ?';

  static const String _linksSql =
      'SELECT key_ref, robot_index, handle, coordinator_alias, '
      'coordinator_hash, open, closed_seen_at FROM words_note_links '
      'WHERE network = ?';

  /// How many links one insert writes: seven variables each, well under SQLite's bound.
  static const int _linksPerStatement = 500;

  final P2pDatabase _database;

  const WordsNoteRepositoryImpl(this._database);

  @override
  Future<Result<WordsNoteStanding, P2pFailure>> standingOf(
    RobosatsNetwork network,
  ) async {
    final QueryRow? row;
    try {
      row = await _database
          .customSelect(
            _standingSql,
            variables: [Variable.withString(_networkValue(network))],
            readsFrom: {_database.storedWordsNoteReadings},
          )
          .getSingleOrNull();
    } on Exception {
      return const Err(P2pStorageFailure());
    }
    if (row == null) return const Ok(WordsNoteStanding());
    final readAt = row.data['read_at'];
    final fullReadAt = row.data['full_read_at'];
    final keyIndex = row.data['key_index'];
    final depositedAt = row.data['deposited_at'];
    final digest = row.data['deposit_digest'];
    if (!_isTime(readAt) ||
        !_isTime(fullReadAt) ||
        !_isTime(depositedAt) ||
        (keyIndex != null && !_isIndex(keyIndex)) ||
        (digest != null && digest is! String)) {
      return const Err(P2pStorageFailure());
    }
    return Ok(
      WordsNoteStanding(
        readAt: _timeOf(readAt),
        fullReadAt: _timeOf(fullReadAt),
        keyIndex: keyIndex as int?,
        depositedAt: _timeOf(depositedAt),
        depositDigest: digest as String?,
      ),
    );
  }

  @override
  Future<Result<void, P2pFailure>> recordLinks(
    RobosatsNetwork network,
    Iterable<WordsNoteLinkRead> links,
  ) async {
    // One row per link and identity, open when one of the notes says so.
    final marks = <_RowOf, bool>{};
    for (final link in links) {
      final row = _RowOf(link);
      marks[row.withoutMark] = (marks[row.withoutMark] ?? false) || row.open;
    }
    final rows = [
      for (final MapEntry(key: row, value: open) in marks.entries)
        open ? row.opened : row,
    ];
    if (rows.isEmpty) return const Ok(null);
    final List<WordsNoteLinkRead> known;
    switch (await linksOf(network)) {
      case Ok(:final value):
        known = value;
      case Err(:final failure):
        return Err(failure);
    }
    final open = {
      for (final link in known)
        if (link.link.open) _RowOf(link).withoutMark,
    };
    final stored = {for (final link in known) _RowOf(link).withoutMark};
    final fresh = [
      for (final row in rows)
        if (!stored.contains(row.withoutMark)) row,
    ];
    final reopened = [
      for (final row in rows)
        if (row.open &&
            stored.contains(row.withoutMark) &&
            !open.contains(row.withoutMark))
          row,
    ];
    final value = _networkValue(network);
    try {
      for (var start = 0; start < fresh.length; start += _linksPerStatement) {
        final chunk = fresh.skip(start).take(_linksPerStatement).toList();
        await _database.customInsert(
          '$_insertLinksSql${List.filled(chunk.length, _linkRow).join(', ')}',
          variables: [
            for (final row in chunk) ...[
              Variable.withString(value),
              ...row.variables,
              Variable.withInt(row.open ? 1 : 0),
            ],
          ],
          updates: {_database.storedWordsNoteLinks},
        );
      }
      for (final row in reopened) {
        await _database.customUpdate(
          _openSql,
          variables: [Variable.withString(value), ...row.variables],
          updates: {_database.storedWordsNoteLinks},
          updateKind: UpdateKind.update,
        );
      }
    } on Exception {
      return const Err(P2pStorageFailure());
    }
    return const Ok(null);
  }

  @override
  Future<Result<void, P2pFailure>> recordKeyIndex(
    RobosatsNetwork network,
    int index,
  ) async {
    if (!_isIndex(index)) return const Err(P2pStorageFailure());
    return _update(network, _keyIndexSql, [
      Variable.withInt(index),
      Variable.withString(_networkValue(network)),
    ]);
  }

  @override
  Future<Result<void, P2pFailure>> recordReading(
    RobosatsNetwork network, {
    required DateTime at,
    required bool full,
  }) => _update(network, _readingSql, [
    Variable.withInt(at.millisecondsSinceEpoch),
    Variable.withInt(full ? 1 : 0),
    Variable.withString(_networkValue(network)),
  ]);

  @override
  Future<Result<void, P2pFailure>> recordDeposit(
    RobosatsNetwork network, {
    required DateTime at,
    required String digest,
  }) => _update(network, _depositSql, [
    Variable.withInt(at.millisecondsSinceEpoch),
    Variable.withString(digest),
    Variable.withString(_networkValue(network)),
  ]);

  @override
  Future<Result<List<WordsNoteLinkRead>, P2pFailure>> linksOf(
    RobosatsNetwork network,
  ) async {
    final List<QueryRow> rows;
    try {
      rows = await _database
          .customSelect(
            _linksSql,
            variables: [Variable.withString(_networkValue(network))],
            readsFrom: {_database.storedWordsNoteLinks},
          )
          .get();
    } on Exception {
      return const Err(P2pStorageFailure());
    }
    final links = <WordsNoteLinkRead>[];
    for (final row in rows) {
      final link = _linkOf(row.data);
      if (link == null) return const Err(P2pStorageFailure());
      links.add(link);
    }
    return Ok(links);
  }

  /// The row of [network] made when missing, then [sql] run over it.
  Future<Result<void, P2pFailure>> _update(
    RobosatsNetwork network,
    String sql,
    List<Variable<Object>> variables,
  ) async {
    try {
      await _database.customInsert(
        _ensureSql,
        variables: [Variable.withString(_networkValue(network))],
        updates: {_database.storedWordsNoteReadings},
      );
      await _database.customUpdate(
        sql,
        variables: variables,
        updates: {_database.storedWordsNoteReadings},
        updateKind: UpdateKind.update,
      );
    } on Exception {
      return const Err(P2pStorageFailure());
    }
    return const Ok(null);
  }

  /// The link the columns of a row of `words_note_links` make, or `null` for a value this code never writes.
  static WordsNoteLinkRead? _linkOf(Map<String, Object?> data) {
    final key = data['key_ref'];
    final robot = data['robot_index'];
    final handle = data['handle'];
    final alias = data['coordinator_alias'];
    final hash = data['coordinator_hash'];
    final open = data['open'];
    final closedSeen = data['closed_seen_at'];
    if (key is! String ||
        robot is! int ||
        handle is! String ||
        alias is! String ||
        hash is! String ||
        (open != 0 && open != 1) ||
        !_isTime(closedSeen)) {
      return null;
    }
    try {
      final link = WordsNoteLink(
        key: key,
        robot: robot,
        handle: handle,
        open: open == 1,
      );
      final seenClosed = closedSeen != null;
      if (alias.isEmpty && hash.isEmpty) {
        return WordsNoteLinkRead(link, null, seenClosed: seenClosed);
      }
      final coordinator = WordsNoteCoordinator(alias: alias, hash: hash);
      if (coordinator.handle != handle) return null;
      return WordsNoteLinkRead(link, coordinator, seenClosed: seenClosed);
    } on ArgumentError {
      return null;
    }
  }

  static bool _isTime(Object? value) =>
      value == null ||
      (value is int && value >= 0 && value <= 8640000000000000);

  static DateTime? _timeOf(Object? value) => value is int
      ? DateTime.fromMillisecondsSinceEpoch(value, isUtc: true)
      : null;

  static bool _isIndex(Object? value) =>
      value is int && value >= 0 && value <= 0x7fffffff;

  static String _networkValue(RobosatsNetwork network) => switch (network) {
    RobosatsNetwork.mainnet => 'mainnet',
    RobosatsNetwork.testnet => 'testnet',
  };
}

/// One row of `words_note_links` to write: its columns but the network, the mark and what later steps record.
final class _RowOf {
  final String key;
  final int robot;
  final String handle;
  final String alias;
  final String hash;
  final bool open;

  _RowOf(WordsNoteLinkRead read)
    : key = read.link.key,
      robot = read.link.robot,
      handle = read.link.handle,
      alias = read.coordinator?.alias ?? '',
      hash = read.coordinator?.hash ?? '',
      open = read.link.open;

  const _RowOf._(
    this.key,
    this.robot,
    this.handle,
    this.alias,
    this.hash,
    this.open,
  );

  /// The same row, not open: what identifies it.
  _RowOf get withoutMark => _RowOf._(key, robot, handle, alias, hash, false);

  /// The same row, open.
  _RowOf get opened => _RowOf._(key, robot, handle, alias, hash, true);

  List<Variable<Object>> get variables => [
    Variable.withString(key),
    Variable.withInt(robot),
    Variable.withString(handle),
    Variable.withString(alias),
    Variable.withString(hash),
  ];

  @override
  bool operator ==(Object other) =>
      other is _RowOf &&
      other.key == key &&
      other.robot == robot &&
      other.handle == handle &&
      other.alias == alias &&
      other.hash == hash &&
      other.open == open;

  @override
  int get hashCode => Object.hash(key, robot, handle, alias, hash, open);
}
