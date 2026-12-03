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
  /// The four ends that leave nothing due are [FoundOrderAtEnd], the only views recorded: the rule follows what the read shows, whichever line of the panel opened the sheet, so an « Active order » found finished is recorded as any finished order, and shows no alert. A status of a cancelled order (4, 12), which a coordinator answers as error 1043 rather than describe it, is [FoundOrderCancelled], never recorded. Every other status, the order still in progress for the coordinator, 13 and 15 included (it still pays the buyer, or waits for an invoice again), is [FoundOrderInProgress], never recorded, so that the take-over of a later step can still hold that robot (#354, the second pull request, decided on 2026-12-02).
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
    CoordinatorOrderStatus.cancelled ||
    CoordinatorOrderStatus.collaborativelyCancelled =>
      const FoundOrderCancelled(),
    CoordinatorOrderStatus.waitingForMakerBond ||
    CoordinatorOrderStatus.public ||
    CoordinatorOrderStatus.paused ||
    CoordinatorOrderStatus.waitingForTakerBond ||
    CoordinatorOrderStatus.waitingForCollateralAndInvoice ||
    CoordinatorOrderStatus.waitingForCollateral ||
    CoordinatorOrderStatus.waitingForInvoice ||
    CoordinatorOrderStatus.sendingFiat ||
    CoordinatorOrderStatus.fiatSent ||
    CoordinatorOrderStatus.inDispute ||
    CoordinatorOrderStatus.sendingSats ||
    CoordinatorOrderStatus.routingFailed ||
    CoordinatorOrderStatus.waitingForDisputeResolution => FoundOrderInProgress(
      order,
    ),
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

/// An order still in progress for its coordinator (0 to 3, 6 to 11, 13, 15, 16): shown read-only with its status in the reference's words, its time left, the alert « View only », the summary when given and its details; never recorded, never an invoice, a QR code or an action (its details say what the order trades, the sats a seller sends at 6 and 7 included, as the coordinator's `trade_satoshis` gives them), though the answer at 0, 1, 3, 6 and 7 may carry a bond or an escrow invoice.
final class FoundOrderInProgress extends FoundOrderView {
  final CoordinatorOrder order;

  const FoundOrderInProgress(this.order);

  /// Whether the order's step runs against a time the coordinator gives (its `expires_at`): not at 13, 15 and 16, where no step expires, as the reference's order details show no countdown there (`components/OrderDetails/index.tsx:494`).
  bool get hasTimeLeft => !const {
    CoordinatorOrderStatus.sendingSats,
    CoordinatorOrderStatus.routingFailed,
    CoordinatorOrderStatus.waitingForDisputeResolution,
  }.contains(order.status);
}

/// Error 1043, or a status of a cancelled order (4, 12): the order was cancelled, and the coordinator shows nothing more of it. Shown, never recorded: the answer to a cancelled order does not say which side the robot was on.
final class FoundOrderCancelled extends FoundOrderView {
  const FoundOrderCancelled();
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

/// The read showed an order still in progress that the robot takes, and took it over (#354, PR A): [record] is the trade now held, open, with its terms and first trail; the sheet gives way to the trade screen.
final class FoundOrderTakenOver extends FoundOrderRead {
  final TradeRecord record;

  const FoundOrderTakenOver(this.record);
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
