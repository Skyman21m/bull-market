import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart' show RobosatsNetwork;

import '../../order_history.dart';
import '../../p2p_failure.dart';
import '../../repositories/trade_record_repository.dart';

/// The history of finished orders of every Garage Key of one network (since #81, each line saying its key), for « See history » in the Garage (#253, design note `docs/design/phase-3-order-history.md`): read from the device only, nothing sent, nothing written.
///
/// An addition of Bull Market: the reference keeps one « Last order #N » per robot (`basic/GaragePage/GarageKeyProfile.tsx`, commit babf62e) and no history.
final class ListOrderHistoryUsecase {
  final TradeRecordRepository _records;

  const ListOrderHistoryUsecase(this._records);

  /// The finished orders of every key on [network], the newest end first ([OrderHistory.of]), with how many closed rows of the records cannot be read (#273, decided on 2026-12-10: such a row costs its own line only, said as an order that cannot be read): a new list after each write of the records or of the trails; a database that cannot be read gives a [P2pStorageFailure] in place of the list, never an empty one.
  Stream<Result<FinishedOrders, P2pFailure>> execute(RobosatsNetwork network) =>
      _records
          .watchClosedTradeRows(network)
          .map(
            (result) => switch (result) {
              Ok(:final value) => Ok(
                FinishedOrders(
                  OrderHistory.of(value.readable),
                  unreadable: value.unreadable,
                ),
              ),
              Err(:final failure) => Err(failure),
            },
          );
}
