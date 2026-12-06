import 'dart:async';

import 'package:bull_logger/bull_logger.dart';
import 'package:meta/meta.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart'
    show
        Federation,
        OrderNotAvailable,
        OrderNotFound,
        RobosatsNetwork,
        RobotUnknown;

import 'found_order.dart';
import 'garage_key_fingerprint.dart';
import 'garage_keyring.dart';
import 'network_garage_key.dart';
import 'p2p_failure.dart';
import 'p2p_tor_state.dart';
import 'repositories/trade_record_repository.dart' show NoteBinding;
import 'repositories/words_note_repository.dart';
import 'robot_binding.dart';
import 'robot_on_coordinator_face.dart';
import 'robot_request_limiter.dart';
import 'usecases/read_robot_on_coordinator_usecase.dart';
import 'usecases/release_robot_usecase.dart';
import 'words_note_links.dart';

/// The shortest wait before each background read of a robot bound again from a note (#81, design note § 4; every such robot since #365): the reads never leave together, and never at the moment the note was read.
const wordsNoteRobotReadGap = Duration(seconds: 20);

/// How much more, drawn at random for each read, the wait before a background read may last: from [wordsNoteRobotReadGap] to that plus this.
const wordsNoteRobotReadSpread = Duration(seconds: 40);

/// What the links of the note of the words do on this device (#81, design note `docs/design/garage-key-from-the-words.md` § 4, « What a link does on a device », the second half of step 5): the robots bound again from them, those robots read at their coordinator in the background with their last order (the history after a restore, #365), and the rule that decides, for one robot, what its links say ([WordsNoteLinks.linksOf]).
///
/// - **Which robots**: those of a key of this device on the network read, an internal Garage Key activated on it (its index and the fingerprint recorded when it was activated) or the external Garage Key of its vault slot, named by a link of either network's notes, by the key's number (an internal key of the link's network with that fingerprint) or by `x` and the first 16 characters of the key's fingerprint, whatever the key. A link for a key this device does not have does nothing.
/// - **Before any request**, each link of a robot without a binding that [WordsNoteLinks.linksOf] finds bindable binds it again ([WordsNoteRepository.restoreBinding], the third writer of `robot_bindings`, beside the bind of `FetchRobotUsecase` and the reservation of a new trade's robot), provenance `acknowledged`, and marks the links that produced it; a conflict, a handle without a valid identity, an alias the embedded list no longer has, a coordinator changed or one of the other network binds nothing and sends nothing. A bound robot keeps its binding, whatever a link says.
/// - **Read in the background**: each robot bound again from a note, with no trade record on this device, not seen without an active order and not set aside, whatever its links say of its trade (#365, decided on 2026-12-06: before, only those marked in progress), once per run of the app, one at a time, in a random order, each after a wait of [wordsNoteRobotReadGap] to that plus [wordsNoteRobotReadSpread] drawn at random and once Tor is ready, by `ReadRobotOnCoordinatorUsecase`, the read of the Garage's panel, at the coordinator of its binding only; what the database says of the robot is read again just before, so that a robot recorded, set aside or seen closed meanwhile (its sheet opened, its panel shown) is not read. A `RobotUnknown` sets the binding aside at once.
/// - **Its last order** (#365): a robot shown without an active order and with a last order has that order read at once, at the same coordinator, with the short header, by `RecoverTradeUsecase.recordEnded`: an order at an end that leaves nothing due (14, 5, 17, 18) is recorded recovered and closed, as its sheet records it (#354), at the moment the pass began, so that the history orders the pass's lines by their robots' indexes; an order cancelled or still in progress is never recorded, nothing is ever taken over or paid. Only then is the robot recorded as seen without an active order (`closed_seen_at`): after no last order, an order recorded or already recorded, cancelled, not found, not available, or of which it is no participant; never after an order still in progress, an answer that did not come or a record refused, so that the next run reads it again. The robot's sessions are closed after both reads.
/// - The links are kept whatever the majority of the reading that gave them: a valid note is authentic, and the majority only keeps a write from carrying less than the relays hold, and the lookup of a robot the note says nothing of (step 8) from concluding too early.
/// - **When**: after each reading of the note, after a reading that did not get as far (Tor not ready, no relay), and when the keys change without a reading ([keysChanged]: an external key imported, an internal key activated); each pass ends with [passes], which the Garage's panel follows.
/// - Nothing here waits for a coordinator, delays a trade, or reaches a screen but through [passes]; the log holds counts and fixed words only.
final class WordsNoteBindings {
  final WordsNoteRepository _notes;

  /// `GarageKeyBookRepository.activatedKeys`: the internal Garage Keys activated on a network, with their fingerprints.
  final Future<Result<List<ActivatedGarageKey>, P2pFailure>> Function(
    RobosatsNetwork network,
  )
  _activated;

  /// The fingerprint of the external Garage Key of a network's vault slot, `null` when the slot is empty.
  final Future<Result<GarageKeyFingerprint?, P2pFailure>> Function(
    RobosatsNetwork network,
  )
  _external;

  /// `TradeRecordRepository.noteBindingsOf`: the bindings of a network, read only.
  final Future<Result<List<NoteBinding>, P2pFailure>> Function(
    RobosatsNetwork network,
  )
  _bindings;

  /// `TradeRobots.robotOfSlot`: the robot of a slot, its key derived again and its fingerprint compared.
  final Future<Result<NetworkRobot, P2pFailure>> Function(RobotSlot slot)
  _robotOf;

  /// The read of the Garage's panel: the robot read back from the coordinator of its binding only.
  final ReadRobotOnCoordinatorUsecase _read;

  /// `RecoverTradeUsecase.recordEnded` (#365): the read of a robot's last order, recorded when it ended with nothing left due, never taken over.
  final Future<FoundOrderRead> Function(
    RobotSlot robot,
    int orderId, {
    required RobotCallOwner owner,
    required DateTime at,
  })
  _recordEnded;

  /// The robot's sessions closed once the calls of [_owner] ended.
  final ReleaseRobotUsecase _release;

  final Federation _federation;
  final DateTime Function() _clock;
  final Future<void> Function(Duration wait) _delay;
  final double Function() _random;

  /// The reports of the embedded Tor, which every background read waits for to be ready; `null` where nothing reports it (Tor taken as ready).
  final Stream<P2pTorReport> Function()? _torReports;

  /// The networks of each pass ended, for the Garage's panel, which reads where its robot stands again (#81).
  final StreamController<RobosatsNetwork> _passes =
      StreamController<RobosatsNetwork>.broadcast(sync: false);

  /// The owner of the background reads, released after each.
  final RobotCallOwner _owner = RobotCallOwner();

  /// The robots read in the background in this run, or waiting for it.
  final Set<RobotSlot> _scheduled = {};
  final List<RobotSlot> _queue = [];
  Future<void>? _reading;

  WordsNoteBindings({
    required this._notes,
    required this._activated,
    required this._external,
    required this._bindings,
    required this._robotOf,
    required this._read,
    required this._recordEnded,
    required this._release,
    required this._federation,
    required this._clock,
    required this._delay,
    required this._random,
    this._torReports,
  });

  /// A pass over the links of a network ended, bindings written or not: the Garage's panel of a robot reads where it stands again, with no request of its own unless the robot is now bound.
  Stream<RobosatsNetwork> get passes => _passes.stream;

  /// The keys of [network] changed without a reading (an external Garage Key imported, an internal one activated): the links already kept act for them at once, from the book alone, with no relay read. It never fails.
  void keysChanged(RobosatsNetwork network) => unawaited(linksRead(network));

  /// The links of [network] were read and kept: the robots of this device's keys they name are bound again where [WordsNoteLinks.linksOf] says so, then the robots bound again from a note are read in the background, with their last order. It never fails; a book that cannot be read binds nothing.
  Future<void> linksRead(RobosatsNetwork network) async {
    try {
      await _bindAgain(network);
    } on Object catch (error, trace) {
      if (error is! Exception) Zone.current.handleUncaughtError(error, trace);
      log.fine('P2P words note links: not bound again');
    }
    _passes.add(network);
  }

  Future<void> _bindAgain(RobosatsNetwork network) async {
    final internal = <(RobosatsNetwork, int), GarageKeyFingerprint>{};
    for (final each in RobosatsNetwork.values) {
      switch (await _activated(each)) {
        case Ok(:final value):
          for (final key in value) {
            internal[(each, key.index)] = key.fingerprint;
          }
        case Err():
          log.fine('P2P words note links: keys unreadable, nothing bound');
          return;
      }
    }
    final targets = <GarageKeyFingerprint>{
      for (final MapEntry(key: (each, _), value: fingerprint)
          in internal.entries)
        if (each == network) fingerprint,
    };
    switch (await _external(network)) {
      case Ok(value: final fingerprint?):
        targets.add(fingerprint);
      case Ok():
        break;
      case Err():
        // The vault refused the read: the external key's links wait for the next reading.
        log.fine('P2P words note links: external key unreadable');
    }
    final List<StoredWordsNoteLink> rows;
    switch (await _notes.allLinks()) {
      case Ok(:final value):
        rows = value;
      case Err():
        log.fine('P2P words note links: links unreadable, nothing bound');
        return;
    }
    if (rows.isEmpty) return;
    final bound = <(GarageKeyFingerprint, int), NoteBinding>{};
    for (final each in RobosatsNetwork.values) {
      switch (await _bindings(each)) {
        case Ok(:final value):
          for (final binding in value) {
            bound[(binding.robot.keyFingerprint, binding.robot.accountIndex)] =
                binding;
          }
        case Err():
          log.fine('P2P words note links: bindings unreadable, nothing bound');
          return;
      }
    }
    final named = <(GarageKeyFingerprint, int), List<StoredWordsNoteLink>>{};
    for (final row in rows) {
      for (final fingerprint in _keysNamedBy(row, targets, internal)) {
        named.putIfAbsent((fingerprint, row.link.robot), () => []).add(row);
      }
    }
    final counts = <String, int>{};
    void count(String word) =>
        counts.update(word, (n) => n + 1, ifAbsent: () => 1);
    final toRead = <RobotSlot>[];
    for (final MapEntry(key: (fingerprint, robot), value: links)
        in named.entries) {
      final slot = RobotSlot(network, fingerprint, robot);
      final binding = bound[(fingerprint, robot)];
      switch (WordsNoteLinks.linksOf(
        links,
        bound: binding?.coordinator,
        network: network,
        federation: _federation,
      )) {
        case RobotLinkToBind(:final identity, :final tag):
          switch (await _notes.restoreBinding(
            slot,
            identity,
            tag,
            at: _clock(),
          )) {
            case Ok(value: true):
              count('bound again');
              // Whatever its links say of its trade (#365): its last order may be one of the history.
              if (!links.any((link) => link.seenClosed)) toRead.add(slot);
            case Ok(value: false):
              // Bound meanwhile, by whatever writer: the binding that won stays, and the next reading looks again.
              count('bound meanwhile');
            case Err():
              count('not recorded');
          }
        case final RobotLinkBound links:
          count(links.restored ? 'bound from a note' : 'bound here');
          if (links.readInBackground &&
              !(binding?.tradeOpen ?? false) &&
              !(binding?.tradeClosed ?? false)) {
            toRead.add(slot);
          }
        case RobotLinksInConflict():
          count('in conflict');
        case RobotLinkWithoutIdentity():
          count('without identity');
        case RobotLinkCoordinatorGone():
          count('coordinator gone');
        case RobotLinkCoordinatorChanged():
          count('coordinator changed');
        case RobotLinkOnOtherNetwork():
          count('other network');
        case RobotWithoutLink():
          break;
      }
    }
    log.fine(
      'P2P words note links: ${named.length} robots of this device named, '
      '${counts.isEmpty ? 'nothing done' : ([...counts.keys]..sort()).map((word) => '$word ${counts[word]}').join(', ')}, '
      '${toRead.length} read in the background',
    );
    _schedule(toRead);
  }

  /// The keys of [targets] that [row] names: by the number of an internal Garage Key activated on the row's network with that fingerprint, or by `x` and the first 16 characters of the fingerprint.
  static Iterable<GarageKeyFingerprint> _keysNamedBy(
    StoredWordsNoteLink row,
    Set<GarageKeyFingerprint> targets,
    Map<(RobosatsNetwork, int), GarageKeyFingerprint> internal,
  ) {
    final key = row.link.key;
    if (key.startsWith('x')) {
      final prefix = key.substring(1);
      return targets.where((target) => target.hex.startsWith(prefix));
    }
    final index = int.tryParse(key);
    final fingerprint = index == null ? null : internal[(row.network, index)];
    return fingerprint != null && targets.contains(fingerprint)
        ? [fingerprint]
        : const [];
  }

  /// [robots] read in the background, each once per run.
  void _schedule(Iterable<RobotSlot> robots) {
    for (final robot in robots) {
      if (_scheduled.add(robot)) _queue.add(robot);
    }
    if (_reading != null || _queue.isEmpty) return;
    _reading = _readQueue()
        .then(
          (_) {},
          onError: (Object error, StackTrace trace) {
            if (error is! Exception) {
              Zone.current.handleUncaughtError(error, trace);
            }
          },
        )
        .whenComplete(() => _reading = null);
  }

  /// The background reads running, done when none is left; for the tests.
  @visibleForTesting
  Future<void> backgroundReads() => _reading ?? Future<void>.value();

  /// One robot at a time, drawn at random among those waiting, each after its wait; the orders recorded all at the moment the pass began.
  Future<void> _readQueue() async {
    final passAt = _clock();
    final counts = <String, int>{};
    void count(String word) =>
        counts.update(word, (n) => n + 1, ifAbsent: () => 1);
    try {
      await _readEach(passAt, count);
    } finally {
      if (counts.isNotEmpty) {
        log.fine(
          'P2P words note links: read in the background, '
          '${([...counts.keys]..sort()).map((word) => '$word ${counts[word]}').join(', ')}',
        );
      }
    }
  }

  Future<void> _readEach(DateTime passAt, void Function(String) count) async {
    while (_queue.isNotEmpty) {
      final slot = _queue.removeAt(
        (_random() * _queue.length).floor().clamp(0, _queue.length - 1),
      );
      await _delay(
        wordsNoteRobotReadGap +
            Duration(
              milliseconds:
                  (wordsNoteRobotReadSpread.inMilliseconds * _random()).floor(),
            ),
      );
      // Never a read before Tor is ready: a pass whose Tor never gets ready leaves its robots to a later pass.
      if (!await _torReady()) {
        log.fine('P2P words note links: Tor not ready, robots not read');
        _scheduled
          ..remove(slot)
          ..removeAll(_queue);
        _queue.clear();
        return;
      }
      // Read again just before the request: a robot recorded, set aside or seen closed meanwhile is not read (#365).
      final coordinator = await _stillToRead(slot);
      if (coordinator == null) {
        count('skipped');
        continue;
      }
      final NetworkRobot robot;
      switch (await _robotOf(slot)) {
        case Ok(:final value):
          robot = value;
        case Err():
          log.fine('P2P words note links: a robot not derived, not read');
          continue;
      }
      try {
        await _readWithLastOrder(robot, coordinator, passAt, count);
      } finally {
        await _release.execute(robot, owner: _owner);
      }
    }
  }

  /// The coordinator of [slot]'s binding when the robot is still one to read in the background: bound again from a note, with no trade record, not seen closed and not set aside; `null` otherwise, or when the database cannot be read.
  Future<CoordinatorIdentity?> _stillToRead(RobotSlot slot) async {
    final NoteBinding binding;
    switch (await _bindings(slot.network)) {
      case Ok(:final value):
        final found = value.where((each) => each.robot == slot).firstOrNull;
        if (found == null || found.tradeOpen || found.tradeClosed) return null;
        binding = found;
      case Err():
        return null;
    }
    switch (await _notes.linksNaming(slot)) {
      case Ok(:final value):
        return switch (WordsNoteLinks.linksOf(
          value,
          bound: binding.coordinator,
          network: slot.network,
          federation: _federation,
        )) {
          RobotLinkBound(readInBackground: true) => binding.coordinator,
          _ => null,
        };
      case Err():
        return null;
    }
  }

  /// [robot] read at the coordinator of its binding, [coordinator], then its last order when it has no active order, and only then seen closed when nothing is left to read of it (#365).
  Future<void> _readWithLastOrder(
    NetworkRobot robot,
    CoordinatorIdentity coordinator,
    DateTime passAt,
    void Function(String) count,
  ) async {
    final read = await _read.execute(
      robot,
      owner: _owner,
      seenClosedByCaller: true,
    );
    final int? lastOrder;
    switch (read) {
      case Ok(
        value: Ok(
          value: RobotOnCoordinatorFace(
            activeOrderId: null,
            :final lastOrderId,
          ),
        ),
      ):
        lastOrder = lastOrderId;
      case Ok(value: Ok()):
        count('active order');
        return;
      // « not known » only for a robot its coordinator does not know; a coordinator silent or answering wrong is no answer (review of PR 370, C2): these are the lines a user is asked to send.
      case Ok(value: Err(failure: RobotUnknown())):
        count('not known');
        return;
      case Ok(value: Err()):
        count('no answer');
        return;
      case Err():
        count('not read');
        return;
    }
    if (lastOrder != null) {
      final order = await _recordEnded(
        robot.slot,
        lastOrder,
        owner: _owner,
        at: passAt,
      );
      count(_wordOf(order));
      if (!_dealtWith(order)) return;
    } else {
      count('no last order');
    }
    await WordsNoteLinks.recordSeenClosed(
      _notes,
      robot.slot,
      coordinator,
      at: _clock(),
    );
  }

  /// Whether nothing is left to read of a robot whose last order gave [order]: recorded or already recorded, cancelled, not found, not available, or shown as an order the robot takes no part in; never an order still in progress, an answer that did not come or that the package refused (an answer about another number, a non-participant the package does not read: review of PR 370, C1), or a record refused. An end without a side, which the package never lets through (it asks for a consistent `is_buyer`), counts as dealt with: defensive only.
  static bool _dealtWith(FoundOrderRead order) => switch (order) {
    FoundOrderShown(view: FoundOrderAtEnd(), recordProblem: null) => true,
    FoundOrderShown(view: FoundOrderCancelled()) => true,
    FoundOrderNotParticipant() => true,
    FoundOrderNotRead(failure: OrderNotFound() || OrderNotAvailable()) => true,
    _ => false,
  };

  /// The fixed word of the log for [order].
  static String _wordOf(FoundOrderRead order) => switch (order) {
    FoundOrderShown(view: FoundOrderAtEnd(), recorded: _?) => 'recorded',
    FoundOrderShown(view: FoundOrderAtEnd(), recordProblem: null) =>
      'already recorded',
    FoundOrderShown(view: FoundOrderAtEnd()) => 'not recorded',
    FoundOrderShown(view: FoundOrderCancelled()) => 'cancelled',
    FoundOrderShown(view: FoundOrderInProgress()) => 'in progress',
    FoundOrderTakenOver() => 'in progress',
    FoundOrderNotParticipant() => 'not a participant',
    FoundOrderNotRead(failure: OrderNotFound() || OrderNotAvailable()) =>
      'order not found',
    FoundOrderNotRead() => 'order no answer',
    FoundOrderRefused() => 'order refused',
  };

  /// Whether the embedded Tor is ready, waiting for it as long as its reports go on; `true` where nothing reports it, `false` when its reports end without « ready ».
  Future<bool> _torReady() async {
    final reports = _torReports;
    if (reports == null) return true;
    try {
      return await reports().any((report) => report.state == P2pTorState.ready);
    } on Exception {
      return false;
    }
  }
}
