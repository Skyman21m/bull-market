import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:meta/meta.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';

import '../domain/p2p_failure.dart';
import '../domain/trade/active_trade.dart';
import '../domain/trade/maker_terms.dart' show tradeRoleMaking;
import '../domain/trade/trade_status.dart';
import '../domain/trade/trade_watch.dart';
import '../domain/trade_record.dart';
import '../domain/usecases/trade/list_active_trades_usecase.dart';
import 'trade_panel.dart';

/// [ListActiveTradesUsecase.execute], which the locator gives the cubit.
typedef ActiveTradesLister =
    Stream<Result<List<ActiveTrade>, P2pFailure>> Function(
      RobosatsNetwork network,
    );

/// `WatchTradeUsecase.lastStored`, which the locator gives the cubit: the newest status this run of the app stored for a trade while it goes on, in memory only (#152).
typedef ActiveTradeLastStored = TradeSeen? Function(TradeRecord record);

/// The active trades of a network, from the device's records only, for the « Order » entry of the P2P tab (#88).
@immutable
sealed class ActiveTradesState {
  const ActiveTradesState();
}

/// The records are being read.
final class ActiveTradesLoading extends ActiveTradesState {
  const ActiveTradesLoading();
}

/// The active trades, newest record last as the repository lists them; empty when there is none.
final class ActiveTradesListed extends ActiveTradesState {
  final List<ActiveTrade> active;

  const ActiveTradesListed(this.active);

  /// The record of the open trade this device made for [order] of the book of [network] (its network, coordinator and number those of an open record of origin `madeHere`), which the book opens as its trade, never « Take Order » (design note § 3.7, #182); since #359's third pull request also a trade taken over whose robot made that order (origin `recovered`, the role a maker of the order's type has, which its taker never has); `null` for any other order.
  TradeRecord? madeHere(PublicOrder order, RobosatsNetwork network) {
    for (final trade in active) {
      final record = trade.record;
      if ((record.origin == TradeOrigin.madeHere ||
              (record.origin == TradeOrigin.recovered &&
                  record.role == tradeRoleMaking(order.type))) &&
          record.isActive &&
          record.network == network &&
          record.coordinatorAlias == order.coordinator.shortAlias &&
          record.orderId == order.id) {
        return record;
      }
    }
    return null;
  }

  /// The trade taken here whose bond still waits at [now] (`ActiveTrade.takerBondLeftAt`), for the card above the book (#346): the one whose time runs out first when several do; `null` when none does.
  ActiveTrade? bondWaiting(DateTime now) {
    ActiveTrade? first;
    for (final trade in active) {
      final deadline = trade.takerBondDeadline;
      if (deadline == null || trade.takerBondLeftAt(now) == null) continue;
      final soonest = first?.takerBondDeadline;
      if (soonest == null || deadline.isBefore(soonest)) first = trade;
    }
    return first;
  }

  /// Whether [order] of the book of [network] is one this device holds a trade of, whatever its origin (made here, taken here, or recovered from a pasted key): its network, coordinator and number those of an open record. « Existing orders match yours! » never offers it to be taken (#186, design note § 3.7).
  bool holds(PublicOrder order, RobosatsNetwork network) => active.any(
    (trade) =>
        trade.record.isActive &&
        trade.record.network == network &&
        trade.record.coordinatorAlias == order.coordinator.shortAlias &&
        trade.record.orderId == order.id,
  );
}

/// The records cannot be read: never shown as « no trade », since a trade may be running (`ListActiveTradesUsecase`).
final class ActiveTradesUnreadable extends ActiveTradesState {
  const ActiveTradesUnreadable();
}

/// Lists the active trades of [network] while the tab is shown: the only caller of [ListActiveTradesUsecase].
///
/// Nothing is asked of a coordinator: a trade is read only once its screen is opened, which has the only watch of the trade.
class ActiveTradesCubit extends Cubit<ActiveTradesState> {
  final RobosatsNetwork network;
  final ActiveTradesLister _list;
  final ActiveTradeLastStored? _lastStored;
  StreamSubscription<Result<List<ActiveTrade>, P2pFailure>>? _subscription;

  ActiveTradesCubit(this.network, this._list, {this._lastStored})
    : super(const ActiveTradesLoading());

  /// The bond [trade] waits for, as its trade screen's title writes it (« Lock {amountSats} Sats to TAKE order », `TradeContract.titleSats`, the coordinator's `bond_satoshis` of the read kept), for the card above the book (#346): from the status this run of the app stored for the trade ([ActiveTradeLastStored]), in memory only, nothing read or sent. Only a status marked stored, waiting for the taker bond, of the read whose deadline the stored trail holds ([ActiveTrade.takerBondDeadline]); `null` otherwise, as after a restart of the app, which forgets it: the database keeps no amount of a bond. Never an estimate.
  Sats? takerBondOf(ActiveTrade trade) {
    final deadline = trade.takerBondDeadline;
    final kept = _lastStored?.call(trade.record);
    if (deadline == null || kept == null || !kept.stored) return null;
    final status = kept.status;
    if (status is! WaitingForTakerBond ||
        status.trail.deadline?.microsecondsSinceEpoch !=
            deadline.microsecondsSinceEpoch) {
      return null;
    }
    return TradeContract(kept, order: kept.order).titleSats;
  }

  /// Starts listing: a new list after each write of the records.
  void start() {
    if (isClosed || _subscription != null) return;
    // An `Error` the list passes on is a bug (rule 11): not caught here.
    _subscription = _list(network).listen((result) {
      if (isClosed) return;
      emit(switch (result) {
        Ok(:final value) => ActiveTradesListed(value),
        Err() => const ActiveTradesUnreadable(),
      });
    });
  }

  @override
  Future<void> close() async {
    await _subscription?.cancel();
    return super.close();
  }
}
