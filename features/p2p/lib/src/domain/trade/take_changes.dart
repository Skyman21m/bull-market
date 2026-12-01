import 'package:meta/meta.dart';
import 'package:primitives/primitives.dart' show Sats;
import 'package:robosats/robosats.dart';

import '../shown_text.dart';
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

  /// The payment methods, as they are shown ([TakeChanges.sameMethods]): two texts that read the same are not a change (#323).
  paymentMethods,

  /// The amount, or the range, exactly.
  amount,

  /// The sats of an order priced in sats, exactly.
  explicitSatoshis,

  /// The time the order expires, exactly: compared between two reads of the robot only, as the order page marked it before #319.
  expiry,

  /// The taker fee of the terms, exactly: compared with the fee the order page showed, when it showed one, and between two reads of the robot (review of #319, C3).
  takerFee,

  /// The maker's description, as it is shown ([ShownText.shownOrNone]): compared between two reads of the robot only, the order page showing none; a description changed, given or taken away always waits for « Continue » (review of #319, R2), and one that draws nothing is none (#323).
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

/// Where the user saw the sats at the price now that a take is held to once its read is shown, until the take is sent (#323): what the confirmation's read is compared with, within [TradeTolerances.price] ([TakeChanges.stillAsSeen]), so that the tolerance never counts twice.
///
/// The order page's ([SatsSeenOnPage]) while no change of the sats was listed; the read's own ([SatsSeenOwn]) once one was listed for it; an earlier read's ([SatsSeenOnRead]) when a read made again was within the tolerance of what was seen and listed no change of the sats.
@immutable
sealed class SatsSeen {
  const SatsSeen();
}

/// The order page's sats: no change of the sats listed since « Take Order ».
final class SatsSeenOnPage extends SatsSeen {
  final PublicOrder shown;

  const SatsSeenOnPage(this.shown);

  @override
  bool operator ==(Object other) =>
      other is SatsSeenOnPage && identical(other.shown, shown);

  @override
  int get hashCode => identityHashCode(shown);

  @override
  String toString() => 'SatsSeenOnPage';
}

/// The sats of [read], a read shown before with a change of the sats.
final class SatsSeenOnRead extends SatsSeen {
  final PreparedTake read;

  const SatsSeenOnRead(this.read);

  @override
  bool operator ==(Object other) =>
      other is SatsSeenOnRead && identical(other.read, read);

  @override
  int get hashCode => identityHashCode(read);

  @override
  String toString() => 'SatsSeenOnRead';
}

/// The read's own sats: a change of the sats was listed for it.
final class SatsSeenOwn extends SatsSeen {
  const SatsSeenOwn();

  @override
  bool operator ==(Object other) => other is SatsSeenOwn;

  @override
  int get hashCode => (SatsSeenOwn).hashCode;

  @override
  String toString() => 'SatsSeenOwn';
}

/// The one place that says what of an order may change before a take and what may not (#319): `TakeOrderUsecase` refuses a read that is not [sameOrder], lists the rest with [ofFirstRead], says where the user saw its sats with [satsSeen], and holds the confirmation's read to them with [stillAsSeen]; `TakeOrderCubit` compares a read made again with [afterRead], or [afterOrderChanged] once the confirmation found the order changed. A term the take may go out on otherwise than the user saw is always listed, so that the user is shown it before « Continue ».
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
        TakeTerm.paymentMethods => !sameMethods(
          read.paymentMethods,
          shown.paymentMethods,
        ),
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
  ///
  /// The sats are compared with where the user saw them ([SatsSeen], [satsChangeAfter]), never with [previous]'s own when its change of the sats was not listed (#323): said against the order page, or against the read that last showed them.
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
      // Said by [satsChangeAfter] below.
      TakeTerm.sats => false,
      TakeTerm.paymentMethods => !sameMethods(
        now.paymentMethods,
        before.paymentMethods,
      ),
      TakeTerm.amount =>
        now.amount != before.amount ||
            prepared.amount?.amount != previous.amount?.amount,
      TakeTerm.explicitSatoshis =>
        prepared.terms.explicitSatoshis != previous.terms.explicitSatoshis,
      TakeTerm.expiry => now.expiresAt != before.expiresAt,
      TakeTerm.takerFee => prepared.terms.takerFee != previous.terms.takerFee,
      TakeTerm.description =>
        ShownText.shownOrNone(prepared.description) !=
            ShownText.shownOrNone(previous.description),
    };
    TakeChange? changeOf(TakeTerm term) {
      if (term == TakeTerm.sats) {
        return satsChangeAfter(previous, now.satoshisNow);
      }
      if (differs(term)) return TakeChangedFromRead(term, previous);
      if (previous.changes.any((c) => c.term == term)) return null;
      return prepared.changes.where((c) => c.term == term).firstOrNull;
    }

    return [for (final term in TakeTerm.values) ?changeOf(term)];
  }

  /// Where the user saw the sats of [read], the read of a take of [shown] whose terms differ from [shown] by [changes] ([ofFirstRead]), once what it changes is shown (#323): at a first read, its own when [changes] lists the sats, else the order page's; at a read made again after [previous], its own when [satsChangeAfter] lists the sats, else where they were seen before.
  static SatsSeen satsSeen(
    PublicOrder shown,
    CoordinatorOrder read,
    List<TakeChange> changes, {
    required PreparedTake? previous,
  }) => switch (previous) {
    null when changes.any((change) => change.term == TakeTerm.sats) =>
      const SatsSeenOwn(),
    null => SatsSeenOnPage(shown),
    final before when satsChangeAfter(before, read.satoshisNow) != null =>
      const SatsSeenOwn(),
    final before => seenBy(before),
  };

  /// Where the user saw the sats once [read] was shown: [PreparedTake.satsSeen], the read's own sats named by the read itself.
  static SatsSeen seenBy(PreparedTake read) => switch (read.satsSeen) {
    SatsSeenOwn() => SatsSeenOnRead(read),
    final seen => seen,
  };

  /// The sats the user saw at [seen].
  static Sats? satsAt(SatsSeen seen, PreparedTake read) => switch (seen) {
    SatsSeenOnPage(:final shown) => shown.satoshisNow,
    SatsSeenOnRead(read: final earlier) => earlier.order.satoshisNow,
    SatsSeenOwn() => read.order.satoshisNow,
  };

  /// The change of the sats a read made again after [previous] shows, its sats being [now]: none within [TradeTolerances.price] of where the user saw them once [previous] was shown ([seenBy]); else against the order page ([TakeChangedFromShown]) or the read that showed them ([TakeChangedFromRead]), its old value the one the user saw.
  static TakeChange? satsChangeAfter(PreparedTake previous, Sats? now) {
    final seen = seenBy(previous);
    if (nearSats(satsAt(seen, previous), now)) return null;
    return _satsChangeFrom(seen, previous);
  }

  /// What a read made again after the confirmation found the order changed shows: [afterRead]; and when that lists nothing, the sats of [prepared] against where the user saw them ([seenBy]), should they differ by a sat or more, so that « The order changed. » never stands alone when the sats moved (functional review of PR 329, R1: a read past the tolerance at the confirmation, then back within it). That row is information only: where the user saw the sats ([PreparedTake.satsSeen]) does not move, and the confirmation is still held to them.
  static List<TakeChange> afterOrderChanged(
    PreparedTake previous,
    PreparedTake prepared,
  ) {
    final changes = afterRead(previous, prepared);
    if (changes.isNotEmpty) return changes;
    final seen = seenBy(previous);
    final before = satsAt(seen, previous)?.value.toInt();
    final now = prepared.order.satoshisNow?.value.toInt();
    if (before == null || now == null || before == now) return changes;
    return [_satsChangeFrom(seen, previous)];
  }

  /// The change of the sats against [seen], where the user saw them once [previous] was shown, its old value the one seen.
  static TakeChange _satsChangeFrom(SatsSeen seen, PreparedTake previous) =>
      switch (seen) {
        SatsSeenOnPage(:final shown) => TakeChangedFromShown(
          TakeTerm.sats,
          shown,
        ),
        SatsSeenOnRead(:final read) => TakeChangedFromRead(TakeTerm.sats, read),
        SatsSeenOwn() => TakeChangedFromRead(TakeTerm.sats, previous),
      };

  /// Whether [again], the order read once more by the robot at the confirmation of [prepared], still has the sats the user saw ([PreparedTake.seenSats]), within [TradeTolerances.price]: never within the tolerance of a read whose sats were not shown (#323).
  static bool stillAsSeen(PreparedTake prepared, CoordinatorOrder again) =>
      nearSats(prepared.seenSats, again.satoshisNow);

  /// Whether the payment methods [a] and [b] read the same, as they are shown: their texts the same once cleaned ([ShownText.prose]), and the same methods recognised in them ([PaymentMethods.recognized], which the order page lists and its reversible payments' warning comes from, read by the package on the raw text). Two texts that differ only by what is drawn as nothing are not a change; two whose cleaned texts or recognised methods differ always are, so that a mark drawn as nothing can never take a method, or the warning, off the page (#323, security review of PR 329, R1).
  static bool sameMethods(PaymentMethods a, PaymentMethods b) {
    if (a == b) return true;
    if (ShownText.prose(a.text) != ShownText.prose(b.text)) return false;
    final ofA = a.recognized;
    final ofB = b.recognized;
    if (ofA.length != ofB.length) return false;
    for (var i = 0; i < ofA.length; i++) {
      if (ofA[i] != ofB[i]) return false;
    }
    return true;
  }

  /// Whether the maker's descriptions [a] and [b] read the same, as they are shown ([ShownText.shownOrNone]): one that draws nothing is none (#323).
  static bool sameDescription(String? a, String? b) =>
      a == b || ShownText.shownOrNone(a) == ShownText.shownOrNone(b);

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
