import 'dart:async';

import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart' show RobosatsNetwork;

import '../../p2p_failure.dart';
import '../../repositories/trade_trail_repository.dart';
import '../../robot_binding.dart';
import '../../trade/active_trade.dart';
import '../../trade/trade_edges.dart';
import '../../trade/trade_status.dart';
import '../../trade/trade_storable.dart';
import '../../trade/trade_terms.dart';
import '../../trade_record.dart';
import '../../trade_robots.dart';

/// The active trades of a network, each with where its stored trail says it stands, for the « Active trades » list (#87, #88): read from the device only, nothing sent.
///
/// A new list after each write of the records, the terms or the trails; a trade made here is read from its maker's terms (#179); a trade whose records cannot be restored is listed as [ActiveTradeUnrestorable], never left out; a database that cannot be read gives a [P2pStorageFailure] in place of the list, never an empty one.
final class ListActiveTradesUsecase {
  final TradeRobots _robots;
  final TradeTrailRepository _trails;
  final DateTime Function() _clock;

  const ListActiveTradesUsecase(
    this._robots,
    this._trails, {
    required this._clock,
  });

  Stream<Result<List<ActiveTrade>, P2pFailure>> execute(
    RobosatsNetwork network,
  ) {
    Result<List<TradeRecord>, P2pFailure>? records;
    Result<Map<RobotSlot, StoredTradeHistory>, P2pFailure>? histories;
    Result<Map<RobotSlot, StoredMadeHistory>, P2pFailure>? made;
    StreamSubscription<Result<List<TradeRecord>, P2pFailure>>? recordsSub;
    StreamSubscription<Result<Map<RobotSlot, StoredTradeHistory>, P2pFailure>>?
    historiesSub;
    StreamSubscription<Result<Map<RobotSlot, StoredMadeHistory>, P2pFailure>>?
    madeSub;
    late final StreamController<Result<List<ActiveTrade>, P2pFailure>> out;

    void emit() {
      final (r, h, m) = (records, histories, made);
      if (r == null || h == null || m == null) return;
      switch ((r, h, m)) {
        case (Err(:final failure), _, _) ||
            (_, Err(:final failure), _) ||
            (_, _, Err(:final failure)):
          out.add(Err(failure));
        case (
          Ok(value: final list),
          Ok(value: final map),
          Ok(value: final makes),
        ):
          out.add(
            Ok(
              List.unmodifiable([
                for (final record in list)
                  ActiveTrade(
                    record,
                    record.origin == TradeOrigin.madeHere
                        ? _madeStandingOf(record, makes[record.robot])
                        : _standingOf(record, map[record.robot]),
                  ),
              ]),
            ),
          );
      }
    }

    void failed(Object error, StackTrace stackTrace) {
      if (error is Exception) {
        out.add(const Err(P2pStorageFailure()));
      } else {
        out.addError(error, stackTrace);
      }
    }

    out = StreamController(
      onListen: () {
        recordsSub = _robots.activeTrades(network).listen((value) {
          records = value;
          emit();
        }, onError: failed);
        historiesSub = _trails.watchHistories(network).listen((value) {
          histories = value;
          emit();
        }, onError: failed);
        madeSub = _trails.watchMadeHistories(network).listen((value) {
          made = value;
          emit();
        }, onError: failed);
      },
      onCancel: () async {
        await recordsSub?.cancel();
        await historiesSub?.cancel();
        await madeSub?.cancel();
      },
    );
    return out.stream;
  }

  /// Where [record], a trade made here, stands by [history], restored as the watch restores it (`TradeReader.open`, #179): its maker's terms ([TradeTerms.restoreMade]), never a taker's; a confirmed make without its first trail at its start, its first read to come.
  ActiveTradeStanding _madeStandingOf(
    TradeRecord record,
    StoredMadeHistory? history,
  ) {
    final termsRecord = history?.terms;
    if (history == null || termsRecord == null || history.unreadable) {
      return const ActiveTradeUnrestorable(TradeRecordMalformed());
    }
    final TradeTerms<MadeSide> terms;
    switch (TradeTerms.restoreMade(termsRecord, orderId: record.orderId)) {
      case Ok(:final value):
        terms = value;
      case Err(:final failure):
        return ActiveTradeUnrestorable(failure);
    }
    if (terms.network != record.network ||
        terms.coordinator.shortAlias != record.coordinatorAlias ||
        terms.role != record.role) {
      return const ActiveTradeUnrestorable(TradeRecordOfAnotherTrade());
    }
    final trail = history.trail;
    if (trail == null) {
      return const ActiveTradeAt(
        TradePosition.start,
        deadline: null,
        breached: false,
        historyUnknown: false,
      );
    }
    return switch (TradeTrail.restore(trail, terms: terms, now: _clock())) {
      Ok(:final value) => ActiveTradeAt(
        value.position,
        deadline: value.deadline,
        breached: value.breached,
        historyUnknown: value.historyUnknown,
      ),
      Err(:final failure) => ActiveTradeUnrestorable(failure),
    };
  }

  /// Where [record], a trade taken here or taken over, stands by [history], restored as the watch restores it: a trade found again and taken over from the terms of its first read and its trail (#354, `TradeReader.open`).
  ActiveTradeStanding _standingOf(
    TradeRecord record,
    StoredTradeHistory? history,
  ) {
    if (history?.found case final found?) {
      return _foundStandingOf(record, found, history);
    }
    final terms = history?.terms;
    // The take sends its request only once its terms and its first trail are written.
    if (record.isPendingTake && (terms == null || history?.trail == null)) {
      return const ActiveTradeTakeNeverSent();
    }
    if (history == null || terms == null) {
      return const ActiveTradeUnrestorable(TradeRecordMalformed());
    }
    if (history.unreadable) {
      return const ActiveTradeUnrestorable(TradeRecordMalformed());
    }
    final TradeTerms restored;
    switch (TradeTerms.restore(terms)) {
      case Ok(:final value):
        restored = value;
      case Err(:final failure):
        return ActiveTradeUnrestorable(failure);
    }
    if (restored.network != record.network ||
        restored.coordinator.shortAlias != record.coordinatorAlias ||
        restored.orderId != record.orderId ||
        restored.role != record.role) {
      return const ActiveTradeUnrestorable(TradeRecordOfAnotherTrade());
    }
    final trail = history.trail;
    if (trail == null) {
      return record.origin == TradeOrigin.recovered
          ? ActiveTradeAt(
              TradePosition.start,
              deadline: null,
              breached: false,
              historyUnknown: record.origin == TradeOrigin.recovered,
            )
          : const ActiveTradeUnrestorable(TradeRecordMalformed());
    }
    return switch (TradeTrail.restore(trail, terms: restored, now: _clock())) {
      Ok(:final value) => ActiveTradeAt(
        value.position,
        deadline: value.deadline,
        breached: value.breached,
        historyUnknown: value.historyUnknown,
      ),
      Err(:final failure) => ActiveTradeUnrestorable(failure),
    };
  }

  /// Where [record], a trade found again and taken over (#354), stands by [found], the terms of its first read, and the trail [history] holds, both written with the record in one transaction: as `TradeReader.open` restores them, anything else being [ActiveTradeUnrestorable].
  ActiveTradeStanding _foundStandingOf(
    TradeRecord record,
    FoundTermsRecord found,
    StoredTradeHistory? history,
  ) {
    final trail = history?.trail;
    if (history == null ||
        history.unreadable ||
        history.terms != null ||
        trail == null ||
        record.origin != TradeOrigin.recovered) {
      return const ActiveTradeUnrestorable(TradeRecordMalformed());
    }
    final TradeTerms<FoundSide> terms;
    switch (TradeTerms.restoreFound(found)) {
      case Ok(:final value):
        terms = value;
      case Err(:final failure):
        return ActiveTradeUnrestorable(failure);
    }
    if (terms.network != record.network ||
        terms.coordinator.shortAlias != record.coordinatorAlias ||
        terms.orderId != record.orderId ||
        terms.role != record.role) {
      return const ActiveTradeUnrestorable(TradeRecordOfAnotherTrade());
    }
    return switch (TradeTrail.restore(trail, terms: terms, now: _clock())) {
      Ok(:final value) => ActiveTradeAt(
        value.position,
        deadline: value.deadline,
        breached: value.breached,
        historyUnknown: value.historyUnknown,
      ),
      Err(:final failure) => ActiveTradeUnrestorable(failure),
    };
  }
}
