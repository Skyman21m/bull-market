import 'package:meta/meta.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart' show FiatAmount, RobosatsCurrency;

import '../../../../public/p2p_wallet_port.dart';
import '../../p2p_failure.dart';
import '../../repositories/trade_payout_repository.dart';
import '../../trade/payout_breakdown.dart';
import '../../trade/payout_trace.dart';
import '../../trade/shown_alerts.dart';
import '../../trade/trade_payout.dart';
import '../../trade/trade_status.dart';
import '../../trade/trade_terms.dart';
import '../../trade/trade_warning.dart';
import '../../trade/trade_watch.dart';
import '../../trade/wallet_rate_check.dart';
import '../../trade_record.dart';
import 'trade_reader.dart';

/// The owner's payment rule on the buyer's side (#182, decided on 2026-11-17, design note `docs/design/phase-3-making-an-order.md` § 3.3): for an order made here whose user buys, the sats the buyer receives against the sats the contract's amount is worth at the Bull wallet's own price, with the order's premium ([WalletRateCheck.ofMakerPayout]). Information and a warning: it never stops « Submit » nor « Confirm … sent », and moves nothing.
///
/// What is compared ([subjectAt], pure), for the contract's amount kept in the trail (the fixed amount, or a range's amount its take chose, #183): at 6 and 8 the sats of the invoice the payout panel asks and « Submit » gives (`PayoutAsk.buyerSats`, the order's `trade_satoshis`), so that the comparison and « Submit invoice for … » speak of the same invoice (security review of #182, C1 bis); at 9, where the coordinator gives no `trade_satoshis` (`api/views.py:346-356` leaves out `CHA`), the order's `satoshis_now` (its `last_satoshis`, `api/views.py:324`) less the maker fee of the terms ([MakerTerms.payoutAt]), which nothing checks: it is compared with the invoice's sats this app kept for the contract ([PayoutRateAsked]), the smaller of the two compared, and without them said as the coordinator's figure of now (security review of #182, C2). Nothing is compared while the state machine says the amounts do not agree ([PayoutRateMismatch]).
///
/// The same rule for an order taken here whose user buys (#249, the owner's decision of 2026-11-20, design note `docs/design/phase-3-taken-order-price-check.md` § 3, § 8 slice 3): the sats the taker buyer receives against the amount taken at the Bull wallet's price with the premium kept in the taker's terms ([WalletRateCheck.ofTakerPayout]), compared at the same steps with the same figures of the coordinator ([subjectOfTake]: at 9 the trade's sats less the taker fee, [TakenTradeTerms.payoutAt]); none of a maker's per-contract cases (one contract only), and nothing compared while the state machine says the terms or the amounts do not agree, `TradeTermsChanged` included ([takeDisagrees]), not even the invoice's sats this app kept: the alert speaks alone.
///
/// The price is read through the wallet's port ([priceOf], [P2pWalletPort.bitcoinRate]), outside Tor, as the wallet's own screens read it, unless the wallet's pricer holds it from less than a minute before or is already reading it: the request carries the currency's code and the user's IP address, nothing of the trade (accepted by the owner on 2026-11-17 for the maker bond, the same read). When the screen asks it is `PayoutRateCubit`'s. The shell bounds a read to 15 s (`ReadWalletRateUsecase.readBound`), past which the price is unavailable.
final class CheckPayoutRateUsecase {
  final TradeReader _reader;
  final P2pWalletPort _wallet;

  /// Where the largest invoice the payout panel asked at 6 or 8 for each contract is kept on the device (schema 16, #285): `null` keeps it nowhere, as before schema 16 ([firstAskedOf] gives `null`, [keepFirstAsked] writes nothing).
  final TradePayoutRepository? _payouts;

  const CheckPayoutRateUsecase(this._reader, this._wallet, {this._payouts});

  /// The largest sats of the invoice the payout panel asked at 6 or 8 for contract [take] of [record] that this device kept (schema 16, #285), `null` when it kept none: what 15 is compared with after a restart. A [P2pStorageFailure] when the records cannot be read now. Only local records are read: nothing is sent.
  Future<Result<Sats?, P2pFailure>> firstAskedOf(
    TradeRecord record,
    int take,
  ) async => switch (_payouts) {
    final payouts? => await payouts.firstAskedOf(record, take: take),
    null => const Ok(null),
  };

  /// Keeps [sats], asked by the payout panel at 6 or 8 for contract [take] of [record], on the device when larger than what is kept (#285): `true` when the device keeps them or more afterwards (written now, or as many or more kept already), `false` when nothing is kept on the device or the write failed: a record the database refuses (a closed trade, another contract than the trail's) or cannot write, which the cubit tries again at the next status shown of the contract, the run comparing meanwhile with its memory; nothing is said, nothing is sent.
  Future<bool> keepFirstAsked(TradeRecord record, int take, Sats sats) async =>
      switch (_payouts) {
        final payouts? => switch (await payouts.keepFirstAsked(
          record,
          take: take,
          sats: sats,
        )) {
          Ok() => true,
          Err() => false,
        },
        null => false,
      };

  /// The terms of [record] when the rule applies to it: an order made here whose user buys ([MakerPayoutTerms]), or an order taken here whose user buys ([TakerPayoutTerms], #249) and that the rule compares ([TakenRateRules.compares]); [PayoutRateTermsUnreadable] when this device's records of a buyer's trade could not be opened now (#237: the database, the vault or the robot's binding refused the read, or the records cannot be restored), so that the screen says the amount was not checked rather than nothing; `null` when the rule does not compare the trade at all (a seller's, an order priced in sats were [TakenRateRules.comparesOrdersPricedInSats] ever `false`), and nothing is ever compared nor read for it.
  ///
  /// Only local records are read: nothing is sent, and no coordinator can make the reading fail (design note `docs/design/phase-3-making-an-order.md` § 3.3 bis).
  Future<PayoutRateTermsRead?> termsOf(TradeRecord record) async {
    if (record.role != TradeRole.buyer) return null;
    final TradeTerms terms;
    switch (await _reader.open(record)) {
      case TradeOpened(:final trade):
        terms = trade.terms;
      case TradeNotOpened() || TradeNotRestorable() || TradeTakeNeverSent():
        return const PayoutRateTermsUnreadable();
    }
    // Terms of the other role are another trade's, which the opening refuses: never here, and never silent.
    if (terms.role != TradeRole.buyer) return const PayoutRateTermsUnreadable();
    if (terms is TradeTerms<TakenSide>) {
      return TakenRateRules.compares(terms) ? TakerPayoutTerms(terms) : null;
    }
    return switch (terms.side) {
      MadeSide(:final maker) when record.origin == TradeOrigin.madeHere =>
        MakerPayoutTerms(maker),
      // A trade found again and taken over (#354, PR A): no terms this device accepted, so nothing for the owner's rule to compare (decided on 2026-12-03: no check the official client has not).
      FoundSide() when record.origin == TradeOrigin.recovered => null,
      // A maker's terms on a record not made here, which the opening never gives: not silent either.
      _ => const PayoutRateTermsUnreadable(),
    };
  }

  /// The Bull wallet's price of a bitcoin in the currency of [terms], for [record]'s network: one request outside Tor, or none when the wallet's pricer holds it from less than a minute before.
  Future<P2pWalletBitcoinRate> priceOf(
    TradeRecord record,
    PayoutRateTerms terms,
  ) => _wallet.bitcoinRate(record.network, terms.currency);

  /// The warnings of the state machine that say the amounts of a contract do not agree with each other or with the terms: while one is raised, nothing is compared, the warning alone said (security review of #182, C1 bis), and the payout panel says no breakdown either: one list for both ([PayoutBreakdown.amountsDisagree], #228).
  static bool amountsDisagree(TradeStatus status) =>
      PayoutBreakdown.amountsDisagree(status);

  /// For a taker buyer (#249): [amountsDisagree], or the state machine says the order read is not the order taken (`TradeTermsChanged`: its currency, type, bond size, escrow duration, premium, sats of an order priced in sats or amount): nothing is compared, the warning said alone, not even beside the invoice's sats this app kept (design note `docs/design/phase-3-taken-order-price-check.md` § 3); the payout panel says no breakdown either, as for an order made here whose amounts do not agree: one list for both ([PayoutBreakdown.takeDisagrees], #267). At 15 the comparison with the first invoice is still said beside the alert ([PayoutRateMismatch.againstFirst], #285).
  static bool takeDisagrees(TradeStatus status) =>
      PayoutBreakdown.takeDisagrees(status);

  /// Whether the line of [check], of sats coming from [basis], would reassure beside an alert [seen] shows (`ShownAlerts.any`: a warning of the state machine, the trace of terms shown otherwise, #231, or at 9 the trace of a payout not given from this wallet, #204): a comparison within the owner's threshold, with no alert of its own (`PayoutRateTold`, `PayoutRateNotSeen`). Such a line is not drawn: an alert speaks alone (the owner's rule; C1 of the functional review and C1, C2 of the security review of #249, for a taker buyer and a maker buyer alike). A comparison that is itself an alert (red, « rate not checked », a currency not priced, a figure that moved since the invoice, at 15 fewer sats than at 6 or 8, #281, or not compared with the first invoice, an orange alert since #285) is still drawn beside it.
  static bool reassuresBesideAlert(
    TradeSeen seen,
    WalletRateCheck check,
    PayoutRateBasis basis,
  ) =>
      ShownAlerts.reassuresBeside(seen, check) &&
      basis is! PayoutRateTold &&
      basis is! PayoutRateNotSeen &&
      !basis.alertsAgainstFirst;

  /// At 15, the sats [asked] against [first], the largest the payout panel asked at 6 or 8 for the contract, as this run of the app kept it (#281), with no tolerance: fewer is [PayoutRateBelowFirst], as many or more [PayoutRateAskedNow]. With nothing kept, [payout], this device's record of where the payout of the contract came from (schema 9, #204), tells the two cases apart (#285): no payout of this contract given from this device ([PayoutNotGivenHere]: given from another app, or a next contract the coordinator opened that this app never saw at 6 or 8) is [PayoutRateFirstNotSeen]; a payout given from it, a record not known or not read is [PayoutRateFirstUnknown] (the app started again since 6 or 8, the trade screen was not shown there, or a payout given from this device at 15 of the same contract wrote its trace: the trace then says « given here » whatever 6 or 8 was, security review of #285, R2). Needs nothing of the Bull wallet's price.
  static PayoutRateBasis againstFirst(
    Sats asked, {
    required Sats? first,
    required PayoutTrace? payout,
  }) => switch (first) {
    null when payout is PayoutNotGivenHere => const PayoutRateFirstNotSeen(),
    null => const PayoutRateFirstUnknown(),
    // No sat of tolerance: both figures are the coordinator's, from the same function of the same inputs (design note § 3.3 bis, point 4).
    final first when asked.value < first.value => PayoutRateBelowFirst(first),
    _ => const PayoutRateAskedNow(),
  };

  /// The comparison with the first invoice that [subject] carries at 15 when it is an alert (#285): what the screen draws beside the state machine's alert, and while the Bull wallet's price is read; `null` otherwise.
  static PayoutRateFirstCheck? firstCheckOf(PayoutRateSubject? subject) =>
      switch (subject) {
        PayoutRateCompared(:final received, :final basis)
            when basis.alertsAgainstFirst =>
          PayoutRateFirstCheck(received, basis),
        PayoutRateMismatch(:final againstFirst) ||
        PayoutRateNoSats(:final againstFirst) => againstFirst,
        _ => null,
      };

  /// What the rule compares at [seen] for [terms], a maker's ([subjectAt]) or a taker's ([subjectOfTake]).
  static PayoutRateSubject? subjectFor(
    TradeRecord record,
    PayoutRateTerms terms,
    TradeSeen seen, {
    Sats? asked,
    Sats? first,
  }) => switch (terms) {
    MakerPayoutTerms(:final maker) => subjectAt(
      record,
      maker,
      seen,
      asked: asked,
      first: first,
    ),
    TakerPayoutTerms(:final terms) => subjectOfTake(
      record,
      terms,
      seen,
      asked: asked,
      first: first,
    ),
  };

  /// What the rule compares at [seen], a status of [record] taken with [terms], whose user buys (#249): `null` outside its steps (the payout at 6 or 8, and since #237 at 15 once a new invoice is asked, « fiat sent » at 9) or for a status not marked stored.
  ///
  /// The amount is the one taken, kept in the terms ([TakenSide.amount]), never the read's. At 6, 8 and 15, the sats of the invoice the payout panel asks and « Submit » gives (`PayoutAsk.buyerSats`), as for a maker buyer; at 9, where the coordinator gives no `trade_satoshis`, the trade's sats (`satoshis_now`, its `last_satoshis`) less the taker fee of the terms ([TakenTradeTerms.payoutAt]), against the smallest invoice's sats this app saw asked at 6 or 8 ([asked]) as for a maker buyer; at 15 against the largest the payout panel asked at 6 or 8 ([first], #281: the state machine's 2 % around the price of the take leaves a drop of about 4 % and the fee unseen), as for a maker buyer ([_atPayout]). While the state machine says the terms or the amounts do not agree ([takeDisagrees]), nothing is compared ([PayoutRateMismatch]), the kept invoice included: a taker has none of a maker's per-contract cases (one contract, no amount moved within it but `TradeTermsChanged`), and at 9 a trade's sats missing is itself `TradePriceOutsideOrder`.
  static PayoutRateSubject? subjectOfTake(
    TradeRecord record,
    TradeTerms<TakenSide> terms,
    TradeSeen seen, {
    Sats? asked,
    Sats? first,
  }) {
    if (!seen.stored) return null;
    final order = seen.order;
    final status = seen.status;
    final amount = terms.amount;
    final disagree = takeDisagrees(status);
    switch (status) {
      case WaitingForBoth(role: TradeRole.buyer) ||
          WaitingForPayout(role: TradeRole.buyer) ||
          RoutingFailed(role: TradeRole.buyer, invoiceExpired: true):
        return _atPayout(
          record,
          seen,
          amount: amount,
          disagree: disagree,
          first: first,
        );
      case Chatting(role: TradeRole.buyer, fiatSent: false):
        if (disagree) return const PayoutRateMismatch(null);
        final last = order?.satoshisNow;
        if (last == null) return const PayoutRateNoSats();
        final told = terms.payoutAt(last);
        if (asked == null) {
          return PayoutRateCompared(
            received: told,
            amount: amount,
            basis: const PayoutRateToldNow(),
          );
        }
        final gap = told.value - asked.value;
        // One sat either way is the rounding of a half (`TakenSide.payoutAt`, exact, against the coordinator's floats).
        final received = told.value <= asked.value ? told : asked;
        return PayoutRateCompared(
          received: received,
          amount: amount,
          basis: gap.abs() <= BigInt.one
              ? const PayoutRateAsked()
              : PayoutRateTold(told: told, asked: asked),
        );
      case _:
        return null;
    }
  }

  /// What the rule compares at [seen], a status of [record] whose terms are [maker]: `null` outside its steps (the payout at 6 or 8, and since #237 at 15 once a new invoice is asked, « fiat sent » at 9) or for a status not marked stored.
  ///
  /// At 15 (the payout failed and its invoice expired) the coordinator asks a new invoice of `trade_satoshis`, `Logics.payout_amount` as at 6 and 8 (`api/views.py:472-488`, `api/logics.py:650-669`): the same figures, compared as at 6 and 8 (design note § 3.3 bis).
  ///
  /// [asked] is the smallest invoice's sats this app saw asked at 6 or 8 for the contract, when it kept one (in memory only: not after a restart, #204); [first] the largest the payout panel asked at 6 or 8 for it, which 15 is compared with ([_atPayout], #281).
  static PayoutRateSubject? subjectAt(
    TradeRecord record,
    MakerTerms maker,
    TradeSeen seen, {
    Sats? asked,
    Sats? first,
  }) {
    if (!seen.stored) return null;
    final order = seen.order;
    final status = seen.status;
    // The contract's amount is the one the trail keeps with the contract (a range's amount taken, kept from the contract's first read, #178), or the terms' fixed amount, never the read's alone: a coordinator that shows another amount within the contract has the state machine say it (`TradeTermsChanged`), and the comparison stays on the amount of the contract the user saw taken (#183). A range without one kept, or with one outside its bounds, gives no amount: « rate not checked », never a comparison.
    final kept = status.trail.takenAmount;
    final amount = maker.contractAmount(
      kept == null ? null : FiatAmount.tryCreate(kept),
    );
    // Another amount than the contract's kept one: the state machine's alert alone (`TradeSeen.contractAmountMoved`, C5 of #183).
    final moved = seen.contractAmountMovedFrom(maker.amount);
    switch (status) {
      case WaitingForBoth(role: TradeRole.buyer) ||
          WaitingForPayout(role: TradeRole.buyer) ||
          RoutingFailed(role: TradeRole.buyer, invoiceExpired: true):
        return _atPayout(
          record,
          seen,
          amount: amount,
          disagree: amountsDisagree(status) || moved,
          first: first,
        );
      case Chatting(role: TradeRole.buyer, fiatSent: false):
        final last = order?.satoshisNow;
        // A contract this app saw only from 9 on (another taker, « seen late »), with no invoice kept: its alert is said whatever the coordinator's figures then say, beside « rate not checked » or the amounts' warning, never hidden by them (third security pass of #182, R13, #207).
        final notSeen = asked == null && status.has<ContractSeenLate>();
        if (amount == null) return PayoutRateNoSats(notSeen: notSeen);
        // Another amount than the contract's: the alert alone, the kept invoice not compared either, so that no line reassures beside it (C5 of #183).
        if (moved) return PayoutRateMismatch(null, notSeen: notSeen);
        final disagree = amountsDisagree(status);
        // The invoice's sats this app kept are its own figure: compared even when the coordinator's figures are missing or do not agree, beside the state machine's warning (second security review of #182, R8).
        if (asked != null && (last == null || disagree)) {
          return PayoutRateCompared(
            received: asked,
            amount: amount,
            basis: const PayoutRateAskedOnly(),
          );
        }
        // No sats at all is said as such (the state machine's fee warning then only says the same).
        if (last == null) return PayoutRateNoSats(notSeen: notSeen);
        if (disagree) return PayoutRateMismatch(null, notSeen: notSeen);
        final told = maker.payoutAt(last);
        if (asked == null) {
          return PayoutRateCompared(
            received: told,
            amount: amount,
            // A contract this app saw only from 9 on (another taker, « seen late »): its invoice was never seen here, which is no restart (second security review of #182, R9).
            basis: notSeen
                ? const PayoutRateNotSeen()
                : const PayoutRateToldNow(),
          );
        }
        final gap = told.value - asked.value;
        // One sat either way is the rounding of a half (`MakerTerms.payoutAt`, exact, against the coordinator's floats).
        if (gap.abs() <= BigInt.one) {
          return PayoutRateCompared(
            received: told.value <= asked.value ? told : asked,
            amount: amount,
            basis: const PayoutRateAsked(),
          );
        }
        return PayoutRateCompared(
          received: told.value <= asked.value ? told : asked,
          amount: amount,
          basis: PayoutRateTold(told: told, asked: asked),
        );
      case _:
        return null;
    }
  }

  /// What the rule compares at the payout's step, 6, 8 or 15 ([seen]), for a maker buyer and a taker buyer alike: the sats of the invoice the payout panel asks and « Submit » gives (`PayoutAsk.buyerSats`, the order's `trade_satoshis`) for the contract's [amount]; nothing compared while [disagree] (the state machine's alert alone).
  ///
  /// At 6 and 8 the figures to keep beyond the page: the smallest of the coordinator's figures for 9 (`keep`), and the invoice's sats for 15 (`keepFirst`). At 15 (the payout failed, a new invoice asked) the coordinator asks again `Logics.payout_amount`, the very sum of 6 and 8 for the same contract, to the sat (`api/views.py:470-488`, `api/logics.py:650-669`): nothing is kept there, so that 15 is compared with what 6 and 8 asked and never with itself, and the sats asked are compared with [first], the largest the payout panel asked at 6 or 8 for the contract, kept by this run of the app ([againstFirst]): fewer by any amount is [PayoutRateBelowFirst], an alert; none kept is [PayoutRateFirstUnknown] or, for a contract whose payout this device never gave, [PayoutRateFirstNotSeen] (#285); as many or more is as at 6 and 8 (design note `docs/design/phase-3-making-an-order.md` § 3.3 bis, point 4). While the state machine says the amounts do not agree ([disagree]), that comparison is still carried, so that the screen says it beside the state machine's alert ([PayoutRateMismatch.againstFirst], #285).
  static PayoutRateSubject _atPayout(
    TradeRecord record,
    TradeSeen seen, {
    required FiatAmount? amount,
    required bool disagree,
    required Sats? first,
  }) {
    final invoice = switch (PayoutAsk.of(record, seen)) {
      Ok(:final value) => value.buyerSats,
      Err() => null,
    };
    final again = seen.status is RoutingFailed;
    // Every figure the coordinator gave at 6 or 8 for what the buyer receives: the smallest is the one kept for 9.
    final payout = seen.order?.payoutInvoiceAmount;
    final keep = again
        ? null
        : switch ((invoice, payout)) {
            (final a?, final b?) => a.value <= b.value ? a : b,
            (final a?, null) => a,
            (null, final b?) => b,
            _ => null,
          };
    final keepFirst = again ? null : invoice;
    // At 15 only: against the first invoice, which needs nothing of the Bull wallet's price nor of the amounts' agreement (#285).
    final against = switch ((again, invoice)) {
      (true, final invoice?) => againstFirst(
        invoice,
        first: first,
        payout: seen.payout,
      ),
      _ => null,
    };
    if (disagree) {
      return PayoutRateMismatch(
        keep,
        keepFirst: keepFirst,
        againstFirst: switch ((invoice, against)) {
          (final invoice?, final against?) when against.alertsAgainstFirst =>
            PayoutRateFirstCheck(invoice, against),
          _ => null,
        },
      );
    }
    // The contract's amount missing (a range whose amount taken the trail does not keep): nothing compared with the Bull wallet's price, « rate not checked » said; but the sats the panel still asks are kept for 15 as at 6 and 8, and at 15 fewer sats than the first invoice is still said beside that line (#285).
    if (invoice == null || amount == null) {
      return PayoutRateNoSats(
        keepFirst: keepFirst,
        againstFirst: switch ((invoice, against)) {
          (final invoice?, final PayoutRateBelowFirst against) =>
            PayoutRateFirstCheck(invoice, against),
          _ => null,
        },
      );
    }
    return PayoutRateCompared(
      received: invoice,
      amount: amount,
      basis: against ?? const PayoutRateAskedNow(),
      keep: keep,
      keepFirst: keepFirst,
    );
  }

  /// The comparison of [subject] for an order of [maker] at the wallet's price [wallet].
  static WalletRateCheck compare(
    MakerTerms maker,
    PayoutRateCompared subject,
    P2pWalletBitcoinRate wallet,
  ) => WalletRateCheck.ofMakerPayout(
    maker,
    amount: subject.amount,
    received: subject.received,
    wallet: wallet,
  );

  /// The comparison of [subject] for [terms], a maker's ([compare]) or a taker's (the amount taken of its terms, [WalletRateCheck.ofTakerPayout], #249), at the wallet's price [wallet].
  static WalletRateCheck compareFor(
    PayoutRateTerms terms,
    PayoutRateCompared subject,
    P2pWalletBitcoinRate wallet,
  ) => switch (terms) {
    MakerPayoutTerms(:final maker) => compare(maker, subject, wallet),
    TakerPayoutTerms(:final terms) => WalletRateCheck.ofTakerPayout(
      terms,
      received: subject.received,
      wallet: wallet,
    ),
  };

  /// For [check], a currency the Bull wallet does not price, of an order made here ([MakerPayoutTerms]) shown at [seen] (#237, the owner's decision of 2026-11-20; design note `docs/design/phase-3-making-an-order.md` § 3.3 bis): how far the contract's sats fixed at the take (the order's `satoshis_now`, its `last_satoshis`) are below its amount's sats at the rate of the creation, in hundredths of a percent, only beyond the owner's threshold ([TradeRateGap.againstFor] for a buyer); `null` for any other check, an order taken here (the owner's decision of 2026-11-24: the « not priced » line alone), a read without those sats or a contract's amount not known, and within the threshold or in the buyer's favour.
  static BigInt? againstOf(
    PayoutRateTerms terms,
    WalletRateCheck check,
    TradeSeen seen,
  ) {
    if (check is! WalletRateNotPriced) return null;
    final maker = switch (terms) {
      MakerPayoutTerms(:final maker) => maker,
      TakerPayoutTerms() => null,
    };
    final last = seen.order?.satoshisNow;
    if (maker == null || last == null) return null;
    final kept = seen.status.trail.takenAmount;
    return maker
        .rateGap(
          rangeAmount: kept == null ? null : FiatAmount.tryCreate(kept),
          tradeSatoshis: last,
        )
        ?.againstFor(TradeRole.buyer);
  }
}

/// What reading the terms the rule compares gave (#237): the terms ([PayoutRateTerms]), or this device's records could not be opened now ([PayoutRateTermsUnreadable]).
@immutable
sealed class PayoutRateTermsRead {
  const PayoutRateTermsRead();
}

/// This device's records of a buyer's trade could not be opened now (the database, the vault or the robot's binding refused the read, or the records cannot be restored): nothing compared, and the screen says so, with « Retry », which reads them again (#237, design note `docs/design/phase-3-making-an-order.md` § 3.3 bis).
final class PayoutRateTermsUnreadable extends PayoutRateTermsRead {
  const PayoutRateTermsUnreadable();

  @override
  bool operator ==(Object other) => other is PayoutRateTermsUnreadable;

  @override
  int get hashCode => 7;
}

/// The terms the owner's payment rule compares a buyer's payout with (design note `docs/design/phase-3-taken-order-price-check.md` § 8 slice 3): a maker buyer's ([MakerPayoutTerms], #182) or a taker buyer's ([TakerPayoutTerms], #249).
@immutable
sealed class PayoutRateTerms extends PayoutRateTermsRead {
  const PayoutRateTerms();

  /// The order's currency, whose Bull wallet's price is read.
  RobosatsCurrency get currency;
}

/// An order made here whose user buys: what its maker asked.
final class MakerPayoutTerms extends PayoutRateTerms {
  final MakerTerms maker;

  const MakerPayoutTerms(this.maker);

  @override
  RobosatsCurrency get currency => maker.currency;

  @override
  bool operator ==(Object other) =>
      other is MakerPayoutTerms && other.maker == maker;

  @override
  int get hashCode => maker.hashCode;
}

/// An order taken here whose user buys: the terms of its take, kept since the take and never read again.
final class TakerPayoutTerms extends PayoutRateTerms {
  final TradeTerms<TakenSide> terms;

  const TakerPayoutTerms(this.terms);

  @override
  RobosatsCurrency get currency => terms.currency;

  @override
  bool operator ==(Object other) =>
      other is TakerPayoutTerms && other.terms == terms;

  @override
  int get hashCode => terms.hashCode;
}

/// What the rule compares at a status.
@immutable
sealed class PayoutRateSubject {
  const PayoutRateSubject();
}

/// The sats the buyer receives, [received], for [amount] of the contract, and where they come from ([basis]); at 6 and 8 the smallest figure to keep for 9 ([keep]) and the invoice's sats to keep for 15 ([keepFirst], #281).
final class PayoutRateCompared extends PayoutRateSubject {
  final Sats received;
  final FiatAmount amount;
  final PayoutRateBasis basis;
  final Sats? keep;
  final Sats? keepFirst;

  const PayoutRateCompared({
    required this.received,
    required this.amount,
    required this.basis,
    this.keep,
    this.keepFirst,
  });

  @override
  bool operator ==(Object other) =>
      other is PayoutRateCompared &&
      other.received == received &&
      other.amount == amount &&
      other.basis == basis;

  @override
  int get hashCode => Object.hash(received, amount, basis);
}

/// The read gives no sats the buyer receives: nothing compared, and the screen says « rate not checked » rather than nothing; at 9, for a contract seen late whose invoice this app never saw, with that alert ([notSeen], #207). At the payout's step, for a contract whose amount is missing while the payout panel still asks its sats (#285): at 6 and 8 those sats, to keep for 15 ([keepFirst]); at 15 fewer of them than the first invoice, said beside « rate not checked » ([againstFirst], [PayoutRateBelowFirst] only: nothing is said there when the first invoice is not known, as before).
final class PayoutRateNoSats extends PayoutRateSubject {
  final bool notSeen;
  final Sats? keepFirst;
  final PayoutRateFirstCheck? againstFirst;

  const PayoutRateNoSats({
    this.notSeen = false,
    this.keepFirst,
    this.againstFirst,
  });

  @override
  bool operator ==(Object other) =>
      other is PayoutRateNoSats &&
      other.notSeen == notSeen &&
      other.againstFirst == againstFirst;

  @override
  int get hashCode => Object.hash(0, notSeen, againstFirst);
}

/// The state machine says the contract's amounts do not agree: nothing compared with the Bull wallet's price, its warning said alone, but at 9 for a contract seen late whose invoice this app never saw, said with that alert ([notSeen], #207), and at 15 with the comparison with the first invoice when it is an alert ([againstFirst], #285: the two sums kept beside the state machine's alert); at 6 and 8 the smallest figure to keep for 9 ([keep]) and the invoice's sats the payout panel still asks, to keep for 15 ([keepFirst], #281).
final class PayoutRateMismatch extends PayoutRateSubject {
  final Sats? keep;
  final Sats? keepFirst;
  final bool notSeen;
  final PayoutRateFirstCheck? againstFirst;

  const PayoutRateMismatch(
    this.keep, {
    this.keepFirst,
    this.notSeen = false,
    this.againstFirst,
  });

  @override
  bool operator ==(Object other) =>
      other is PayoutRateMismatch &&
      other.notSeen == notSeen &&
      other.againstFirst == againstFirst;

  @override
  int get hashCode => Object.hash(1, notSeen, againstFirst);
}

/// At 15, an alert against the first invoice (#281, #285): the sats [asked] now and what they are against it, [basis] ([PayoutRateBelowFirst], [PayoutRateFirstUnknown] or [PayoutRateFirstNotSeen]), for the screen to draw it where no comparison with the Bull wallet's price is drawn (beside the state machine's alert, or while that price is read).
@immutable
final class PayoutRateFirstCheck {
  final Sats asked;
  final PayoutRateBasis basis;

  const PayoutRateFirstCheck(this.asked, this.basis);

  @override
  bool operator ==(Object other) =>
      other is PayoutRateFirstCheck &&
      other.asked == asked &&
      other.basis == basis;

  @override
  int get hashCode => Object.hash(PayoutRateFirstCheck, asked, basis);
}

/// Where the sats compared come from.
@immutable
sealed class PayoutRateBasis {
  const PayoutRateBasis();

  /// Whether this is one of the alerts of 15 against the first invoice (#281, #285): fewer sats ([PayoutRateBelowFirst], red), or nothing kept to compare with ([PayoutRateFirstUnknown], [PayoutRateFirstNotSeen], orange). A fact of the basis, read by the use case, the cubit and the screen alike.
  bool get alertsAgainstFirst => false;
}

/// At 6 and 8: the invoice the payout panel asks now; at 15 the same, when it is not fewer sats than the largest asked at 6 or 8 for the contract (#281).
final class PayoutRateAskedNow extends PayoutRateBasis {
  const PayoutRateAskedNow();

  @override
  bool operator ==(Object other) => other is PayoutRateAskedNow;

  @override
  int get hashCode => 2;
}

/// At 9: the coordinator's figure of now agrees with the invoice's sats this app kept for the contract.
final class PayoutRateAsked extends PayoutRateBasis {
  const PayoutRateAsked();

  @override
  bool operator ==(Object other) => other is PayoutRateAsked;

  @override
  int get hashCode => 3;
}

/// At 9: the coordinator now tells [told] sats where the invoice it asked for the contract was of [asked]: the smaller compared, and said.
final class PayoutRateTold extends PayoutRateBasis {
  final Sats told;
  final Sats asked;

  const PayoutRateTold({required this.told, required this.asked});

  @override
  bool operator ==(Object other) =>
      other is PayoutRateTold && other.told == told && other.asked == asked;

  @override
  int get hashCode => Object.hash(told, asked);
}

/// At 9, the coordinator's figures missing or not agreeing: the invoice's sats this app kept for the contract compared alone, the state machine's warning said beside them. Only ever beside that alert, so its neutral line is not said, only its red warning when those kept sats (« Given by the coordinator » at 6 or 8, before the routing budget) are too few (#228, the ticket's comment).
final class PayoutRateAskedOnly extends PayoutRateBasis {
  const PayoutRateAskedOnly();

  @override
  bool operator ==(Object other) => other is PayoutRateAskedOnly;

  @override
  int get hashCode => 5;
}

/// At 9, a contract seen late (`ContractSeenLate`, another taker) whose invoice this app never saw: the coordinator's figure of now, and an alert that the invoice was not seen.
final class PayoutRateNotSeen extends PayoutRateBasis {
  const PayoutRateNotSeen();

  @override
  bool operator ==(Object other) => other is PayoutRateNotSeen;

  @override
  int get hashCode => 6;
}

/// At 9 with no invoice's sats kept for the contract (the app started again between 8 and 9, #204): the coordinator's figure of now, said as such.
final class PayoutRateToldNow extends PayoutRateBasis {
  const PayoutRateToldNow();

  @override
  bool operator ==(Object other) => other is PayoutRateToldNow;

  @override
  int get hashCode => 4;
}

/// At 15 (the payout failed, a new invoice asked): the invoice the payout panel asks now is of fewer sats than [first], the largest it asked at 6 or 8 for the same contract, as this run of the app kept it (#281). In the reference both are the same sum, to the sat: an alert of its own, whatever the Bull wallet's price says, beside which nothing within the threshold reassures.
final class PayoutRateBelowFirst extends PayoutRateBasis {
  final Sats first;

  const PayoutRateBelowFirst(this.first);

  @override
  bool get alertsAgainstFirst => true;

  @override
  bool operator ==(Object other) =>
      other is PayoutRateBelowFirst && other.first == first;

  @override
  int get hashCode => Object.hash(PayoutRateBelowFirst, first);
}

/// At 15 with nothing kept of the invoice asked at 6 or 8 for the contract, while this device recorded that the payout of the contract was given from it, or cannot tell (#281, #285): the app started again since, the trade screen was not shown at 6 or 8 during this run, or a payout given from this device at 15 of the same contract wrote the trace (a second failure at 15: the trace then says « given here » even when 6 or 8 was not, security review of #285, R2). The invoice the payout panel asks now, compared with the Bull wallet's price only, and said not compared with the first invoice, in an orange alert (decided on 2026-12-10).
final class PayoutRateFirstUnknown extends PayoutRateBasis {
  const PayoutRateFirstUnknown();

  @override
  bool get alertsAgainstFirst => true;

  @override
  bool operator ==(Object other) => other is PayoutRateFirstUnknown;

  @override
  int get hashCode => 8;
}

/// At 15 with nothing kept of the invoice asked at 6 or 8 for the contract, and no payout of this contract given from this device (`PayoutNotGivenHere`, #285): the invoice of this contract was never seen here (given from another app with the same Garage Key, or a next contract the coordinator opened, `TradeStatus._contractOf`, which this app never saw at 6 or 8). Said as an orange alert of its own, the invoice asked now compared with the Bull wallet's price only.
final class PayoutRateFirstNotSeen extends PayoutRateBasis {
  const PayoutRateFirstNotSeen();

  @override
  bool get alertsAgainstFirst => true;

  @override
  bool operator ==(Object other) => other is PayoutRateFirstNotSeen;

  @override
  int get hashCode => 10;
}
