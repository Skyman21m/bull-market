import 'dart:async';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/domain/found_order.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/order_history.dart';
import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:p2p/src/domain/repositories/trade_record_repository.dart';
import 'package:p2p/src/domain/repositories/words_note_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/robot_request_limiter.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/domain/words_note_links.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:test/test.dart';

import 'support/note_relays.dart';
import 'support/robot_coordinators.dart';
import 'support/words_note_device.dart';

/// The history after a restore (#365, decided on 2026-12-06): the background pass of the note of the words (`WordsNoteBindings`) reads each robot the note bound again at the coordinator of its binding, then its last order, and records an order at an end that leaves nothing due as the sheet of a found order records it (#354), with no tap; on the feature's real database, repositories, robot use cases and read of a found order (`RecoverTradeUsecase`), against coordinators played in memory (`FakeRobotCoordinators`, never a real one), whose requests are counted per coordinator, robot and kind.
///
/// Keys: fixed test bytes standing for internal Garage Key 0 of the words, never a wallet's.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  const network = RobosatsNetwork.mainnet;
  final now = DateTime.utc(2026, 12, 6, 3);

  GarageKey keyOf(int first) => switch (GarageKey.fromBytes(
    Uint8List.fromList(List<int>.generate(32, (i) => i + first)),
  )) {
    Ok(:final value) => value,
    Err(:final failure) => throw StateError('$failure'),
  };
  // Fixed test bytes 0x01 to 0x20, standing for internal Garage Key 0; 0x41 to 0x60, for the external key.
  final internalKey = NetworkGarageKey(network, keyOf(1));
  final externalKey = NetworkGarageKey(network, keyOf(0x41));

  NetworkRobot robotAt(int index) =>
      switch (internalKey.firstUsableRobot(index)) {
        Ok(:final value) when value.accountIndex == index => value,
        _ => throw StateError('no robot $index'),
      };

  CoordinatorIdentity identityOf(String alias) =>
      CoordinatorIdentity.of(
        Federation.robosats.byAlias(alias) ?? (throw StateError(alias)),
        network,
      ) ??
      (throw StateError('no onion'));
  WordsNoteCoordinator tag(String alias) =>
      WordsNoteLinks.tagOf(identityOf(alias)) ?? (throw StateError('no tag'));
  String hostOf(String alias) => FakeRobotCoordinators.hostOf(alias, network);

  // The robots of the test: 1 to 8 of internal Garage Key 0; robot 9 is the other side of every order.
  const indexes = [1, 2, 3, 4, 5, 6, 7, 8];
  late Map<RobotHashId, RobotPgpKey> pairs;
  setUpAll(() {
    // The pairs the coordinators keep, made once: one S2K of 32 MiB each.
    pairs = {
      for (final index in indexes)
        robotAt(index).identity.hashId: pairOf(robotAt(index).identity),
    };
  });

  late FakeRobotCoordinators coordinators;
  late FakeNoteRelays relays;
  final databases = <P2pDatabase>[];

  setUp(() {
    coordinators = FakeRobotCoordinators([
      for (var i = 0; i < 10; i++) robotAt(i).identity,
    ]);
    relays = FakeNoteRelays();
  });

  tearDown(() async {
    for (final database in databases) {
      await database.close();
    }
    databases.clear();
  });

  P2pDatabase newDatabase() {
    final database = P2pDatabase.forTesting(NativeDatabase.memory());
    databases.add(database);
    return database;
  }

  /// One run of the app over [database]: a new device, its memory of the run empty, the waits it asks for recorded in [waits].
  WordsNoteDevice run(
    P2pDatabase database, {
    List<Duration>? waits,
    Future<void> Function(Duration)? delay,
    DateTime Function()? clock,
    TradeRecordRepository Function(TradeRecordRepository records)?
    recoverRecords,
  }) => WordsNoteDevice(
    database,
    coordinators,
    relays,
    pairs,
    () => throw StateError('no note read here'),
    now: clock ?? () => now,
    recoverRecords: recoverRecords,
    internalKey: internalKey,
    externalKey: externalKey,
    delay:
        delay ??
        (wait) async {
          waits?.add(wait);
        },
  );

  /// [index] kept by [alias], as after its first contact there from another installation, with [fields] in every answer.
  void keptBy(
    int index,
    String alias, [
    Map<String, Object?> fields = const {},
  ]) {
    final robot = robotAt(index);
    coordinators.keepFor(
      robot.identity,
      alias,
      network,
      pairs[robot.identity.hashId] ?? (throw StateError('no pair')),
    );
    coordinators.fields[robot.identity.sessionKey] = fields;
  }

  /// [alias] answers the read of order [id] with [body] and [status].
  void answer(String alias, int id, Object body, {int status = 200}) =>
      coordinators.orders[(hostOf(alias), id)] = (status, body);

  /// What each coordinator received, by alias, in order: `r<n>` for a read of robot n, `o<n>` for a read of an order by robot n; each with the robot's short header (no key) and never a first contact.
  Map<String, List<String>> received() {
    final names = {
      for (var i = 0; i < 10; i++) robotAt(i).identity.sessionKey: '$i',
    };
    final byHost = {
      for (final listed in Federation.robosats.on(network))
        hostOf(listed.shortAlias): listed.shortAlias,
    };
    final sent = <String, List<String>>{};
    for (final request in coordinators.requests) {
      expect(
        request.headers['Authorization']?.split(' | '),
        hasLength(1),
        reason: 'the short header only',
      );
      expect(request.method, CoordinatorHttpMethod.get);
      final kind = request.url.path == '/api/order/' ? 'o' : 'r';
      sent
          .putIfAbsent(byHost[request.url.host] ?? '?', () => [])
          .add('$kind${names[request.robot] ?? '?'}');
    }
    expect(coordinators.firstContacts, isEmpty);
    return sent;
  }

  /// The links of a note the first installation wrote, each robot at its coordinator, kept on [phone] as a reading keeps them.
  Future<void> links(
    WordsNoteDevice phone,
    Map<int, String> robots, {
    Set<int> open = const {},
  }) => phone.recordLinks([
    for (final MapEntry(key: index, value: alias) in robots.entries)
      WordsNoteLinkRead(
        WordsNoteLink(
          key: '0',
          robot: index,
          handle: tag(alias).handle,
          open: open.contains(index),
        ),
        tag(alias),
      ),
  ]);

  /// One pass of the links on [phone]: the robots bound again, then the background reads, to their end.
  Future<void> pass(WordsNoteDevice phone) async {
    await phone.bindings.linksRead(network);
    await phone.bindings.backgroundReads();
  }

  /// The rows of the trades, as (robot, order, role, origin, closed, end).
  Future<List<(int, int?, String, String, bool, String?)>> trades(
    P2pDatabase database,
  ) async => [
    for (final row
        in await database
            .customSelect(
              'SELECT robot_index, order_id, role, origin, closed_at, found_end '
              'FROM trades ORDER BY robot_index',
            )
            .get())
      (
        row.read<int>('robot_index'),
        row.read<int?>('order_id'),
        row.read<String>('role'),
        row.read<String>('origin'),
        row.read<int?>('closed_at') != null,
        row.read<String?>('found_end'),
      ),
  ];

  /// How many rows the tables a found order never writes hold: no terms, trail, payment, payout, nor terms of a take-over.
  Future<int> elsewhere(P2pDatabase database) async {
    var count = 0;
    for (final table in [
      'trade_terms',
      'trade_trails',
      'maker_terms',
      'trade_payments',
      'trade_payouts',
      'found_terms',
    ]) {
      count +=
          (await database
                  .customSelect('SELECT COUNT(*) AS n FROM $table')
                  .getSingle())
              .read<int>('n');
    }
    return count;
  }

  /// The robots seen without an active order, by index.
  Future<Set<int>> seenClosed(WordsNoteDevice phone) async => {
    for (final row in await phone.links())
      if (row.seenClosed) row.link.robot,
  };

  /// The robots whose binding was set aside after a `RobotUnknown`, by index.
  Future<Set<int>> setAside(WordsNoteDevice phone) async => {
    for (final row in await phone.links())
      if (row.setAside) row.link.robot,
  };

  /// The history's lines, newest first, as (robot, order, end).
  Future<List<(int, int, OrderEnd)>> history(WordsNoteDevice phone) async {
    final closed = switch (await phone.records
        .watchClosedTrades(network)
        .first) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    };
    return [
      for (final line in OrderHistory.of(closed))
        (line.record.robot.accountIndex, line.record.orderId, line.end),
    ];
  }

  test(
    'a restore of robots with mixed ends: each read at the coordinator of its binding, its last order after it, the ended orders in the history with no tap, once, in the order of their robots',
    () async {
      final database = newDatabase();
      final waits = <Duration>[];
      final phone = run(database, waits: waits);
      await phone.withInternalKey();
      // 1: taker who bought, 14; 2: maker who sold, 5, at lake; 3: no last order; 4: forgotten by temple; 5: cancelled; 6: an active order; 7: taker, 13 (still paying the buyer); 8: maker, 18 (the taker lost the dispute).
      keptBy(1, 'temple', {'last_order_id': 191});
      keptBy(2, 'lake', {'last_order_id': 102});
      keptBy(3, 'temple');
      keptBy(5, 'temple', {'last_order_id': 105});
      keptBy(6, 'temple', {'active_order_id': 106});
      keptBy(7, 'temple', {'last_order_id': 107});
      keptBy(8, 'temple', {'last_order_id': 108});
      answer(
        'temple',
        191,
        foundOrderOf(robotAt(1), robotAt(9), id: 191, status: 14),
      );
      answer(
        'lake',
        102,
        foundOrderOf(robotAt(2), robotAt(9), id: 102, status: 5, maker: true),
      );
      answer('temple', 105, {
        'error_code': 1043,
        'bad_request': 'This order has been cancelled',
      }, status: 400);
      answer(
        'temple',
        107,
        foundOrderOf(robotAt(7), robotAt(9), id: 107, status: 13),
      );
      answer(
        'temple',
        108,
        foundOrderOf(robotAt(8), robotAt(9), id: 108, status: 18, maker: true),
      );
      await links(
        phone,
        {
          1: 'temple',
          2: 'lake',
          3: 'temple',
          4: 'temple',
          5: 'temple',
          6: 'temple',
          7: 'temple',
          8: 'temple',
        },
        open: {6},
      );

      await pass(phone);

      final sent = received();
      // One read of each robot, at its coordinator only; one read of its last order right after, at the same coordinator, only without an active order and with a last order.
      expect(sent.keys.toSet(), {'temple', 'lake'});
      expect(sent['lake'], ['r2', 'o2']);
      final atTemple = sent['temple'] ?? const [];
      expect(atTemple..sort(), [
        'o1',
        'o5',
        'o7',
        'o8',
        'r1',
        'r3',
        'r4',
        'r5',
        'r6',
        'r7',
        'r8',
      ]);
      final order = [
        for (final request in coordinators.requests)
          (request.url.path == '/api/order/', request.robot),
      ];
      for (var i = 0; i < order.length; i++) {
        if (order[i].$1) {
          expect(order[i - 1], (false, order[i].$2), reason: 'right after');
        }
      }
      // A wait drawn before each robot (8), none between a robot and its order.
      expect(waits, hasLength(8));
      expect(
        waits,
        everyElement(greaterThanOrEqualTo(const Duration(seconds: 20))),
      );
      expect(await trades(database), [
        (1, 191, 'buyer', 'recovered', true, 'succeeded'),
        (2, 102, 'seller', 'recovered', true, 'expired'),
        (8, 108, 'seller', 'recovered', true, 'takerLostDispute'),
      ]);
      expect(await elsewhere(database), 0);
      // One moment for the pass: the lines in the order of their robots, the newest robot first, whatever their order numbers.
      expect(await history(phone), [
        (8, 108, OrderEnd.dispute),
        (2, 102, OrderEnd.expired),
        (1, 191, OrderEnd.traded),
      ]);
      // Seen closed once nothing is left to read: never the active order, nor the order still in progress, nor the robot forgotten (set aside).
      expect(await seenClosed(phone), {1, 2, 3, 5, 8});
      expect(await setAside(phone), {4});

      // The next run reads again only the robot with an active order and the one whose order is still in progress, with its order.
      coordinators.requests.clear();
      final next = run(database);
      await pass(next);
      expect(received(), {
        'temple': unorderedEquals(['r6', 'r7', 'o7']),
      });
      expect(await trades(database), hasLength(3));
    },
  );

  test(
    'a robot that is the taker of an order still in progress is never taken over in the background: nothing recorded, nothing paid, read again at the next run',
    () async {
      final database = newDatabase();
      final phone = run(database);
      await phone.withInternalKey();
      keptBy(1, 'temple', {'last_order_id': 201});
      answer(
        'temple',
        201,
        foundOrderOf(robotAt(1), robotAt(9), id: 201, status: 9),
      );
      await links(phone, {1: 'temple'}, open: {1});

      await pass(phone);

      expect(received(), {
        'temple': ['r1', 'o1'],
      });
      expect(await trades(database), isEmpty);
      expect(await elsewhere(database), 0);
      expect(await seenClosed(phone), isEmpty);
    },
  );

  test(
    'a coordinator that stays silent: nothing written, not even seen closed; the next run reads the robot again and records its order once',
    () async {
      final database = newDatabase();
      final phone = run(database);
      await phone.withInternalKey();
      keptBy(1, 'temple', {'last_order_id': 301});
      answer(
        'temple',
        301,
        foundOrderOf(robotAt(1), robotAt(9), id: 301, status: 14),
      );
      await links(phone, {1: 'temple'});
      coordinators.script.add(RobotReply.unreachable);

      await pass(phone);

      expect(received(), {
        'temple': ['r1'],
      });
      expect(await trades(database), isEmpty);
      expect(await seenClosed(phone), isEmpty);

      coordinators.requests.clear();
      await pass(run(database));
      expect(received(), {
        'temple': ['r1', 'o1'],
      });
      expect(await trades(database), [
        (1, 301, 'buyer', 'recovered', true, 'succeeded'),
      ]);
      expect(await seenClosed(phone), {1});

      coordinators.requests.clear();
      await pass(run(database));
      expect(received(), isEmpty);
    },
  );

  test(
    'the read of the last order fails: the robot is not seen closed, and the next run reads it again, with its order, recorded once',
    () async {
      final database = newDatabase();
      final phone = run(database);
      await phone.withInternalKey();
      keptBy(1, 'temple', {'last_order_id': 401});
      answer(
        'temple',
        401,
        foundOrderOf(robotAt(1), robotAt(9), id: 401, status: 14),
      );
      await links(phone, {1: 'temple'});
      coordinators.orderScript.add(RobotReply.unreachable);

      await pass(phone);

      expect(received(), {
        'temple': ['r1', 'o1'],
      });
      expect(await trades(database), isEmpty);
      expect(await seenClosed(phone), isEmpty);

      coordinators.requests.clear();
      await pass(run(database));
      expect(received(), {
        'temple': ['r1', 'o1'],
      });
      expect(await trades(database), hasLength(1));
      expect(await seenClosed(phone), {1});
    },
  );

  test(
    'the app closed between the read of the robot and the read of its order: the robot is read again at the next run, its order recorded once, never twice',
    () async {
      final database = newDatabase();
      final first = run(database);
      await first.withInternalKey();
      keptBy(1, 'temple', {'last_order_id': 501});
      answer(
        'temple',
        501,
        foundOrderOf(robotAt(1), robotAt(9), id: 501, status: 14),
      );
      await links(first, {1: 'temple'});
      final never = Completer<void>();
      coordinators.holdOrders = never;

      await first.bindings.linksRead(network);
      // The read of the order left and never gets its answer: the app is gone.
      while (coordinators.orderReads.isEmpty) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(await trades(database), isEmpty);
      expect(await seenClosed(first), isEmpty);

      coordinators
        ..holdOrders = null
        ..requests.clear();
      final second = run(database);
      await pass(second);
      expect(received(), {
        'temple': ['r1', 'o1'],
      });
      expect(await trades(database), [
        (1, 501, 'buyer', 'recovered', true, 'succeeded'),
      ]);

      // The first run's answer, should it ever come, writes nothing more.
      never.complete();
      await first.bindings.backgroundReads();
      expect(await trades(database), hasLength(1));
      coordinators.requests.clear();
      await pass(run(database));
      expect(received(), isEmpty);
    },
  );

  test(
    'a robot whose order its sheet recorded is never read in the background, even when the sheet recorded it after the pass chose the robot',
    () async {
      final database = newDatabase();
      final gate = Completer<void>();
      final phone = run(database, delay: (_) => gate.future);
      await phone.withInternalKey();
      keptBy(1, 'temple', {'last_order_id': 601});
      keptBy(2, 'temple', {'last_order_id': 602});
      answer(
        'temple',
        601,
        foundOrderOf(robotAt(1), robotAt(9), id: 601, status: 14),
      );
      answer(
        'temple',
        602,
        foundOrderOf(robotAt(2), robotAt(9), id: 602, status: 14),
      );
      await links(phone, {1: 'temple', 2: 'temple'});

      // The pass chooses both robots, then waits.
      await phone.bindings.linksRead(network);
      // Meanwhile, « Last order #601 » of robot 1 opens its sheet, which records the order.
      expect(
        await phone.recover.read(
          robotAt(1).slot,
          601,
          owner: RobotCallOwner(),
          stillShown: () => true,
        ),
        isA<FoundOrderShown>().having(
          (read) => read.recorded,
          'recorded',
          isNotNull,
        ),
      );
      coordinators.requests.clear();
      gate.complete();
      await phone.bindings.backgroundReads();

      expect(received(), {
        'temple': ['r2', 'o2'],
      });
      expect(await trades(database), [
        (1, 601, 'buyer', 'recovered', true, 'succeeded'),
        (2, 602, 'buyer', 'recovered', true, 'succeeded'),
      ]);
      // And the next run reads neither.
      coordinators.requests.clear();
      await pass(run(database));
      expect(received(), isEmpty);
    },
  );

  test('two passes in the same run read each robot once', () async {
    final database = newDatabase();
    final gate = Completer<void>();
    final phone = run(database, delay: (_) => gate.future);
    await phone.withInternalKey();
    keptBy(1, 'temple', {'last_order_id': 701});
    answer(
      'temple',
      701,
      foundOrderOf(robotAt(1), robotAt(9), id: 701, status: 13),
    );
    await links(phone, {1: 'temple'});

    await phone.bindings.linksRead(network);
    await phone.bindings.linksRead(network);
    gate.complete();
    await phone.bindings.backgroundReads();
    // A third pass after the first ended: the robot, still in progress, waits for the next run.
    await pass(phone);

    expect(received(), {
      'temple': ['r1', 'o1'],
    });
  });

  test(
    'an answer about another order than the one the robot\'s read named, or an order the robot takes no part in: nothing recorded, the robot not seen closed, read again at each run (review of PR 370, C1)',
    () async {
      final database = newDatabase();
      final phone = run(database);
      await phone.withInternalKey();
      keptBy(1, 'temple', {'last_order_id': 801});
      keptBy(2, 'temple', {'last_order_id': 802});
      // Temple answers 801 with order 899, and 802 with an order robot 2 is no participant of.
      answer(
        'temple',
        801,
        foundOrderOf(robotAt(1), robotAt(9), id: 899, status: 14),
      );
      answer(
        'temple',
        802,
        foundOrderOf(robotAt(2), robotAt(9), id: 802, status: 14)
          ..['is_participant'] = false
          ..['is_maker'] = false
          ..['is_taker'] = false,
      );
      await links(phone, {1: 'temple', 2: 'temple'});

      await pass(phone);

      expect(received(), {
        'temple': unorderedEquals(['r1', 'o1', 'r2', 'o2']),
      });
      expect(await trades(database), isEmpty);
      // The package refuses both answers: nothing is dealt with, so neither robot is seen closed, and the next run reads both again, two requests each.
      expect(await seenClosed(phone), isEmpty);
      coordinators.requests.clear();
      await pass(run(database));
      expect(received(), {
        'temple': unorderedEquals(['r1', 'o1', 'r2', 'o2']),
      });
      expect(await trades(database), isEmpty);
    },
  );

  test(
    'a record refused: the robot is not seen closed, and the next run reads it again and records its order (review of PR 370, R1)',
    () async {
      final database = newDatabase();
      final phone = run(
        database,
        recoverRecords: (records) => _RefusingRecords(records),
      );
      await phone.withInternalKey();
      keptBy(1, 'temple', {'last_order_id': 1001});
      answer(
        'temple',
        1001,
        foundOrderOf(robotAt(1), robotAt(9), id: 1001, status: 14),
      );
      await links(phone, {1: 'temple'});

      await pass(phone);

      expect(received(), {
        'temple': ['r1', 'o1'],
      });
      expect(await trades(database), isEmpty);
      expect(await seenClosed(phone), isEmpty);

      coordinators.requests.clear();
      await pass(run(database));
      expect(received(), {
        'temple': ['r1', 'o1'],
      });
      expect(await trades(database), [
        (1, 1001, 'buyer', 'recovered', true, 'succeeded'),
      ]);
      expect(await seenClosed(phone), {1});
    },
  );

  test(
    'a clock that runs during a pass: every order the pass records takes the moment it began, and the history keeps the order of the robots (review of PR 370, R1)',
    () async {
      final database = newDatabase();
      var time = now;
      // Each reading of the clock a second later than the one before.
      DateTime clock() => time = time.add(const Duration(seconds: 1));
      final phone = run(database, clock: clock);
      await phone.withInternalKey();
      // The robots read in the order of the links (the test's draw), their order numbers falling as their indexes rise.
      for (final (index, id) in [(1, 1103), (2, 1102), (3, 1101)]) {
        keptBy(index, 'temple', {'last_order_id': id});
        answer(
          'temple',
          id,
          foundOrderOf(robotAt(index), robotAt(9), id: id, status: 14),
        );
      }
      await links(phone, {1: 'temple', 2: 'temple', 3: 'temple'});

      await pass(phone);

      final times = {
        for (final row
            in await database
                .customSelect(
                  'SELECT taken_at, confirmed_at, closed_at FROM trades',
                )
                .get())
          for (final column in ['taken_at', 'confirmed_at', 'closed_at'])
            row.read<int>(column),
      };
      expect(times, hasLength(1), reason: 'one moment for the pass');
      expect(await history(phone), [
        (3, 1101, OrderEnd.traded),
        (2, 1102, OrderEnd.traded),
        (1, 1103, OrderEnd.traded),
      ]);
    },
  );

  test(
    'a robot without a last order, and one the coordinator no longer knows: one read each, nothing more, never again',
    () async {
      final database = newDatabase();
      final phone = run(database);
      await phone.withInternalKey();
      keptBy(1, 'temple');
      await links(phone, {1: 'temple', 2: 'temple'});

      await pass(phone);

      expect(received(), {
        'temple': unorderedEquals(['r1', 'r2']),
      });
      expect(await seenClosed(phone), {1});
      expect(await setAside(phone), {2});
      expect(await trades(database), isEmpty);
      coordinators.requests.clear();
      await pass(run(database));
      expect(received(), isEmpty);
    },
  );

  test(
    'the background read without a sheet still refuses what the sheet\'s read refuses: no binding, nothing sent',
    () async {
      final database = newDatabase();
      final phone = run(database);
      await phone.withInternalKey();
      expect(
        await phone.recover.recordEnded(
          robotAt(1).slot,
          901,
          owner: RobotCallOwner(),
          at: now,
        ),
        isA<FoundOrderRefused>().having(
          (read) => read.failure,
          'failure',
          isA<RobotNotBoundFailure>(),
        ),
      );
      expect(coordinators.requests, isEmpty);
    },
  );
}

/// The device's records, but a found order's record refused, as a database that fails the write would (review of PR 370, R1).
final class _RefusingRecords implements TradeRecordRepository {
  final TradeRecordRepository _inner;

  _RefusingRecords(this._inner);

  @override
  Stream<Result<List<TradeRecord>, P2pFailure>> watchTrades(
    RobosatsNetwork network,
  ) => _inner.watchTrades(network);

  @override
  Future<Result<TradeRecord, P2pFailure>> recordFoundOrder(
    RobotSlot robot,
    CoordinatorIdentity coordinator, {
    required int orderId,
    required TradeRole role,
    required FoundEnd end,
    DateTime? at,
  }) async => const Err(P2pStorageFailure());

  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw StateError('not used: ${invocation.memberName}');
}

/// The taker's summary at 13, 14 and 15, for a buyer taker and a seller maker.
const _summary = <String, Object?>{
  'maker_summary': {
    'trade_fee_percent': 0.00025,
    'bond_size_sats': 3207,
    'bond_size_percent': 3.0,
    'is_buyer': false,
    'sent_sats': 106900,
    'received_fiat': 100.0,
    'trade_fee_sats': 27,
  },
  'taker_summary': {
    'trade_fee_percent': 0.00175,
    'bond_size_sats': 3207,
    'bond_size_percent': 3.0,
    'is_buyer': true,
    'sent_fiat': 100.0,
    'received_sats': 106713,
    'payment_hash':
        'ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff',
    'preimage': 'processing',
    'trade_fee_sats': 187,
  },
  'platform_summary': {
    'contract_exchange_rate': 91234.5,
    'contract_timestamp': '2026-11-20T10:03:00Z',
    'contract_total_time': 1234.5,
    'routing_budget_sats': 0.0,
    'trade_revenue_sats': 214,
  },
};

/// A sell order of 100 EUR by Revolut as its coordinator describes it to [robot] at [status]: [robot] its taker, who buys, or with [maker] its maker, who sells; [peer] the other side.
Map<String, Object?> foundOrderOf(
  NetworkRobot robot,
  NetworkRobot peer, {
  required int id,
  required int status,
  bool maker = false,
}) {
  final makerRobot = maker ? robot.identity : peer.identity;
  final takerRobot = maker ? peer.identity : robot.identity;
  return {
    'id': id,
    'status': status,
    'created_at': '2026-11-20T09:00:00Z',
    'expires_at': '2026-11-21T09:00:00Z',
    'total_secs_exp': 0,
    'type': 1,
    'currency': 2,
    'amount': '100.00000000',
    'has_range': false,
    'min_amount': null,
    'max_amount': null,
    'payment_method': 'Revolut',
    'is_explicit': false,
    'premium': '2.00',
    'satoshis': null,
    'maker': 7,
    'taker': 8,
    'escrow_duration': 10800,
    'bond_size': '3.00',
    'latitude': null,
    'longitude': null,
    'is_maker': maker,
    'is_taker': !maker,
    'is_participant': true,
    'has_password': false,
    'maker_nick': makerRobot.nickname,
    'maker_hash_id': makerRobot.hashId.hex,
    'maker_nostr_pubkey': 'None',
    'description': null,
    'maker_status': 'Inactive',
    'is_buyer': !maker,
    'is_seller': maker,
    'taker_nick': takerRobot.nickname,
    'taker_hash_id': takerRobot.hashId.hex,
    'taker_nostr_pubkey': 'None',
    'ur_nick': robot.identity.nickname,
    'status_message': 'Some label',
    'is_fiat_sent': false,
    'is_disputed': status >= 16,
    'satoshis_now': 106900,
    'maker_locked': true,
    'taker_locked': true,
    'escrow_locked': status >= 8,
    if ([13, 14, 15].contains(status)) ...{
      'trade_satoshis': maker ? 107087 : 106713,
      ..._summary,
    },
    if (status == 5) ...{'public_duration': 86399, 'expiry_reason': 2},
  };
}
