import 'package:drift/drift.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart'
    show RobosatsNetwork, WordsNoteCoordinator, WordsNoteLink;

import '../domain/p2p_failure.dart';
import '../domain/repositories/words_note_repository.dart';
import '../domain/robot_binding.dart';
import 'p2p_database.dart';

/// What this device read and wrote of the note of the words, in the feature's database (schema 12, #81).
///
/// Every statement commits on its own, synced to disk, before its future completes, but those of [restoreBinding], which commit together in the one transaction of the feature (security review of PR 350, R8): it returns only after the commit, and nothing is sent from inside it. A [P2pStorageFailure] for any [Exception] the database throws, or for a row this code never writes.
/// The triggers of `words_notes.drift` refuse, whatever the code, any delete, a second insert of a row (`INSERT OR REPLACE` included), a row moved, a key number lowered or cleared, and a time or the digest cleared.
/// It writes `robot_bindings` in one statement only, [_restoreSql], which binds a robot again from a link (step 5 of the design note, second half), for `WordsNoteBindings` and, a robot the note placed at several coordinators that one of them only knew, for `ReadRobotAtNamedCoordinatorsUsecase` (#349); it names `derived_garage_keys` only to find the links of a robot ([_namingSql]) and never names `trades`.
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

  static const String _allLinksSql =
      'SELECT network, key_ref, robot_index, handle, coordinator_alias, '
      'coordinator_hash, open, produced_binding, robot_unknown_at, '
      'closed_seen_at FROM words_note_links '
      'ORDER BY network, key_ref, robot_index, handle, coordinator_alias, '
      'coordinator_hash';

  /// The links that name one robot: `?1` its index, `?2` `x` and the first 16 characters of its key's fingerprint, `?3` that fingerprint, which an internal Garage Key activated on the link's network may have under the link's number.
  static const String _namingSql =
      'robot_index = ?1 AND (key_ref = ?2 OR key_ref IN (SELECT '
      'CAST(key_index AS TEXT) FROM derived_garage_keys '
      'WHERE derived_garage_keys.network = words_note_links.network '
      'AND derived_garage_keys.key_fingerprint = ?3))';

  static const String _linksNamingSql =
      'SELECT network, key_ref, robot_index, handle, coordinator_alias, '
      'coordinator_hash, open, produced_binding, robot_unknown_at, '
      'closed_seen_at FROM words_note_links WHERE $_namingSql '
      'ORDER BY network, key_ref, robot_index, handle, coordinator_alias, '
      'coordinator_hash';

  /// Binds a robot again from a link, only when its index has no binding on either network, with the provenance `acknowledged`; it returns the index only when it wrote the binding.
  static const String _restoreSql =
      'INSERT INTO robot_bindings (network, key_fingerprint, robot_index, '
      'coordinator_alias, coordinator_onion, coordinator_node_keys, '
      'coordinator_nostr_key, bound_at, provenance) '
      "VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'acknowledged') "
      'ON CONFLICT (key_fingerprint, robot_index) DO NOTHING '
      'RETURNING robot_index';

  /// The links of a robot with one tag marked as producing its binding, only while the robot has no binding, before [_restoreSql] writes it: `?1` to `?3` as in [_namingSql], `?4` the handle, `?5` the alias, `?6` the hash, `?7` the key's fingerprint again for the binding. Written out in full, so that the architecture test pins it as it is.
  ///
  /// So no crash leaves a binding written again without its mark: a mark without its binding changes nothing (a robot without a binding is read by no one, and the next pass writes the binding), while a binding without its mark would count as made here.
  static const String _producedSql =
      'UPDATE words_note_links SET produced_binding = 1 '
      'WHERE produced_binding = 0 AND handle = ?4 AND coordinator_alias = ?5 '
      'AND coordinator_hash = ?6 AND robot_index = ?1 AND (key_ref = ?2 '
      'OR key_ref IN (SELECT CAST(key_index AS TEXT) FROM derived_garage_keys '
      'WHERE derived_garage_keys.network = words_note_links.network '
      'AND derived_garage_keys.key_fingerprint = ?3)) '
      'AND NOT EXISTS (SELECT 1 FROM robot_bindings '
      'WHERE robot_bindings.key_fingerprint = ?7 '
      'AND robot_bindings.robot_index = ?1)';

  /// The time of a `RobotUnknown`, set once, on the links of a robot with one tag that produced its binding: `?4` the hash, `?5` the time.
  static const String _robotUnknownSql =
      'UPDATE words_note_links SET robot_unknown_at = ?5 '
      'WHERE produced_binding = 1 AND robot_unknown_at IS NULL '
      'AND coordinator_hash = ?4 AND $_namingSql';

  /// The time of a `RobotUnknown`, set once, on the links of a robot with one tag that produced no binding, while another coordinator the note named knew the robot (#349): `?4` the handle, `?5` the alias, `?6` the hash, `?7` the time. Only [restoreBinding] runs it, in the transaction that binds the robot at that other coordinator.
  static const String _setAsideSql =
      'UPDATE words_note_links SET robot_unknown_at = ?7 '
      'WHERE produced_binding = 0 AND robot_unknown_at IS NULL '
      'AND handle = ?4 AND coordinator_alias = ?5 AND coordinator_hash = ?6 '
      'AND $_namingSql';

  /// The time the robot was seen without an active order, set once, on the links of a robot with one tag: `?4` the hash, `?5` the time.
  static const String _seenClosedSql =
      'UPDATE words_note_links SET closed_seen_at = ?5 '
      'WHERE closed_seen_at IS NULL AND coordinator_hash = ?4 AND $_namingSql';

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

  @override
  Future<Result<List<StoredWordsNoteLink>, P2pFailure>> allLinks() =>
      _stored(_allLinksSql, const []);

  @override
  Future<Result<List<StoredWordsNoteLink>, P2pFailure>> linksNaming(
    RobotSlot robot,
  ) => _stored(_linksNamingSql, _naming(robot));

  @override
  Future<Result<bool, P2pFailure>> restoreBinding(
    RobotSlot robot,
    CoordinatorIdentity coordinator,
    WordsNoteCoordinator tag, {
    required DateTime at,
    Iterable<WordsNoteCoordinator> setAside = const [],
  }) async {
    final others = [...setAside];
    // The identity of the tag, on the robot's network, at a time the table holds, and no link set aside with that very tag, or nothing is written.
    if (coordinator.network != robot.network ||
        _tagOf(coordinator)?.hash != tag.hash ||
        !_isTime(at.millisecondsSinceEpoch) ||
        others.any((other) => other.hash == tag.hash)) {
      return const Err(P2pStorageFailure());
    }
    try {
      // One transaction around the three steps (security review of PR 350, R8, #352): a crash, a refusal or a binding written meanwhile leaves no mark without its binding, and no binding without its marks.
      return Ok(
        await _database.transaction(() async {
          // The other links of a robot the note placed at several coordinators, whose coordinators answered `RobotUnknown` (#349).
          for (final other in others) {
            await _database.customUpdate(
              _setAsideSql,
              variables: [
                ..._naming(robot),
                Variable.withString(other.handle),
                Variable.withString(other.alias),
                Variable.withString(other.hash),
                Variable.withInt(at.millisecondsSinceEpoch),
              ],
              updates: {_database.storedWordsNoteLinks},
              updateKind: UpdateKind.update,
            );
          }
          // The links of the tag marked, while the robot has no binding.
          await _database.customUpdate(
            _producedSql,
            variables: [
              ..._naming(robot),
              Variable.withString(tag.handle),
              Variable.withString(tag.alias),
              Variable.withString(tag.hash),
              Variable.withString(robot.keyFingerprint.hex),
            ],
            updates: {_database.storedWordsNoteLinks},
            updateKind: UpdateKind.update,
          );
          final written = await _database.customWriteReturning(
            _restoreSql,
            variables: [
              Variable.withString(_networkValue(robot.network)),
              Variable.withString(robot.keyFingerprint.hex),
              Variable.withInt(robot.accountIndex),
              Variable.withString(coordinator.alias),
              Variable.withString(coordinator.onion),
              Variable.withString(coordinator.nodeKeys.join(',')),
              Variable.withString(coordinator.nostrKey),
              Variable.withInt(at.millisecondsSinceEpoch),
            ],
            updates: {_database.robotBindings},
            updateKind: UpdateKind.insert,
          );
          // The statement returns the row only when it wrote it: bound already, to whatever coordinator, everything this transaction wrote is rolled back.
          if (written.isEmpty) throw const _BoundAlready();
          return true;
        }),
      );
    } on _BoundAlready {
      return const Ok(false);
    } on Exception {
      return const Err(P2pStorageFailure());
    }
  }

  @override
  Future<Result<void, P2pFailure>> recordRobotUnknown(
    RobotSlot robot,
    WordsNoteCoordinator tag, {
    required DateTime at,
  }) => _mark(_robotUnknownSql, robot, tag, at);

  @override
  Future<Result<void, P2pFailure>> recordSeenClosed(
    RobotSlot robot,
    WordsNoteCoordinator tag, {
    required DateTime at,
  }) => _mark(_seenClosedSql, robot, tag, at);

  Future<Result<void, P2pFailure>> _mark(
    String sql,
    RobotSlot robot,
    WordsNoteCoordinator tag,
    DateTime at,
  ) async {
    final time = at.millisecondsSinceEpoch;
    if (!_isTime(time)) return const Err(P2pStorageFailure());
    try {
      await _database.customUpdate(
        sql,
        variables: [
          ..._naming(robot),
          Variable.withString(tag.hash),
          Variable.withInt(time),
        ],
        updates: {_database.storedWordsNoteLinks},
        updateKind: UpdateKind.update,
      );
    } on Exception {
      return const Err(P2pStorageFailure());
    }
    return const Ok(null);
  }

  /// The links [sql] selects with [variables], each with what this device recorded of it.
  Future<Result<List<StoredWordsNoteLink>, P2pFailure>> _stored(
    String sql,
    List<Variable<Object>> variables,
  ) async {
    final List<QueryRow> rows;
    try {
      rows = await _database
          .customSelect(
            sql,
            variables: variables,
            readsFrom: {
              _database.storedWordsNoteLinks,
              _database.derivedGarageKeys,
            },
          )
          .get();
    } on Exception {
      return const Err(P2pStorageFailure());
    }
    final links = <StoredWordsNoteLink>[];
    for (final row in rows) {
      final read = _linkOf(row.data);
      final network = _networkFrom(row.data['network']);
      final restored = row.data['produced_binding'];
      final unknownAt = row.data['robot_unknown_at'];
      if (read == null ||
          network == null ||
          (restored != 0 && restored != 1) ||
          !_isTime(unknownAt)) {
        return const Err(P2pStorageFailure());
      }
      links.add(
        StoredWordsNoteLink(
          network,
          read.link,
          read.coordinator,
          restored: restored == 1,
          setAside: unknownAt != null,
          seenClosed: read.seenClosed,
        ),
      );
    }
    return Ok(links);
  }

  /// The three variables of [_namingSql] for [robot].
  static List<Variable<Object>> _naming(RobotSlot robot) => [
    Variable.withInt(robot.accountIndex),
    Variable.withString('x${robot.keyFingerprint.hex.substring(0, 16)}'),
    Variable.withString(robot.keyFingerprint.hex),
  ];

  /// The tag of [identity], or `null` for an alias the note cannot write.
  static WordsNoteCoordinator? _tagOf(CoordinatorIdentity identity) {
    try {
      return WordsNoteCoordinator.ofIdentity(
        network: identity.network,
        alias: identity.alias,
        onion: identity.onion,
        nodeKeys: identity.nodeKeys,
        nostrKey: identity.nostrKey,
      );
    } on ArgumentError {
      return null;
    }
  }

  /// The network a row stores, or `null` for a value this code never writes.
  static RobosatsNetwork? _networkFrom(Object? value) {
    for (final network in RobosatsNetwork.values) {
      if (_networkValue(network) == value) return network;
    }
    return null;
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

/// The binding of [WordsNoteRepositoryImpl.restoreBinding] was not written, the robot bound already: what the transaction wrote is rolled back.
final class _BoundAlready implements Exception {
  const _BoundAlready();
}

Future<int> lot25Mutant(P2pDatabase d) => d.customUpdate('DELETE FROM selected_garage_keys', updates: {d.selectedGarageKeys});
