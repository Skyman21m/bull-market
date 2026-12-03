import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/data/robot_binding_repository_impl.dart';
import 'package:p2p/src/data/trade_record_repository_impl.dart';
import 'package:p2p/src/data/trade_trail_repository_impl.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:p2p/src/domain/repositories/trade_trail_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/trade/trade_storable.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:test/test.dart';

import 'support/fakes.dart';
import 'support/robot_bindings.dart';

/// The records of a trade found again whose robot made the order (#359, its third pull request's first part): its found terms of the side `maker` with a range's smallest amount, written by the take-over's one transaction with a first trail that holds the contract its first read shows, and its trail stored afterwards by its side, never its origin: a maker's moves to its next contract, a taker's taken over never holds one. No take-over of a maker is reachable by the user in this pull request: the repository is driven directly, as `take_over_records_test.dart` drives it for a taker.
void main() {
  const testnet = RobosatsNetwork.testnet;

  // Fixed test bytes: not keys anyone uses.
  final fingerprint = switch (GarageKey.fromBytes(
    Uint8List.fromList(List<int>.generate(32, (i) => 5 + i)),
  )) {
    Ok(value: final key) => switch (GarageKeyFingerprint.of(key)) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    },
    Err(:final failure) => throw StateError('$failure'),
  };
  final temple = switch (CoordinatorIdentity.of(
    coordinator('temple'),
    testnet,
  )) {
    final identity? => identity,
    null => throw StateError('temple is not on testnet'),
  };
  final at = testNow.microsecondsSinceEpoch;
  final takerA = 'ab' * 32;
  final takerB = 'cd' * 32;
  final escrowA = '0e' * 32;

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

  /// The found terms of a maker who sells, a range of 50 to 200 EUR ([maker]), or of a taker who buys a fixed 100 EUR.
  FoundTermsRecord termsOf(int orderId, {bool maker = true}) =>
      FoundTermsRecord(
        version: 1,
        network: 'testnet',
        coordinatorAlias: 'temple',
        orderId: orderId,
        role: maker ? 'seller' : 'buyer',
        side: maker ? FoundTermsRecord.makerSide : FoundTermsRecord.takerSide,
        type: 1,
        currencyId: 2,
        amount: maker ? 200 : 100,
        isRange: maker,
        minAmount: maker ? 50 : null,
        premiumPercent: 2,
        explicitSatoshis: null,
        bondSizePercent: 3,
        escrowSeconds: 10800,
        readAtMicros: at,
      );

  /// A trail of order [orderId] for [role], its history unknown, at [position], read [later] µs after the take-over, with the contract given.
  TradeTrailRecord trailOf(
    int orderId, {
    String role = 'seller',
    String position = 'waitingForEscrow',
    int later = 0,
    int take = 0,
    int? deadline,
    String? taker,
    double? taken,
    String? escrow,
    String earlier = '',
  }) => TradeTrailRecord(
    version: 1,
    network: 'testnet',
    coordinatorAlias: 'temple',
    orderId: orderId,
    role: role,
    position: position,
    readAtMicros: at + later,
    bondHash: null,
    escrowHash: escrow,
    deadlineMicros: null,
    bondStepSeenAtMicros: null,
    bondStepDeadlineMicros: null,
    breached: false,
    historyUnknown: true,
    take: take,
    takeDeadlineMicros: deadline,
    takerHashId: taker,
    takenAmount: taken,
    earlierEscrows: earlier,
  );

  Future<TradeRecord> takenOver(
    int index,
    FoundTermsRecord terms,
    TradeTrailRecord trail,
  ) async {
    final robot = RobotSlot(testnet, fingerprint, index);
    expect(await bindings.bind(robot, temple), isA<Ok>());
    return switch (await trades.recordTakeOver(
      robot,
      temple,
      orderId: terms.orderId,
      role: TradeRole.values.byName(terms.role),
      terms: terms,
      trail: trail,
    )) {
      Ok(:final value) => value,
      Err(:final failure) => fail('$failure'),
    };
  }

  Future<int> countOf(String table) async =>
      (await database
              .customSelect('SELECT COUNT(*) AS n FROM $table')
              .getSingle())
          .read<int>('n');

  test(
    'a maker taken over: its found terms of the side `maker` with the range\'s smallest amount, and a first trail with the contract its first read shows, in one transaction; read back as written; never a maker\'s terms of an order made here',
    () async {
      final terms = termsOf(4301);
      final first = trailOf(
        4301,
        deadline: at + 1000,
        taker: takerA,
        taken: 120,
        escrow: escrowA,
      );
      final record = await takenOver(1, terms, first);
      expect(record.origin, TradeOrigin.recovered);
      expect(record.closedAt, isNull);
      final history = switch (await trails.historyOf(record)) {
        Ok(:final value) => value,
        Err(:final failure) => fail('$failure'),
      };
      expect(history.unreadable, isFalse);
      expect(history.terms, isNull);
      expect(history.found, terms);
      expect(history.found?.minAmount, 50);
      expect(history.trail, first);
      expect(await countOf('maker_terms'), 0);
      // A maker's terms of an order made here are never written for it: the database refuses them for anything but a pending make.
      await expectLater(
        database.customStatement(
          "INSERT INTO maker_terms VALUES ('${fingerprint.hex}', 1, 1, 'testnet', 'temple', 'seller', 1, 2, NULL, 50.0, 200.0, 2.0, 'Revolut', 3.0, 86340, 10800, NULL, 0, NULL, NULL, 91711.15, 0.00025)",
        ),
        throwsA(isA<Exception>()),
      );
      expect(await countOf('maker_terms'), 0);
    },
  );

  test(
    'a maker\'s first trail at a later contract, or its history said known: nothing written, the record undone with the terms',
    () async {
      for (final (index, trail) in [
        (2, trailOf(4302, take: 1, deadline: at + 1000, taker: takerA)),
        (
          3,
          TradeTrailRecord(
            version: 1,
            network: 'testnet',
            coordinatorAlias: 'temple',
            orderId: 4303,
            role: 'seller',
            position: 'public',
            readAtMicros: at,
            bondHash: null,
            escrowHash: null,
            deadlineMicros: null,
            bondStepSeenAtMicros: null,
            bondStepDeadlineMicros: null,
            breached: false,
            historyUnknown: false,
          ),
        ),
      ]) {
        final robot = RobotSlot(testnet, fingerprint, index);
        expect(await bindings.bind(robot, temple), isA<Ok>());
        expect(
          await trades.recordTakeOver(
            robot,
            temple,
            orderId: trail.orderId,
            role: TradeRole.seller,
            terms: termsOf(trail.orderId),
            trail: trail,
          ),
          isA<Err<TradeRecord, P2pFailure>>(),
        );
      }
      expect(await countOf('trades'), 0);
      expect(await countOf('found_terms'), 0);
      expect(await countOf('trade_trails'), 0);
    },
  );

  test(
    'stored by its side: a maker taken over moves to its next contract, the escrow it left joining the earlier ones; a taker taken over never holds a contract, refused before the database is asked',
    () async {
      final maker = await takenOver(
        4,
        termsOf(4304),
        trailOf(
          4304,
          deadline: at + 1000,
          taker: takerA,
          taken: 120,
          escrow: escrowA,
        ),
      );
      final nextContract = trailOf(
        4304,
        position: 'waitingForBoth',
        later: 10,
        take: 1,
        deadline: at + 2000,
        taker: takerB,
        taken: 150,
        earlier: '$escrowA;',
      );
      expect(
        await trails.storeTrail(maker, nextContract),
        isA<Ok<TrailStoreOutcome, P2pFailure>>().having(
          (ok) => ok.value,
          'outcome',
          isA<TrailStored>(),
        ),
      );
      expect(
        switch (await trails.historyOf(maker)) {
          Ok(:final value) => value.trail,
          Err(:final failure) => fail('$failure'),
        },
        nextContract,
      );

      final taker = await takenOver(
        5,
        termsOf(4305, maker: false),
        trailOf(4305, role: 'buyer', position: 'chatting'),
      );
      final withContract = trailOf(
        4305,
        role: 'buyer',
        position: 'chatting',
        later: 10,
        taker: takerA,
      );
      expect(
        await trails.storeTrail(taker, withContract),
        isA<Ok<TrailStoreOutcome, P2pFailure>>().having(
          (ok) => ok.value,
          'outcome',
          isA<TrailKept>().having(
            (kept) => kept.reason,
            'reason',
            TrailReplacementRefusal.contractMoved,
          ),
        ),
      );
      // And the database refuses it too, whatever the code: the trails' update trigger, by the side.
      await expectLater(
        database.customStatement(
          "UPDATE trade_trails SET taker_hash_id = '$takerA' WHERE robot_index = 5",
        ),
        throwsA(isA<Exception>()),
      );
    },
  );
}
