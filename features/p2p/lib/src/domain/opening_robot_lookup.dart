import 'dart:async';

import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart' show RobosatsNetwork;

import 'garage_opening.dart';
import 'network_garage_key.dart';
import 'p2p_failure.dart';
import 'p2p_tor_state.dart';
import 'usecases/look_up_robot_usecase.dart';

/// The robot the Garage would open on, looked up at every coordinator at the first showing of the P2P tab of a network in the run, without the Garage (#360, its second pull request; design note `docs/design/garage-key-from-the-words.md` § 5), as the official client presents its robot at start-up (`contexts/GarageContext.tsx:96-104` of the reference).
///
/// Once per network and run of the app, once the tab has stayed shown [lookupAfter] (a tab left before then looks nothing up, and its next showing waits again), once the note of the words of the run was read as far as a new trade waits for it ([noteWait] at most, as the Garage's panel waits) and Tor is ready: the key new trades take (`GarageKeyRepository.forNewTrade`, which the tab's recovery note already reads at that moment), the robot the Garage would open on over the device's records (`GarageNavigation.robotOf`, else the first usable robot from index 0), then [LookUpRobotUsecase] for it, with its plan, its guard, its run's memory and its rule of the binding: nothing is sent for a robot bound, reserved, named by a link, or for the robot the next trade of a key the device knows would take; a robot one coordinator alone knows is bound there. The Garage's panel, opened meanwhile or later, takes what it found, with no second request.
///
/// It sends nothing of its own, shows nothing, and keeps nothing but the networks shown and those it ran for. Only `P2pRouter` calls [opened] and [left]: `robot_bindings_architecture_test.dart` pins them, as the one lookup without a panel.
final class OpeningRobotLookup {
  /// How long the tab is shown before its robot is looked up, as a robot shown in the Garage.
  static const lookupAfter = Duration(seconds: 2);

  final Future<Result<NetworkGarageKey, P2pFailure>> Function(
    RobosatsNetwork network,
  )
  _keyForNewTrade;
  final Stream<Result<GarageRecords, P2pFailure>> Function(NetworkGarageKey key)
  _records;
  final GarageNavigation _navigation;
  final LookUpRobotUsecase Function() _lookUp;

  /// `WordsNoteSync.readingUnderway`: the reading of the note of the words of a network a new trade would still wait for, or `null`.
  final Future<void>? Function(RobosatsNetwork network)? _noteReading;
  final Duration _noteWait;

  /// The reports of the embedded Tor; `null` where nothing reports it (Tor taken as ready).
  final Stream<P2pTorReport> Function()? _torReports;
  final Future<void> Function(Duration wait) _delay;

  /// The tab of each network shown now, by the token of that showing: [left] ends it, and a lookup waiting for its two seconds goes only while that very showing lasts (review of PR 366, C1).
  final Map<RobosatsNetwork, Object> _showing = {};

  /// The networks whose lookup was launched in this run: once each.
  final Set<RobosatsNetwork> _launched = {};

  OpeningRobotLookup({
    required this._keyForNewTrade,
    required this._records,
    required this._navigation,
    required this._lookUp,
    required this._noteWait,
    this._noteReading,
    this._torReports,
    Future<void> Function(Duration wait)? delay,
  }) : _delay = delay ?? Future<void>.delayed;

  /// The P2P tab of [network] is shown (called at each build while it is): when it was not shown already and no lookup was launched for [network] in this run, the robot the Garage would open on is looked up in the background once the tab has stayed shown [lookupAfter]; later calls while it is shown do nothing.
  void opened(RobosatsNetwork network) {
    if (_launched.contains(network) || _showing.containsKey(network)) return;
    final showing = Object();
    _showing[network] = showing;
    unawaited(_afterShown(network, showing));
  }

  /// The P2P tab of [network] is no longer shown (the page left, or another network shown): a lookup still waiting for its two seconds does not go, and the next showing waits its own (review of PR 366, C1); a lookup already launched goes on, as for a Garage's panel closed.
  void left(RobosatsNetwork network) => _showing.remove(network);

  /// The lookup, launched only when the showing [showing] of [network] lasted [lookupAfter], once per network and run.
  Future<void> _afterShown(RobosatsNetwork network, Object showing) async {
    await _delay(lookupAfter);
    if (!identical(_showing[network], showing) || !_launched.add(network)) {
      return;
    }
    await _lookUpOpening(network);
  }

  Future<void> _lookUpOpening(RobosatsNetwork network) async {
    // As the Garage's panel: never while the note of the words of the run is read, [_noteWait] at most.
    if (_noteReading?.call(network) case final reading?) {
      try {
        await reading.timeout(_noteWait, onTimeout: () {});
      } on Exception {
        // A reading that failed holds nothing back.
      }
    }
    if (!await _torReady()) return;
    final NetworkGarageKey key;
    switch (await _keyForNewTrade(network)) {
      case Ok(:final value):
        key = value;
      case Err():
        return;
    }
    final records = await _firstOf(_records(key));
    // Records that cannot be read tell no robot: nothing is looked up.
    if (records is Err) return;
    final robot = switch (_navigation.robotOf(key, records)) {
      final slot? => key.robotOf(slot),
      null => switch (key.firstUsableRobot(0)) {
        Ok(:final value) => value,
        Err() => null,
      },
    };
    if (robot == null) return;
    await _lookUp().execute(key, robot);
  }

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

  /// The first records [follow] gives, its watches then cancelled.
  static Future<Result<GarageRecords, P2pFailure>> _firstOf(
    Stream<Result<GarageRecords, P2pFailure>> follow,
  ) {
    final first = Completer<Result<GarageRecords, P2pFailure>>();
    late final StreamSubscription<Result<GarageRecords, P2pFailure>> listening;
    listening = follow.listen(
      (records) {
        if (first.isCompleted) return;
        first.complete(records);
        unawaited(listening.cancel());
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!first.isCompleted) first.complete(const Err(P2pStorageFailure()));
      },
      onDone: () {
        if (!first.isCompleted) first.complete(const Err(P2pStorageFailure()));
      },
    );
    return first.future;
  }
}
