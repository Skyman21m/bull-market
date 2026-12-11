import 'package:meta/meta.dart';

import 'found_order.dart';
import 'garage_key_fingerprint.dart';
import 'trade/trade_edges.dart';
import 'trade_record.dart';

/// How a finished order ended, as the history of the Garage says it (#253, design note `docs/design/phase-3-order-history.md` § 3): an addition of Bull Market, the reference having no history.
enum OrderEnd {
  /// 14: the trade went through.
  traded,

  /// 5: the order expired, at whatever step.
  expired,

  /// Error 1043: the order was cancelled, by one side or by both.
  cancelled,

  /// 17 or 18: the order ended by a dispute's resolution, whoever won it; a dispute the coordinator ends by giving everything back is [cancelled], one it settles as a trade [traded].
  dispute,

  /// A take whose bond this device knows never locked (#273, decided on 2026-12-02): this robot left the order at the pre-take (public again without it, or no longer shown to it), the end read less than the order's escrow duration after the last read of the pre-take, so nothing was taken from the user. Said only from what the stored trail recorded at that end ([ClosedTrade.bondNeverLocked]), never guessed.
  bondNotPaid,

  /// Not known: this robot dropped out of the order (public again without it, or no longer shown to it) without its trail recording that its bond never locked, or the records do not say (no trail, a trail this code does not read back, a position that is no end).
  unknown;

  /// The end the last position of a finished order's stored trail says, [lastPosition] being `null` when no trail is stored or the one stored is not read back as that order's, and [bondNeverLocked] what that trail recorded of the bond at a taker's end out of the order.
  ///
  /// Only the five ends that say how the order ended are given a word that affirms it, and [bondNotPaid] when the trail at `publicAgain` or `notAvailable` recorded that the bond never locked (`true`); every other `publicAgain` and `notAvailable`, where only this robot's own part is known to have ended and its bond may have been lost (`false`) or the trail does not say (`null`, an end reached before schema 12 kept it), is [unknown], as every position that is no end.
  static OrderEnd of(TradePosition? lastPosition, {bool? bondNeverLocked}) =>
      switch (lastPosition) {
        TradePosition.publicAgain ||
        TradePosition.notAvailable when bondNeverLocked == true => bondNotPaid,
        TradePosition.succeeded => traded,
        TradePosition.expired => expired,
        TradePosition.cancelled => cancelled,
        TradePosition.makerLostDispute ||
        TradePosition.takerLostDispute => dispute,
        TradePosition.publicAgain ||
        TradePosition.notAvailable ||
        TradePosition.start ||
        TradePosition.makerBondStep ||
        TradePosition.public ||
        TradePosition.paused ||
        TradePosition.bondStep ||
        TradePosition.preTakeUnavailable ||
        TradePosition.waitingForBoth ||
        TradePosition.waitingForEscrow ||
        TradePosition.waitingForPayout ||
        TradePosition.chatting ||
        TradePosition.fiatSent ||
        TradePosition.inDispute ||
        TradePosition.sendingSats ||
        TradePosition.routingFailed ||
        TradePosition.waitingDisputeResolution ||
        null => unknown,
      };

  /// Whether the robot of a finished order whose stored trail stops at [lastPosition] has served, so that the Garage moves away from it (#251, design note `docs/design/phase-3-fresh-robot.md` § 3): as the reference's `Slot.isReusable` reads it (`models/Slot.model.ts:293-309`, commit babf62e), a trade, a dispute, a cancellation or an end not known serves, an expiry does not.
  ///
  /// The one distinction [of] does not make: `publicAgain` and `notAvailable`, a take that never started (a pre-take that ran out, was cancelled, or lost to another taker), have not served, as the reference leaves no last order on a pre-taker (`api/logics.py:1205-1219`, `:1326`); every other [unknown] has. Nothing the history shows depends on it, and it does not depend on what the trail recorded of the bond (#273): [of] is asked without it, so never [bondNotPaid].
  static bool served(TradePosition? lastPosition) => switch (of(lastPosition)) {
    traded || cancelled || dispute => true,
    expired || bondNotPaid => false,
    unknown =>
      lastPosition != TradePosition.publicAgain &&
          lastPosition != TradePosition.notAvailable,
  };
}

/// A closed record of the trades with an order id, and the last position of its stored trail, as `TradeRecordRepository.watchClosedTrades` reads them in one statement.
@immutable
final class ClosedTrade {
  final TradeRecord record;

  /// The position of the stored trail, or `null` when none is stored or the one stored is not read back as the trail of [record]'s order (another type than this code writes, a version or position it does not know, another order, coordinator, network or role).
  final TradePosition? lastPosition;

  /// What that trail recorded of the bond at a taker's end out of the order (schema 12, #273): `true` when the bond never locked, `false` when it may have, `null` when the trail does not say (another position, no trail read back, or an end reached before schema 12 kept it).
  final bool? bondNeverLocked;

  /// The end the coordinator showed when a found order was recorded (schema 13, #354): only for a record of origin `recovered` written closed with it, `null` otherwise.
  final FoundEnd? foundEnd;

  const ClosedTrade(
    this.record,
    this.lastPosition, {
    this.bondNeverLocked,
    this.foundEnd,
  });

  @override
  bool operator ==(Object other) =>
      other is ClosedTrade &&
      other.record == record &&
      other.lastPosition == lastPosition &&
      other.bondNeverLocked == bondNeverLocked &&
      other.foundEnd == foundEnd;

  @override
  int get hashCode =>
      Object.hash(record, lastPosition, bondNeverLocked, foundEnd);

  /// Its type only: never the order's number, its coordinator or its robot (design note § 6).
  @override
  String toString() => 'ClosedTrade';
}

/// Whether [a] and [b] hold equal elements in the same order.
bool _same<T>(List<T> a, List<T> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// The closed records of one network as `TradeRecordRepository.watchClosedTradeRows` reads them in one statement (#273, decided on 2026-12-10): the rows it reads back, and how many it does not (a row this code never writes: a damaged file, or one a later version wrote), so that the history loses only the lines of those rows, each still shown as an order that cannot be read, never left out in silence.
@immutable
final class ClosedTradeRows {
  /// The rows read back, in the order of the statement.
  final List<ClosedTrade> readable;

  /// How many rows are not read back as a record.
  final int unreadable;

  ClosedTradeRows(Iterable<ClosedTrade> readable, {required this.unreadable})
    : readable = List.unmodifiable(readable);

  @override
  bool operator ==(Object other) =>
      other is ClosedTradeRows &&
      other.unreadable == unreadable &&
      _same(other.readable, readable);

  @override
  int get hashCode => Object.hash(Object.hashAll(readable), unreadable);

  /// Counts only (design note § 6).
  @override
  String toString() =>
      'ClosedTradeRows(${readable.length} read, $unreadable not read)';
}

/// The history of finished orders of a network (#253) as « See history » lists it: the finished orders, the newest end first ([OrderHistory.of]), and how many rows of the records cannot be read, each a line of its own that says so (#273, decided on 2026-12-10).
@immutable
final class FinishedOrders {
  final List<FinishedOrder> orders;

  /// How many closed rows of the records cannot be read: one line each, never left out in silence.
  final int unreadable;

  FinishedOrders(Iterable<FinishedOrder> orders, {this.unreadable = 0})
    : orders = List.unmodifiable(orders);

  @override
  bool operator ==(Object other) =>
      other is FinishedOrders &&
      other.unreadable == unreadable &&
      _same(other.orders, orders);

  @override
  int get hashCode => Object.hash(Object.hashAll(orders), unreadable);

  /// Counts only (design note § 6).
  @override
  String toString() =>
      'FinishedOrders(${orders.length} orders, $unreadable not read)';
}

/// An order of the history: its record, closed after its order was confirmed, and how it ended.
@immutable
final class FinishedOrder {
  final TradeRecord record;
  final OrderEnd end;

  /// When this device read the end: the record's time of closing, which may be later than the time the coordinator ended the order.
  final DateTime endedAt;

  const FinishedOrder._(this.record, this.end, this.endedAt);

  @override
  bool operator ==(Object other) =>
      other is FinishedOrder &&
      other.record == record &&
      other.end == end &&
      other.endedAt == endedAt;

  @override
  int get hashCode => Object.hash(record, end, endedAt);

  /// Its type only: never the order's number, its coordinator or its robot (design note § 6).
  @override
  String toString() => 'FinishedOrder';
}

/// The history of finished orders of one Garage Key on one network (#253), from the device's records only.
abstract final class OrderHistory {
  /// How many lines the history shows when it opens, and how many more « See more » adds.
  static const int page = 10;

  /// Of [closed], the finished orders of every key of the network, or of the key of [key] when it is given, the newest end first (since #81 the Garage's history covers every key, its lines saying each one's key): each record closed after its order was confirmed, made here or taken here, as the « Last order #N » lines take them (`ListLastOrdersUsecase.lastOrdersOf`), and since #354 each found order recorded recovered and closed, with the end the coordinator showed then ([ClosedTrade.foundEnd]); a take or a make that never happened (never confirmed) is no order.
  ///
  /// A found order's end is its recorded end (it has no trail); a recovered record without one ends as its trail says, « End unknown » without a trail.
  /// Its time is the time it was recorded, which orders the lines only: the history says no day for it (decided on 2026-12-02).
  /// Equal ends are ordered by the higher robot index, then the higher order number, so that the order of the lines never depends on the order of the rows: the orders the background pass of the history after a restore records all share the moment the pass began (#365), and within a Garage Key a robot's index grows from one trade to the next, whereas order numbers differ from one coordinator to another.
  static List<FinishedOrder> of(
    Iterable<ClosedTrade> closed, [
    GarageKeyFingerprint? key,
  ]) {
    final orders = <FinishedOrder>[
      for (final ClosedTrade(
            :record,
            :lastPosition,
            :bondNeverLocked,
            :foundEnd,
          )
          in closed)
        if ((record.closedAt, record.confirmedAt) case (
          final endedAt?,
          _?,
        ) when key == null || record.robot.keyFingerprint == key)
          FinishedOrder._(record, switch ((record.origin, foundEnd)) {
            (TradeOrigin.recovered, final found?) => OrderEnd.of(
              found.position,
            ),
            _ => OrderEnd.of(lastPosition, bondNeverLocked: bondNeverLocked),
          }, endedAt),
    ];
    orders.sort((a, b) {
      final byEnd = b.endedAt.compareTo(a.endedAt);
      if (byEnd != 0) return byEnd;
      final byIndex = b.record.robot.accountIndex.compareTo(
        a.record.robot.accountIndex,
      );
      if (byIndex != 0) return byIndex;
      return b.record.orderId.compareTo(a.record.orderId);
    });
    return List.unmodifiable(orders);
  }
}
