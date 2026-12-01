import 'package:meta/meta.dart';
import 'package:primitives/primitives.dart' show Sats;
import 'package:robosats/robosats.dart';

import 'taken_price_check.dart';
import 'trade_take.dart';
import 'trade_terms.dart';
import 'trade_tolerances.dart';

/// A term of an order that the read a take is sent on may give otherwise than what the user saw, and that the user may accept, once shown, with « Continue » (#319, decided on 2026-11-28, on mock-ups).
///
/// Only these: a difference in anything else the take checks (the coordinator, the order's number, its type, its currency, its maker, its bond size, its escrow duration, whether it has a range, whether it is priced in sats) is not the same order, and the take is refused ([TakeChanges.sameOrder]).
enum TakeTerm {
  /// The premium: the maker's for an order priced against the market, exactly; for an order priced in sats, the coordinator's at its price now, beyond [TradeTolerances.price] ([TakenPriceCheck.premiumMovedFrom]).
  premium,

  /// The sats at the price now, beyond [TradeTolerances.price] ([TakeChanges.nearSats]): the taker's « You receive » or « You send ».
  sats,

  /// The payment methods, exactly.
  paymentMethods,

  /// The amount, or the range, exactly.
  amount,

  /// The sats of an order priced in sats, exactly.
  explicitSatoshis,

  /// The time the order expires, exactly: compared between two reads of the robot only, as the order page marked it before #319.
  expiry,

  /// The taker fee of the terms, exactly: compared with the fee the order page showed, when it showed one, and between two reads of the robot (review of #319, C3).
  takerFee,

  /// The maker's description, exactly: compared between two reads of the robot only, the order page showing none; a description changed, given or taken away always waits for « Continue » (review of #319, R2).
  description,
}

/// A term whose value the take's read gives otherwise than what the user saw, and what the user saw of it: the order page ([TakeChangedFromShown]) or the robot's read shown before ([TakeChangedFromRead]).
@immutable
sealed class TakeChange {
  final TakeTerm term;

  const TakeChange(this.term);
}

/// [term] as the order page showed it in [shown], before « Take Order »: found otherwise at the first read (#319), where a take was refused before.
final class TakeChangedFromShown extends TakeChange {
  final PublicOrder shown;

  const TakeChangedFromShown(super.term, this.shown);

  @override
  bool operator ==(Object other) =>
      other is TakeChangedFromShown &&
      other.term == term &&
      identical(other.shown, shown);

  @override
  int get hashCode => Object.hash(term, identityHashCode(shown));

  @override
  String toString() => 'TakeChangedFromShown($term)';
}

/// [term] as the robot's read [previous] gave it, the read the user was shown before the confirmation found the order changed or its preparation gone.
final class TakeChangedFromRead extends TakeChange {
  final PreparedTake previous;

  const TakeChangedFromRead(super.term, this.previous);

  @override
  bool operator ==(Object other) =>
      other is TakeChangedFromRead &&
      other.term == term &&
      identical(other.previous, previous);

  @override
  int get hashCode => Object.hash(term, identityHashCode(previous));

  @override
  String toString() => 'TakeChangedFromRead($term)';
}

/// The one place that says what of an order may change before a take and what may not (#319): `TakeOrderUsecase` refuses a read that is not [sameOrder], and lists the rest with [ofFirstRead]; `TakeOrderCubit` compares a read made again with [afterRead]. A term the take may go out on otherwise than the user saw is always listed, so that the user is shown it before « Continue ».
abstract final class TakeChanges {
  /// Whether [fresh] is still the order of [shown]: the same coordinator, number, type, currency, maker, bond size and escrow duration, with a range exactly when [shown] has one, and priced in sats exactly when [shown] is. Anything else would change the nature of the trade, or is something the book could not show honestly: the take is refused (`TakeOrderChanged`).
  static bool sameOrder(OrderFacts shown, OrderFacts fresh) =>
      fresh.coordinator == shown.coordinator &&
      fresh.id == shown.id &&
      fresh.type == shown.type &&
      fresh.currency == shown.currency &&
      fresh.maker == shown.maker &&
      fresh.bondSize == shown.bondSize &&
      fresh.escrowDuration == shown.escrowDuration &&
      fresh.isRange == shown.isRange &&
      (fresh.explicitSatoshis == null) == (shown.explicitSatoshis == null);

  /// The terms of [read], whose terms are [terms], that differ from [shown], the order the page showed before « Take Order », in the order the dialog says them: the premium, the sats, the payment methods, the amount, the sats of an order priced in sats, and the taker fee of [terms] when it is not [shownTakerFee], the fee the page showed (none compared when the page showed none: the fee's ceiling, `TakerFeeTooHigh`, still holds). [read] is [sameOrder] as [shown]; the expiry, never compared with the page before #319, is not compared here either, and the page shows no description.
  static List<TakeChange> ofFirstRead(
    PublicOrder shown,
    CoordinatorOrder read,
    TradeTerms<TakenSide> terms, {
    double? shownTakerFee,
  }) => [
    for (final term in TakeTerm.values)
      if (switch (term) {
        TakeTerm.premium =>
          shown.explicitSatoshis == null
              ? terms.premium != shown.premium
              : TakenPriceCheck.premiumMovedFrom(terms, shown.premium),
        TakeTerm.sats => !nearSats(shown.satoshisNow, read.satoshisNow),
        TakeTerm.paymentMethods => read.paymentMethods != shown.paymentMethods,
        TakeTerm.amount => read.amount != shown.amount,
        TakeTerm.explicitSatoshis =>
          read.explicitSatoshis != shown.explicitSatoshis,
        TakeTerm.takerFee =>
          shownTakerFee != null && terms.takerFee != shownTakerFee,
        TakeTerm.expiry || TakeTerm.description => false,
      })
        TakeChangedFromShown(term, shown),
  ];

  /// What [prepared], a read made again after the confirmation found the order changed or its preparation gone, shows otherwise than what the user saw: each term that differs from [previous], the read shown before, as [TakeChangedFromRead]; then each term the use case found changed from the order page ([PreparedTake.changes]) that [previous] did not, as it found it, so that a term that moved by small steps past the tolerance is said all the same.
  static List<TakeChange> afterRead(
    PreparedTake previous,
    PreparedTake prepared,
  ) {
    final before = previous.order;
    final now = prepared.order;
    bool differs(TakeTerm term) => switch (term) {
      TakeTerm.premium =>
        prepared.terms.explicitSatoshis == null
            ? prepared.terms.premium != previous.terms.premium
            : TakenPriceCheck.premiumMovedFrom(
                prepared.terms,
                previous.terms.premium,
              ),
      TakeTerm.sats => !nearSats(before.satoshisNow, now.satoshisNow),
      TakeTerm.paymentMethods => now.paymentMethods != before.paymentMethods,
      TakeTerm.amount =>
        now.amount != before.amount ||
            prepared.amount?.amount != previous.amount?.amount,
      TakeTerm.explicitSatoshis =>
        prepared.terms.explicitSatoshis != previous.terms.explicitSatoshis,
      TakeTerm.expiry => now.expiresAt != before.expiresAt,
      TakeTerm.takerFee => prepared.terms.takerFee != previous.terms.takerFee,
      TakeTerm.description => prepared.description != previous.description,
    };
    return [
      for (final term in TakeTerm.values)
        if (differs(term))
          TakeChangedFromRead(term, previous)
        else if (prepared.changes.where((c) => c.term == term).firstOrNull
            case final fromShown?
            when !previous.changes.any((c) => c.term == term))
          fromShown,
    ];
  }

  /// [OrderFacts] of an order of the book.
  static OrderFacts factsOfBook(PublicOrder order) => (
    coordinator: order.coordinator,
    id: order.id,
    type: order.type,
    currency: order.currency,
    maker: order.maker,
    bondSize: order.bondSize,
    escrowDuration: order.escrowDuration,
    isRange: order.amount is RangeOrderAmount,
    explicitSatoshis: order.explicitSatoshis,
  );

  /// [OrderFacts] of a robot's read of an order.
  static OrderFacts factsOfRead(CoordinatorOrder order) => (
    coordinator: order.coordinator,
    id: order.id,
    type: order.type,
    currency: order.currency,
    maker: order.maker,
    bondSize: order.bondSize,
    escrowDuration: order.escrowDuration,
    isRange: order.amount is RangeOrderAmount,
    explicitSatoshis: order.explicitSatoshis,
  );

  /// Whether [fresh] is within [TradeTolerances.price] of [shown], plus [TradeTolerances.roundingSats], both known: the one comparison of the sats of a take.
  static bool nearSats(Sats? shown, Sats? fresh) {
    if (shown == null || fresh == null) return shown == fresh;
    final a = shown.value.toInt();
    final b = fresh.value.toInt();
    return (b - a).abs() <=
        a * TradeTolerances.price + TradeTolerances.roundingSats;
  }
}

/// What [TakeChanges.sameOrder] compares of an order, from the book's ([TakeChanges.factsOfBook]) or a robot's read ([TakeChanges.factsOfRead]).
typedef OrderFacts = ({
  Coordinator coordinator,
  int id,
  OrderType type,
  RobosatsCurrency currency,
  RobotHashId maker,
  BondSize bondSize,
  Duration escrowDuration,
  bool isRange,
  Sats? explicitSatoshis,
});
