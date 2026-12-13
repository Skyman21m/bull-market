import 'dart:convert';
import 'dart:io';

import 'package:bull_tor/tor.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:p2p/src/data/garage_recovery_note_repository_impl.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/data/tor_coordinator_transport.dart';
import 'package:p2p/src/data/trade_record_repository_impl.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:p2p/src/domain/recovery_note_sync.dart';
import 'package:p2p/src/domain/repositories/garage_key_repository.dart';
import 'package:p2p/src/domain/repositories/garage_recovery_note_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:test/test.dart';

import 'support/garage_words.dart';
import 'support/nip01_relay.dart';
import 'support/note_relays.dart';

/// The RoboSats recovery note of a Garage Key when a third party floods its recovery identity on every coordinator relay (#310): the real synchronisation (`RecoveryNoteSync`) over the real transport (`TorCoordinatorTransport.readOnOwnSession`, its pages), against six relays played on the loopback as the reference's relay answers (500 events per request at most, the newest first), each holding more than 1,000 events addressed to the identity. Its floods are cheap ones, events without a key that the reader drops before any key agreement: what a third party with throwaway keys costs the reading is shown by the transport's test of them, and the design note says what it means on a phone. Keys: the public test phrase « abandon ×11 about » only.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  const network = RobosatsNetwork.mainnet;
  final onions = nostrRelaysOfNetwork(Federation.robosats, network);
  final at = DateTime.utc(2026, 11, 27, 10);
  final key = NetworkGarageKey(network, switch (GarageKey.parse(
    abandonMainnet0,
  )) {
    Ok(:final value) => value,
    Err(:final failure) => throw StateError('$failure'),
  }, index: 0);
  final fingerprint = switch (key.fingerprint) {
    Ok(:final value) => value,
    Err(:final failure) => throw StateError('$failure'),
  };
  final identity = key.key.recoveryNostrKeyPair.publicKeyHex;
  final note =
      jsonDecode(noteOf(key.key.recoveryNostrKeyPair, 12, at))
          as Map<String, Object?>;
  final noteAt = note['created_at'] as int;

  late P2pDatabase database;
  late List<Nip01Relay> loopback;
  late TorCoordinatorTransport transport;

  setUp(() async {
    database = P2pDatabase.forTesting(NativeDatabase.memory());
    loopback = [for (final _ in onions) await Nip01Relay.start()];
    var port = 9000;
    transport = TorCoordinatorTransport.withSeams(
      openSession: () async {
        late final TorSession session;
        session = TorSession(
          TorProxyEndpoint(host: '127.0.0.1', port: port++),
          TorTransport.direct,
          () async {},
        );
        return session;
      },
      createHttpClient: (_) => HttpClient(),
      deadline: const Duration(seconds: 20),
      attemptTimeout: const Duration(seconds: 5),
      acceptsHost: (host) => host == '127.0.0.1',
      readDeadline: const Duration(seconds: 30),
    );
  });

  tearDown(() async {
    await transport.closeSessions();
    for (final relay in loopback) {
      await relay.close();
    }
    await database.close();
  });

  GarageRecoveryNoteRepositoryImpl notes() =>
      GarageRecoveryNoteRepositoryImpl(database, clock: () => at);

  RecoveryNoteSync sync() {
    final records = TradeRecordRepositoryImpl(database, clock: () => at);
    return RecoveryNoteSync(
      relays: _Loopback(transport, {
        for (final (index, onion) in onions.indexed) onion: loopback[index].url,
      }),
      compute: InlineNoteCompute(),
      notes: notes(),
      standing: records.newTradeStandingOf,
      keysInUse: records.keysInUse,
      keys: _Keys(key),
      federation: Federation.robosats,
      clock: () => at,
      newTradeWait: const Duration(seconds: 60),
      readDeadline: const Duration(seconds: 60),
    );
  }

  /// Every relay holds [newer] events addressed to the identity dated after the note, one second apart, the note, and [older] such events dated before it.
  void flood({required int newer, required int older}) {
    for (final relay in loopback) {
      relay.stored.addAll([
        for (var n = 0; n < newer; n++) floodEvent(identity, n, noteAt + 1 + n),
        note,
        for (var n = 0; n < older; n++)
          floodEvent(identity, newer + n, noteAt - 1 - n),
      ]);
    }
  }

  Future<GarageNoteStanding> standing() async =>
      switch (await notes().standingOf(network, fingerprint)) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };

  test(
    'the note in the middle of 1,200 events on every relay: each read reaches it past the relay\'s 500, the floor is raised, and the key is not read for good, since no read is whole',
    () async {
      flood(newer: 600, older: 599);
      await sync().beforeNewTrade(key);
      expect(
        await standing(),
        const GarageNoteStanding(floor: 12, read: false),
      );
      for (final relay in loopback) {
        expect(
          relay.requests.where((filter) => filter.containsKey('until')),
          isNotEmpty,
        );
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'the note the oldest under 900 newer events on every relay: each read is whole past the relay\'s 500, the floor is raised and the key read for good',
    () async {
      flood(newer: 900, older: 0);
      await sync().beforeNewTrade(key);
      expect(await standing(), const GarageNoteStanding(floor: 12, read: true));
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'the note under 1,200 newer events on every relay is out of reach: no floor, and never a whole answer without the note, so the key is not read for good',
    () async {
      flood(newer: 1200, older: 0);
      await sync().beforeNewTrade(key);
      expect(
        await standing(),
        const GarageNoteStanding(floor: null, read: false),
      );
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}

/// The real transport, each coordinator relay's onion address read on its relay of the loopback.
final class _Loopback implements OwnSessionNostrRelayTransport {
  final TorCoordinatorTransport _transport;
  final Map<Uri, Uri> _relays;

  _Loopback(this._transport, this._relays);

  @override
  Future<NostrRelayRead> readOnOwnSession(
    Uri relay,
    List<NostrRelayFilter> filters, {
    int? maxEvents,
  }) => _transport.readOnOwnSession(
    _relays[relay]!,
    filters,
    maxEvents: maxEvents,
  );

  @override
  Future<NostrRelayOutcome> publishOnOwnSession(
    Uri relay,
    NostrRelayPublication message,
  ) => _transport.publishOnOwnSession(_relays[relay]!, message);
}

/// The one key of the test, the key of new trades.
final class _Keys with KeysFromRead implements GarageKeyRepository {
  final NetworkGarageKey _key;

  _Keys(this._key);

  @override
  Future<Result<NetworkGarageKey, P2pFailure>> read(
    RobosatsNetwork network,
  ) async => Ok(_key);

  @override
  Future<Result<NetworkGarageKey, P2pFailure>> ofSlot(RobotSlot slot) async =>
      Ok(_key);

  @override
  Future<Result<void, P2pFailure>> import(
    RobosatsNetwork network,
    GarageKey key,
  ) => throw UnimplementedError();

  @override
  Future<Result<bool, P2pFailure>> exists(RobosatsNetwork network) =>
      throw UnimplementedError();

  @override
  Future<Result<NetworkRobot, P2pFailure>> firstUsableRobot(
    RobosatsNetwork network,
  ) => throw UnimplementedError();
}
