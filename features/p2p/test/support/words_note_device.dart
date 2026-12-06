import 'dart:async';

import 'package:p2p/src/data/garage_key_book_repository_impl.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/data/robot_binding_repository_impl.dart';
import 'package:p2p/src/data/trade_record_repository_impl.dart';
import 'package:p2p/src/data/trade_trail_repository_impl.dart';
import 'package:p2p/src/data/words_note_repository_impl.dart';
import 'package:p2p/src/domain/found_order.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:p2p/src/domain/p2p_tor_state.dart';
import 'package:p2p/src/domain/repositories/trade_record_repository.dart';
import 'package:p2p/src/domain/repositories/words_note_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/robot_request_limiter.dart';
import 'package:p2p/src/domain/trade/bolt11.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/domain/trade_robots.dart';
import 'package:p2p/src/domain/usecases/close_robot_sessions_usecase.dart';
import 'package:p2p/src/domain/usecases/fetch_robot_usecase.dart';
import 'package:p2p/src/domain/usecases/put_robot_on_coordinator_usecase.dart';
import 'package:p2p/src/domain/usecases/read_robot_at_named_coordinators_usecase.dart';
import 'package:p2p/src/domain/usecases/read_robot_on_coordinator_usecase.dart';
import 'package:p2p/src/domain/usecases/read_robot_standing_usecase.dart';
import 'package:p2p/src/domain/usecases/release_robot_usecase.dart';
import 'package:p2p/src/domain/usecases/trade/recover_trade_usecase.dart';
import 'package:p2p/src/domain/usecases/trade/trade_read_order.dart';
import 'package:p2p/src/domain/usecases/trade/trade_reader.dart';
import 'package:p2p/src/domain/words_note_bindings.dart';
import 'package:p2p/src/domain/words_note_key_source.dart';
import 'package:p2p/src/domain/words_note_sync.dart';
import 'package:p2p/testing.dart' show Bolt11TestDecoder;
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:test/test.dart';

import 'note_relays.dart';
import 'robot_coordinators.dart';

/// One device: its book, its repositories, its robot use cases and what the links do, over coordinators and relays shared with the other devices of the test.
final class WordsNoteDevice {
  final P2pDatabase database;
  final FakeRobotCoordinators coordinators;
  final FakeNoteRelays relays;
  final WordsNoteKeys Function() keys;
  final DateTime Function() now;
  final NetworkGarageKey internalKey;
  final NetworkGarageKey externalKey;

  /// Whether the vault of the network holds [externalKey]: after a reinstall, it is imported after the note was read.
  bool externalStored = true;

  /// What the put of a robot without a binding waits for: the reading of the note of this run.
  final Future<void> Function(RobosatsNetwork network)? noteRead;
  final RobotRequestLimiter limiter = RobotRequestLimiter(
    elapsed: () => Duration.zero,
    delay: (_) => Future<void>.value(),
    random: () => 0.5,
  );
  late final RobotBindingRepositoryImpl bindingsRepository;
  late final TradeRecordRepositoryImpl records;
  late final WordsNoteRepositoryImpl notes;
  late final GarageKeyBookRepositoryImpl book;
  late final FetchRobotUsecase fetch;
  late final ReadRobotOnCoordinatorUsecase read;
  late final PutRobotOnCoordinatorUsecase put;
  late final ReadRobotStandingUsecase standing;

  /// The read of a robot the note places at several coordinators, at each of them, without a binding (#349).
  late final ReadRobotAtNamedCoordinatorsUsecase readAtNamed;

  /// The read of a found order, the sheet's and the background pass's (#354, #365), as the composition builds it.
  late final RecoverTradeUsecase recover;
  late final WordsNoteBindings bindings;
  final List<Future<void>> _waits = [];

  WordsNoteDevice(
    this.database,
    this.coordinators,
    this.relays,
    Map<RobotHashId, RobotPgpKey> pairs,
    this.keys, {
    required this.now,
    required this.internalKey,
    required this.externalKey,
    Future<void> Function(Duration)? delay,
    this.noteRead,
    Stream<P2pTorReport> Function()? torReports,
    double Function()? random,
    TradeRecordRepository Function(TradeRecordRepository records)?
    recoverRecords,
    Future<FoundOrderRead> Function(
      RobotSlot robot,
      int orderId, {
      required RobotCallOwner owner,
      required DateTime at,
    })?
    recordEnded,
  }) {
    bindingsRepository = RobotBindingRepositoryImpl(database, clock: now);
    records = TradeRecordRepositoryImpl(database, clock: now);
    notes = WordsNoteRepositoryImpl(database);
    book = GarageKeyBookRepositoryImpl(database, clock: now);
    fetch = FetchRobotUsecase(
      CoordinatorClient(coordinators, clock: now),
      bindingsRepository,
      PairsByRobot(pairs),
    );
    read = ReadRobotOnCoordinatorUsecase(
      fetch,
      bindingsRepository,
      limiter,
      Federation.robosats,
      notes: notes,
      clock: now,
    );
    put = PutRobotOnCoordinatorUsecase(
      fetch,
      bindingsRepository,
      limiter,
      notes: notes,
      noteRead: noteRead,
      clock: now,
    );
    standing = ReadRobotStandingUsecase(bindingsRepository, notes: notes);
    readAtNamed = ReadRobotAtNamedCoordinatorsUsecase(
      fetch,
      bindingsRepository,
      notes,
      limiter,
      Federation.robosats,
      clock: now,
    );
    final robots = _DeviceRobots(this);
    final release = ReleaseRobotUsecase(
      limiter,
      CloseRobotSessionsUsecase(RecordingSessions()),
    );
    recover = RecoverTradeUsecase(
      robots,
      bindingsRepository,
      recoverRecords?.call(records) ?? records,
      TradeReader(
        robots,
        records,
        TradeTrailRepositoryImpl(database),
        bindingsRepository,
        CoordinatorClient(coordinators, clock: now),
        Federation.robosats,
        Bolt11Reader(Bolt11TestDecoder()),
        clock: now,
        requestOrder: TradeReadOrder(),
      ),
      limiter,
      release,
      Federation.robosats,
      notes: notes,
    );
    bindings = WordsNoteBindings(
      notes: notes,
      activated: book.activatedKeys,
      external: (network) async => Ok(
        network == RobosatsNetwork.mainnet && externalStored
            ? _fingerprint(externalKey)
            : null,
      ),
      bindings: records.noteBindingsOf,
      robotOf: robotOfSlot,
      read: read,
      recordEnded: recordEnded ?? recover.recordEnded,
      release: release,
      federation: Federation.robosats,
      clock: now,
      delay: delay ?? (_) => Future<void>.value(),
      random: random ?? () => 0,
      torReports: torReports,
    );
  }

  /// The robot of [slot], from [internalKey] or [externalKey].
  Future<Result<NetworkRobot, P2pFailure>> robotOfSlot(RobotSlot slot) async {
    for (final key in [internalKey, externalKey]) {
      if (_fingerprint(key) == slot.keyFingerprint) {
        return key.firstUsableRobot(slot.accountIndex);
      }
    }
    return const Err(TradeKeyMissingFailure());
  }

  static GarageKeyFingerprint _fingerprint(NetworkGarageKey key) =>
      switch (key.fingerprint) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };

  /// Internal Garage Key 0 activated with the fingerprint of [internalKey].
  Future<WordsNoteDevice> withInternalKey() async {
    expect(
      await book.activate(
        RobosatsNetwork.mainnet,
        0,
        _fingerprint(internalKey),
      ),
      isA<Ok<Object?, Failure>>(),
    );
    return this;
  }

  /// [robot] reserved for a new trade at [coordinator], with a pending take when [open].
  Future<void> reserve(
    NetworkRobot robot,
    CoordinatorIdentity coordinator, {
    bool open = false,
  }) async {
    final reservation = switch (await records.reserveForNewTrade(
      robot.slot,
      coordinator,
    )) {
      Ok(value: final value?) => value,
      final other => throw StateError('not reserved: $other'),
    };
    if (!open) return;
    expect(
      await records.recordPendingTake(
        reservation,
        orderId: 1000 + robot.accountIndex,
        role: TradeRole.buyer,
      ),
      isA<Ok<Object?, Failure>>(),
    );
  }

  /// Whether a new trade's reservation of [robot] at [coordinator] binds it.
  Future<bool> reserved(
    NetworkRobot robot,
    CoordinatorIdentity coordinator,
  ) async =>
      switch (await records.reserveForNewTrade(robot.slot, coordinator)) {
        Ok(:final value) => value != null,
        Err(:final failure) => throw StateError('$failure'),
      };

  Future<Set<int>> inUse(GarageKeyFingerprint key) async =>
      switch (await records.newTradeStandingOf(RobosatsNetwork.mainnet, key)) {
        Ok(:final value) => value.indexesInUse,
        Err(:final failure) => throw StateError('$failure'),
      };

  Future<void> recordLinks(List<WordsNoteLinkRead> links) async => expect(
    await notes.recordLinks(RobosatsNetwork.mainnet, links),
    isA<Ok<Object?, Failure>>(),
  );

  Future<List<StoredWordsNoteLink>> links() async =>
      switch (await notes.allLinks()) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };

  Future<RobotNoteLinks> noteLinksOf(NetworkRobot robot) async =>
      switch (await standing.execute(robot)) {
        Ok(:final value) => value.noteLinks,
        Err(:final failure) => throw StateError('$failure'),
      };

  /// The bindings of the book, by robot index: the coordinator's alias and the provenance.
  Future<List<(int, String, String)>> bindingRows() async => [
    for (final row
        in await database
            .customSelect(
              'SELECT robot_index, coordinator_alias, provenance FROM robot_bindings '
              'ORDER BY robot_index',
            )
            .get())
      (
        row.read<int>('robot_index'),
        row.read<String>('coordinator_alias'),
        row.read<String>('provenance'),
      ),
  ];

  /// A new run of the app's note of the words on this device, its links acting.
  WordsNoteSync sync() {
    final sync = WordsNoteSync(
      relays: relays,
      compute: InlineNoteCompute(),
      keys: TestWordsNoteKeys(keys),
      notes: notes,
      bindings: records.noteBindingsOf,
      activated: book.activatedKeys,
      activateUpTo: (network, index) async => const Ok(0),
      linksRead: (network) async {
        await bindings.linksRead(network);
        _waits.add(bindings.backgroundReads());
      },
      federation: Federation.robosats,
      clock: now,
      readDeadline: const Duration(seconds: 5),
      relayReadLimit: const Duration(seconds: 2),
      newTradeWait: const Duration(seconds: 5),
    );
    _last = sync;
    return sync;
  }

  WordsNoteSync? _last;

  /// The last run's reading and writes ended, and the background reads they started.
  Future<void> settled() async {
    final sync = _last;
    if (sync != null) {
      await sync.readingEnded(RobosatsNetwork.mainnet);
      // The writes run after the reading, one after the other: their end is a reading that never starts again, so wait for their outcome on the relays.
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    await Future.wait(_waits);
    _waits.clear();
  }
}

/// The robots of a device's two keys, as `TradeRobots.robotOfSlot` derives them; a found order needs nothing else.
final class _DeviceRobots implements TradeRobots {
  final WordsNoteDevice _device;

  const _DeviceRobots(this._device);

  @override
  Future<Result<NetworkRobot, P2pFailure>> robotOfSlot(RobotSlot slot) =>
      _device.robotOfSlot(slot);

  @override
  Future<Result<ReservedRobot, P2pFailure>> robotForNewTrade(
    RobosatsNetwork network,
    Coordinator coordinator,
  ) => throw UnimplementedError('no new trade here');

  @override
  Future<Result<NetworkRobot, P2pFailure>> robotOfTrade(TradeRecord record) =>
      throw UnimplementedError('no trade here');

  @override
  Stream<Result<List<TradeRecord>, P2pFailure>> activeTrades(
    RobosatsNetwork network,
  ) => throw UnimplementedError('no trade here');
}

final class TestWordsNoteKeys implements WordsNoteKeySource {
  final WordsNoteKeys Function() _derive;

  TestWordsNoteKeys(this._derive);

  @override
  Future<Result<WordsNoteKeys, P2pFailure>> keysOf(
    RobosatsNetwork network,
  ) async => Ok(_derive());
}
