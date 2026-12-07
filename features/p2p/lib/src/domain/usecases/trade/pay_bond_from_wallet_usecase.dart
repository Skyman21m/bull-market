import 'dart:async';

import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';

import '../../../../public/p2p_wallet_port.dart';
import '../../p2p_failure.dart';
import '../../repositories/trade_payment_repository.dart';
import '../../robot_request_limiter.dart';
import '../../trade/bond_payment.dart';
import '../../trade/escrow_contract.dart';
import '../../trade/trade_answer.dart';
import '../../trade/trade_payment.dart';
import '../../trade/trade_status.dart';
import '../../trade/trade_terms.dart';
import '../../trade/trade_watch.dart';
import '../../trade/wallet_payment.dart';
import '../../trade/wallet_rate_check.dart';
import '../../trade_record.dart';
import 'bond_payments_in_flight.dart';
import 'trade_reader.dart';
import 'trade_take_locks.dart';

/// Pays a trade's bond (#100, W4), or a seller's escrow (#97), from the wallet's Instant Payments wallet, inside the trade screen: the only caller of [P2pWalletPort.payInvoice] (`wallet_port_architecture_test.dart`).
///
/// One instance per [step], the same code for both: the bond is paid from a stored `WaitingForTakerBond` within [TradeTerms.bondCeiling], or for an order made here from a stored `WaitingForMakerBond` within the same getter, which is then `MakerTerms.bondCeiling` (#180); the escrow from a stored `WaitingForBoth` or `WaitingForEscrow`, a taker seller's within [TradeTerms.escrowCeiling], a maker seller's (#187) under the owner's payment rule of 2026-11-17 and, for a retaken order, after an alert of the earlier escrows not back yet (the owner's decision of 2026-11-19, below); the methods keep the bond's names, the step it was written for first.
///
/// A maker seller's escrow (#187, design note `docs/design/phase-3-making-an-order.md` § 3.3, § 4.3, § 6 row 13): no ceiling (the owner's rule replaced it), but the exact agreements the state machine checks (the invoice equal to `escrow_satoshis` and `trade_satoshis`, the implied fee within the announced one), any warning of which forbids the wallet (`walletPaymentFor`); the comparison with the contract's amount at the wallet's own price ([rateOfBond]), information and a warning only; the contract the confirmation states ([escrowContractOf]: a new contract after the order's first take, the earlier escrows of the order this wallet was asked to pay with their sats and case, what is not back yet and what will be out with this one, those the coordinator kept: an alert, never a refusal, the owner's decision of 2026-11-19), which [payBond] takes back, checks against the trail read again under the payment's lock, and has confirmed again when more is out by then ([BondPayConfirmAgain]); never an escrow whose payment hash was presented before ([BondPayEscrowSeenBefore]). Each escrow is recorded under its contract (`trade_payments.take`), and followed under it ([followBond] for the current one, [followEscrows] for every one, after the trade's end too).
///
/// - [watchBalance]: what the Instant Payments wallet can spend, as the wallet reads it.
/// - [quoteBond]: on the user's tap of « Pay with this wallet » only, the swap service's quote for the invoice the status shown offers (`walletPaymentFor`, at most the bond the take's or the make's terms imply, [TradeTerms.bondCeiling]); nothing is created at the service.
/// - [rateOfBond]: once the quote is given and before the confirmation is shown, how the bond or the escrow quoted compares with what the order implies at the wallet's own price of a bitcoin ([WalletRateCheck], the owner's payment rule of 2026-11-17, for an order made here and, since #249, for an order taken here). Information and a warning for the confirmation: it never refuses for the price, and [payBond] never reads it.
/// - [payBond]: on the user's confirmation of that quote only, one action of the order at a time ([TradeTakeLocks], shared with the take and the payout). It reads the order again with the trade's robot, keeps what the read gives, and pays only when the status it now stores is [step]'s and `walletPaymentFor` offers the very invoice quoted; the payment is recorded ([TradePaymentRepository.recordStart]) before the wallet is asked, and the wallet's id of it after.
/// - [followBond]: where the payment recorded for the trade stands, from the wallet's records ([P2pWalletPort.findPayment], then [P2pWalletPort.watchPayment]); it pays nothing.
///
/// A trade found again and taken over (#359, decided on 2026-12-03) is paid at the steps of its side, for the invoice's own amount, with no ceiling: a taker's bond at the pre-take and a seller's escrow at 6 and 7 (PR B), a maker's bond at 0 and a maker seller's escrow at 6 and 7 (the last pull request), the latter checked contract by contract as a maker seller's escrow made here, with what this device recorded since the take-over; the wallet's own records are asked of the invoice's hash before it is offered ([checkBond]).
///
/// Nothing here retries a payment or pays by itself: a poll, a reopen or a follow never reaches [payBond]. Every refusal of the wallet but [P2pWalletBroadcastUnknown] means nothing left the wallet.
final class PayBondFromWalletUsecase {
  final TradeReader _reader;
  final RobotRequestLimiter _limiter;
  final TradePaymentRepository _payments;
  final P2pWalletPort _wallet;
  final TradeTakeLocks _locks;
  final BondPaymentsInFlight _inFlight;

  /// The invoice this instance pays: the taker's bond, or the seller's escrow.
  final InvoiceStep step;

  PayBondFromWalletUsecase(
    this._reader,
    this._limiter,
    this._payments,
    this._wallet,
    this._locks,
    this._inFlight, {
    this.step = InvoiceStep.bond,
  });

  /// When the payment of [record]'s [step] this process is making now ends, `null` when none runs: a screen opened meanwhile says the payment is being sent.
  Future<void>? bondPaymentRunning(TradeRecord record) =>
      _inFlight.running(record, step);

  /// What the Instant Payments wallet on [network] can spend, at once and after each sync of it; a refusal ends the stream.
  Stream<Result<Sats, P2pWalletRefusal>> watchBalance(
    RobosatsNetwork network,
  ) => _wallet.instantBalance(network);

  /// Whether the wallet may be offered for the bond of [record] at [seen], without asking anything of the swap service: the invoice `walletPaymentFor` offers, or why not.
  Future<Result<WalletPaymentOffered, BondPayRefusal>> checkBond(
    TradeRecord record,
    TradeSeen seen,
  ) async {
    if (!seen.stored || !_atStep(seen.status)) {
      return const Err(BondPayNotAtBondStep());
    }
    final TradeTerms terms;
    switch (await _reader.open(record)) {
      case TradeOpened(:final trade):
        terms = trade.terms;
      case TradeNotRestorable() || TradeTakeNeverSent():
        return const Err(BondPayNotAtBondStep());
      case TradeNotOpened(:final failure):
        return Err(BondPayRecordsUnreadable(failure));
    }
    final WalletPaymentOffered offered;
    switch (_offered(terms, seen.status)) {
      case Ok(:final value):
        offered = value;
      case Err(:final failure):
        return Err(failure);
    }
    // A trade taken over (#359, PR B): a payment of its invoice the wallet made after the reinstall may be missing from this device's records of the trade; the wallet's own records are asked of the invoice's hash before it is offered. A payment whose funds may have left, or left signed, is never offered again: refused with that payment, which the panel then follows ([followBond] finds it by the same hash) as it follows a payment recorded here, the other wallet closed while it may be on its way. One that provably moved nothing (preparing, or ended with nothing sent) offers the wallet again, as the follow of a payment recorded here does. Records the wallet cannot read never offer it.
    if (terms is TradeTerms<FoundSide>) {
      switch (await _wallet.findPayment(offered.walletInvoice.paymentHash)) {
        case Ok(value: null):
          break;
        case Ok(value: final found?)
            when !found.progress.fundsMayHaveLeft &&
                found.progress is! P2pWalletPaymentSigned:
          break;
        case Ok(value: final found?):
          return Err(
            BondPayWalletRefused(
              P2pWalletPaymentExists(
                progress: found.progress,
                payment: found.payment,
              ),
            ),
          );
        case Err(:final failure):
          return Err(BondPayWalletRefused(failure));
      }
    }
    // A maker seller's escrow (#187), made here or found again (#359): never for a payment hash the trade, or another trade, saw before; earlier escrows not back are the confirmation's alert, never a refusal (the owner's decision of 2026-11-19). For a trade found again, what this device knows since the take-over: its trail's earlier escrows and the payments it recorded.
    if (_isMakerEscrow(terms)) {
      switch (await _contractOf(
        record,
        take: offered.take,
        paymentHash: offered.walletInvoice.paymentHash,
        escrow: offered.walletInvoice.amount,
        earlierEscrows: seen.status.trail.earlierEscrows,
      )) {
        case Ok():
          break;
        case Err(:final failure):
          return Err(failure);
      }
    }
    return Ok(offered);
  }

  /// The swap service's quote for the bond of [record] as [seen] shows it, on the tap of « Pay with this wallet »: the quote is what the confirmation states, and what [payBond] pays within.
  Future<Result<P2pWalletQuote, BondPayRefusal>> quoteBond(
    TradeRecord record,
    TradeSeen seen,
  ) async {
    final WalletPaymentOffered offered;
    switch (await checkBond(record, seen)) {
      case Ok(:final value):
        offered = value;
      case Err(:final failure):
        return Err(failure);
    }
    return switch (await _wallet.quote(offered.walletInvoice)) {
      Ok(:final value) => Ok(value),
      Err(:final failure) => Err(BondPayWalletRefused(failure)),
    };
  }

  /// How the bond or the escrow of [quote] (the swap service's quote [quoteBond] gave) compares with what the order implies at the wallet's own price of a bitcoin, read now through the wallet's port (the owner's payment rule of 2026-11-17, design note `docs/design/phase-3-making-an-order.md` § 3.3): for the maker bond, the bond of the order's largest amount ([WalletRateCheck.ofMakerBond], #180); for a maker seller's escrow, the sats of the contract's amount kept in the trail, the fixed amount or a range's amount its take chose ([WalletRateCheck.ofMakerEscrow], #187); for a take (#249, the owner's decision of 2026-11-20), the taker bond and a taker seller's escrow against the amount taken at that price with the premium of the take's terms ([_rateOfTake]).
  ///
  /// Asked once the quote is given, before the confirmation is shown: the price is the one of the moment of paying. The amount compared is the quote's invoice's, the one the wallet pays. It refuses nothing for the price: an amount beyond the owner's threshold is shown in red, and [payBond] still pays what the user confirms. For the escrow, a quote of another invoice than the escrow the trail pins is [BondPayInvoiceChanged], and a contract's amount the trail does not give (a range without one kept, which the state machine never stores at 6 or 7) [BondPayNotAtBondStep]. The wallet's price is asked only here, once the quote is given.
  Future<Result<WalletRateCheck?, BondPayRefusal>> rateOfBond(
    TradeRecord record,
    P2pWalletQuote quote,
  ) async {
    final OpenTrade trade;
    switch (await _reader.open(record)) {
      case TradeOpened(trade: final opened):
        trade = opened;
      case TradeNotRestorable() || TradeTakeNeverSent():
        return const Err(BondPayNotAtBondStep());
      case TradeNotOpened(:final failure):
        return Err(BondPayRecordsUnreadable(failure));
    }
    final terms = trade.terms;
    if (terms is TradeTerms<TakenSide>) return _rateOfTake(trade, terms, quote);
    if (terms is TradeTerms<FoundSide>) {
      return _rateOfFound(trade, terms, quote);
    }
    switch ((terms.side, step)) {
      case (TakenSide(), _):
        // Taken above: never here.
        return const Ok(null);
      // Found above: never here.
      case (FoundSide(), _):
        return const Ok(null);
      case (MadeSide(:final maker), InvoiceStep.bond):
        final rate = await _wallet.bitcoinRate(maker.network, maker.currency);
        return Ok(
          WalletRateCheck.ofMakerBond(maker, asked: quote.amount, wallet: rate),
        );
      case (MadeSide(:final maker), InvoiceStep.escrow):
        if (!_isMakerEscrow(terms)) return const Ok(null);
        final trail = trade.seen.status.trail;
        if (trail.escrowHash != quote.invoice.paymentHash) {
          return const Err(BondPayInvoiceChanged());
        }
        final kept = trail.takenAmount;
        final amount = maker.contractAmount(
          kept == null ? null : FiatAmount.tryCreate(kept),
        );
        if (amount == null) return const Err(BondPayNotAtBondStep());
        final rate = await _wallet.bitcoinRate(maker.network, maker.currency);
        return Ok(
          WalletRateCheck.ofMakerEscrow(
            maker,
            amount: amount,
            asked: quote.amount,
            wallet: rate,
          ),
        );
    }
  }

  /// [rateOfBond] for a take (#249, design note `docs/design/phase-3-taken-order-price-check.md` § 3): the taker bond against the bond size of the amount taken at the wallet's price with the premium kept in the terms ([WalletRateCheck.ofTakerBond]); a taker seller's escrow against the amount taken at that price ([WalletRateCheck.ofTakerEscrow]), only for the escrow the trail pins ([BondPayInvoiceChanged] for a quote of another invoice, as for a maker seller); `null` for a taker buyer's escrow step (a buyer locks no escrow), and for an order the rule does not compare ([TakenRateRules.compares]).
  ///
  /// Every figure expected comes from the terms kept at the take, never from the coordinator's read; the amount compared is the quote's invoice's, the one the wallet pays.
  Future<Result<WalletRateCheck?, BondPayRefusal>> _rateOfTake(
    OpenTrade trade,
    TradeTerms<TakenSide> terms,
    P2pWalletQuote quote,
  ) async {
    if (!TakenRateRules.compares(terms)) return const Ok(null);
    switch (step) {
      case InvoiceStep.bond:
        final rate = await _wallet.bitcoinRate(terms.network, terms.currency);
        return Ok(
          WalletRateCheck.ofTakerBond(terms, asked: quote.amount, wallet: rate),
        );
      case InvoiceStep.escrow:
        if (terms.role != TradeRole.seller) return const Ok(null);
        if (trade.seen.status.trail.escrowHash != quote.invoice.paymentHash) {
          return const Err(BondPayInvoiceChanged());
        }
        final rate = await _wallet.bitcoinRate(terms.network, terms.currency);
        return Ok(
          WalletRateCheck.ofTakerEscrow(
            terms,
            asked: quote.amount,
            wallet: rate,
          ),
        );
    }
  }

  /// [rateOfBond] for a trade found again and taken over (#359, PR B): as for a take ([_rateOfTake]), with the figures of the first read of the take-over, the coordinator's (its amount, premium and bond size, `found_terms`: nothing this device accepted before); `null` where they compare nothing: an order priced in sats, whose read gave no premium, and a buyer's escrow step (a buyer locks no escrow). A seller's escrow only for the escrow the trail pins ([BondPayInvoiceChanged] for a quote of another invoice, as for a take).
  Future<Result<WalletRateCheck?, BondPayRefusal>> _rateOfFound(
    OpenTrade trade,
    TradeTerms<FoundSide> terms,
    P2pWalletQuote quote,
  ) async {
    if (terms.readPremium == null) return const Ok(null);
    switch (step) {
      case InvoiceStep.bond:
        final rate = await _wallet.bitcoinRate(terms.network, terms.currency);
        return Ok(
          WalletRateCheck.ofFoundBond(terms, asked: quote.amount, wallet: rate),
        );
      case InvoiceStep.escrow:
        if (terms.role != TradeRole.seller) return const Ok(null);
        final trail = trade.seen.status.trail;
        if (trail.escrowHash != quote.invoice.paymentHash) {
          return const Err(BondPayInvoiceChanged());
        }
        // A maker seller's escrow is the sats of its contract's amount (#359, last pull request), as for an order made here: a fixed order's amount, or the amount the take of a range chose, kept in the trail; a range without one kept (which the state machine never stores at 6 or 7) compares nothing and pays nothing, as for an order made here. A taker's terms hold the amount taken.
        final kept = trail.takenAmount;
        final amount = switch (terms.side.makerAmount) {
          null => terms.amount,
          FixedOrderAmount(amount: final fixed) => fixed,
          RangeOrderAmount(:final min, :final max)
              when kept != null && kept >= min.value && kept <= max.value =>
            FiatAmount.tryCreate(kept),
          RangeOrderAmount() => null,
        };
        if (amount == null) return const Err(BondPayNotAtBondStep());
        final rate = await _wallet.bitcoinRate(terms.network, terms.currency);
        return Ok(
          WalletRateCheck.ofFoundEscrow(
            terms,
            asked: quote.amount,
            wallet: rate,
            amount: amount,
          ),
        );
    }
  }

  /// For a maker seller's escrow (#187), what the confirmation of [quote] says of its contract ([EscrowContract]): the contract the trail stands at (a new contract when above 0), each escrow this wallet was asked to pay for the order's other contracts with its case and its sats when this run knows them, the sats of those not back yet and what will be out of the wallet with this one, and those the coordinator kept; `null` for the bond's instance and for a taker. An earlier escrow not back, or kept, is an alert of the confirmation, never a refusal (the owner's decision of 2026-11-19). [payBond] takes it back, pays only for that very contract, and asks a new confirmation when more is out by then.
  ///
  /// [BondPayEscrowSeenBefore] for a payment hash the trade, or another trade, saw before, [BondPayInvoiceChanged] for a quote of another invoice than the escrow the trail pins. It reads the device's records and the wallet's, and asks nothing of the coordinator or the swap service.
  Future<Result<EscrowContract?, BondPayRefusal>> escrowContractOf(
    TradeRecord record,
    P2pWalletQuote quote,
  ) async {
    if (step != InvoiceStep.escrow) return const Ok(null);
    final OpenTrade trade;
    switch (await _reader.open(record)) {
      case TradeOpened(trade: final opened):
        trade = opened;
      case TradeNotRestorable() || TradeTakeNeverSent():
        return const Err(BondPayNotAtBondStep());
      case TradeNotOpened(:final failure):
        return Err(BondPayRecordsUnreadable(failure));
    }
    if (!_isMakerEscrow(trade.terms)) return const Ok(null);
    final trail = trade.seen.status.trail;
    final hash = quote.invoice.paymentHash;
    if (trail.escrowHash != hash) return const Err(BondPayInvoiceChanged());
    return switch (await _contractOf(
      record,
      take: trail.take,
      paymentHash: hash,
      escrow: quote.total,
      earlierEscrows: trail.earlierEscrows,
    )) {
      Ok(:final value) => Ok(value),
      Err(:final failure) => Err(failure),
    };
  }

  /// Pays the [step] of [record] within [accepted], the quote the user confirmed.
  ///
  /// The order is read again first, with the trade's robot through its places in [RobotRequestLimiter], and kept as every read is; the payment goes on only when the status now stored is [step]'s and `walletPaymentFor` offers the invoice of [accepted] (same text and payment hash): a status that moved on, an invoice replaced or too little time left refuse it, with nothing paid.
  /// For a maker seller's escrow (#187), also only for [contract], the one its confirmation stated ([escrowContractOf]): [BondPayContractNotConfirmed] when none was given or the trail, read again from the records under the payment's lock, stands at another contract or pins another escrow; then, still under that lock, every payment recorded for the trade is read again with the wallet's records of each: the payment is refused for a payment hash seen before ([BondPayEscrowSeenBefore]), and asks a new confirmation ([BondPayConfirmAgain]) when the earlier escrows are more out than the confirmation showed ([EscrowContract.needsNewConfirmation]: more sats not back, or an escrow kept since); as much or less out, it pays. [contract] is not looked at for any other payment.
  /// Then the payment's start is written, under the contract of the status read ([WalletPaymentOffered.take], equal to the trail's for a maker seller's escrow, 0 otherwise), with what it takes out of the wallet, the total of [accepted] (schema 9, #233), in the same statement; only once that statement is committed is the wallet asked. The wallet's id of the payment is written as soon as the wallet gives one (paid, or a refusal that carries a payment: broadcast unknown, interrupted, or a payment that already exists).
  Future<Result<P2pWalletPayment, BondPayRefusal>> payBond(
    TradeRecord record, {
    required P2pWalletQuote accepted,
    EscrowContract? contract,
  }) => _inFlight.run(
    record,
    step,
    () => _payBond(record, accepted: accepted, contract: contract),
  );

  Future<Result<P2pWalletPayment, BondPayRefusal>> _payBond(
    TradeRecord record, {
    required P2pWalletQuote accepted,
    required EscrowContract? contract,
  }) async {
    final OpenTrade trade;
    switch (await _reader.open(record)) {
      case TradeOpened(trade: final opened):
        trade = opened;
      case TradeNotRestorable() || TradeTakeNeverSent():
        return const Err(BondPayNotAtBondStep());
      case TradeNotOpened(:final failure):
        return Err(BondPayRecordsUnreadable(failure));
    }
    // One action of an order at a time in the process: its take, its payout and this payment (`TradeTakeLocks`, shared with the take and the payout); a second payment of the bond waits, reads the order again and finds the first.
    return _locks.run(record.network, trade.coordinator, record.orderId, () async {
      final requests = _limiter.open(trade.robot.identity.sessionKey);
      TradeStep advanced;
      try {
        // Its read is this action's only request to the coordinator: the watch sends no read while it runs, and a read superseded (one of the watch's, which left before, answered after it left) is read once more (#141).
        final read = await _reader.duringAction(record, () async {
          var current = trade;
          TradeStep? last;
          for (
            var reads = 0;
            reads < 2 && (last?.superseded ?? true);
            reads++
          ) {
            final times = _reader.request();
            final read = await _reader.readOrder(
              requests,
              record,
              current.robot,
              current.coordinator,
              times: times,
            );
            final answer = switch (read) {
              Ok(:final value) => TradeAnswer.ofRead(value),
              Err() => null,
            };
            if (answer == null) {
              return Err<TradeStep, BondPayRefusal>(
                BondPayTradeUnavailable(switch (read) {
                  Err(:final failure) => failure,
                  Ok(value: Err(:final failure)) => failure,
                  // An order this robot read, which every read gives an answer for: never here.
                  Ok(value: Ok()) => const P2pStorageFailure(),
                }),
              );
            }
            last = await _reader.advance(
              current,
              answer,
              at: _reader.now(),
              request: times,
            );
            current = last.trade;
          }
          return Ok<TradeStep, BondPayRefusal>(
            last ?? (throw StateError('no read')),
          );
        });
        switch (read) {
          case Err(:final failure):
            return Err(failure);
          case Ok(:final value):
            advanced = value;
        }
      } finally {
        requests.close();
      }
      if (advanced.superseded) return const Err(BondPayReadSuperseded());
      final status = advanced.trade.seen.status;
      if (!advanced.stored || !_atStep(status)) {
        return const Err(BondPayNotAtBondStep());
      }
      final WalletPaymentOffered offered;
      switch (_offered(advanced.trade.terms, status)) {
        case Ok(:final value):
          offered = value;
        case Err(:final failure):
          return Err(failure);
      }
      final invoice = offered.walletInvoice;
      if (invoice.paymentHash != accepted.invoice.paymentHash ||
          invoice.bolt11 != accepted.invoice.bolt11) {
        return const Err(BondPayInvoiceChanged());
      }
      if (_isMakerEscrow(advanced.trade.terms)) {
        switch (await _stillThisContract(record, offered, accepted, contract)) {
          case Ok():
            break;
          case Err(:final failure):
            return Err(failure);
        }
      }
      // The payment's start and what it takes out of the wallet, the confirmed quote's total (the invoice, the swap service's fee and the network fee), in one statement committed before the wallet is asked (#233): after a restart the confirmation of a next contract says an earlier escrow's exact sats.
      switch (await _payments.recordStart(
        record,
        step,
        paymentHash: invoice.paymentHash,
        at: _reader.now(),
        sats: accepted.total,
        take: offered.take,
      )) {
        case Ok(value: true):
          break;
        case Ok(value: false) || Err():
          return const Err(BondPayNotRecorded());
      }
      final paid = await _wallet.payInvoice(invoice, accepted: accepted);
      final payment = switch (paid) {
        Ok(:final value) => value,
        Err(failure: P2pWalletBroadcastUnknown(:final payment)) ||
        Err(failure: P2pWalletPaymentInterrupted(:final payment)) => payment,
        Err(failure: P2pWalletPaymentExists(:final payment?)) => payment,
        Err() => null,
      };
      if (payment != null) {
        // A failed write here loses nothing: the start is recorded, and [followBond] finds the payment by its hash and writes its id then.
        final _ = await _payments.recordWalletPayment(
          record,
          step,
          paymentHash: payment.paymentHash,
          walletPaymentId: payment.id,
          take: offered.take,
        );
      }
      return switch (paid) {
        Ok(:final value) => Ok(value),
        Err(:final failure) => Err(BondPayWalletRefused(failure)),
      };
    });
  }

  /// Where the payment of [record]'s bond stands: none when none was recorded from this device or the wallet has none for its invoice, then the wallet's progress of it at once and at each change it records.
  ///
  /// For a maker seller's escrow (#187), the payment of the contract the trail stands at when the follow starts (`trade_payments.take`): an escrow of an earlier contract is [followEscrows]'. A trade found again whose robot made the order (#359, last pull request) is followed so too, by its side: its trail keeps a maker's contracts as an order made here does; a taker's trail stays at 0.
  Stream<BondPaymentWatch> followBond(TradeRecord record) async* {
    var take = 0;
    if (step == InvoiceStep.escrow && record.origin == TradeOrigin.madeHere) {
      switch (await _reader.open(record)) {
        case TradeOpened(:final trade):
          take = trade.seen.status.trail.take;
        case TradeNotOpened(:final failure):
          yield BondPaymentUnreadable(failure);
          return;
        case TradeNotRestorable() || TradeTakeNeverSent():
          yield const BondPaymentUnreadable(P2pStorageFailure());
          return;
      }
    } else if (step == InvoiceStep.escrow &&
        record.origin == TradeOrigin.recovered) {
      switch (await _reader.open(record)) {
        case TradeOpened(:final trade) when trade.terms.isMakerSide:
          take = trade.seen.status.trail.take;
        case TradeNotOpened(:final failure):
          yield BondPaymentUnreadable(failure);
          return;
        // A taker's, at 0; a trade not restorable, never paid from here ([checkBond] opens it too), followed at 0 as before.
        case TradeOpened() || TradeNotRestorable() || TradeTakeNeverSent():
          break;
      }
    }
    final recorded = await _payments.paymentOf(record, step, take: take);
    switch (recorded) {
      case Err(:final failure):
        yield BondPaymentUnreadable(failure);
      case Ok(value: null) when record.origin == TradeOrigin.recovered:
        yield* _followFound(record);
      case Ok(value: null):
        yield const BondPaymentNone();
      case Ok(value: final payment?):
        yield* _follow(record, payment);
    }
  }

  /// For a trade found again and taken over (#359, PR B) with no payment of [step] recorded on this device: the wallet's own payment of the step's invoice, by the payment hash its trail pins (a step never changes its invoice), found as [checkBond] finds it and followed as a recorded one is ([_watch]), so that a payment the wallet made after the reinstall is said, and the other wallet closed while it may be on its way; none for any other trade, or before the trail pins an invoice of [step].
  Stream<BondPaymentWatch> _followFound(TradeRecord record) async* {
    final String? hash;
    switch (await _reader.open(record)) {
      case TradeOpened(:final trade) when trade.terms is TradeTerms<FoundSide>:
        final trail = trade.seen.status.trail;
        hash = switch (step) {
          InvoiceStep.bond => trail.bondHash,
          InvoiceStep.escrow => trail.escrowHash,
        };
      case TradeOpened() || TradeNotRestorable() || TradeTakeNeverSent():
        yield const BondPaymentNone();
        return;
      case TradeNotOpened(:final failure):
        yield BondPaymentUnreadable(failure);
        return;
    }
    if (hash == null) {
      yield const BondPaymentNone();
      return;
    }
    switch (await _wallet.findPayment(hash)) {
      case Err(:final failure):
        yield BondPaymentUnreadable(failure);
      case Ok(value: null):
        yield const BondPaymentNone();
      case Ok(value: final found?):
        yield* _watch(found);
    }
  }

  /// Where every escrow this wallet was asked to pay for [record] stands, contract by contract (#187): each recorded payment of step `escrow`, whatever its contract, followed as [followBond] follows the current one, the list given again at each change of any of them; whether or not the trade is still open, so that an escrow paid for a contract the trail moved on from, or for a trade that ended, is still said. Nothing for the bond's instance.
  ///
  /// The records are read once, when the stream is listened to: a payment recorded later (a new contract's escrow) is followed by listening again, as the escrow's cubit does at each contract and after each payment (#188). A payment whose recorded wallet id the wallet does not hold is given as unknown ([EscrowPaymentOfContract.unknownToWallet]), never as none.
  Stream<EscrowPaymentsWatch> followEscrows(TradeRecord record) {
    final follows = <StreamSubscription<BondPaymentWatch>>[];
    var cancelled = false;
    late final StreamController<EscrowPaymentsWatch> out;
    Future<void> start() async {
      if (step != InvoiceStep.escrow) {
        out.add(EscrowPaymentsFollowed(const []));
        await out.close();
        return;
      }
      final List<TradePaymentRecord> escrows;
      switch (await _payments.paymentsOfTrade(record)) {
        case Err(:final failure):
          if (!cancelled) out.add(EscrowPaymentsUnreadable(failure));
          await out.close();
          return;
        case Ok(:final value):
          escrows = [
            for (final payment in value)
              if (payment.step == InvoiceStep.escrow) payment,
          ];
      }
      if (cancelled) return;
      if (escrows.isEmpty) {
        out.add(EscrowPaymentsFollowed(const []));
        await out.close();
        return;
      }
      final latest = <int, BondPaymentWatch>{};
      var open = escrows.length;
      void give() {
        if (cancelled || latest.length < escrows.length) return;
        out.add(
          EscrowPaymentsFollowed([
            for (final payment in escrows)
              switch (latest[payment.take] ?? const BondPaymentNone()) {
                // A wallet id recorded for the payment, and the wallet holds none for its invoice: where it stands cannot be told (#188, security review of #187, R6), never « none ».
                final BondPaymentNone none
                    when payment.walletPaymentId != null =>
                  EscrowPaymentOfContract(
                    payment.take,
                    none,
                    unknownToWallet: true,
                  ),
                final watch => EscrowPaymentOfContract(payment.take, watch),
              },
          ]),
        );
      }

      for (final payment in escrows) {
        follows.add(
          _follow(record, payment).listen(
            (watch) {
              latest[payment.take] = watch;
              give();
            },
            onDone: () {
              open -= 1;
              if (open == 0 && !cancelled) unawaited(out.close());
            },
          ),
        );
      }
    }

    out = StreamController<EscrowPaymentsWatch>(
      onListen: () => unawaited(start()),
      // Not awaited: a follow waiting for the wallet's next change ends only at that change (an `async*` body stops at its next `yield`), as the panel's own follow is left (`BondPaymentCubit`).
      onCancel: () {
        cancelled = true;
        for (final follow in follows) {
          unawaited(follow.cancel());
        }
      },
    );
    return out.stream;
  }

  /// The wallet's progress of [payment], recorded for [record]'s [step]: none when the wallet has none for its invoice, then at once and at each change the wallet records; its wallet id written when the wallet's differs (an id the app was killed before writing).
  Stream<BondPaymentWatch> _follow(
    TradeRecord record,
    TradePaymentRecord payment,
  ) async* {
    final hash = payment.paymentHash;
    final id = payment.walletPaymentId;
    final P2pWalletPaymentFound found;
    switch (await _wallet.findPayment(hash)) {
      case Err(:final failure):
        yield BondPaymentUnreadable(failure);
        return;
      case Ok(value: null):
        yield const BondPaymentNone();
        return;
      case Ok(value: final value?):
        found = value;
    }
    if (found.payment.id != id) {
      final _ = await _payments.recordWalletPayment(
        record,
        step,
        paymentHash: hash,
        walletPaymentId: found.payment.id,
        take: payment.take,
      );
    }
    yield* _watch(found);
  }

  /// [found] at once, then its progress at each change the wallet records; a refusal of the wallet ends it, unreadable.
  Stream<BondPaymentWatch> _watch(P2pWalletPaymentFound found) async* {
    yield BondPaymentFollowed(found.payment, found.progress);
    await for (final progress in _wallet.watchPayment(found.payment)) {
      switch (progress) {
        case Ok(:final value):
          yield BondPaymentFollowed(found.payment, value);
        case Err(:final failure):
          yield BondPaymentUnreadable(failure);
          return;
      }
    }
  }

  /// Whether [status] is the step of [step]: the bond's pre-take or, for a maker (an order made here, #180, or a trade found again whose robot made it, #359), the maker bond at 0, or the statuses that await the seller's escrow (`walletPaymentFor` then offers only an escrow invoice, which a buyer's status never holds). Which of them the trade's own terms may be paid at, [_offered] says.
  bool _atStep(TradeStatus status) => switch (step) {
    InvoiceStep.bond =>
      status is WaitingForTakerBond || status is WaitingForMakerBond,
    InvoiceStep.escrow =>
      status is WaitingForBoth || status is WaitingForEscrow,
  };

  Result<WalletPaymentOffered, BondPayRefusal> _offered(
    TradeTerms terms,
    TradeStatus status,
  ) {
    final Sats accepted;
    // A trade found again and taken over (#359, decided on 2026-12-03: as the official client, which pays the invoice the coordinator shows): the steps of its side only, a taker's bond at the pre-take (PR B), a maker's bond at 0 (the last pull request), a seller's escrow at 6 and 7, of either side; no ceiling, the user having accepted nothing of it before, none invented: the invoice's own amount, the one the confirmation shows, which `walletPaymentFor` offers with its unknown history alone and nothing else. A maker seller's escrow is then checked against the order's other contracts as an order made here ([_isMakerEscrow], [_contractOf]), with what this device recorded since the take-over.
    if (terms is TradeTerms<FoundSide>) {
      switch (step) {
        case InvoiceStep.bond:
          final bondStep = terms.isMaker
              ? status is WaitingForMakerBond
              : status is WaitingForTakerBond;
          if (!bondStep) return const Err(BondPayNotAtBondStep());
        case InvoiceStep.escrow:
          if (terms.role != TradeRole.seller ||
              (status is! WaitingForBoth && status is! WaitingForEscrow)) {
            return const Err(BondPayNotAtBondStep());
          }
      }
      final invoice = status.invoice;
      accepted = invoice is CheckedInvoice ? invoice.amount : Sats.zero;
    } else if (terms is TradeTerms<TakenSide>) {
      // A taker is never at a maker's step: its terms are paid at its own steps only.
      if (status is WaitingForMakerBond) {
        return const Err(BondPayNotAtBondStep());
      }
      accepted = switch (step) {
        InvoiceStep.bond => terms.bondCeiling,
        InvoiceStep.escrow => terms.escrowCeiling,
      };
    } else {
      switch (step) {
        // An order made here: its maker bond at 0 only (#180), within `MakerTerms.bondCeiling` (`TradeTerms.bondCeiling` of a maker's side), the bond at the creation's price with the state machine's tolerance; the owner's payment rule then compares the quote with the wallet's own price ([rateOfBond]).
        case InvoiceStep.bond:
          if (status is! WaitingForMakerBond) {
            return const Err(BondPayNotAtBondStep());
          }
          accepted = terms.bondCeiling;
        // A maker seller's escrow at 6 and 7 (#187): no ceiling, the owner's rule of 2026-11-17 having replaced the factor of the creation's price (`makerEscrowFactor`, removed): the invoice the state machine checked against the contract's exact agreements (`EscrowAmountMismatch`, `MakerFeeAboveAnnounced`, the invoice's own checks), any warning of which forbids the wallet (`walletPaymentFor`); the comparison with the wallet's own price informs and warns ([rateOfBond]), never stops. The escrows of the order's other contracts are the caller's to check ([_contractOf]). A maker buyer locks no escrow.
        case InvoiceStep.escrow:
          if (terms.role != TradeRole.seller ||
              (status is! WaitingForBoth && status is! WaitingForEscrow)) {
            return const Err(BondPayNotAtBondStep());
          }
          final invoice = status.invoice;
          accepted = invoice is CheckedInvoice ? invoice.amount : Sats.zero;
      }
    }
    return switch (walletPaymentFor(
      accepted: accepted,
      status: status,
      step: step,
      now: _reader.now(),
      terms: terms,
    )) {
      final WalletPaymentOffered offered => Ok(offered),
      WalletPaymentRefused(:final reason) => Err(BondPayNotOffered(reason)),
    };
  }

  /// Whether [terms] are a maker seller's and this instance pays the escrow: the payment of #187, for an order made here or, since #359's last pull request, a trade found again whose robot made the order ([TradeTerms.isMakerSide]): the side, never the origin.
  bool _isMakerEscrow(TradeTerms terms) =>
      step == InvoiceStep.escrow &&
      terms.isMakerSide &&
      terms.role == TradeRole.seller;

  /// The contract of a maker seller's escrow of [paymentHash], [escrow] being what it takes out of the wallet (the quote's total; the invoice's amount where no quote was asked yet, `checkBond`), at contract [take], with the escrows of the order's other contracts this wallet was asked to pay (#187, design note § 6 row 13, the owner's decision of 2026-11-19): read from every payment recorded for the trade, whatever its contract, the maker bond's left aside, and the wallet's records of each ([EarlierEscrow.of]), their sats from their records (schema 9, #233), unknown for a payment recorded before.
  ///
  /// Refused only with [BondPayEscrowSeenBefore] when [paymentHash] is one of [earlierEscrows] (the trail's), the hash of another payment recorded for the trade (another contract's escrow, the bond), or of a payment recorded for another trade (which the database would refuse at `recordStart`, `trade_payments_hash_once`); with [BondPayRecordsUnreadable] when the records cannot be read. Earlier escrows not back, or kept, are never a refusal.
  Future<Result<EscrowContract, BondPayRefusal>> _contractOf(
    TradeRecord record, {
    required int take,
    required String paymentHash,
    required Sats escrow,
    required List<String> earlierEscrows,
  }) async {
    if (earlierEscrows.contains(paymentHash)) {
      return const Err(BondPayEscrowSeenBefore());
    }
    final List<TradePaymentRecord> payments;
    switch (await _payments.paymentsOfTrade(record)) {
      case Ok(:final value):
        payments = value;
      case Err(:final failure):
        return Err(BondPayRecordsUnreadable(failure));
    }
    final earlier = <EarlierEscrow>[];
    var own = false;
    for (final payment in payments) {
      // The attempts of this very escrow: a new attempt of the same invoice, which the wallet pays again only while every earlier order of it is provably unspent.
      if (payment.step == InvoiceStep.escrow && payment.take == take) {
        own = own || payment.paymentHash == paymentHash;
        continue;
      }
      if (payment.paymentHash == paymentHash) {
        return const Err(BondPayEscrowSeenBefore());
      }
      if (payment.step != InvoiceStep.escrow) continue;
      final found = await _wallet.findPayment(payment.paymentHash);
      // A wallet id never written (the app killed between the wallet's answer and its record), or written for an earlier attempt: written now, as the follow does.
      if (found case Ok(
        value: final known?,
      ) when known.payment.id != payment.walletPaymentId) {
        final _ = await _payments.recordWalletPayment(
          record,
          InvoiceStep.escrow,
          paymentHash: payment.paymentHash,
          walletPaymentId: known.payment.id,
          take: payment.take,
        );
      }
      earlier.add(EarlierEscrow.of(payment, found));
    }
    // An invoice recorded for another trade (security review of #187, R4): said as one presented before, rather than as records that could not be written.
    if (!own) {
      switch (await _payments.holdsPaymentHash(paymentHash)) {
        case Ok(value: true):
          return const Err(BondPayEscrowSeenBefore());
        case Ok(value: false):
          break;
        case Err(:final failure):
          return Err(BondPayRecordsUnreadable(failure));
      }
    }
    return Ok(EscrowContract(take: take, escrow: escrow, earlier: earlier));
  }

  /// Under the payment's lock, after the read just before a maker seller's escrow is paid (#187): the contract [confirmed] by the user is the one of the status read ([offered]) and of the trail read again from the records, which pins this very escrow; the payment hash was not seen before; and the earlier escrows, read again now ([_contractOf]), are not more out than [confirmed] showed, else [BondPayConfirmAgain] with what they are now (the owner's decision of 2026-11-19: a confirmation to make again, not a lock). `recordStart` takes a new attempt of an earlier contract's escrow as an update, which the database's contract rule does not see (#176): this is where a payment's contract is compared with the trail before any attempt.
  Future<Result<EscrowContract, BondPayRefusal>> _stillThisContract(
    TradeRecord record,
    WalletPaymentOffered offered,
    P2pWalletQuote accepted,
    EscrowContract? confirmed,
  ) async {
    if (confirmed == null || confirmed.take != offered.take) {
      return const Err(BondPayContractNotConfirmed());
    }
    final TradeTrail trail;
    switch (await _reader.open(record)) {
      case TradeOpened(:final trade):
        trail = trade.seen.status.trail;
      case TradeNotRestorable() || TradeTakeNeverSent():
        return const Err(BondPayNotAtBondStep());
      case TradeNotOpened(:final failure):
        return Err(BondPayRecordsUnreadable(failure));
    }
    final hash = offered.walletInvoice.paymentHash;
    if (trail.take != offered.take || trail.escrowHash != hash) {
      return const Err(BondPayContractNotConfirmed());
    }
    final EscrowContract now;
    switch (await _contractOf(
      record,
      take: offered.take,
      paymentHash: hash,
      escrow: accepted.total,
      earlierEscrows: trail.earlierEscrows,
    )) {
      case Ok(:final value):
        now = value;
      case Err(:final failure):
        return Err(failure);
    }
    if (confirmed.needsNewConfirmation(now)) {
      return Err(BondPayConfirmAgain(now));
    }
    return Ok(now);
  }
}
