import 'package:meta/meta.dart';
import 'package:robosats/robosats.dart';

import 'p2p_failure.dart';
import 'trade/trade_edges.dart';
import 'trade_record.dart';

/// The end of a found order, as the coordinator showed it when the order was recorded recovered and closed (schema 13, #354; design note `docs/design/garage-key-from-the-words.md` § 5, « As step 6 built it »): the column `trades.found_end`, which keeps these names.
///
/// A cancelled order is no such end: its answer (error 1043) says nothing of the robot's side, so it is shown and never recorded.
enum FoundEnd {
  /// 14: the trade went through.
  succeeded,

  /// 5: the order expired.
  expired,

  /// 17: the coordinator decided the dispute against the maker.
  makerLostDispute,

  /// 18: the coordinator decided the dispute against the taker.
  takerLostDispute;

  /// The end of the trail of the same name, which the history reads (`OrderEnd.of`).
  TradePosition get position => switch (this) {
    succeeded => TradePosition.succeeded,
    expired => TradePosition.expired,
    makerLostDispute => TradePosition.makerLostDispute,
    takerLostDispute => TradePosition.takerLostDispute,
  };

  /// The end stored as [name], `null` for any other text: the column's CHECK keeps the four names.
  static FoundEnd? fromName(Object? name) {
    for (final value in values) {
      if (value.name == name) return value;
    }
    return null;
  }
}

/// What the read-only sheet of a found order shows (#354): a pure function of the coordinator's answer, which never feeds a payment, never offers an action, and never shows an invoice.
///
/// The screens show it as it is, with no rule of their own on statuses (`AGENTS.md`, « Rules for the screens »).
@immutable
sealed class FoundOrderView {
  const FoundOrderView();

  /// The view of [order], an order this robot takes part in (the read checked it).
  ///
  /// The four ends that leave nothing due are [FoundOrderAtEnd], the only views recorded; 13 and 15, where the coordinator still pays the buyer or waits for its invoice again, are [FoundOrderPaying] and [FoundOrderPayoutFailed], never recorded, so that the take-over of a later step can still hold that robot; any other status, which a « Last order » never is (the reference's last order is one out of its active statuses, `api/logics.py:75-115`), is [FoundOrderStatusUnknown], with nothing of the order shown: the answers at those statuses may carry a bond or an escrow invoice.
  static FoundOrderView of(CoordinatorOrder order) => switch (order.status) {
    CoordinatorOrderStatus.successful => FoundOrderAtEnd(
      order,
      FoundEnd.succeeded,
    ),
    CoordinatorOrderStatus.expired => FoundOrderAtEnd(order, FoundEnd.expired),
    CoordinatorOrderStatus.makerLostDispute => FoundOrderAtEnd(
      order,
      FoundEnd.makerLostDispute,
    ),
    CoordinatorOrderStatus.takerLostDispute => FoundOrderAtEnd(
      order,
      FoundEnd.takerLostDispute,
    ),
    CoordinatorOrderStatus.sendingSats => FoundOrderPaying(order),
    CoordinatorOrderStatus.routingFailed => FoundOrderPayoutFailed(order),
    CoordinatorOrderStatus.waitingForMakerBond ||
    CoordinatorOrderStatus.public ||
    CoordinatorOrderStatus.paused ||
    CoordinatorOrderStatus.waitingForTakerBond ||
    CoordinatorOrderStatus.cancelled ||
    CoordinatorOrderStatus.waitingForCollateralAndInvoice ||
    CoordinatorOrderStatus.waitingForCollateral ||
    CoordinatorOrderStatus.waitingForInvoice ||
    CoordinatorOrderStatus.sendingFiat ||
    CoordinatorOrderStatus.fiatSent ||
    CoordinatorOrderStatus.inDispute ||
    CoordinatorOrderStatus.collaborativelyCancelled ||
    CoordinatorOrderStatus.waitingForDisputeResolution =>
      const FoundOrderStatusUnknown(),
  };
}

/// An order at an end that leaves nothing due (14, 5, 17, 18): its state, the trade summary when the coordinator gives one, and its details; recorded recovered and closed.
final class FoundOrderAtEnd extends FoundOrderView {
  final CoordinatorOrder order;
  final FoundEnd end;

  const FoundOrderAtEnd(this.order, this.end);

  /// Whether this robot won the dispute that ended the order: the coordinator decided against the other side. `null` for an end that is no dispute.
  bool? get wonDispute => switch (end) {
    FoundEnd.makerLostDispute => !order.isMaker,
    FoundEnd.takerLostDispute => order.isMaker,
    FoundEnd.succeeded || FoundEnd.expired => null,
  };
}

/// 13: the coordinator is paying the buyer. Shown, never recorded.
final class FoundOrderPaying extends FoundOrderView {
  final CoordinatorOrder order;

  const FoundOrderPaying(this.order);
}

/// 15: the payment of the buyer failed, and the coordinator waits for its invoice again. Shown, never recorded: a later step takes it over.
final class FoundOrderPayoutFailed extends FoundOrderView {
  final CoordinatorOrder order;

  const FoundOrderPayoutFailed(this.order);
}

/// Error 1043: the order was cancelled, and the coordinator shows nothing more of it. Shown, never recorded: the answer does not say which side the robot was on.
final class FoundOrderCancelled extends FoundOrderView {
  const FoundOrderCancelled();
}

/// A status a last order never has: the reference's default title alone, nothing of the order (no amount, no invoice).
final class FoundOrderStatusUnknown extends FoundOrderView {
  const FoundOrderStatusUnknown();
}

/// What one read of a found order gave (`RecoverTradeUsecase.read`).
@immutable
sealed class FoundOrderRead {
  const FoundOrderRead();
}

/// The order, as [view] shows it; [recorded] when this read recorded it recovered and closed, [recordProblem] when that write failed for another reason than a record already there (the sheet is shown all the same).
final class FoundOrderShown extends FoundOrderRead {
  final FoundOrderView view;
  final TradeRecord? recorded;
  final P2pFailure? recordProblem;

  const FoundOrderShown(this.view, {this.recorded, this.recordProblem});
}

/// Nothing was sent, or the read could not be kept: no binding, another network, a coordinator changed, a key missing, the robot's places released.
final class FoundOrderRefused extends FoundOrderRead {
  final P2pFailure failure;

  const FoundOrderRefused(this.failure);
}

/// The coordinator answered without the order: [failure] as the client read it ([RobotUnknown], [OrderNotAvailable], [OrderNotFound], a malformed answer…).
final class FoundOrderNotRead extends FoundOrderRead {
  final CoordinatorFailure failure;

  const FoundOrderNotRead(this.failure);
}

/// The coordinator described an order this robot takes no part in: nothing is recorded, and the sheet says the order is not available.
final class FoundOrderNotParticipant extends FoundOrderRead {
  const FoundOrderNotParticipant();
}
