import 'package:meta/meta.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';

import '../trade_record.dart' show TradeRole;
import 'exact_ratio.dart';
import 'maker_terms.dart';
import 'sats_at_price.dart';
import 'trade_storable.dart';
import 'trade_tolerances.dart';

export '../trade_record.dart' show TradeRole;
export 'maker_terms.dart';

/// The role of the robot that takes an order of [type]: taking a sell order makes a buyer, taking a buy order a seller (`Logics.is_buyer`, `api/logics.py`, commit ff1998c).
TradeRole tradeRoleTaking(OrderType type) => switch (type) {
  OrderType.sell => TradeRole.buyer,
  OrderType.buy => TradeRole.seller,
};

/// Why a take cannot be checked, so is not made: a type, the take use case gives the user its text (#87, #88).
sealed class TradeTermsRefusal extends Failure {
  const TradeTermsRefusal();
}

/// The coordinator announces a taker fee above [TradeTolerances.takerFeeCeiling].
final class TakerFeeTooHigh extends TradeTermsRefusal {
  const TakerFeeTooHigh();
}

/// The order gives nothing to check a take against: no sats at the current price, or no valid amount.
final class TradeTermsUnusable extends TradeTermsRefusal {
  const TradeTermsUnusable();
}

/// What depends on the side of a trade in its terms (design note `docs/design/phase-3-making-an-order.md` § 3.2): [TakenSide] for a trade taken here, [MadeSide] for an order made here, [FoundSide] for a trade found again that this device took over, its robot the taker (schema 14, #354) or the maker (#359, third pull request).
@immutable
sealed class TradeSide {
  const TradeSide();
}

/// What a taker's terms hold beside the order's: the amount taken, the book's price and the taker fee, fixed at the take (phase 2).
@immutable
final class TakenSide extends TradeSide {
  /// The fiat amount traded: the order's fixed amount, or the amount chosen in its range.
  final FiatAmount amount;

  /// Whether the order has a range, so that [amount] was chosen at the take.
  final bool isRange;

  /// The sats the maker fixed, for an order priced in sats: then the trade is these sats whatever the price (`Logics.satoshis_now`, `api/logics.py:262-275`).
  final Sats? explicitSatoshis;

  /// The price the book gave, in the order's currency per bitcoin, premium included: the order's largest amount over the sats the book said it trades now, the rate the official client estimates with (`TakerEstimate`).
  final double bookPrice;

  /// The taker's fee as a fraction of the trade, as `/api/info/` of the coordinator announced it (`taker_fee`): 0.00175 with the reference's defaults.
  final double takerFee;

  const TakenSide._({
    required this.amount,
    required this.isRange,
    required this.explicitSatoshis,
    required this.bookPrice,
    required this.takerFee,
  });

  /// The sats the trade is worth at the book's price, before any fee: what the coordinator computes as `satoshis_now` for the amount taken, at the price of its own when it does (`Logics.satoshis_now`, `api/logics.py:262-275`).
  double get expectedSatoshis => switch (explicitSatoshis) {
    final sats? => sats.value.toDouble(),
    null => amount.value / bookPrice * TradeTerms.satsPerBitcoin,
  };

  /// The most an escrow invoice of this trade may ask (#97): the most the state machine lets the seller's escrow be without a warning, rounded down to the sat.
  ///
  /// The trade's sats fixed at the bond's lock (`last_satoshis`) are within [TradeTolerances.price] and [TradeTolerances.roundingSats] of [expectedSatoshis] (`TradePriceOutsideOrder`), and the escrow adds at most the announced [takerFee] of them and [TradeTolerances.feeSats] (`TakerFeeAboveAnnounced`, `Logics.escrow_amount`, `api/logics.py:733-749`). It is what the seller accepts by taking the order, as [TradeTerms.bondCeiling] for the bond: the wallet pays the invoice's own decoded amount, never more than this.
  Sats get escrowCeiling => Sats.fromInt(
    ((expectedSatoshis * (1 + TradeTolerances.price) +
                    TradeTolerances.roundingSats) *
                (1 + takerFee) +
            TradeTolerances.feeSats)
        .floor(),
  );

  /// What a taker buyer receives for a trade whose sats the coordinator fixed at [lastSatoshis] (`last_satoshis`, `satoshis_now` to a participant from 6 on, `api/views.py:324`): its `invoice_amount`, `round(last_satoshis − last_satoshis × taker fee)` (`Logics.payout_amount`, `api/logics.py:650-669`), with the taker fee of these terms, rounded half to even ([payoutLessFee]); at 9, where the coordinator gives no `trade_satoshis` (`api/views.py:345-371`), the sats the owner's payment rule compares (#249, design note `docs/design/phase-3-taken-order-price-check.md` § 3).
  Sats payoutAt(Sats lastSatoshis) => payoutLessFee(lastSatoshis, takerFee);

  @override
  bool operator ==(Object other) =>
      other is TakenSide &&
      other.amount == amount &&
      other.isRange == isRange &&
      other.explicitSatoshis == explicitSatoshis &&
      other.bookPrice == bookPrice &&
      other.takerFee == takerFee;

  @override
  int get hashCode =>
      Object.hash(amount, isRange, explicitSatoshis, bookPrice, takerFee);

  /// Never an amount.
  @override
  String toString() => 'TakenSide';
}

/// What a maker's terms hold beside the order's: what the maker asked ([maker]), only; what a take of a range chooses belongs to its contract, kept in the trail, since it changes at each contract (`api/logics.py:1210-1213`, `:1329-1330`).
@immutable
final class MadeSide extends TradeSide {
  final MakerTerms maker;

  const MadeSide._(this.maker);

  @override
  bool operator ==(Object other) => other is MadeSide && other.maker == maker;

  @override
  int get hashCode => maker.hashCode;

  /// Never an amount.
  @override
  String toString() => 'MadeSide';
}

/// What the terms of a trade found again and taken over hold beside the order's (schema 14, #354; design note `docs/design/garage-key-from-the-words.md` § 7): the order as the first read of the take-over described it to the robot, its taker or, since #359's third pull request, its maker ([isMaker]), and nothing more. This device never accepted these terms: no book price, no fee announced, no price of the creation, no ceiling of a bond or an escrow, so nothing that a wallet payment could be bounded by ([TradeTerms.bondCeiling] has none for them); the state machine compares each later read with them (`TradeTermsChanged`) and checks each answer against itself.
@immutable
final class FoundSide extends TradeSide {
  /// Whether the robot made the order (its maker) rather than took it (its taker): a maker's trade follows a maker's positions, edges and contracts, as an order made here, with none of the checks that need what its maker asked (#359, third pull request).
  final bool isMaker;

  /// For a taker, the fiat amount traded: the order's fixed amount, or for a range the amount its take chose, as the read gave it (`amount`, `api/views.py:384`). For a maker, the order's fixed amount, or its range's largest amount ([makerRange]): what a take of a range chooses belongs to its contract, kept in the trail, as for an order made here (`api/logics.py:1210-1213`, `:1329-1330`).
  final FiatAmount amount;

  /// Whether the order has a range.
  final bool isRange;

  /// A maker's range, as the read gave it; `null` for a taker and for a fixed order.
  final RangeOrderAmount? makerRange;

  /// The sats the maker fixed, for an order priced in sats.
  final Sats? explicitSatoshis;

  /// The premium the read gave; `null` only for an order priced in sats, whose answer gives a participant none (`premium` is `null` for an order the official client made in sats, `frontend/src/models/Order.model.ts:206`; `premium_now` goes to a participant only before 6, `api/views.py:301-309`).
  final Premium? premium;

  /// When the first read of the take-over was answered.
  final DateTime readAt;

  const FoundSide._({
    required this.isMaker,
    required this.amount,
    required this.isRange,
    required this.makerRange,
    required this.explicitSatoshis,
    required this.premium,
    required this.readAt,
  });

  /// A maker's order amount as the first read gave it: its range, or its fixed amount; `null` for a taker, whose terms keep the amount traded only.
  OrderAmount? get makerAmount =>
      isMaker ? makerRange ?? FixedOrderAmount(amount) : null;

  @override
  bool operator ==(Object other) =>
      other is FoundSide &&
      other.isMaker == isMaker &&
      other.amount == amount &&
      other.isRange == isRange &&
      other.makerRange == makerRange &&
      other.explicitSatoshis == explicitSatoshis &&
      other.premium == premium &&
      other.readAt == readAt;

  @override
  int get hashCode => Object.hash(
    isMaker,
    amount,
    isRange,
    makerRange,
    explicitSatoshis,
    premium,
    readAt,
  );

  /// Never an amount.
  @override
  String toString() => 'FoundSide';
}

/// What a trade was taken or made with, fixed before its request left and never read again from the coordinator: every answer about the trade is checked against it (the phase 2 design note § 3.2; for a maker, `docs/design/phase-3-making-an-order.md` § 3.2).
///
/// It holds what both sides share (the network, the coordinator, the order, the role, the order's type, currency, premium, bond size and escrow duration) and, in [side], what depends on the side: a taker's ([TakenSide], from the public order as the book showed it when the user took it, the amount taken, and the taker fee `/api/info/` announced) or a maker's ([MadeSide], the [MakerTerms] it asked). The coordinator, the network and the order are the ones the request was sent to, never the answer's.
/// [S] is the side when it is known where the terms are made: the take's own terms are `TradeTerms<TakenSide>` (read with [TakenTradeTerms]), a maker's `TradeTerms<MadeSide>`, a trade taken over `TradeTerms<FoundSide>` (read with [FoundTradeTerms]); every factory instantiates the type of its side, so `terms is TradeTerms<TakenSide>` holds exactly when [side] is a [TakenSide].
@immutable
final class TradeTerms<S extends TradeSide> {
  static const satsPerBitcoin = 100000000;

  final RobosatsNetwork network;

  /// The coordinator of the federation list the request was sent to.
  final Coordinator coordinator;
  final int orderId;
  final TradeRole role;
  final OrderType type;
  final RobosatsCurrency currency;

  /// The premium of the order: the maker's, or for an order priced in sats the one the coordinator computed at the price now (the book's `premium`, a robot's `premium_now`).
  final Premium premium;
  final BondSize bondSize;
  final Duration escrowDuration;

  /// What depends on the side of the trade.
  final S side;

  const TradeTerms._({
    required this.network,
    required this.coordinator,
    required this.orderId,
    required this.role,
    required this.type,
    required this.currency,
    required this.premium,
    required this.bondSize,
    required this.escrowDuration,
    required this.side,
  });

  /// The terms of taking [order], as the book listed it on [network], for [rangeAmount] when the order has a range, with the [takerFee] of the coordinator's `/api/info/`.
  ///
  /// Build them from a fresh read of the order just before the take (the book reloaded, or [takeRead]), never from a book left open: the bond and the trade's sats are checked against this price within [TradeTolerances.price].
  /// Refused with [TakerFeeTooHigh] above [TradeTolerances.takerFeeCeiling], and with [TradeTermsUnusable] when the order cannot be checked so: no sats at the current price, an amount for a fixed order or none for a range, an amount out of the range.
  static Result<TradeTerms<TakenSide>, TradeTermsRefusal> take(
    PublicOrder order, {
    required RobosatsNetwork network,
    FiatAmount? rangeAmount,
    required double takerFee,
  }) => _of(
    network: network,
    coordinator: order.coordinator,
    orderId: order.id,
    type: order.type,
    currency: order.currency,
    orderAmount: order.amount,
    rangeAmount: rangeAmount,
    premium: order.premium,
    explicitSatoshis: order.explicitSatoshis,
    bondSize: order.bondSize,
    escrowDuration: order.escrowDuration,
    satoshisNow: order.satoshisNow,
    takerFee: takerFee,
  );

  /// The terms of taking [order], read just before the take by the robot that takes it, which is not one of its participants yet (`GET /api/order/` of a public order, `api/views.py:287-299`).
  ///
  /// Refused as [take] refuses, and with [TradeTermsUnusable] for a read that is not of a public order this robot does not take part in.
  /// The premium of an order priced in sats is the one the coordinator computes at the price now, `premium_now` (`Logics.price_and_premium_now`, `api/views.py:289`), the very one the book gives as its `premium` (`api/views.py:809-812`): the order's own `premium` is `null` when the official client made it (`frontend/src/models/Order.model.ts:206`), and the state machine never checks the premium of such an order (`TradeStatus`).
  static Result<TradeTerms<TakenSide>, TradeTermsRefusal> takeRead(
    CoordinatorOrder order, {
    FiatAmount? rangeAmount,
    required double takerFee,
  }) {
    final premium = order.isExplicit ? order.premiumNow : order.premium;
    if (order.status != CoordinatorOrderStatus.public ||
        order.isParticipant ||
        premium == null) {
      return const Err(TradeTermsUnusable());
    }
    return _of(
      network: order.network,
      coordinator: order.coordinator,
      orderId: order.id,
      type: order.type,
      currency: order.currency,
      orderAmount: order.amount,
      rangeAmount: rangeAmount,
      premium: premium,
      explicitSatoshis: order.explicitSatoshis,
      bondSize: order.bondSize,
      escrowDuration: order.escrowDuration,
      satoshisNow: order.satoshisNow,
      takerFee: takerFee,
    );
  }

  static Result<TradeTerms<TakenSide>, TradeTermsRefusal> _of({
    required RobosatsNetwork network,
    required Coordinator coordinator,
    required int orderId,
    required OrderType type,
    required RobosatsCurrency currency,
    required OrderAmount orderAmount,
    required FiatAmount? rangeAmount,
    required Premium premium,
    required Sats? explicitSatoshis,
    required BondSize bondSize,
    required Duration escrowDuration,
    required Sats? satoshisNow,
    required double takerFee,
  }) {
    if (!takerFee.isFinite || takerFee < 0) {
      return const Err(TradeTermsUnusable());
    }
    if (takerFee > TradeTolerances.takerFeeCeiling) {
      return const Err(TakerFeeTooHigh());
    }
    final sats = satoshisNow?.value.toInt();
    if (sats == null || sats <= 0) return const Err(TradeTermsUnusable());
    final FiatAmount amount;
    switch ((orderAmount, rangeAmount)) {
      case (FixedOrderAmount(amount: final fixed), null):
        amount = fixed;
      case (RangeOrderAmount(:final min, :final max), final chosen?)
          when chosen.value >= min.value && chosen.value <= max.value:
        amount = chosen;
      default:
        return const Err(TradeTermsUnusable());
    }
    return Ok(
      TradeTerms<TakenSide>._(
        network: network,
        coordinator: coordinator,
        orderId: orderId,
        role: tradeRoleTaking(type),
        type: type,
        currency: currency,
        premium: premium,
        bondSize: bondSize,
        escrowDuration: escrowDuration,
        side: TakenSide._(
          amount: amount,
          isRange: orderAmount is RangeOrderAmount,
          explicitSatoshis: explicitSatoshis,
          bookPrice: orderAmount.max.value / (sats / satsPerBitcoin),
          takerFee: takerFee,
        ),
      ),
    );
  }

  /// The terms of the order [orderId] that [maker] made, once a read of it shows this robot as its maker (design note § 3.4): `null` unless [orderId] is a positive order number.
  ///
  /// Everything but the order's number is the maker's: the network, the coordinator, the role ([tradeRoleMaking]), the type, currency, premium, bond size and escrow duration of [MakerTerms.request].
  static TradeTerms<MadeSide>? made(MakerTerms maker, {required int orderId}) {
    if (orderId < 1) return null;
    final request = maker.request;
    return TradeTerms<MadeSide>._(
      network: maker.network,
      coordinator: maker.coordinator,
      orderId: orderId,
      role: maker.role,
      type: request.type,
      currency: request.currency,
      premium: request.premium,
      bondSize: request.bondSize,
      escrowDuration: request.escrowDuration,
      side: MadeSide._(maker),
    );
  }

  /// The terms of the order [orderId] made with the terms [record] holds: refused as [MakerTerms.restore] refuses, and as [TradeRecordMalformed] for an order number that is not positive.
  static Result<TradeTerms<MadeSide>, TradeRecordRefusal> restoreMade(
    MakerTermsRecord record, {
    required int orderId,
  }) => switch (MakerTerms.restore(record)) {
    Ok(:final value) => switch (made(value, orderId: orderId)) {
      final terms? => Ok(terms),
      null => const Err(TradeRecordMalformed()),
    },
    Err(:final failure) => Err(failure),
  };

  /// The terms of a trade found again that its robot takes over (schema 14, #354): [order], the first read of the take-over, answered at [readAt], by the robot that took the order or, since #359's third pull request, made it, as its coordinator describes it, figures and all; never terms this device accepted, and never a maker's terms of an order made here (`MakerTerms`: nothing of what the maker asked is known on this device).
  ///
  /// The side is the read's: a taker's terms for a robot that took the order (`is_taker`), a maker's for the robot that made it (`is_maker`), with the role each side implies for the order's type ([tradeRoleTaking], [tradeRoleMaking]). A taker's amount is the fixed amount or the amount its take of a range chose; a maker's, the fixed amount or the range itself, an amount a take chose belonging to its contract, kept in the trail.
  /// Refused with [TradeTermsUnusable] for a read of a robot that is not a participant, of a side the read does not say (neither or both of maker and taker, or no `is_buyer`), a role that does not follow from the order's type for that side, a coordinator the list does not give on the read's network, a taker's amount of a range the read does not give within its bounds, an order priced in sats without its sats or an order not priced in sats without a premium, or an escrow duration out of the bounds a take checks.
  static Result<TradeTerms<FoundSide>, TradeTermsRefusal> found(
    CoordinatorOrder order, {
    required DateTime readAt,
  }) {
    const refused = Err<TradeTerms<FoundSide>, TradeTermsRefusal>(
      TradeTermsUnusable(),
    );
    final isBuyer = order.isBuyer;
    if (!order.isParticipant ||
        order.isTaker == order.isMaker ||
        isBuyer == null ||
        order.id < 1 ||
        !order.coordinator.isOn(order.network)) {
      return refused;
    }
    final isMaker = order.isMaker;
    final role = isBuyer ? TradeRole.buyer : TradeRole.seller;
    if (role !=
        (isMaker ? tradeRoleMaking(order.type) : tradeRoleTaking(order.type))) {
      return refused;
    }
    final escrowSeconds = order.escrowDuration.inSeconds;
    if (escrowSeconds < _minEscrowSeconds ||
        escrowSeconds > _maxEscrowSeconds) {
      return refused;
    }
    final FiatAmount amount;
    RangeOrderAmount? makerRange;
    switch ((isMaker, order.amount, order.takenAmount)) {
      case (_, FixedOrderAmount(amount: final fixed), _):
        amount = fixed;
      case (false, RangeOrderAmount(:final min, :final max), final taken?)
          when taken.value >= min.value && taken.value <= max.value:
        amount = taken;
      case (true, final RangeOrderAmount range, _):
        amount = range.max;
        makerRange = range;
      default:
        return refused;
    }
    final explicit = order.explicitSatoshis;
    final premium = order.premium;
    if (order.isExplicit != (explicit != null) ||
        (explicit == null && premium == null)) {
      return refused;
    }
    return Ok(
      TradeTerms<FoundSide>._(
        network: order.network,
        coordinator: order.coordinator,
        orderId: order.id,
        role: role,
        type: order.type,
        currency: order.currency,
        premium: premium ?? _noPremium,
        bondSize: order.bondSize,
        escrowDuration: order.escrowDuration,
        side: FoundSide._(
          isMaker: isMaker,
          amount: amount,
          isRange: order.amount is RangeOrderAmount,
          makerRange: makerRange,
          explicitSatoshis: explicit,
          premium: premium,
          readAt: readAt.toUtc(),
        ),
      ),
    );
  }

  /// The bounds of an escrow duration a take checks, in seconds, as `trade_terms` and `found_terms` keep them (`api/models/order.py`, `escrow_duration`).
  static const int _minEscrowSeconds = 1800;
  static const int _maxEscrowSeconds = 36000;

  /// [premium] of found terms of an order priced in sats, whose read gave none ([FoundSide.premium] is `null`): read by nothing, the trade's own premium of such an order being `null` (`TradeReader.premiumOf`) and its sats, not its premium, compared by the state machine; never stored (`found_terms.premium_percent` is `NULL`).
  static final Premium _noPremium =
      Premium.tryCreate(0) ?? (throw StateError('0 % is a premium'));

  /// The terms of a trade found again and taken over that [record] holds, or why not, as [restore] refuses: [TradeCoordinatorGone] for a coordinator no longer in the list on its network, [TradeRecordMalformed] for a record [FoundTradeTerms.record] never wrote (an unknown version, network or side, a role that does not follow from the order's type for its side, a premium missing for an order not priced in sats, a range's smallest amount for a taker or a fixed order, none for a maker's range, or one above its largest, any value out of the bounds of [found]).
  static Result<TradeTerms<FoundSide>, TradeRecordRefusal> restoreFound(
    FoundTermsRecord record,
  ) {
    const refused = Err<TradeTerms<FoundSide>, TradeRecordRefusal>(
      TradeRecordMalformed(),
    );
    final bool isMaker;
    switch (record.side) {
      case FoundTermsRecord.takerSide:
        isMaker = false;
      case FoundTermsRecord.makerSide:
        isMaker = true;
      default:
        return refused;
    }
    if (record.version != FoundTermsRecord.currentVersion) return refused;
    final network = RobosatsNetwork.values
        .where((value) => value.name == record.network)
        .firstOrNull;
    final coordinator = Federation.robosats.byAlias(record.coordinatorAlias);
    final type = OrderType.fromWire(record.type);
    final role = TradeRole.values
        .where((value) => value.name == record.role)
        .firstOrNull;
    final currency = RobosatsCurrency.fromId(record.currencyId);
    final amount = FiatAmount.tryCreate(record.amount);
    final percent = record.premiumPercent;
    final premium = percent == null ? null : Premium.tryCreate(percent);
    final bondSize = BondSize.tryCreate(record.bondSizePercent);
    final explicit = record.explicitSatoshis;
    if (network == null) return refused;
    if (coordinator == null || !coordinator.isOn(network)) {
      return const Err(TradeCoordinatorGone());
    }
    // A maker's range: its smallest amount, never above its largest; none for a taker or a fixed order.
    final RangeOrderAmount? makerRange;
    switch ((isMaker && record.isRange, record.minAmount, amount)) {
      case (false, null, _):
        makerRange = null;
      case (true, final min?, final max?):
        final low = FiatAmount.tryCreate(min);
        makerRange = low == null ? null : RangeOrderAmount.tryCreate(low, max);
        if (makerRange == null) return refused;
      default:
        return refused;
    }
    if (type == null ||
        role == null ||
        role != (isMaker ? tradeRoleMaking(type) : tradeRoleTaking(type)) ||
        currency == null ||
        amount == null ||
        (percent != null && premium == null) ||
        (explicit == null && premium == null) ||
        bondSize == null ||
        record.orderId < 1 ||
        (explicit != null && explicit < 1) ||
        record.escrowSeconds < _minEscrowSeconds ||
        record.escrowSeconds > _maxEscrowSeconds ||
        record.readAtMicros < 0 ||
        record.readAtMicros > _maxMicros) {
      return refused;
    }
    return Ok(
      TradeTerms<FoundSide>._(
        network: network,
        coordinator: coordinator,
        orderId: record.orderId,
        role: role,
        type: type,
        currency: currency,
        premium: premium ?? _noPremium,
        bondSize: bondSize,
        escrowDuration: Duration(seconds: record.escrowSeconds),
        side: FoundSide._(
          isMaker: isMaker,
          amount: amount,
          isRange: record.isRange,
          makerRange: makerRange,
          explicitSatoshis: explicit == null ? null : Sats.fromInt(explicit),
          premium: premium,
          readAt: DateTime.fromMicrosecondsSinceEpoch(
            record.readAtMicros,
            isUtc: true,
          ),
        ),
      ),
    );
  }

  /// The year 9999, as the trails bound their times.
  static const int _maxMicros = 253402300799999999;

  /// The exact, storable form of found terms, of which [found] is the side ([FoundTradeTerms.record]).
  FoundTermsRecord _foundRecord(FoundSide found) => FoundTermsRecord(
    version: FoundTermsRecord.currentVersion,
    network: network.name,
    coordinatorAlias: coordinator.shortAlias,
    orderId: orderId,
    role: role.name,
    side: found.isMaker
        ? FoundTermsRecord.makerSide
        : FoundTermsRecord.takerSide,
    type: type.wire,
    currencyId: currency.id,
    amount: found.amount.value,
    isRange: found.isRange,
    minAmount: found.makerRange?.min.value,
    premiumPercent: found.premium?.percent,
    explicitSatoshis: found.explicitSatoshis?.value.toInt(),
    bondSizePercent: bondSize.percent,
    escrowSeconds: escrowDuration.inSeconds,
    readAtMicros: found.readAt.toUtc().microsecondsSinceEpoch,
  );

  /// The exact, storable form of a taker's terms, of which [taken] is the side ([TakenTradeTerms.record]).
  TradeTermsRecord _takenRecord(TakenSide taken) => TradeTermsRecord(
    version: TradeTermsRecord.currentVersion,
    network: network.name,
    coordinatorAlias: coordinator.shortAlias,
    orderId: orderId,
    role: role.name,
    type: type.wire,
    currencyId: currency.id,
    amount: taken.amount.value,
    isRange: taken.isRange,
    premiumPercent: premium.percent,
    explicitSatoshis: taken.explicitSatoshis?.value.toInt(),
    bondSizePercent: bondSize.percent,
    escrowSeconds: escrowDuration.inSeconds,
    bookPrice: taken.bookPrice,
    takerFee: taken.takerFee,
  );

  /// The terms [record] holds, or why not: [TradeCoordinatorGone] when its coordinator is no longer in the federation list on its network (the trade is shown, never resumed), [TradeRecordMalformed] when it is not one [record] wrote (an unknown version or network, a role that does not follow from the order's type, any value out of the bounds the take checks).
  ///
  /// The terms are set once, at the take: their record is never written again (#87).
  static Result<TradeTerms<TakenSide>, TradeRecordRefusal> restore(
    TradeTermsRecord record,
  ) {
    const refused = Err<TradeTerms<TakenSide>, TradeRecordRefusal>(
      TradeRecordMalformed(),
    );
    if (record.version != TradeTermsRecord.currentVersion) return refused;
    final network = RobosatsNetwork.values
        .where((value) => value.name == record.network)
        .firstOrNull;
    final coordinator = Federation.robosats.byAlias(record.coordinatorAlias);
    final type = OrderType.fromWire(record.type);
    final role = TradeRole.values
        .where((value) => value.name == record.role)
        .firstOrNull;
    final currency = RobosatsCurrency.fromId(record.currencyId);
    final amount = FiatAmount.tryCreate(record.amount);
    final premium = Premium.tryCreate(record.premiumPercent);
    final bondSize = BondSize.tryCreate(record.bondSizePercent);
    final explicit = record.explicitSatoshis;
    if (network == null) return refused;
    if (coordinator == null || !coordinator.isOn(network)) {
      return const Err(TradeCoordinatorGone());
    }
    if (type == null ||
        role == null ||
        role != tradeRoleTaking(type) ||
        currency == null ||
        amount == null ||
        premium == null ||
        bondSize == null ||
        record.orderId < 1 ||
        (explicit != null && explicit < 1) ||
        record.escrowSeconds < 1800 ||
        record.escrowSeconds > 36000 ||
        !record.bookPrice.isFinite ||
        record.bookPrice <= 0 ||
        !record.takerFee.isFinite ||
        record.takerFee < 0 ||
        record.takerFee > TradeTolerances.takerFeeCeiling) {
      return refused;
    }
    return Ok(
      TradeTerms<TakenSide>._(
        network: network,
        coordinator: coordinator,
        orderId: record.orderId,
        role: role,
        type: type,
        currency: currency,
        premium: premium,
        bondSize: bondSize,
        escrowDuration: Duration(seconds: record.escrowSeconds),
        side: TakenSide._(
          amount: amount,
          isRange: record.isRange,
          explicitSatoshis: explicit == null ? null : Sats.fromInt(explicit),
          bookPrice: record.bookPrice,
          takerFee: record.takerFee,
        ),
      ),
    );
  }

  /// What these terms are equal by: a taker's record, or a maker's order with the record of what it asked.
  Object get _identity => switch (side) {
    final TakenSide taken => _takenRecord(taken),
    MadeSide(:final maker) => (orderId, maker.record),
    final FoundSide found => _foundRecord(found),
  };

  @override
  bool operator ==(Object other) =>
      other is TradeTerms && other._identity == _identity;

  @override
  int get hashCode => _identity.hashCode;

  /// The bond this robot locks, as the order implies it: for a taker, its bond size of [TakenSide.expectedSatoshis] at the book's price (`Logics.gen_taker_hold_invoice`, `api/logics.py:1402-1404`); for a maker, the maker bond at the rate of the creation ([MakerTerms.expectedBond]).
  ///
  /// Found terms (#354) imply none: the bond they hold is the coordinator's word only, and asking for one is a bug ([StateError]).
  double get expectedBond => switch (side) {
    final TakenSide taken => taken.expectedSatoshis * bondSize.percent / 100,
    MadeSide(:final maker) => maker.expectedBond,
    FoundSide() => throw StateError('found terms imply no bond'),
  };

  /// The most a bond invoice of this trade may ask: for a taker, [expectedBond] with the state machine's tolerance on it ([TradeTolerances.price] and [TradeTolerances.roundingSats], as `BondAmountOutsideOrder` checks the order's bond), rounded down to the sat; for a maker, [MakerTerms.bondCeiling], the same rule on the maker bond, computed exactly.
  ///
  /// It is what the user accepts by taking or making the order (#100): the wallet pays the invoice's own decoded amount, never more than this, and never the coordinator's `bond_satoshis`.
  /// Found terms (#354) have none: the user accepted nothing of a trade found again, and the wallet pays one for the invoice's own amount, with no ceiling (`PayBondFromWalletUsecase._offered`, #359, decided on 2026-12-03); asking for one is a bug ([StateError]).
  Sats get bondCeiling => switch (side) {
    TakenSide() => Sats.fromInt(
      (expectedBond * (1 + TradeTolerances.price) +
              TradeTolerances.roundingSats)
          .floor(),
    ),
    MadeSide(:final maker) => maker.bondCeiling,
    FoundSide() => throw StateError('found terms have no ceiling'),
  };

  /// Whether these terms are a maker's: an order made here ([MadeSide]), or a trade found again whose robot made the order ([FoundSide.isMaker], #359); what the maker's actions (the pause, a cancel before any take) are allowed by, never the record's origin alone.
  bool get isMakerSide => switch (side) {
    MadeSide() => true,
    FoundSide(:final isMaker) => isMaker,
    TakenSide() => false,
  };

  /// The Lightning node keys the federation list gives [coordinator] on [network]: an invoice of the trade must be one of theirs.
  List<String> get nodeKeys => coordinator.nodesPubkeys(network);

  /// The coordinator, the network and the order, never an amount.
  @override
  String toString() =>
      'TradeTerms(${coordinator.shortAlias}#$orderId, ${network.name}, ${role.name})';
}

/// What only a taker's terms have, read on terms whose side is known to be [TakenSide], as the take's own terms are: the fields of [TakenSide], and the record of [TradeTermsRecord].
extension TakenTradeTerms on TradeTerms<TakenSide> {
  FiatAmount get amount => side.amount;
  bool get isRange => side.isRange;
  Sats? get explicitSatoshis => side.explicitSatoshis;
  double get bookPrice => side.bookPrice;
  double get takerFee => side.takerFee;
  double get expectedSatoshis => side.expectedSatoshis;
  Sats get escrowCeiling => side.escrowCeiling;

  Sats payoutAt(Sats lastSatoshis) => side.payoutAt(lastSatoshis);

  /// The sats the amount taken ([amount]) is worth at [price], a price of one bitcoin in the order's currency without the premium, with the order's premium kept in these terms ([premium], read from the robot's read at the take and never read again), exactly ([amountSatsAtPrice]): the figure the owner's payment rule expects at each payment of a taker, at the Bull wallet's price of the moment (#249, design note `docs/design/phase-3-taken-order-price-check.md` § 3); `null` for a price outside [TradePriceBounds] or a premium of −100 %.
  ///
  /// The amount is the one this take chose (a range's amount, or the fixed amount), never a range's maximum; the taker fee is not added, so that it shows in the gap.
  ExactRatio? satsAtPrice(double price) =>
      amountSatsAtPrice(amount: amount, premium: premium, price: price);

  /// The exact, storable form of these terms: store it at the take, with the trade (#87).
  TradeTermsRecord get record => _takenRecord(side);
}

/// What only found terms have, read on terms whose side is known to be [FoundSide] (#354): the fields of [FoundSide], and the record of [FoundTermsRecord].
extension FoundTradeTerms on TradeTerms<FoundSide> {
  /// Whether the robot made the order ([FoundSide.isMaker]).
  bool get isMaker => side.isMaker;

  /// A taker's amount traded; a maker's fixed amount or range's largest ([FoundSide.amount]).
  FiatAmount get amount => side.amount;
  bool get isRange => side.isRange;
  Sats? get explicitSatoshis => side.explicitSatoshis;

  /// The premium the first read gave, `null` for an order priced in sats ([FoundSide.premium]).
  Premium? get readPremium => side.premium;

  /// The exact, storable form of these terms: stored once, with the record of the take-over and its first trail (#354).
  FoundTermsRecord get record => _foundRecord(side);
}
