import 'dart:async';
import 'dart:math' show Random, max;

import 'package:bull_logger/bull_logger.dart';
import 'package:bull_tor/tor.dart' show torConnectDeadline;
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart'
    show
        Federation,
        GarageRecoveryNote,
        GarageRecoveryReading,
        NostrKeyPair,
        NostrRelayAccepted,
        NostrRelayFilter,
        OwnSessionNostrRelayTransport,
        RobosatsNetwork,
        nostrRelaysOfNetwork;

import 'garage_key_fingerprint.dart';
import 'garage_note_compute_port.dart';
import 'network_garage_key.dart';
import 'p2p_failure.dart';
import 'p2p_tor_state.dart';
import 'repositories/garage_key_repository.dart';
import 'repositories/garage_recovery_note_repository.dart';
import 'usecases/trade/follow_trades_usecase.dart' show NewTradeStandingOf;
import 'robot_binding.dart';
import 'trade_record.dart';

/// The longest a reading of a key's note takes in all (#81): the read of every relay at once, each bounded by `relayReadDeadline` of the transport ([torConnectDeadline]), then the reading of its events in an isolate, within what is left of 30 seconds more: a thousand events a hostile relay made up take about 25 seconds on a desktop (`packages/robosats/README.md`); a relay whose events are not read by then counts as not answered.
final noteReadDeadline = torConnectDeadline + const Duration(seconds: 30);

/// The longest the reservation of a new trade's robot waits for the reading of its key's note in this run (#81, design note `docs/design/garage-key-from-the-words.md` § 3, « As PR 3 built it »), for every key, read for good at an earlier run or not (security review of #302: a note may have been written elsewhere since), as the official client reads the note of a key entered for at most 5 seconds before it goes on (`RoboPool/index.ts:640`, commit babf62e), over sockets already open.
///
/// Here the relays are reached through Tor, each on a new session: on cold installs a first onion contact took up to 34 seconds, as measured in the comment of `torConnectBudget` of `bull_tor` (whose value is 60 seconds), and the answer of a relay for a few notes and their reading take a few seconds more. Forty seconds keeps that worst observed contact; in most cases the reading started earlier, at the first showing of the P2P tab of the key's network or when the Garage showed the key, so a user waits less, or not at all. The wait ends as soon as a strict majority of the relays gave their whole answer, the floors they gave recorded (review of #302), when one of them gave a note or the key was read for good at an earlier run; when the majority gave no note for a key never read for good, the wait goes on for the relays left, until one gives a note or all ended (a minority may hold the only note); past it the trade goes on with the floor recorded so far.
///
/// It is waited again by each new trade of the key as long as the reading of this run has not let trades go (a reading still waiting for Tor, say): waiting again is the safe side.
const newTradeNoteWait = Duration(seconds: 40);

/// How old the last reading of a key in this run may be when a note of the key is written or a new trade of it starts (security review of #302, R8 and third pass): older, the key is read again first; nothing is written without a majority at that reading, and the trade waits for it as for any reading, at most [newTradeNoteWait]. A run of the app may last days (Android keeps the process), and another device may have written a higher note since; the coordinators' relays copy the notes among themselves every minute (`docker/strfry/sync.sh` of the reference), so ten minutes is well past that copy, while a trade confirmed in the minutes after the opening of the tab, the common case, writes without a second reading (six more Tor sessions).
const noteReadFreshness = Duration(minutes: 10);

/// How old the note of a key read at the opening of the P2P tab may be before that opening writes it again (#309): younger, carrying at least the index the device would write, and held by a strict majority of the relays, it is left as it is.
///
/// The relays of the coordinators erase what is older than 28 days, by the date of the wrap, which is dated up to two days back (design note `docs/design/garage-key-from-the-words.md` § 3, « Beyond four weeks »): a note lives 26 to 28 days. Written again once it is seven days old, by the clock of its rumor (never dated back), it lives at least 19 days after the app was last opened, and three openings in a row whose reading reached no majority (no write then) still leave it on the relays; the note of the words keeps the same rhythm (`wordsNoteRewriteAfter`, decided on 2026-12-01).
const recoveryNoteRewriteAfter = Duration(days: 7);

/// The longest a reading of a note waits for the embedded Tor to be ready before it gives up until the next run: the start of Tor took 62 seconds on 10/11/2026, and the Snowflake fallback takes longer.
const noteTorWait = Duration(minutes: 5);

/// Keeps the RoboSats recovery note of the Garage Keys on the coordinators' relays (#81, design note `docs/design/garage-key-from-the-words.md` § 3, « As PR 3 built it »), as the official client keeps it (`GarageKey.model.ts:89-119`, `Garage.model.ts:547-569`, commit babf62e): the note of a key says the index of its last robot used.
///
/// - **Read once per key and per run of the app**, never in a loop: at the first showing of the P2P tab of a network, for the key new trades take there ([opened], with [GarageKeyRepository.forNewTrade]) at once, and for every other key with a robot in use there after its own delay (their writes wait for it, #309); when the Garage shows a key, internal or external, imported or not ([visit]); before the reservation of a new trade's robot ([beforeNewTrade]). On every coordinator relay of the key's network, for its recovery identity and its legacy one, each relay read apart ([OwnSessionNostrRelayTransport.readOnOwnSession]) and its events read apart in an isolate ([GarageNoteComputePort.readNotes]); a relay whose reading fails counts as not answered, the others keep theirs.
/// - **The floor**, recorded relay by relay as soon as one gave a note (review of #302): the index of the latest note of each relay raises the floor of the key's new trades, which only goes up ([GarageRecoveryNoteRepository.recordReading]), whatever number of relays answered; it never lowers anything, it can only help, and one slow relay never holds back what the others gave.
/// - **A majority**: a reading reaches it once a strict majority of the network's relays ([nostrRelaysOfNetwork]: 4 of 6, 2 of 2, 1 of 1) gave their whole answer and their events were read in time, a note found or not (review of #302). The key is then recorded read for good on this installation, which serves one thing only: a later run whose majority gives no note does not wait for the relays left.
/// - **The wait of a new trade** ([beforeNewTrade]), for every key: until the reading of this run (read again first when it ended more than [noteReadFreshness] ago) reached a majority, and, for a key never read for good, a note or the end of the reading when the majority gave none; at most [newTradeNoteWait].
/// - **Written** only after a reading of this run that reached a majority (review of #302): after each make and take the coordinator confirmed ([tradeConfirmed]) and at the first showing of the P2P tab of each network in a run ([opened]), for every key with a robot in use there, only when the note read is not kept fresh on the relays (#309: [recoveryNoteRewriteAfter]); each write waits for the end of the reading of this run, reads the key again first when that reading is older than [noteReadFreshness], and carries the highest of what the device knows ([NewTradeStanding.highestKnown]: its robots in use and the floor) and of what this reading gave. A run whose reading did not reach a majority writes nothing for the key, even for a key read for good in an earlier run: a note written since by another device, higher, is never covered by an older knowledge. On every coordinator relay of the key's network, each publication on a Tor session of its own. The writes of one key run one after the other, the next after the one before it, whatever that one gave.
/// - **Spread at the opening** (#309): the key new trades take is read at once, as before, so that a trade soon after the opening waits for nothing more than its own key's reading; every other key in use waits a delay of its own drawn at random ([spreadWait], ten to sixty seconds), counted from the moment the embedded Tor is ready (delta review of #309: a delay counted from the opening ran out while Tor started, about a minute, and every key then left together), before its reading and its write, so that its identity does not reach the relays at the same moment as another's. A new trade or the Garage showing such a key reads it at once, whatever its delay; the write of the opening then waits for that reading, as any, and writes nothing when a write of this run already had a note at least as high accepted by a strict majority of the relays (review of #309: a trade confirmed during the delay). [close] cancels the delays still pending, and those not started yet.
/// - What this does not guarantee: two devices that read at the same moment, then write each, or a device that writes within [noteReadFreshness] of another's write; four relays of six that agree to serve an old note while the two others are unreachable; three relays of six down, or one of the two of testnet, stop every write.
/// - Nothing here retries in a tight loop, delays a trade more than [newTradeNoteWait], or makes one fail: a relay that cannot be reached costs the user nothing, and every outcome stays out of the screens.
/// - Nothing of the key, of its recovery identity, of a note or of a relay goes to a log; at most a fixed word.
final class RecoveryNoteSync {
  final OwnSessionNostrRelayTransport _relays;
  final GarageNoteComputePort _compute;
  final GarageRecoveryNoteRepository _notes;

  /// `TradeRecordRepository.newTradeStandingOf`: the robots in use of a key and its floor.
  final NewTradeStandingOf _standing;

  /// `TradeRecordRepository.keysInUse`: the keys with a robot bound or recorded on a network.
  final Future<Result<Set<GarageKeyFingerprint>, P2pFailure>> Function(
    RobosatsNetwork network,
  )
  _keysInUse;
  final GarageKeyRepository _keys;
  final Federation _federation;
  final DateTime Function() _clock;
  final Stream<P2pTorReport> Function()? _torReports;
  final Duration _readDeadline;
  final Duration _newTradeWait;
  final Duration _torWait;

  /// The delay of each key in use, other than the key of new trades, before its reading and its write at the opening of the tab (#309): [spreadWait] in the app, a fixed one in `setUpP2pForTesting`.
  final Duration Function() _spreadWait;

  /// What starts the timer of a delay: [Timer.new] in the app, the test's own where it plays the time.
  final Timer Function(Duration wait, void Function() then) _startTimer;

  /// The delays of the opening still pending, which [close] cancels.
  final Set<Timer> _pending = {};

  /// The highest index of the notes of each key a write of this run had accepted by a strict majority of the relays: the opening writes nothing more for the key unless it would write a higher one (reviews of #309).
  final Map<(RobosatsNetwork, GarageKeyFingerprint), int> _published = {};

  /// Whether [close] was called: a delay that waits for Tor then never starts.
  bool _closed = false;

  /// The reading of each key of each network in this run of the app.
  final Map<(RobosatsNetwork, GarageKeyFingerprint), _Reading> _reads = {};

  /// The last write of each key of each network, which the next one waits for, whatever it gave.
  final Map<(RobosatsNetwork, GarageKeyFingerprint), Future<void>> _writes = {};

  /// The networks whose P2P tab was shown in this run of the app.
  final Set<RobosatsNetwork> _opened = {};

  RecoveryNoteSync({
    required this._relays,
    required this._compute,
    required this._notes,
    required this._standing,
    required this._keysInUse,
    required this._keys,
    required this._federation,
    required this._clock,
    this._torReports,
    Duration? readDeadline,
    this._newTradeWait = newTradeNoteWait,
    this._torWait = noteTorWait,
    this._spreadWait = RecoveryNoteSync.spreadWait,
    this._startTimer = Timer.new,
  }) : _readDeadline = readDeadline ?? noteReadDeadline;

  /// The delay before the reading and the write at the opening of the tab of a key in use that is not the key of new trades (#309): from ten to sixty seconds, drawn anew for each key with [Random.secure], so that the keys of one device do not reach the relays at the same moment, and nobody can predict the delay of a key from another's. Short (review of #309), so that an app opened briefly still reads and writes those keys: the embedded Tor sleeps in the background.
  static Duration spreadWait() =>
      Duration(milliseconds: 10000 + Random.secure().nextInt(50000));

  /// Cancels the delays of the opening still pending, and those still waiting for Tor: their keys are neither read nor written in this run, unless a trade or the Garage reads them. Called when the feature's container lets it go.
  void close() {
    _closed = true;
    for (final timer in _pending) {
      timer.cancel();
    }
    _pending.clear();
  }

  /// The Garage shows [key]: its note is read in the background, unless this run already reads it.
  void visit(NetworkGarageKey key) => _readingOf(key, fresh: false);

  /// Before the robot of a new trade of [key] is reserved: the reading of its note in this run starts, if it has not or if the last one ended more than [noteReadFreshness] ago, and is waited for at most [newTradeNoteWait], whether the key was read for good at an earlier run or not (security review of #302), until a strict majority of the relays answered with a note seen, or, for a key never read for good whose majority gave none, until a note comes or every relay ended (security review of #302, R9); then the trade goes on with the floor recorded. It never fails.
  Future<void> beforeNewTrade(NetworkGarageKey key) async {
    // A reading of this run that ended more than [noteReadFreshness] ago is done again first (security review of #302): a run may last days, and another device may have written a higher note since.
    final reading = _readingOf(key, fresh: true);
    if (reading == null) return;
    await reading.tradesGo.future.timeout(_newTradeWait, onTimeout: () {});
  }

  /// The coordinator confirmed the make or the take of [record]: the note of its key is written in the background, once the reading of this run reached a majority.
  void tradeConfirmed(TradeRecord record) =>
      unawaited(_guarded(_writeForRobot(record.robot)));

  /// The P2P tab of [network] is shown: at the first time in this run of the app, in the background, the reading of the key new trades take on [network] starts at once ([GarageKeyRepository.forNewTrade]), with robots in use or not, so that after a reinstall it runs well before the first trade (functional review of #302); and the note of every key with a robot in use on [network] is written again, after the reading of this run reached a majority, unless the relays keep it fresh ([recoveryNoteRewriteAfter], #309). Every key in use but the key of new trades first waits its own delay ([spreadWait], #309), its reading included.
  ///
  /// A key that cannot be had (no default wallet, a passphrase, a wallet locked, words that no longer give the key recorded) is neither read nor written, and nothing is shown.
  void opened(RobosatsNetwork network) {
    if (!_opened.add(network)) return;
    final forNewTrade = _readForNewTrade(network);
    unawaited(_guarded(forNewTrade));
    unawaited(_guarded(_writeAll(network, forNewTrade)));
  }

  /// The reading of the key new trades take on [network] started, when there is one, and its fingerprint.
  Future<GarageKeyFingerprint?> _readForNewTrade(
    RobosatsNetwork network,
  ) async {
    if (await _keys.forNewTrade(network) case Ok(:final value)) {
      _readingOf(value, fresh: false);
      return switch (value.fingerprint) {
        Ok(:final value) => value,
        Err() => null,
      };
    }
    return null;
  }

  /// The reading of [key] in this run, started at the first call; `null` for a key without a fingerprint.
  ///
  /// With [fresh], a reading that ended more than [noteReadFreshness] ago, by the clock of the notes, is replaced by a new one started now: one at a time per key, the trades and writes that come meanwhile waiting for the same, never in a loop (a reading just ended is fresh, whatever it gave).
  _Reading? _readingOf(NetworkGarageKey key, {required bool fresh}) {
    final fingerprint = switch (key.fingerprint) {
      Ok(:final value) => value,
      Err() => null,
    };
    if (fingerprint == null) return null;
    final id = (key.network, fingerprint);
    final current = _reads[id];
    final endedAt = current?.endedAt;
    if (current != null &&
        !(fresh &&
            endedAt != null &&
            _clock().difference(endedAt) > noteReadFreshness)) {
      return current;
    }
    return _reads[id] = _startReading(key, fingerprint);
  }

  /// A new reading of [key], started now.
  _Reading _startReading(
    NetworkGarageKey key,
    GarageKeyFingerprint fingerprint,
  ) {
    final reading = _Reading();
    // Whatever the reading gives or throws, it ends: an Error is reported to the zone, and the reading then reached no majority.
    unawaited(
      _guarded(_readOnce(key, fingerprint, reading)).whenComplete(
        () => reading.end(
          majority: false,
          highest: null,
          at: _clock(),
          notes: const [],
          relays: 0,
        ),
      ),
    );
    return reading;
  }

  /// Whether the key of [fingerprint] was read for good on this installation, at an earlier run.
  Future<bool> _readForGood(
    RobosatsNetwork network,
    GarageKeyFingerprint fingerprint,
  ) async {
    return switch (await _notes.standingOf(network, fingerprint)) {
      Ok(value: GarageNoteStanding(read: true)) => true,
      Ok() || Err() => false,
    };
  }

  Future<void> _readOnce(
    NetworkGarageKey key,
    GarageKeyFingerprint fingerprint,
    _Reading reading,
  ) async {
    // Read before this reading can record anything: whether a majority without a note may let trades go at once.
    final readEarlier = await _readForGood(key.network, fingerprint);
    final clock = Stopwatch()..start();
    if (!await _torReady()) return;
    clock.reset();
    final relays = nostrRelaysOfNetwork(_federation, key.network);
    if (relays.isEmpty) return;
    final identities = [
      key.key.recoveryNostrKeyPair,
      key.key.legacyRecoveryNostrKeyPair,
    ];
    final filters = GarageRecoveryNote.filters(key.key);
    int? highest;
    final notes = <GarageRecoveryReading>[];
    var answers = 0;
    var settled = false;
    var noteSeen = false;
    var majorityRecorded = false;
    // Each relay read apart, and its events read apart: one relay's events never hide another's, and one slow relay never holds back the floor the others gave (review of #302).
    Future<void> readOne(Uri relay) async {
      final read = await _readRelay(relay, filters, identities, clock);
      if (read.note case final note?) {
        highest = max(highest ?? note.accountIndex, note.accountIndex);
        notes.add(note);
        if (await _notes.recordReading(
              key.network,
              fingerprint,
              floor: note.accountIndex,
              answered: false,
            )
            case Err()) {
          log.info('P2P recovery note: floor not recorded');
        }
        noteSeen = true;
        // A note after the majority was recorded, its floor recorded too: trades waiting for the relays left go.
        if (majorityRecorded) reading.letTradesGo();
      }
      if (!read.answered) return;
      answers++;
      if (settled || answers * 2 <= relays.length) return;
      settled = true;
      // A strict majority answered in full, their floors recorded: read for good on this installation.
      if (await _notes.recordReading(
            key.network,
            fingerprint,
            floor: null,
            answered: true,
          )
          case Err()) {
        log.info('P2P recovery note: reading not recorded');
      }
      majorityRecorded = true;
      // Trades go once a note was seen, or for a key read for good at an earlier run; a majority without a note for a key never read for good waits for the relays left (security review of #302, R9): a minority may hold the only note.
      if (noteSeen || readEarlier) reading.letTradesGo();
    }

    await Future.wait([for (final relay in relays) readOne(relay)]);
    final majority = answers * 2 > relays.length;
    if (!majority) log.info('P2P recovery note: not read');
    reading.end(
      majority: majority,
      highest: highest,
      at: _clock(),
      notes: notes,
      relays: relays.length,
    );
  }

  /// One relay's reading: the note its events hold, and whether it gave its whole answer and its events were read within the reading's deadline. A failure of this relay's reading, whatever it is, makes it a relay that did not answer, and leaves the others' (review of #302); an [Error] is reported to the zone.
  Future<({GarageRecoveryReading? note, bool answered})> _readRelay(
    Uri relay,
    List<NostrRelayFilter> filters,
    List<NostrKeyPair> identities,
    Stopwatch clock,
  ) async {
    try {
      final read = await _relays.readOnOwnSession(relay, filters);
      final left = _readDeadline - clock.elapsed;
      if (left <= Duration.zero) return (note: null, answered: false);
      if (read.events.isEmpty) return (note: null, answered: read.complete);
      return switch (await _compute.readNotes(
        identities,
        read.events,
        limit: left,
      )) {
        Ok(:final value) => (note: value, answered: read.complete),
        Err() => (note: null, answered: false),
      };
    } on Object catch (error, trace) {
      if (error is! Exception) Zone.current.handleUncaughtError(error, trace);
      return (note: null, answered: false);
    }
  }

  /// The writes of the opening of the tab of [network], for every key in use there: the key of new trades ([forNewTrade]) at once, after the reading started for it; every other one after its own delay ([spreadWait], #309) counted from the moment Tor is ready, its reading started then.
  Future<void> _writeAll(
    RobosatsNetwork network,
    Future<GarageKeyFingerprint?> forNewTrade,
  ) async {
    final Set<GarageKeyFingerprint> keys;
    switch (await _keysInUse(network)) {
      case Ok(:final value):
        keys = value;
      case Err():
        return;
    }
    // Whatever the key of new trades gave, a failure included (reported by [opened]): the keys in use are written.
    final first = await forNewTrade.then<GarageKeyFingerprint?>(
      (value) => value,
      onError: (Object _) => null,
    );
    await Future.wait([
      for (final fingerprint in keys)
        _writeAtOpening(
          RobotSlot(network, fingerprint, 0),
          spread: fingerprint != first,
        ),
    ]);
  }

  /// The write of the opening for the key of [robot], after its delay when [spread], counted from the moment Tor is ready.
  Future<void> _writeAtOpening(RobotSlot robot, {required bool spread}) async {
    if (spread) {
      // The delay counts from Tor ready (delta review of #309): counted from the opening, it ran out while Tor started, and the key reached the relays with the key of new trades. Tor not ready in time: nothing read nor written, as for any reading.
      if (!await _torReady() || _closed) return;
      final waited = Completer<void>();
      late final Timer timer;
      timer = _startTimer(_spreadWait(), () {
        _pending.remove(timer);
        waited.complete();
      });
      _pending.add(timer);
      // A delay [close] cancelled never ends: nothing is read nor written for the key.
      await waited.future;
    }
    await _writeForRobot(robot, opening: true);
  }

  /// The note of the key of [robot] written, the key found as a trade finds it ([GarageKeyRepository.ofSlot]); nothing when it is no longer there. At the [opening] of the tab, only when the relays do not keep it fresh (#309).
  Future<void> _writeForRobot(RobotSlot robot, {bool opening = false}) async {
    switch (await _keys.ofSlot(robot)) {
      case Ok(:final value):
        await _write(value, opening: opening);
      case Err():
        return;
    }
  }

  /// The note of [key] written on every relay of its network, after the write before it of the same key, whatever that one gave: its failure was reported to its own caller, and never stops the writes after it (review of #302).
  Future<void> _write(NetworkGarageKey key, {required bool opening}) {
    final fingerprint = switch (key.fingerprint) {
      Ok(:final value) => value,
      Err() => null,
    };
    if (fingerprint == null) return Future.value();
    final id = (key.network, fingerprint);
    final previous = _writes[id] ?? Future<void>.value();
    final next = previous
        .then<void>((_) {}, onError: (Object _) {})
        .then((_) => _writeNow(key, fingerprint, opening: opening));
    _writes[id] = next;
    return next;
  }

  Future<void> _writeNow(
    NetworkGarageKey key,
    GarageKeyFingerprint fingerprint, {
    required bool opening,
  }) async {
    final id = (key.network, fingerprint);
    // A reading older than its freshness is done again first, once for this write (security review of #302, R8): a run may last days.
    var reading = _readingOf(key, fresh: true);
    if (reading == null) return;
    // Never without a reading of this run that reached a majority (review of #302): a note written since by another device may be higher than all the device knew.
    var run = await reading.ended.future;
    // A write that waited for a reading which ended long ago (after a write before it, say) reads again too, or waits for the reading another trade or write started.
    if (run.majority && _clock().difference(run.at) > noteReadFreshness) {
      reading = _readingOf(key, fresh: true);
      if (reading == null) return;
      run = await reading.ended.future;
    }
    if (!run.majority) return;
    final int highest;
    switch (await _standing(key.network, fingerprint)) {
      case Ok(value: NewTradeStanding(:final highestKnown)):
        final known = [highestKnown, run.highest].nonNulls;
        if (known.isEmpty) return;
        highest = known.reduce(max);
      case Err():
        return;
    }
    // A write of this run already had a note at least as high accepted (a trade confirmed during the key's delay, reviews of #309): the opening adds nothing. A robot reserved since, higher, is written.
    if (opening && (_published[id] ?? -1) >= highest) {
      log.info('P2P recovery note: written in this run, not written again');
      return;
    }
    // The opening writes only what the relays do not keep fresh (#309); a confirmed trade always writes.
    if (opening && _keptFresh(run, highest)) {
      log.info('P2P recovery note: fresh on the relays, not written');
      return;
    }
    if (!await _torReady()) return;
    final relays = nostrRelaysOfNetwork(_federation, key.network);
    if (relays.isEmpty) return;
    switch (await _compute.composeNote(
      key.key.recoveryNostrKeyPair,
      accountIndex: highest,
      now: _clock(),
    )) {
      case Ok(value: Ok(value: final note)):
        final outcomes = await Future.wait([
          for (final relay in relays) _relays.publishOnOwnSession(relay, note),
        ]);
        if (outcomes.whereType<NostrRelayAccepted>().length * 2 >
            relays.length) {
          _published.update(
            id,
            (accepted) => max(accepted, highest),
            ifAbsent: () => highest,
          );
        }
      case Ok(value: Err()) || Err():
        log.info('P2P recovery note: not composed');
    }
  }

  /// Whether the reading [run] found the note of the key kept fresh on the relays, so that the opening of the tab leaves it as it is (#309): the latest note read ([GarageRecoveryNote.latestOf], the one the official client would keep) says at least [highest], the index this write would carry, and a strict majority of the network's relays gave a note that says at least [highest], dated by its rumor less than [recoveryNoteRewriteAfter] ago and not in the future by the device's clock. Anything else writes, as before: a note missing, older, lower, newer but lower (the official client would keep it), dated in the future, or held by too few relays.
  bool _keptFresh(_Run run, int highest) {
    final now = _clock();
    bool fresh(GarageRecoveryReading note) {
      final age = now.difference(
        DateTime.fromMillisecondsSinceEpoch(note.createdAt * 1000, isUtc: true),
      );
      return !age.isNegative && age < recoveryNoteRewriteAfter;
    }

    final latest = GarageRecoveryNote.latestOf(run.notes);
    if (latest == null || latest.accountIndex < highest || !fresh(latest)) {
      return false;
    }
    final holding = run.notes
        .where((note) => note.accountIndex >= highest && fresh(note))
        .length;
    return holding * 2 > run.relays;
  }

  /// Whether the embedded Tor is ready, waiting for it at most [noteTorWait]; `true` where nothing reports it, `false` when its reports end without « ready » (review of #302).
  Future<bool> _torReady() async {
    final reports = _torReports;
    if (reports == null) return true;
    try {
      return await reports()
          .any((report) => report.state == P2pTorState.ready)
          .timeout(_torWait);
    } on Exception {
      return false;
    }
  }

  /// [work], whose failure stays out of the trades and the screens: an [Error], a bug, is reported to the zone, so that this optional path never makes a trade fail.
  static Future<void> _guarded(Future<void> work) => work.then(
    (_) {},
    onError: (Object error, StackTrace trace) {
      if (error is! Exception) Zone.current.handleUncaughtError(error, trace);
    },
  );
}

/// The end of a reading: whether it reached a majority, the highest index of the notes it read, when it ended by the clock of the notes, the latest note of each relay that gave one (#309), and the number of the network's relays.
typedef _Run = ({
  bool majority,
  int? highest,
  DateTime at,
  List<GarageRecoveryReading> notes,
  int relays,
});

/// The reading of one key's note in one run of the app.
final class _Reading {
  /// Completes when a new trade of the key may go: a strict majority of the relays gave their whole answer, the floors they gave recorded, and a note was seen or the key was read for good at an earlier run; else when a note comes after the majority, or when the reading ends.
  final Completer<void> tradesGo = Completer<void>();

  /// The end of the reading.
  final Completer<_Run> ended = Completer();

  /// When the reading ended, by the clock of the notes; `null` while it runs.
  DateTime? endedAt;

  void letTradesGo() {
    if (!tradesGo.isCompleted) tradesGo.complete();
  }

  void end({
    required bool majority,
    required int? highest,
    required DateTime at,
    required List<GarageRecoveryReading> notes,
    required int relays,
  }) {
    letTradesGo();
    if (!ended.isCompleted) {
      endedAt = at;
      ended.complete((
        majority: majority,
        highest: highest,
        at: at,
        notes: List<GarageRecoveryReading>.unmodifiable(notes),
        relays: relays,
      ));
    }
  }
}
