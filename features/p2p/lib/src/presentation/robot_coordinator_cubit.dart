import 'dart:async';
import 'dart:math' show Random;

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart'
    show Coordinator, CoordinatorFailure, RobosatsNetwork, RobotUnknown;

import '../domain/network_garage_key.dart';
import '../domain/p2p_failure.dart';
import '../domain/p2p_tor_state.dart';
import '../domain/recovery_note_sync.dart' show newTradeNoteWait;
import '../domain/robot_binding.dart';
import '../domain/robot_host.dart';
import '../domain/robot_on_coordinator_face.dart';
import '../domain/robot_request_limiter.dart';
import '../domain/tor_wait.dart';
import '../domain/usecases/acknowledge_garage_key_history_usecase.dart';
import '../domain/usecases/list_robot_hosts_usecase.dart';
import '../domain/usecases/look_up_robot_usecase.dart';
import '../domain/usecases/put_robot_on_coordinator_usecase.dart';
import '../domain/usecases/read_robot_at_named_coordinators_usecase.dart';
import '../domain/usecases/read_robot_on_coordinator_usecase.dart';
import '../domain/usecases/read_robot_standing_usecase.dart';
import '../domain/usecases/release_robot_usecase.dart';
import '../domain/usecases/watch_p2p_tor_state_usecase.dart';
import 'robot_coordinator_state.dart';

/// The panel of one robot of the Garage: where the robot stands with a coordinator, read on the device, then what its coordinator says of it.
///
/// There is one per robot shown, made from the Garage Key of the Garage and the robot's index, and closed when the user moves to another robot or leaves the Garage.
/// It derives the robot from the key only when it calls a use case, and keeps no robot: its states hold no token, no key and no fingerprint.
///
/// A robot that no coordinator received from this device is put on one only by [putOn], which the screen calls once the user chose a coordinator in « Select Host » and confirmed it.
/// For a key of unknown history (pasted, or whose draw this device could not record), « Select Host » first asks the user's acknowledgement, which only [acknowledge] records, on « I understand ».
/// A robot bound to a coordinator of its network is read back from it at once when Tor is ready, as the official client reads its robots each time it shows them; the coordinator is always the one the binding names, never one a screen gives.
/// Closing it releases the robot ([ReleaseRobotUsecase]) for this panel's calls only: their requests still waiting are dropped, one already sent ends and its answer is ignored; a call of the robot's trade (its watch, its chat, its actions) goes on (#251, security review of PR 274, C1); a closed cubit records and sends nothing more, whatever is asked of it.
/// A robot that nothing on the device places (no binding, no link of the note of the words), shown for two seconds once the note was read as far as a new trade waits for, is looked up at every coordinator of its network, read-only, by [LookUpRobotUsecase] (#360), with no button: the cubit only times it, once per display and on « Retry », and shows what each coordinator answered.
/// The rules (binding, places, retries, refusal caps, proof of the key pair, which history needs the acknowledgement) are the use cases' and the domain's: this cubit only calls them and shows what they return.
class RobotCoordinatorCubit extends Cubit<RobotCoordinatorState> {
  final NetworkGarageKey _key;
  final int _index;
  final ReadRobotStandingUsecase _readStanding;
  final PutRobotOnCoordinatorUsecase _putOnCoordinator;
  final ReadRobotOnCoordinatorUsecase _readOnCoordinator;
  final ReleaseRobotUsecase _release;
  final WatchP2pTorStateUsecase _watchTor;
  final ListRobotHostsUsecase _listHosts;
  final AcknowledgeGarageKeyHistoryUsecase _acknowledge;

  /// How long a request runs before the panel says it is still waiting.
  final Duration _stillWaitingAfter;

  /// The passes of `WordsNoteBindings` over the links of the note of the words, by network (#81): a robot shown without a coordinator reads where it stands again after each pass of its network; `null` where nothing reads the note.
  final Stream<RobosatsNetwork>? _notePasses;
  StreamSubscription<RobosatsNetwork>? _passes;

  /// A pass ended while the panel was busy: where the robot stands is read again once it is done.
  bool _passMissed = false;

  /// « Retry » pressed under a coordinator of a robot in conflict while the other coordinator was still being read (#349, functional review of PR 353, C1): the coordinators whose read failed are read again once that pass is done, once.
  bool _retryMissed = false;

  /// `WordsNoteSync.readingUnderway` (#345): the reading of the note of the words of a network while a new trade would still wait for it, or `null`; `null` where nothing reads the note.
  final Future<void>? Function(RobosatsNetwork network)? _noteReading;

  /// How long the panels say « Reading your robots' backup… » for one reading at most: the wait of a new trade for it.
  final Duration _noteReadingWait;

  /// The device's clock, which measures [_noteReadingWait] from the first panel that said a reading (#352).
  final DateTime Function() _now;

  /// When a panel first said « Reading your robots' backup… » for each reading of the note (#352): [_noteReadingWait] counts from then for every panel of that reading, a robot shown with the arrows and the Garage opened again included, never anew for each panel. Kept on the reading itself, and gone with it.
  static final Expando<DateTime> _readingFirstSaid = Expando(
    'reading first said',
  );

  /// The reading the panel last waited for (an empty future for a wait that began with a binding still to be written), and whether that wait is over ([_noteReadingWait] passed since a panel first said that reading): once over, the panel shows where the robot stands, even while that reading or the pass of its links still runs. A new reading starts a new wait; a wait that began with a binding still to be written is this panel's own.
  Future<void>? _readingWaited;
  bool _readingOver = false;
  Timer? _readingTimer;

  /// What the links of the note of the words said of the robot at the last read of where it stands, when it is bound (#345): a `RobotUnknown` of a binding bound again from a note, and a coordinator changed, are said with whether the note says the trade is in progress.
  RobotLinkBound? _boundLinks;

  /// Whether this device holds a trade record of the robot, at the last read of where it stands, when it is bound (#352): a `RobotUnknown` of its coordinator is then said in grey, with no « Retry ».
  bool _hasTradeRecord = false;

  /// The read of a robot the note of the words places at several coordinators, at each of them, without a binding (#349); `null` where nothing reads the note, and such a robot is only listed.
  final ReadRobotAtNamedCoordinatorsUsecase? _readAtNamed;

  /// What each coordinator of such a robot answered in this display of the panel, by alias: « Retry » reads again only those whose answer is not settled, and then, when several know the robot, those that know it (#383, `ReadRobotAtNamedCoordinatorsUsecase`).
  final Map<String, RobotNamedAnswer> _namedAnswers = {};

  /// What the panel showed once such a robot was read in this display: shown again, with no request, after a pass of the links; read again only on « Retry » (#349, once per display).
  RobotCoordinatorState? _conflictShown;

  /// The lookup of a robot that nothing on the device places, at every coordinator of its network (#360); `null` where nothing reads the note, and such a robot gets « Select Host » at once, as before.
  final LookUpRobotUsecase? _lookUp;

  /// How long the robot is shown before it is looked up: a robot passed over with the arrows is asked of nobody.
  final Duration _lookupAfter;
  Timer? _shownTimer;
  bool _shownLongEnough = false;

  /// What the lookup of this display showed once every request settled, nothing bound: shown again, with no request, after a pass of the links or an acknowledgement; looked up again only on « Retry » (once per display, as #349).
  _LookedUp? _lookupShown;

  /// The attempt said with the records that cannot be read after a lookup whose binding could not be written: « Retry » decides again from the answers kept, with no request.
  RobotAttempt? _lookupAttempt;

  /// Whether a lookup that ended with the robot no longer one to look up has read where the robot stands again in this display: once only, so that nothing loops.
  bool _lookupReread = false;

  /// The lines of the lookup running now, and the way to ask its failed lines again while it runs (functional review of PR 362, C3); `null` when none runs.
  Map<String, RobotNamedCoordinator>? _lookupLines;
  RobotLookupRetries? _lookupRetries;

  /// How long a panel whose robot the Garage moved to by itself waits before it reads anything (#275, [load]): drawn anew for each such panel.
  final Duration Function() _movedWait;
  Timer? _movedTimer;

  /// The panel says that a request is still waiting once it has run this long.
  static const stillWaitingAfter = Duration(seconds: 30);

  /// The wait of a panel whose robot the Garage moved to by itself (#275): from 2 to 8 seconds, at random, so that the read of that robot does not follow the read that moved the Garage (another robot's, at the same coordinator) by a few hundred milliseconds.
  static Duration movedWait() =>
      Duration(milliseconds: 2000 + Random.secure().nextInt(6000));

  /// A robot shown this long, nothing on the device placing it, is looked up at every coordinator (#360, design note § 5).
  static const lookupAfter = Duration(seconds: 2);

  StreamSubscription<P2pTorReport>? _torReports;
  TorWait _tor = TorWait.initializing;
  Timer? _stillWaiting;

  /// Whether a read of the database or a request is running: an action of the user meanwhile is ignored.
  bool _working = false;

  /// The owner of this panel's calls: its release stops them, never a call of the robot's trade (#251, security review of PR 274, C1).
  final RobotCallOwner _calls = RobotCallOwner();

  RobotCoordinatorCubit(
    this._key,
    this._index,
    this._readStanding,
    this._putOnCoordinator,
    this._readOnCoordinator,
    this._release,
    this._watchTor,
    this._listHosts,
    this._acknowledge, {
    this._stillWaitingAfter = RobotCoordinatorCubit.stillWaitingAfter,
    this._notePasses,
    this._noteReading,
    this._noteReadingWait = newTradeNoteWait,
    this._readAtNamed,
    this._lookUp,
    this._lookupAfter = RobotCoordinatorCubit.lookupAfter,
    this._movedWait = RobotCoordinatorCubit.movedWait,
    this._now = DateTime.now,
  }) : super(const RobotStandingReading());

  /// Follows Tor and reads where the robot stands: when the panel is shown.
  ///
  /// It starts nothing: the book of the tab starts Tor. A closed cubit does nothing.
  /// Two seconds later, a robot that nothing on the device places is looked up at every coordinator ([LookUpRobotUsecase]), where the lookup is given.
  /// [movedByItself], a robot the Garage moved to by itself while shown, not by a gesture (#275, `GarageWithKey.movedByItself`): the panel says it is reading and does nothing for [movedWait] (from 2 to 8 seconds, at random), then loads as any panel; closed meanwhile, nothing is read nor sent. A robot shown by the user's gesture or at the opening of the Garage is read at once.
  Future<void> load({bool movedByItself = false}) async {
    if (isClosed) return;
    if (movedByItself) {
      _movedTimer ??= Timer(_movedWait(), () => unawaited(load()));
      return;
    }
    _torReports ??= _watchTor.execute().listen(_onTor);
    _passes ??= _notePasses?.listen(_onNotePass);
    if (_lookUp != null) {
      _shownTimer ??= Timer(_lookupAfter, _onShownLongEnough);
    }
    await _settle();
  }

  /// The robot has been shown long enough to be looked up: a panel waiting for it reads where the robot stands again, which starts the lookup; a busy one does it once done.
  void _onShownLongEnough() {
    _shownLongEnough = true;
    if (isClosed || state is! RobotLookingUp) return;
    if (_working) {
      _passMissed = true;
    } else {
      unawaited(_settle());
    }
  }

  /// A pass over the links of the note of the words of [network] ended: a robot of that network still shown without a coordinator reads where it stands again (its binding may be back, or a link may now name it), sending nothing unless it is now bound; a panel busy reads it again once done.
  void _onNotePass(RobosatsNetwork network) {
    if (isClosed || network != _key.network) return;
    if (_working) {
      _passMissed = true;
      return;
    }
    if (state
        case RobotWithoutCoordinator() ||
            RobotStandingReading() ||
            RobotReadingNote() ||
            RobotNamedAtSeveral() ||
            RobotKnownNowhere() ||
            RobotLookingUp()) {
      unawaited(_settle());
    }
  }

  /// The coordinators « Select Host » lists for this robot's network, in the order of the federation.
  List<RobotHost> hosts() => _listHosts.execute(_key.network).choices;

  /// Puts the robot on [coordinator], which the user chose in « Select Host » and confirmed: the robot's first contact, which binds it to that coordinator for good.
  ///
  /// Only for a robot that no coordinator received from this device, whose key needs no acknowledgement, once Tor is ready, and while nothing else runs; ignored otherwise.
  /// So a robot of a key whose history the user has not acknowledged is refused here too, before any use case, whatever the screen asks.
  Future<void> putOn(Coordinator coordinator) async {
    if (isClosed) return;
    final current = state;
    if (_working || current is! RobotWithoutCoordinator) return;
    if (!current.mayChooseHost) return;
    await _firstContact(coordinator);
  }

  /// Records that the user acknowledged the unknown history of the robot's key on its network ([AcknowledgeGarageKeyHistoryUsecase]), then reads where the robot stands again: only on « I understand » of « Robots from elsewhere », which « Select Host » asks first for such a key.
  ///
  /// Only for a robot that no coordinator received from this device, whose key needs it, once Tor is ready, and while nothing else runs; ignored otherwise, so a second tap records nothing more.
  /// It holds for the key on that network: its other robots go straight to the sheet, until an import of the key makes its history unknown again.
  /// A record that fails is shown on the robot ([RobotWithoutCoordinator.acknowledgementFailure]): nothing is recorded or sent, and « Select Host » asks again.
  /// A closed cubit records nothing: its panel is gone, and the Garage may show another key or network (security review of step 6).
  Future<void> acknowledge() async {
    if (isClosed) return;
    final current = state;
    if (_working || current is! RobotWithoutCoordinator) return;
    if (!current.maySelectHost || !current.needsAcknowledgement) return;
    _working = true;
    final Result<void, P2pFailure> recorded;
    try {
      recorded = await _acknowledge.execute(_key);
    } finally {
      _working = false;
    }
    if (isClosed) return;
    switch (recorded) {
      case Ok():
        await _settle();
      case Err(:final failure):
        if (state case final RobotWithoutCoordinator shown) {
          emit(shown.withAcknowledgementFailure(failure));
        }
    }
  }

  /// « Retry » after a failure: the database read again, or the robot read back from the coordinator of its binding, or the robot put on that same coordinator again when it said it does not know the robot or refused its key as too recent (`PutRobotOnCoordinatorUsecase` reads a bound robot back first, and makes a first contact only when the coordinator does not know it).
  ///
  /// For a binding bound again from the note of the words whose coordinator does not know the robot (#345), only when the note says its trade is in progress: the put, which reads it back there and never makes a first contact for such a binding, shown as a read; ignored otherwise.
  /// For a robot the note places at several coordinators (#349): the coordinators whose read failed with « Retry » shown are read again, without a binding, the others' answers kept, but those of coordinators that know the robot when several then do, read again after them (#383); pressed while the other coordinator is still being read, it is kept and done once that read is over (functional review of PR 353, C1), the bar under the title meanwhile (#352).
  /// For a robot looked up at every coordinator (#360): likewise, the coordinators whose request failed with « Retry » shown are asked again, and once the lookup ended, those that know the robot when several then do (#383, `LookUpRobotUsecase`).
  Future<void> retry() async {
    if (isClosed) return;
    if (_working) {
      // A lookup that runs asks its failed lines again at once (functional review of PR 362, C3); otherwise, as for a conflict, once it is over.
      if (_retryRunningLookup()) return;
      if (_retriesConflict(state)) {
        _retryMissed = true;
        // The press is taken: the bar says so until the coordinators it reads again are asked (#352); nothing leaves before the read under way ends.
        if (state case final RobotNamedAtSeveral shown when !shown.retryKept) {
          emit(RobotNamedAtSeveral(shown.coordinators, retryKept: true));
        }
      }
      return;
    }
    switch (state) {
      // The failed first contact, if any, stays with the robot until its standing can be read.
      case RobotStandingUnreadable(:final lastAttempt):
        await _settle(attempt: lastAttempt, again: true);
      case final RobotNamedAtSeveral shown when _retriesConflict(shown):
        await _settle(again: true);
      // A lookup (#360): the coordinators whose request failed with « Retry » shown are asked again, the others' answers kept.
      case final RobotLookingUp shown when _retriesConflict(shown):
        await _settle(again: true);
      case final RobotWithoutCoordinator shown when _retriesConflict(shown):
        await _settle(again: true);
      case RobotOnCoordinator(
        :final coordinator,
        activity: RobotFailed(:final problem),
      ):
        switch (problem.wayOut) {
          case RobotWayOut.readBack:
            await _readBack(coordinator);
          case RobotWayOut.firstContact:
            await _firstContact(coordinator);
          case RobotWayOut.none:
            return;
        }
      case RobotOnCoordinator(
        :final coordinator,
        activity: RobotUnknownToNoteCoordinator(inProgress: true),
      ):
        await _firstContact(coordinator, shown: RobotContactKind.read);
      case _:
        return;
    }
  }

  void _onTor(P2pTorReport report) {
    final previous = _tor;
    _tor = previous.after(report.state);
    if (_tor == previous || isClosed) return;
    switch (state) {
      case final RobotWithoutCoordinator current:
        emit(current.withTor(_tor));
      case RobotOnCoordinator(
        :final coordinator,
        activity: RobotWaitingForTor(),
      ):
        if (_tor == TorWait.ready) {
          unawaited(_readBack(coordinator));
        } else {
          emit(RobotOnCoordinator(coordinator, RobotWaitingForTor(_tor)));
        }
      // A robot the note places at several coordinators, waiting for Tor to read it there (#349).
      case RobotNamedAtSeveral(:final coordinators)
          when coordinators.any((line) => line.activity is RobotWaitingForTor):
        if (_tor == TorWait.ready) {
          if (_working) {
            _passMissed = true;
          } else {
            unawaited(_settle(again: true));
          }
        } else {
          emit(
            RobotNamedAtSeveral([
              for (final line in coordinators)
                line.activity is RobotWaitingForTor
                    ? RobotNamedCoordinator(
                        line.alias,
                        line.listed,
                        activity: RobotWaitingForTor(_tor),
                      )
                    : line,
            ], retryKept: _retryMissed),
          );
        }
      // A lookup waiting for Tor, or running (#360): it starts once Tor is ready; a busy panel does it once done.
      case RobotLookingUp(:final coordinators, :final running):
        emit(RobotLookingUp(coordinators, running: running, tor: _tor));
        if (_tor == TorWait.ready && running) {
          if (_working) {
            _passMissed = true;
          } else {
            unawaited(_settle());
          }
        }
      case _:
        return;
    }
  }

  /// Reads where the robot stands and shows it, with [attempt] when a first contact just failed; a robot bound to a coordinator of its network is read back once Tor is ready, unless [attempt] says why its last request failed.
  ///
  /// A robot the note of the words places at several coordinators is read at each of them once per display of the panel, and again only when [again] (« Retry », Tor become ready).
  Future<void> _settle({RobotAttempt? attempt, bool again = false}) async {
    if (isClosed) return;
    _working = true;
    try {
      if (state is RobotStandingUnreadable) emit(const RobotStandingReading());
      final RobotStanding standing;
      switch (switch (_robot()) {
        Ok(value: final robot) => await _readStanding.execute(robot),
        Err(:final failure) => Err<RobotStanding, P2pFailure>(failure),
      }) {
        case Ok(:final value):
          standing = value;
        case Err(:final failure):
          if (!isClosed) {
            emit(RobotStandingUnreadable(failure, lastAttempt: attempt));
          }
          return;
      }
      if (isClosed) return;
      final binding = standing.binding;
      _boundLinks = switch (standing.noteLinks) {
        final RobotLinkBound links when binding != null => links,
        _ => null,
      };
      _hasTradeRecord = binding != null && standing.hasTradeRecord;
      if (binding == null) {
        // What the links of the note of the words say of a robot they do not bind (#81, design note § 4): a coordinator changed or gone is shown as for a binding, with whether the note says its trade is in progress (#345), one of the other network as for a binding there; a conflict names its coordinators, from the note alone, and nothing is read (#345); any other link keeps « Select Host » disabled.
        switch (standing.noteLinks) {
          case RobotLinkCoordinatorChanged(
            :final alias,
            :final listed,
            :final open,
          ):
            emit(RobotCoordinatorChanged(alias, listed, inProgress: open));
          case RobotLinkCoordinatorGone(:final alias, :final open):
            emit(RobotCoordinatorChanged(alias, null, inProgress: open));
          case RobotLinkOnOtherNetwork(:final network):
            emit(RobotOnOtherNetwork(network));
          case RobotLinksInConflict(:final coordinators)
              when coordinators.length > 1:
            await _readConflict(coordinators, again: again);
          // Nothing on the device places the robot while the note is read: no « Select Host » until it got as far as a new trade waits for, 40 s at most. Never over a first contact that just failed, whose request may have left: the panel says what it got.
          case RobotWithoutLink() when attempt == null && _readsNote():
            emit(const RobotReadingNote());
          // A binding the pass of the links is about to write again: still the backup being read, not a robot bound elsewhere (#345, review of PR 350, R1).
          case RobotLinkToBind() when attempt == null && _awaitsBinding():
            emit(const RobotReadingNote());
          // Nothing on the device places the robot, the note read as far as a new trade waits for: it is looked up at every coordinator (#360), never over a first contact that just failed.
          case RobotWithoutLink()
              when _lookUp != null &&
                  (attempt == null || identical(attempt, _lookupAttempt)):
            await _lookUpShown(standing, again: again);
          case final links:
            emit(
              RobotWithoutCoordinator(
                needsAcknowledgement: standing.needsAcknowledgement,
                tor: _tor,
                lastAttempt: attempt,
                namedByNote: links.named,
              ),
            );
        }
        return;
      }
      if (standing.isBoundOnOtherNetwork) {
        emit(RobotOnOtherNetwork(binding.coordinator.network));
        return;
      }
      final hosts = _listHosts.execute(_key.network);
      switch (hosts.boundTo(binding)) {
        case Ok(value: final coordinator):
          if (attempt != null) {
            emit(
              RobotOnCoordinator(
                coordinator,
                _failed(attempt.problem, RobotContactKind.create),
              ),
            );
          } else if (_tor != TorWait.ready) {
            emit(RobotOnCoordinator(coordinator, RobotWaitingForTor(_tor)));
          } else {
            _working = false;
            await _readBack(coordinator);
          }
        case Err():
          final alias = binding.coordinator.alias;
          emit(
            RobotCoordinatorChanged(
              alias,
              hosts.listed(alias),
              inProgress: _noteSaysInProgress,
            ),
          );
      }
    } finally {
      _working = false;
      if (!_afterMissedRetry()) _afterMissedPass();
    }
  }

  /// Whether « Retry » of [shown] reads again coordinators of a robot in conflict: one of its lines failed with « Retry » shown, or does not know the robot where the note says its trade is in progress.
  ///
  /// So for the lines of a lookup (#360), shown while it runs, for several coordinators that know the robot, or above « Select Host ».
  static bool _retriesConflict(RobotCoordinatorState shown) => switch (shown) {
    RobotNamedAtSeveral(:final coordinators) ||
    RobotLookingUp(:final coordinators) ||
    RobotWithoutCoordinator(lookedUp: final coordinators) => coordinators.any(
      (line) => switch (line.activity) {
        RobotFailed(:final problem) => problem.wayOut != RobotWayOut.none,
        RobotUnknownAtNamed(:final retry) => retry,
        _ => false,
      },
    ),
    _ => false,
  };

  /// « Retry » pressed while a lookup runs (functional review of PR 362, C3): each line whose request failed with « Retry » shown is asked again at once, and says « Looking for orders! » meanwhile. Whether one was.
  bool _retryRunningLookup() {
    final lines = _lookupLines;
    final retries = _lookupRetries;
    if (lines == null || retries == null || state is! RobotLookingUp) {
      return false;
    }
    var asked = false;
    for (final alias in [...lines.keys]) {
      final line = lines[alias];
      if (line == null) continue;
      if (line.activity case RobotFailed(
        :final problem,
      ) when problem.wayOut != RobotWayOut.none && retries.ask(alias)) {
        lines[alias] = RobotNamedCoordinator(
          line.alias,
          line.listed,
          activity: const RobotContacting(RobotContactKind.read),
        );
        asked = true;
      }
    }
    if (asked) {
      emit(RobotLookingUp(lines.values, running: true, tor: _tor));
    }
    return asked;
  }

  /// « Retry » pressed under a robot in conflict while the panel was busy: its failed coordinators read again now, once, where the robot stands read first, which also covers a pass of the links missed meanwhile. Whether it did.
  bool _afterMissedRetry() {
    if (!_retryMissed || isClosed) return false;
    _retryMissed = false;
    if (!_retriesConflict(state)) {
      // Nothing left to read again (the robot bound meanwhile, or no line with « Retry »): the bar goes.
      if (state case final RobotNamedAtSeveral shown when shown.retryKept) {
        emit(RobotNamedAtSeveral(shown.coordinators));
      }
      return false;
    }
    _passMissed = false;
    unawaited(_settle(again: true));
    return true;
  }

  /// A pass that ended while the panel was busy: where a robot still shown without a coordinator stands is read again.
  void _afterMissedPass() {
    if (!_passMissed || isClosed) return;
    _passMissed = false;
    if (state
        case RobotWithoutCoordinator() ||
            RobotReadingNote() ||
            RobotNamedAtSeveral() ||
            RobotKnownNowhere() ||
            RobotLookingUp()) {
      unawaited(_settle());
    }
  }

  /// A robot without a binding that the note of the words places at the coordinators [named] (#345): each the list gives with the very identity of the note is read there, with the short header and without a binding, once per display of the panel and again on « Retry » ([again]), each line showing its answer as it comes (#349); a robot one of them alone knows is bound there by the use case, and shown as any robot on its coordinator, from that very read.
  ///
  /// Where nothing reads the note, the coordinators are only listed. Called from [_settle], whose work this is.
  Future<void> _readConflict(
    List<RobotNamedIdentity> named, {
    required bool again,
  }) async {
    final readAtNamed = _readAtNamed;
    if (readAtNamed == null) {
      emit(
        RobotNamedAtSeveral([
          for (final each in named)
            RobotNamedCoordinator(each.alias, each.verified),
        ]),
      );
      return;
    }
    if (_conflictShown case final shown? when !again) {
      emit(switch (shown) {
        // A « Retry » kept meanwhile keeps its bar (#352).
        RobotNamedAtSeveral(:final coordinators) when _retryMissed =>
          RobotNamedAtSeveral(coordinators, retryKept: true),
        _ => shown,
      });
      return;
    }
    _conflictShown = null;
    final lines = {
      for (final each in named)
        each.alias: RobotNamedCoordinator(
          each.alias,
          each.verified,
          activity: switch ((each.verified, _namedAnswers[each.alias])) {
            (null, _) => null,
            (_, final answer?) when answer.settled => _activityOf(answer),
            _ when _tor != TorWait.ready => RobotWaitingForTor(_tor),
            _ => const RobotContacting(RobotContactKind.read),
          },
        ),
    };
    // With the bar of a « Retry » pressed meanwhile, kept until this read ends (#352).
    RobotNamedAtSeveral shownNow() =>
        RobotNamedAtSeveral([...lines.values], retryKept: _retryMissed);
    emit(shownNow());
    if (_tor != TorWait.ready) return;
    // « Still waiting for {coordinator}. » under each line still read after the same wait as for one coordinator (functional review of PR 353, C2); again from the read of a coordinator asked again (#383).
    void waitForSlowLines() {
      _stillWaiting?.cancel();
      _stillWaiting = Timer(_stillWaitingAfter, () {
        if (isClosed || state is! RobotNamedAtSeveral) return;
        var changed = false;
        for (final alias in [...lines.keys]) {
          final line = lines[alias];
          if (line == null) continue;
          if (line.activity case RobotContacting(:final kind, slow: false)) {
            lines[alias] = RobotNamedCoordinator(
              line.alias,
              line.listed,
              activity: RobotContacting(kind, slow: true),
            );
            changed = true;
          }
        }
        if (changed) emit(shownNow());
      });
    }

    waitForSlowLines();
    final NetworkRobot robot;
    switch (_robot()) {
      case Ok(:final value):
        robot = value;
      case Err(:final failure):
        emit(RobotStandingUnreadable(failure));
        return;
    }
    final read = await readAtNamed.execute(
      robot,
      owner: _calls,
      kept: [..._namedAnswers.values],
      onAnswer: (answer) {
        _namedAnswers[answer.alias] = answer;
        final line = lines[answer.alias];
        if (isClosed || line == null || state is! RobotNamedAtSeveral) return;
        lines[answer.alias] = RobotNamedCoordinator(
          line.alias,
          line.listed,
          activity: _activityOf(answer),
        );
        emit(shownNow());
      },
      // A coordinator that knows the robot read again after the others on « Retry » (#383): its line says « Looking for orders! » again meanwhile (functional review of PR 384, C2).
      onAskAgain: (alias) {
        final line = lines[alias];
        if (isClosed || line == null || state is! RobotNamedAtSeveral) return;
        lines[alias] = RobotNamedCoordinator(
          line.alias,
          line.listed,
          activity: const RobotContacting(RobotContactKind.read),
        );
        emit(shownNow());
        waitForSlowLines();
      },
    );
    _stillWaiting?.cancel();
    if (isClosed) return;
    switch (read) {
      case RobotConflictBound(:final coordinator, :final face):
        _namedAnswers.clear();
        emit(RobotOnCoordinator(coordinator, RobotKnown(face)));
      case RobotConflictAnswered(knownNowhere: true):
        emit(_conflictShown = const RobotKnownNowhere());
      case RobotConflictAnswered(:final answers):
        for (final answer in answers) {
          _namedAnswers[answer.alias] = answer;
          if (lines[answer.alias] case final line?) {
            lines[answer.alias] = RobotNamedCoordinator(
              line.alias,
              line.listed,
              activity: _activityOf(answer),
            );
          }
        }
        // What is shown again with no request is kept without the bar of a « Retry » pressed meanwhile (#352).
        _conflictShown = RobotNamedAtSeveral([...lines.values]);
        emit(shownNow());
      // The robot was to be bound (one coordinator alone knew it, or one alone announced an order in progress among several, #378) and its binding could not be written: the requests left, so the panel says that the records cannot be read, and « Retry » decides again from the answers kept, with no request (binding again only where one alone knew the robot).
      case RobotConflictUnrecorded(:final coordinator):
        emit(
          RobotStandingUnreadable(
            const P2pStorageFailure(),
            lastAttempt: RobotAttempt(
              coordinator,
              const RobotRequestRefused(P2pStorageFailure()),
            ),
          ),
        );
      case RobotConflictNotRead(:final failure?):
        emit(RobotStandingUnreadable(failure));
      // No longer a robot the note places at several coordinators without a binding (bound meanwhile): where it stands is read again at the next pass or display; meanwhile the coordinators as the note names them.
      case RobotConflictNotRead():
        emit(
          RobotNamedAtSeveral([
            for (final each in named)
              RobotNamedCoordinator(each.alias, each.verified),
          ]),
        );
    }
  }

  /// The robot, which nothing on the device places ([standing], no binding and no link), looked up at every coordinator of its network (#360, decided on 2026-12-01 and 2026-12-03): once it has been shown for [_lookupAfter], Tor ready, each coordinator this run holds no settled answer of asked at once ([LookUpRobotUsecase]), each line showing its answer as it comes; once per display, and again on « Retry » ([again]).
  ///
  /// One coordinator alone knows it: bound there by the use case, and shown as any robot on its coordinator, from that very read. None: the panel of today, « Select Host » included, with the lines above it when one of them failed. Several: their lines, nothing bound.
  /// A robot the use case does not look up (the robot the next trade of a key the device knows would take) gets the panel of today at once. Called from [_settle], whose work this is.
  Future<void> _lookUpShown(
    RobotStanding standing, {
    required bool again,
  }) async {
    final lookUp = _lookUp;
    if (lookUp == null) return;
    if (_lookupShown case final shown? when !again) {
      emit(_afterLookup(shown, standing));
      return;
    }
    final NetworkRobot robot;
    switch (_robot()) {
      case Ok(:final value):
        robot = value;
      case Err(:final failure):
        emit(RobotStandingUnreadable(failure));
        return;
    }
    final RobotLookupPlan plan;
    switch (await lookUp.plan(_key, robot)) {
      case Err(:final failure):
        if (!isClosed) emit(RobotStandingUnreadable(failure));
        return;
      case Ok(value: null):
        if (!isClosed) emit(_withoutCoordinator(standing));
        return;
      case Ok(value: final found?):
        plan = found;
    }
    if (isClosed) return;
    final lines = {
      for (final coordinator in plan.coordinators)
        coordinator.shortAlias: RobotNamedCoordinator(
          coordinator.shortAlias,
          coordinator,
          // A request of another lookup in flight to it (the robot the tab looked up): « Looking for orders! » at once (functional re-verification of PR 362, point 7).
          activity: switch (plan.kept[coordinator.shortAlias]) {
            final answer? => _activityOf(answer),
            null when plan.asking.contains(coordinator.shortAlias) =>
              const RobotContacting(RobotContactKind.read),
            null => null,
          },
        ),
    };
    RobotLookingUp shownNow({bool running = true}) =>
        RobotLookingUp(lines.values, running: running, tor: _tor);
    // « Still waiting for {coordinator}. » under each line still asked after the same wait as for one coordinator; again from the request of a coordinator asked again (#383).
    void waitForSlowLines() {
      _stillWaiting?.cancel();
      _stillWaiting = Timer(_stillWaitingAfter, () {
        if (isClosed || state is! RobotLookingUp) return;
        var changed = false;
        for (final alias in [...lines.keys]) {
          final line = lines[alias];
          if (line == null) continue;
          if (line.activity case RobotContacting(:final kind, slow: false)) {
            lines[alias] = RobotNamedCoordinator(
              line.alias,
              line.listed,
              activity: RobotContacting(kind, slow: true),
            );
            changed = true;
          }
        }
        if (changed) emit(shownNow());
      });
    }

    final asking = [
      for (final coordinator in plan.coordinators)
        if (!plan.kept.containsKey(coordinator.shortAlias)) coordinator,
    ];
    // Requests of this panel's own: not those another lookup has in flight, which are waited for at once.
    final sending = asking.any(
      (coordinator) => !plan.asking.contains(coordinator.shortAlias),
    );
    if (asking.isNotEmpty) {
      // Before it starts: the title, the bar and the coordinators, nothing under them but a request in flight; the robot shown for two seconds and Tor ready start it.
      if (sending && ((!_shownLongEnough && !again) || _tor != TorWait.ready)) {
        emit(shownNow());
        return;
      }
      for (final coordinator in asking) {
        lines[coordinator.shortAlias] = RobotNamedCoordinator(
          coordinator.shortAlias,
          coordinator,
          activity: const RobotContacting(RobotContactKind.read),
        );
      }
      emit(shownNow());
      waitForSlowLines();
    }
    final retries = _lookupRetries = RobotLookupRetries();
    _lookupLines = lines;
    final RobotLookupRead read;
    try {
      read = await lookUp.execute(
        _key,
        robot,
        owner: _calls,
        retries: retries,
        // « Retry » of a lookup of this display that ended with nothing bound (#383, functional review of PR 384, C1).
        retry: again && _lookupShown != null,
        // A coordinator that knows the robot asked again after the others on « Retry » (#383): its line says « Looking for orders! » again meanwhile (functional review of PR 384, C2).
        onAskAgain: (alias) {
          final line = lines[alias];
          if (line == null) return;
          lines[alias] = RobotNamedCoordinator(
            line.alias,
            line.listed,
            activity: const RobotContacting(RobotContactKind.read),
          );
          if (isClosed || state is! RobotLookingUp) return;
          emit(shownNow());
          waitForSlowLines();
        },
        onAnswer: (answer) {
          final line = lines[answer.alias];
          if (line == null) return;
          lines[answer.alias] = RobotNamedCoordinator(
            line.alias,
            line.listed,
            activity: _activityOf(answer),
          );
          if (isClosed || state is! RobotLookingUp) return;
          emit(shownNow());
        },
      );
    } finally {
      _lookupRetries = null;
      _lookupLines = null;
    }
    _stillWaiting?.cancel();
    if (isClosed) return;
    _lookupAttempt = null;
    switch (read) {
      case RobotLookupBound(:final coordinator, :final face):
        _lookupShown = null;
        emit(RobotOnCoordinator(coordinator, RobotKnown(face)));
      case RobotLookupAnswered(:final answers, :final knowing):
        for (final answer in answers) {
          if (lines[answer.alias] case final line?) {
            lines[answer.alias] = RobotNamedCoordinator(
              line.alias,
              line.listed,
              activity: _activityOf(answer),
            );
          }
        }
        final shown = _lookupShown = (
          lines: [...lines.values],
          knowing: knowing,
          allUnknown: answers.every((answer) => answer.doesNotKnow),
          // A coordinator that answered with this robot's token but with another robot or a pair the token does not prove (decided on 2026-12-03, functional review of PR 362, C4).
          otherRobot: answers.any(
            (answer) => answer.settled && !answer.knows && !answer.doesNotKnow,
          ),
        );
        emit(_afterLookup(shown, standing));
      // The robot was to be bound (one coordinator alone knew it, or one alone announced an order in progress among several, #383) and its binding could not be written: the requests left, so the panel says that the records cannot be read, and « Retry » decides again from the answers kept, with no request (binding again only where one alone knew the robot).
      case RobotLookupUnrecorded(:final coordinator):
        final attempt = _lookupAttempt = RobotAttempt(
          coordinator,
          const RobotRequestRefused(P2pStorageFailure()),
        );
        emit(
          RobotStandingUnreadable(
            const P2pStorageFailure(),
            lastAttempt: attempt,
          ),
        );
      case RobotLookupNotRead(:final failure?):
        emit(RobotStandingUnreadable(failure));
      // No longer a robot to look up (bound, reserved or named meanwhile): where it stands is read again once, at the end of this work.
      case RobotLookupNotRead():
        emit(shownNow(running: false));
        if (!_lookupReread) {
          _lookupReread = true;
          _passMissed = true;
        }
    }
  }

  /// What the panel shows once a lookup of this display ended with nothing bound ([shown]), where the robot stands being [standing]: the panel of today when no coordinator knows the robot, with the lines above « Select Host » when one of them failed; the lines alone when several know it, or when one answered with another robot or a pair the token does not prove (decided on 2026-12-03: as for several, no « Select Host » that would offer that very coordinator).
  RobotCoordinatorState _afterLookup(_LookedUp shown, RobotStanding standing) =>
      switch (shown) {
        (knowing: 0, otherRobot: false, allUnknown: true, lines: _) =>
          _withoutCoordinator(standing),
        (knowing: 0, otherRobot: false, allUnknown: false, :final lines) =>
          _withoutCoordinator(standing, lookedUp: lines),
        (:final lines, knowing: _, otherRobot: _, allUnknown: _) =>
          RobotLookingUp(lines, running: false, tor: _tor),
      };

  /// The panel of a robot no coordinator received from this device, where it stands being [standing]: « Select Host », with the lines of a lookup above it ([lookedUp]) when given.
  RobotWithoutCoordinator _withoutCoordinator(
    RobotStanding standing, {
    List<RobotNamedCoordinator> lookedUp = const [],
  }) => RobotWithoutCoordinator(
    needsAcknowledgement: standing.needsAcknowledgement,
    tor: _tor,
    namedByNote: standing.noteLinks.named,
    lookedUp: lookedUp,
  );

  /// What the panel shows of a coordinator's [answer] to the read without a binding: the robot it describes, that it does not know it, or why the read failed, as for a read back.
  static RobotActivity _activityOf(RobotNamedAnswer answer) =>
      switch (answer.shown) {
        Ok(value: Ok(value: final face)) => RobotKnown(face),
        Ok(value: Err(failure: RobotUnknown())) => RobotUnknownAtNamed(
          retry: answer.inProgressThere,
        ),
        Ok(value: Err(:final failure)) => RobotFailed(
          RobotRequestAnswered(failure),
          kind: RobotContactKind.read,
        ),
        Err(:final failure) => RobotFailed(
          RobotRequestRefused(failure),
          kind: RobotContactKind.read,
        ),
      };

  /// Whether the note of the words of the robot's network is being read and the panel still waits for it (#345): a reading not waited for yet starts a wait that ends [_noteReadingWait] after a panel first said it (#352), after which, or once the reading got as far as a new trade waits for, the panel reads where the robot stands again.
  bool _readsNote() {
    final reading = _noteReading?.call(_key.network);
    if (reading == null) return false;
    if (!identical(reading, _readingWaited)) {
      _readingWaited = reading;
      final now = _now();
      final passed = now.difference(_readingFirstSaid[reading] ??= now);
      // A clock set back counts as no time passed.
      _startReadingWait(
        _noteReadingWait - (passed.isNegative ? Duration.zero : passed),
      );
      // Its end reads where the robot stands again; only the timer ends the wait, so that a binding the reading's links still have to write keeps the line (#345, review of PR 350, R1).
      unawaited(
        reading.then(
          (_) => _afterReadingWait(),
          onError: (Object _) => _afterReadingWait(),
        ),
      );
    }
    return !_readingOver;
  }

  /// Whether a link of the note of the words, read, is about to bind the robot again (`RobotLinkToBind`, written by the pass of `WordsNoteBindings` that follows a reading) and the panel still waits for it (#345, review of PR 350, R1): « Reading your robots' backup… » stays rather than the line of a robot bound elsewhere, which would be wrong for that moment, within the wait already running, or a new one of [_noteReadingWait] when none ran; after it, the line of a robot bound elsewhere.
  bool _awaitsBinding() {
    if (_readingWaited == null) {
      _readingWaited = Future<void>.value();
      _startReadingWait();
    }
    return !_readingOver;
  }

  /// Starts the wait of [left], [_noteReadingWait] when not given, after which the panel shows where the robot stands, even while the reading or the pass still runs; nothing left, the wait is over at once.
  void _startReadingWait([Duration? left]) {
    _readingTimer?.cancel();
    final wait = left ?? _noteReadingWait;
    _readingOver = wait <= Duration.zero;
    if (_readingOver) return;
    _readingTimer = Timer(wait, () {
      _readingOver = true;
      _afterReadingWait();
    });
  }

  /// Reads where the robot stands again when the panel says « Reading your robots' backup… »: a busy panel does it once done.
  void _afterReadingWait() {
    if (isClosed || state is! RobotReadingNote) return;
    if (_working) {
      _passMissed = true;
    } else {
      unawaited(_settle());
    }
  }

  /// Whether the note of the words says the trade of the robot, bound again from that note, is in progress at the coordinator of its binding, and this device has not seen it without an active order (#345). A binding made on this device is judged by its own records, never by the note, which this device also reads and whose mark is never cleared (security review of PR 350, C1): orange.
  bool get _noteSaysInProgress => switch (_boundLinks) {
    final links? => links.restored && links.open && !links.seenClosed,
    null => false,
  };

  /// The failure [problem] of a request of [kind], as the panel shows it: a `RobotUnknown` from the coordinator of a binding bound again from the note of the words is [RobotUnknownToNoteCoordinator] (#345); from the coordinator of a robot this device holds a trade record of, [RobotUnknownWithTradeRecord], grey and with no « Retry » (#352); any other, as before.
  RobotActivity _failed(RobotRequestProblem problem, RobotContactKind kind) =>
      switch ((problem, _boundLinks)) {
        (
          RobotRequestAnswered(failure: RobotUnknown()),
          RobotLinkBound(restored: true),
        ) =>
          RobotUnknownToNoteCoordinator(inProgress: _noteSaysInProgress),
        (RobotRequestAnswered(failure: RobotUnknown()), _)
            when _hasTradeRecord =>
          const RobotUnknownWithTradeRecord(),
        _ => RobotFailed(problem, kind: kind),
      };

  /// The robot read back from [coordinator], the coordinator of its binding; [ReadRobotOnCoordinatorUsecase] reads the binding again and sends nothing to any other.
  Future<void> _readBack(Coordinator coordinator) async {
    if (isClosed || _working) return;
    _working = true;
    try {
      _contacting(coordinator, RobotContactKind.read);
      final _Shown result = switch (_robot()) {
        Ok(value: final robot) => await _readOnCoordinator.execute(
          robot,
          owner: _calls,
        ),
        Err(:final failure) => Err(failure),
      };
      _stillWaiting?.cancel();
      if (isClosed) return;
      emit(switch (result) {
        Err(failure: RobotCoordinatorChangedFailure()) =>
          RobotCoordinatorChanged(
            coordinator.shortAlias,
            coordinator,
            inProgress: _noteSaysInProgress,
          ),
        Err(:final failure) => RobotOnCoordinator(
          coordinator,
          RobotFailed(
            RobotRequestRefused(failure),
            kind: RobotContactKind.read,
          ),
        ),
        Ok(value: Err(:final failure)) => RobotOnCoordinator(
          coordinator,
          _failed(RobotRequestAnswered(failure), RobotContactKind.read),
        ),
        Ok(value: Ok(value: final face)) => RobotOnCoordinator(
          coordinator,
          RobotKnown(face),
        ),
      });
    } finally {
      _working = false;
    }
  }

  /// The robot put on [coordinator] (`PutRobotOnCoordinatorUsecase`): the first contact of a robot without a binding, which binds it there before anything leaves, or, for a robot bound there, a read back and a first contact only if the coordinator does not know it; a failure is shown where the robot stands afterwards, read again on the device.
  ///
  /// [shown] is what the panel says meanwhile: « Building your robot! », or « Looking for orders! » for a binding bound again from the note of the words, which the put only reads back (#345).
  Future<void> _firstContact(
    Coordinator coordinator, {
    RobotContactKind shown = RobotContactKind.create,
  }) async {
    if (isClosed || _working) return;
    _working = true;
    final RobotRequestProblem problem;
    try {
      _contacting(coordinator, shown);
      final _Shown result = switch (_robot()) {
        Ok(value: final robot) => await _putOnCoordinator.execute(
          robot,
          coordinator,
          owner: _calls,
        ),
        Err(:final failure) => Err(failure),
      };
      _stillWaiting?.cancel();
      if (isClosed) return;
      switch (result) {
        case Ok(value: Ok(value: final face)):
          emit(RobotOnCoordinator(coordinator, RobotKnown(face)));
          return;
        case Ok(value: Err(:final failure)):
          problem = RobotRequestAnswered(failure);
        case Err(:final failure):
          problem = RobotRequestRefused(failure);
      }
    } finally {
      _working = false;
    }
    await _settle(attempt: RobotAttempt(coordinator, problem));
  }

  /// Shows that a request of [kind] to [coordinator] runs, and that it is still waiting after [_stillWaitingAfter].
  void _contacting(Coordinator coordinator, RobotContactKind kind) {
    emit(RobotOnCoordinator(coordinator, RobotContacting(kind)));
    _stillWaiting?.cancel();
    _stillWaiting = Timer(_stillWaitingAfter, () {
      final current = state;
      if (isClosed || current is! RobotOnCoordinator) return;
      if (current.activity case RobotContacting(:final kind, slow: false)) {
        emit(
          RobotOnCoordinator(
            current.coordinator,
            RobotContacting(kind, slow: true),
          ),
        );
      }
    });
  }

  /// The robot of this panel, derived from the key now: the robot at the index shown, or a failure when the key gives another one there.
  Result<NetworkRobot, P2pFailure> _robot() =>
      switch (_key.firstUsableRobot(_index)) {
        Ok(value: final robot) when robot.accountIndex == _index => Ok(robot),
        Ok() => const Err(GarageRobotUnavailableFailure()),
        Err(:final failure) => Err(failure),
      };

  @override
  Future<void> close() async {
    _movedTimer?.cancel();
    _stillWaiting?.cancel();
    _readingTimer?.cancel();
    _shownTimer?.cancel();
    unawaited(_torReports?.cancel());
    _torReports = null;
    unawaited(_passes?.cancel());
    _passes = null;
    await super.close();
    // Closed first, so that an answer arriving during the release is ignored.
    if (_robot() case Ok(value: final robot)) {
      await _release.execute(robot, owner: _calls);
    }
  }
}

/// What the robot use cases return: a refusal of the feature, or what the coordinator answered, its robot shown.
typedef _Shown =
    Result<Result<RobotOnCoordinatorFace, CoordinatorFailure>, P2pFailure>;

/// What a lookup of a display showed once it ended with nothing bound (#360): the lines, how many coordinators know the robot, whether every one answered that it does not, and whether one answered with another robot or a pair the token does not prove.
typedef _LookedUp = ({
  List<RobotNamedCoordinator> lines,
  int knowing,
  bool allUnknown,
  bool otherRobot,
});
