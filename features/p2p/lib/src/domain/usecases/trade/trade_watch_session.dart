import 'dart:async';

import 'package:primitives/primitives.dart';

import '../../p2p_failure.dart';
import '../../p2p_waits.dart';
import '../../robot_binding.dart';
import '../../robot_request_limiter.dart';
import '../../trade/trade_answer.dart';
import '../../trade/trade_cadence.dart';
import '../../trade/trade_edges.dart';
import '../../trade/trade_watch.dart';
import '../../trade_record.dart';
import 'trade_reader.dart';

/// One subscription to the watch of one trade (`WatchTradeUsecase`): its reads, their cadence and what each emits.
///
/// At most one read is in flight; the next one starts the cadence's delay after it ended ([TradeCadence]), at once when the screen asks, and none once the trade is at a terminal status.
/// Nothing runs once the subscription is cancelled: no timer, no new read; a read whose answer comes after the cancel is dropped, and the writes of an answer already being kept finish (`TradeTrailRepository.storeTrail` keeps the stored trail correct whatever their order).
/// One subscription reads a trade at a time ([TradeWatchRegistry]): the newest takes it over, the earlier one ends with [TradeWatchSuperseded], and the newest reads only once the earlier one's read in flight has ended, so that a trade never has two reads in flight.
final class TradeWatchSession {
  final TradeReader _reader;
  final RobotRequestLimiter _limiter;
  final P2pWaits _waits;
  final TradeRecord _record;
  final Stream<TradeWatchSignal> _signals;
  final StreamController<TradeWatchState> _out;
  final TradeWatchRegistry _registry;

  /// Completes when the read in flight, and the writes of its answer, have ended.
  Completer<void>? _inFlight;

  bool _onScreen;
  OpenTrade? _trade;
  RobotRequests? _requests;
  StreamSubscription<TradeWatchSignal>? _signalSubscription;
  Timer? _timer;
  bool _reading = false;
  bool _readAgain = false;
  bool _stopped = false;

  /// Whether the screen asked for a read ([TradeWatchSignal.readNow]) that an action of the trade held back: sent once the action ends (#141).
  bool _askedNow = false;
  bool _waitingForAction = false;
  DateTime? _lastReadEnded;
  int _failedReads = 0;
  Failure? _lastReadFailure;

  /// Whether a read was refused for invalid figures since the last read that told something ([TradeWatchStatus.invalidSinceValid], #267).
  bool _invalidSinceValid = false;

  /// A [TradeClosedFailure] seen once stays on every later status: the record was closed while the coordinator shows this robot as the taker.
  P2pFailure? _closedButTaken;

  /// Whether this subscription reads the trade once and ends (`WatchTradeUsecase.readOnce`, #251): no read is scheduled after the first.
  final bool _once;

  TradeWatchSession(
    this._reader,
    this._limiter,
    this._waits,
    this._record,
    this._signals,
    this._out,
    this._registry, {
    required this._onScreen,
    this._once = false,
  });

  /// Opens the trade from its stored records, emits what they give, and reads at once when the trade goes on.
  Future<void> start() async {
    // The newest subscription takes the trade over, once the earlier one's read in flight has ended.
    final previous = _registry.takeOver(_record.robot, this);
    if (previous != null) await previous.supersede();
    if (_stopped) return;
    _signalSubscription = _signals.listen(_onSignal);
    final opening = await _reader.open(_record);
    if (_stopped) return;
    switch (opening) {
      case TradeNotRestorable(:final reason):
        _emit(TradeWatchUnrestorable(_record, reason));
        await _finish();
      case TradeNotOpened(:final failure):
        _emit(TradeWatchUnavailable(_record, failure));
        await _finish();
      case TradeTakeNeverSent():
        // Its request never left: closed at once, with no read.
        final closed = await _reader.closeNeverSent(_record);
        if (_stopped) return;
        _emit(switch (closed) {
          Ok(:final value) => TradeWatchTakeNeverSent(value, closed: true),
          Err(:final failure) => TradeWatchTakeNeverSent(
            _record,
            closed: false,
            recordProblem: failure,
          ),
        });
        await _finish();
      case TradeOpened(:final trade):
        _trade = trade;
        if (trade.seen.status.isTerminal) {
          // The app was killed between the trail of an end and the close of its record.
          var record = trade.record;
          P2pFailure? problem;
          if (record.isActive) {
            switch (await _reader.closeAtEnd(record)) {
              case Ok(:final value):
                record = value;
              case Err(:final failure):
                problem = failure;
            }
          }
          if (_stopped) return;
          final readsEnd = TradeReader.readsEndOnce(trade.seen.status.position);
          _emit(
            TradeWatchStatus(
              record,
              trade.seen,
              recordProblem: problem,
              takePending: record.isPendingTake,
              // The end not confirmed yet while its one read runs (security review of #220, C1).
              endReread: readsEnd ? const TradeEndReading() : null,
            ),
          );
          // A successful end and an expired order are read once, as the reference reads an order whenever its page opens: the coordinator sums up the first in every read (#95), and gives the second's terms and reason, for an order opened again to renew it (#216).
          if (readsEnd) {
            await _readEndOnce(trade, record, problem);
          }
          await _finish();
          return;
        }
        _requests = _limiter.open(trade.robot.identity.sessionKey);
        _emitStatus(trade, null);
        unawaited(_read());
    }
  }

  /// One read of [trade]'s end (a successful end, or an expired order, [TradeReader.readsEndOnce]), through the robot's places as every read of the watch, never sent while an action of the trade runs: what it shows is emitted with [record] as [TradeReader.endRead] judges it (the summary, the payment's lines, the rating, an expired order's terms and reason, with the state machine's warnings); a read that fails, is held back, an order the coordinator no longer knows or one no longer at that end leave the end shown as the records hold it, marked [TradeWatchStatus.endReread] with what it gave, which the screen says (#216, functional review of #220, C1). Nothing is written, the record is not touched, and no other read follows.
  Future<void> _readEndOnce(
    OpenTrade trade,
    TradeRecord record,
    P2pFailure? problem,
  ) async {
    // Its own places, never [_requests]: a read the screen asks for meanwhile finds none and sends nothing, so that this read stays the only one.
    final requests = _limiter.open(trade.robot.identity.sessionKey);
    final inFlight = _inFlight = Completer<void>();
    try {
      final times = _reader.request();
      final read = await _reader.readOrder(
        requests,
        trade.record,
        trade.robot,
        trade.coordinator,
        times: times,
        watch: true,
      );
      if (_stopped) return;
      final (:seen, :reread) = switch (read) {
        Ok(value: final result) when !times.heldBack => _reader.endRead(
          trade,
          result,
          at: _reader.now(),
          request: times,
        ),
        _ => (seen: trade.seen, reread: const TradeEndNotRead()),
      };
      if (_stopped) return;
      _emit(
        TradeWatchStatus(
          record,
          seen,
          recordProblem: problem,
          takePending: record.isPendingTake,
          endReread: reread,
        ),
      );
    } finally {
      requests.close();
      inFlight.complete();
      if (identical(_inFlight, inFlight)) _inFlight = null;
    }
  }

  /// Stops this subscription because a newer one took its trade over: its stream says so ([TradeWatchSuperseded]) and ends; a read in flight is dropped as for a cancel.
  ///
  /// Completes once its read in flight, and the writes of its answer, have ended.
  Future<void> supersede() {
    if (!_stopped) {
      _emit(TradeWatchSuperseded(_record));
      _stopped = true;
      _timer?.cancel();
      _requests?.close();
      unawaited(_signalSubscription?.cancel());
      if (!_out.isClosed) unawaited(_out.close());
    }
    return _inFlight?.future ?? Future.value();
  }

  /// Stops everything: the subscription was cancelled.
  Future<void> stop() async {
    _stopped = true;
    _release();
    _timer?.cancel();
    _requests?.close();
    await _signalSubscription?.cancel();
  }

  void _onSignal(TradeWatchSignal signal) {
    if (_stopped) return;
    switch (signal) {
      case TradeWatchSignal.readNow:
        _askedNow = true;
        unawaited(_read());
      case TradeWatchSignal.onScreen || TradeWatchSignal.offScreen:
        final onScreen = signal == TradeWatchSignal.onScreen;
        if (onScreen == _onScreen) return;
        _onScreen = onScreen;
        // Waiting for the next read: it is due the new delay after the last one ended.
        if (!_reading && (_timer?.isActive ?? false)) _schedule();
    }
  }

  /// One read, unless one is in flight: then another right after it.
  Future<void> _read() async {
    final requests = _requests;
    if (_stopped || requests == null) return;
    if (_reading) {
      _readAgain = true;
      return;
    }
    _reading = true;
    final inFlight = _inFlight = Completer<void>();
    _timer?.cancel();
    final trade = _trade;
    try {
      if (trade != null) await _readTrade(requests, trade);
    } finally {
      _reading = false;
      inFlight.complete();
      if (identical(_inFlight, inFlight)) _inFlight = null;
    }
    if (_stopped || _out.isClosed) return;
    // One read only: what it gave is kept, and the subscription ends (#251).
    if (_once) {
      await _finish();
      return;
    }
    if (_readAgain) {
      _readAgain = false;
      unawaited(_read());
      return;
    }
    _schedule();
  }

  Future<void> _readTrade(RobotRequests requests, OpenTrade trade) async {
    // Ranked when it leaves (what it shows is no older than that, `TradeSeen.requestedAt`) and when its answer arrives; not sent while an action of the trade runs (#141).
    final times = _reader.request();
    final asked = _askedNow;
    _askedNow = false;
    final read = await _reader.readOrder(
      requests,
      trade.record,
      trade.robot,
      trade.coordinator,
      times: times,
      watch: true,
    );
    // Cancelled while the read was in flight: its answer is dropped.
    if (_stopped) return;
    final at = _reader.now();
    _lastReadEnded = at;
    if (times.heldBack) {
      // Nothing was sent: the next tick reads, and a read the screen asked for is sent once the action ends.
      if (asked && !_waitingForAction) {
        _waitingForAction = true;
        unawaited(
          _reader.actionEnded(trade.record).then((_) {
            _waitingForAction = false;
            if (!_stopped) {
              _askedNow = true;
              unawaited(_read());
            }
          }),
        );
      }
      return;
    }
    final TradeAnswer answer;
    switch (read) {
      case Err(:final failure):
        await _failed(trade, failure);
        return;
      case Ok(value: final result):
        switch (TradeAnswer.ofRead(result)) {
          case final told?:
            answer = told;
          case null:
            // An answer that says nothing of the trade keeps the last status.
            await _failed(trade, switch (result) {
              Err(:final failure) => failure,
              Ok() => null,
            });
            return;
        }
    }
    final step = await _reader.advance(
      trade,
      answer,
      at: at,
      request: times,
      keepsTime: true,
    );
    if (_stopped) return;
    _failedReads = 0;
    _lastReadFailure = null;
    _invalidSinceValid = false;
    final next = step.trade;
    _trade = next;
    // Superseded: an action's answer, accepted while this read flew, is the trade's newest status; nothing to say until the next read, unless it is an end.
    if (step.superseded && !next.seen.status.isTerminal) return;
    if (step.recordProblem case final TradeClosedFailure closed) {
      _closedButTaken = closed;
    }
    if (step.takeNotMade) {
      _emit(
        TradeWatchTakeNotMade(
          next.record,
          closed: next.record.closedAt != null,
          recordProblem: step.recordProblem,
        ),
      );
      await _finish();
      return;
    }
    _emitStatus(next, step.recordProblem);
    if (next.seen.status.isTerminal) await _finish();
  }

  /// A read that said nothing of the trade: the last status stays, or the newer one an action of the trade stored meanwhile (its fresh read before sending, its read after), which this subscription never read itself ([TradeReader.newestStored]); at an end so adopted, the stream ends, as after a read of that end (reviews of #161).
  Future<void> _failed(OpenTrade trade, Failure? failure) async {
    _failedReads++;
    _lastReadFailure = failure;
    if (TradeWatchStatus.invalidFigures(failure)) _invalidSinceValid = true;
    final newest = _reader.newestStored(trade);
    // The cadence and the next read go on from it.
    _trade = newest;
    _emitStatus(newest, null);
    if (newest.seen.status.isTerminal) await _finish();
  }

  /// The next read, the cadence's delay after the last one ended; none at a terminal position.
  void _schedule() {
    _timer?.cancel();
    final position = _trade?.seen.status.position ?? TradePosition.start;
    final delay = TradeCadence.delayAfter(position, onScreen: _onScreen);
    if (delay == null) return;
    final ended = _lastReadEnded;
    final elapsed = ended == null
        ? Duration.zero
        : _reader.now().difference(ended);
    final left = delay - elapsed;
    if (left <= Duration.zero) {
      unawaited(_read());
      return;
    }
    _timer = _waits.start(left, () => unawaited(_read()));
  }

  void _emitStatus(OpenTrade trade, P2pFailure? problem) => _emit(
    TradeWatchStatus(
      trade.record,
      trade.seen,
      failedReads: _failedReads,
      lastReadFailure: _failedReads == 0 ? null : _lastReadFailure,
      invalidSinceValid: _failedReads > 0 && _invalidSinceValid,
      recordProblem: problem ?? _closedButTaken,
      takePending: trade.record.isPendingTake,
    ),
  );

  void _emit(TradeWatchState state) {
    if (_stopped || _out.isClosed) return;
    _out.add(state);
  }

  /// The trade is at an end, or cannot be read: the stream ends.
  Future<void> _finish() async {
    _release();
    _timer?.cancel();
    _requests?.close();
    _requests = null;
    await _signalSubscription?.cancel();
    if (!_out.isClosed) await _out.close();
  }

  void _release() => _registry.release(_record.robot, this);
}

/// The subscriptions reading each trade in this process, one per trade (a lazy singleton of the composition, `P2pLocator.registerTrades`): the newest takes a trade over, the earlier one is superseded.
///
/// The newest rather than the first: Flutter builds the route of a screen before it disposes the previous one, so a screen that opens a trade while the previous screen's subscription is alive must read it, at once, during a bond's 150 to 200 s; the previous one is going away (review of #117).
final class TradeWatchRegistry {
  final Map<RobotSlot, TradeWatchSession> _watched = {};

  /// Makes [session] the one reading [robot]'s trade, and gives the session it replaces, if any, for it to be superseded.
  TradeWatchSession? takeOver(RobotSlot robot, TradeWatchSession session) {
    final previous = _watched[robot];
    _watched[robot] = session;
    return identical(previous, session) ? null : previous;
  }

  /// [session] no longer reads [robot]'s trade, if it still was the one.
  void release(RobotSlot robot, TradeWatchSession session) {
    if (identical(_watched[robot], session)) _watched.remove(robot);
  }

  /// Whether a subscription reads [robot]'s trade.
  bool isWatched(RobotSlot robot) => _watched.containsKey(robot);
}
