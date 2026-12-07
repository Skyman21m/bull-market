import 'dart:async';

import 'package:p2p/p2p.dart';
import 'package:p2p/src/domain/trade/bond_payment.dart';
import 'package:p2p/src/domain/trade/trade_status.dart' show InvoiceStep;
import 'package:p2p/src/domain/trade/escrow_contract.dart';
import 'package:p2p/src/domain/trade/trade_watch.dart';
import 'package:p2p/src/domain/trade/trade_terms.dart';
import 'package:p2p/src/domain/trade/wallet_payment.dart';
import 'package:p2p/src/domain/trade/wallet_rate_check.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/presentation/bond_payment_cubit.dart';
import 'package:p2p/testing.dart';
import 'package:test/test.dart';

import 'support/maker_orders.dart' show madeTerms;
import 'support/trade_screens.dart';

/// The use case's functions, played by the test.
final class Payments {
  final StreamController<Result<Sats, P2pWalletRefusal>> balances =
      StreamController<Result<Sats, P2pWalletRefusal>>.broadcast();
  final List<StreamController<BondPaymentWatch>> follows = [];
  Result<WalletPaymentOffered, BondPayRefusal>? offer;
  final List<Completer<Result<P2pWalletQuote, BondPayRefusal>>> quotes = [];
  final List<Completer<Result<P2pWalletPayment, BondPayRefusal>>> pays = [];
  final List<P2pWalletQuote> accepted = [];

  /// The contract given with each payment (#188), `null` where none was.
  final List<EscrowContract?> contracts = [];
  int checks = 0;

  /// The payment of the bond this process is making now, as the use case knows it.
  Future<void>? running;

  Stream<Result<Sats, P2pWalletRefusal>> balance(RobosatsNetwork network) =>
      balances.stream;

  Future<Result<WalletPaymentOffered, BondPayRefusal>> check(
    TradeRecord record,
    TradeSeen seen,
  ) async {
    checks++;
    return offer ?? const Err(BondPayNotAtBondStep());
  }

  Future<Result<P2pWalletQuote, BondPayRefusal>> quote(
    TradeRecord record,
    TradeSeen seen,
  ) {
    final answer = Completer<Result<P2pWalletQuote, BondPayRefusal>>();
    quotes.add(answer);
    return answer.future;
  }

  Future<Result<P2pWalletPayment, BondPayRefusal>> pay(
    TradeRecord record, {
    required P2pWalletQuote accepted,
    EscrowContract? contract,
  }) {
    this.accepted.add(accepted);
    contracts.add(contract);
    final answer = Completer<Result<P2pWalletPayment, BondPayRefusal>>();
    pays.add(answer);
    return answer.future;
  }

  Stream<BondPaymentWatch> follow(TradeRecord record) {
    final follow = StreamController<BondPaymentWatch>();
    follows.add(follow);
    return follow.stream;
  }

  BondPaymentCubit cubit() => BondPaymentCubit(
    TradeScreenStatuses.record,
    balance,
    check,
    quote,
    pay,
    follow,
    (record) => running,
  );
}

P2pWalletQuote walletQuote() {
  final now = DateTime.now();
  final invoice = checkedBolt11InvoiceForTesting(
    bolt11: Bolt11TestInvoice(
      network: Bolt11Network.mainnet,
      sats: 3207,
      seed: 1,
      createdAt: now,
    ).text,
    amount: Sats.fromInt(3207),
    network: RobosatsNetwork.mainnet,
    expiresAt: now.add(const Duration(minutes: 3)),
    now: now,
  );
  return P2pWalletQuote(
    invoice: invoice ?? (throw StateError('no invoice')),
    payin: Sats.fromInt(3330),
    networkFee: Sats.fromInt(27),
    balance: Sats.fromInt(50000),
    quotedAt: now,
  );
}

Future<void> settle() => pumpEventQueue();

/// The comparison of a maker's quote when the Bull wallet's price could not be read.
final WalletRateCheck unverifiedRate = WalletRateCheck.ofMakerBond(
  switch (madeTerms().side) {
    MadeSide(:final maker) => maker,
  },
  asked: Sats.fromInt(3207),
  wallet: const P2pWalletRateUnavailable(),
);

void main() {
  late TradeSeen seen;

  setUpAll(() async {
    seen = await (await TradeScreenStatuses.make()).bondStep();
  });

  test(
    'start: the balance and a payment made earlier looked for, once; nothing quoted',
    () async {
      final payments = Payments();
      final cubit = payments.cubit()
        ..start()
        ..start();
      payments.balances.add(Ok(Sats.fromInt(50000)));
      payments.follows.single.add(const BondPaymentNone());
      await settle();
      expect(cubit.state.balance, isA<Ok<Sats, P2pWalletRefusal>>());
      expect(cubit.state.step, isA<BondPayIdle>());
      expect(payments.follows, hasLength(1));
      expect(payments.quotes, isEmpty);
      await cubit.close();
    },
  );

  test('the offer is checked once per status shown', () async {
    final payments = Payments();
    final cubit = payments.cubit();
    await cubit.offerFor(seen);
    await cubit.offerFor(seen);
    expect(payments.checks, 1);
    expect(cubit.state.offer, isA<Err<void, BondPayRefusal>>());
    await cubit.close();
  });

  test(
    'ask, confirm: one quote, one payment, then the payment followed',
    () async {
      final payments = Payments();
      final cubit = payments.cubit()..start();
      payments.follows.single.add(const BondPaymentNone());
      await settle();

      final asking = cubit.ask(seen);
      unawaited(cubit.ask(seen));
      expect(cubit.state.step, isA<BondPayQuoting>());
      final quote = walletQuote();
      payments.quotes.single.complete(Ok(quote));
      await asking;
      expect(cubit.state.step, isA<BondPayConfirming>());

      final paying = cubit.confirm();
      unawaited(cubit.confirm());
      expect(cubit.state.step, isA<BondPaySending>());
      expect(payments.accepted, [same(quote)]);
      payments.pays.single.complete(
        Ok(P2pWalletPayment(id: 'swap', paymentHash: testPaymentHash)),
      );
      await paying;
      expect(payments.follows, hasLength(2));
      payments.follows.last.add(
        BondPaymentFollowed(
          P2pWalletPayment(id: 'swap', paymentHash: testPaymentHash),
          const P2pWalletPaymentSent(),
        ),
      );
      await settle();
      expect(cubit.state.step, isA<BondPayFollowing>());
      await cubit.close();
    },
  );

  test('dismiss: back to the offer, nothing paid', () async {
    final payments = Payments();
    final cubit = payments.cubit()..start();
    payments.follows.single.add(const BondPaymentNone());
    await settle();
    final asking = cubit.ask(seen);
    payments.quotes.single.complete(Ok(walletQuote()));
    await asking;
    cubit.dismiss();
    expect(cubit.state.step, isA<BondPayIdle>());
    await cubit.confirm();
    expect(payments.pays, isEmpty);
    await cubit.close();
  });

  test(
    'a refusal that moved nothing: back to the offer with its reason',
    () async {
      final payments = Payments();
      final cubit = payments.cubit()..start();
      payments.follows.single.add(const BondPaymentNone());
      await settle();
      final asking = cubit.ask(seen);
      payments.quotes.single.complete(
        Err(
          BondPayWalletRefused(
            P2pWalletUnderMinimum(minimum: Sats.fromInt(1000)),
          ),
        ),
      );
      await asking;
      expect(
        cubit.state.step,
        isA<BondPayIdle>().having(
          (idle) => idle.refused,
          'refused',
          isA<BondPayWalletRefused>(),
        ),
      );
      await cubit.close();
    },
  );

  test(
    'a broadcast whose outcome is unknown is followed, never paid again',
    () async {
      final payments = Payments();
      final cubit = payments.cubit()..start();
      payments.follows.single.add(const BondPaymentNone());
      await settle();
      final asking = cubit.ask(seen);
      payments.quotes.single.complete(Ok(walletQuote()));
      await asking;
      final paying = cubit.confirm();
      final payment = P2pWalletPayment(
        id: 'swap',
        paymentHash: testPaymentHash,
      );
      payments.pays.single.complete(
        Err(BondPayWalletRefused(P2pWalletBroadcastUnknown(payment))),
      );
      await paying;
      expect(payments.follows, hasLength(2));
      payments.follows.last.add(
        BondPaymentFollowed(payment, const P2pWalletPaymentBroadcastUnknown()),
      );
      await settle();
      expect(cubit.state.step, isA<BondPayFollowing>());
      await cubit.ask(seen);
      expect(payments.quotes, hasLength(1));
      await cubit.close();
    },
  );

  test(
    'a payment found that moved nothing and is not signed may be tried again; a signed one may not',
    () async {
      final payments = Payments();
      final cubit = payments.cubit()..start();
      final payment = P2pWalletPayment(
        id: 'swap',
        paymentHash: testPaymentHash,
      );
      payments.follows.single.add(
        BondPaymentFollowed(
          payment,
          const P2pWalletPaymentFailed(P2pWalletFunds.notSent),
        ),
      );
      await settle();
      expect(cubit.state.step, isA<BondPayIdle>());
      payments.follows.single.add(
        BondPaymentFollowed(payment, const P2pWalletPaymentSigned()),
      );
      await settle();
      expect(cubit.state.step, isA<BondPayFollowing>());
      await cubit.close();
    },
  );

  test('records that cannot be read: nothing offered', () async {
    final payments = Payments();
    final cubit = payments.cubit()..start();
    payments.follows.single.add(
      const BondPaymentUnreadable(P2pWalletUnavailable()),
    );
    await settle();
    expect(cubit.state.step, isA<BondPayUnreadable>());
    await cubit.ask(seen);
    expect(payments.quotes, isEmpty);
    await cubit.close();
  });

  test(
    'opened again while this process pays the bond: being sent, then followed once it ends; never offered meanwhile',
    () async {
      final payments = Payments();
      final running = Completer<void>();
      payments.running = running.future;
      final cubit = payments.cubit()..start();
      expect(cubit.state.step, isA<BondPaySending>());
      expect(payments.follows, isEmpty);
      await cubit.ask(seen);
      expect(payments.quotes, isEmpty);
      payments.running = null;
      running.complete();
      await settle();
      expect(payments.follows, hasLength(1));
      payments.follows.single.add(
        BondPaymentFollowed(
          P2pWalletPayment(id: 'swap', paymentHash: testPaymentHash),
          const P2pWalletPaymentSent(),
        ),
      );
      await settle();
      expect(cubit.state.step, isA<BondPayFollowing>());
      await cubit.close();
    },
  );

  test(
    'a payment being prepared by this process is being sent; one left by an earlier run may be tried again',
    () async {
      final payments = Payments();
      final cubit = payments.cubit()..start();
      final payment = P2pWalletPayment(
        id: 'swap',
        paymentHash: testPaymentHash,
      );
      final running = Completer<void>();
      payments.running = running.future;
      payments.follows.single.add(
        BondPaymentFollowed(payment, const P2pWalletPaymentPreparing()),
      );
      await settle();
      expect(cubit.state.step, isA<BondPaySending>());
      // That payment ends with nothing sent: followed again, its preparation left behind may be tried again.
      payments.running = null;
      running.complete();
      await settle();
      expect(payments.follows, hasLength(2));
      payments.follows.last.add(
        BondPaymentFollowed(payment, const P2pWalletPaymentPreparing()),
      );
      await settle();
      expect(cubit.state.step, isA<BondPayIdle>());
      await cubit.close();
    },
  );

  test(
    'a payment of the invoice made by the wallet\'s own screens: paid elsewhere, never offered again',
    () async {
      final payments = Payments();
      final cubit = payments.cubit()..start();
      payments.follows.single.add(const BondPaymentNone());
      await settle();
      final asking = cubit.ask(seen);
      payments.quotes.single.complete(Ok(walletQuote()));
      await asking;
      final paying = cubit.confirm();
      payments.pays.single.complete(
        const Err(
          BondPayWalletRefused(
            P2pWalletPaymentExists(progress: P2pWalletPaymentSent()),
          ),
        ),
      );
      await paying;
      expect(cubit.state.step, isA<BondPayPaidElsewhere>());
      await cubit.ask(seen);
      expect(payments.quotes, hasLength(1));
      await cubit.close();
    },
  );

  test('a payment sent for a while says it still waits', () async {
    final payments = Payments();
    final cubit = BondPaymentCubit(
      TradeScreenStatuses.record,
      payments.balance,
      payments.check,
      payments.quote,
      payments.pay,
      payments.follow,
      (record) => null,
      stillWaitingAfter: const Duration(milliseconds: 10),
    )..start();
    payments.follows.single.add(const BondPaymentNone());
    await settle();
    final asking = cubit.ask(seen);
    payments.quotes.single.complete(Ok(walletQuote()));
    await asking;
    unawaited(cubit.confirm());
    expect((cubit.state.step as BondPaySending).slow, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect((cubit.state.step as BondPaySending).slow, isTrue);
    await cubit.close();
  });

  test(
    'a preparation left by an earlier run that ends while a new payment is sent does not offer to pay again',
    () async {
      final payments = Payments();
      final cubit = payments.cubit()..start();
      final earlier = P2pWalletPayment(
        id: 'earlier',
        paymentHash: testPaymentHash,
      );
      payments.follows.single.add(
        BondPaymentFollowed(earlier, const P2pWalletPaymentPreparing()),
      );
      await settle();
      expect(cubit.state.step, isA<BondPayIdle>());
      final asking = cubit.ask(seen);
      payments.quotes.single.complete(Ok(walletQuote()));
      await asking;
      unawaited(cubit.confirm());
      expect(cubit.state.step, isA<BondPaySending>());
      // The earlier follow, if it were still listened to, would say the old order expired with nothing sent.
      if (!payments.follows.single.isClosed) {
        payments.follows.single.add(
          BondPaymentFollowed(
            earlier,
            const P2pWalletPaymentExpired(P2pWalletFunds.notSent),
          ),
        );
      }
      await settle();
      expect(cubit.state.step, isA<BondPaySending>());
      await cubit.confirm();
      expect(payments.pays, hasLength(1));
      await cubit.close();
    },
  );

  test(
    'a payment answered sent stays sent when the follow finds nothing yet',
    () async {
      final payments = Payments();
      final cubit = payments.cubit()..start();
      payments.follows.single.add(const BondPaymentNone());
      await settle();
      final asking = cubit.ask(seen);
      payments.quotes.single.complete(Ok(walletQuote()));
      await asking;
      final paying = cubit.confirm();
      payments.pays.single.complete(
        Ok(P2pWalletPayment(id: 'swap', paymentHash: testPaymentHash)),
      );
      await paying;
      expect(cubit.state.step, isA<BondPayFollowing>());
      payments.follows.last.add(const BondPaymentNone());
      await settle();
      expect(
        cubit.state.step,
        isA<BondPayFollowing>().having(
          (f) => f.progress,
          'progress',
          isA<P2pWalletPaymentSent>(),
        ),
      );
      await cubit.close();
    },
  );

  test(
    'an error of the payment leaves « Sending » for « cannot tell », follows again, and goes on',
    () async {
      final payments = Payments();
      final cubit = payments.cubit()..start();
      payments.follows.single.add(const BondPaymentNone());
      await settle();
      final asking = cubit.ask(seen);
      payments.quotes.single.complete(Ok(walletQuote()));
      await asking;
      final paying = cubit.confirm();
      payments.pays.single.completeError(StateError('a bug'));
      await expectLater(paying, throwsStateError);
      expect(cubit.state.step, isA<BondPayUnreadable>());
      expect(payments.follows, hasLength(2));
      await cubit.close();
    },
  );

  test(
    'a refusal carrying a payment whose follow finds nothing: « cannot tell », a payment may exist',
    () async {
      final payments = Payments();
      final cubit = payments.cubit()..start();
      payments.follows.single.add(const BondPaymentNone());
      await settle();
      final asking = cubit.ask(seen);
      payments.quotes.single.complete(Ok(walletQuote()));
      await asking;
      final paying = cubit.confirm();
      payments.pays.single.complete(
        Err(
          BondPayWalletRefused(
            P2pWalletBroadcastUnknown(
              P2pWalletPayment(id: 'swap', paymentHash: testPaymentHash),
            ),
          ),
        ),
      );
      await paying;
      payments.follows.last.add(const BondPaymentNone());
      await settle();
      expect(
        cubit.state.step,
        isA<BondPayUnreadable>().having(
          (u) => u.paymentMayExist,
          'paymentMayExist',
          isTrue,
        ),
      );
      await cubit.close();
    },
  );

  test('closed while a payment runs: nothing emitted after', () async {
    final payments = Payments();
    final cubit = payments.cubit()..start();
    payments.follows.single.add(const BondPaymentNone());
    await settle();
    final asking = cubit.ask(seen);
    payments.quotes.single.complete(Ok(walletQuote()));
    await asking;
    final paying = cubit.confirm();
    await cubit.close();
    payments.pays.single.complete(
      Ok(P2pWalletPayment(id: 'swap', paymentHash: testPaymentHash)),
    );
    await expectLater(paying, completes);
  });

  group('a maker seller\'s escrow (#188)', () {
    EscrowContract contractOf(P2pWalletQuote quote, {int take = 0}) =>
        EscrowContract(take: take, escrow: quote.total, earlier: const []);

    test(
      'the confirmation states the contract built from the very quote it pays, and « Pay » passes that contract with that quote',
      () async {
        final payments = Payments();
        final read = <P2pWalletQuote>[];
        final cubit = EscrowPaymentCubit(
          TradeScreenStatuses.record,
          payments.balance,
          payments.check,
          payments.quote,
          payments.pay,
          payments.follow,
          (record) => null,
          step: InvoiceStep.escrow,
          contract: (record, walletQuote) async {
            read.add(walletQuote);
            return Ok(contractOf(walletQuote));
          },
        )..start();
        payments.follows.single.add(const BondPaymentNone());
        await settle();
        final asking = cubit.ask(seen);
        final quote = walletQuote();
        payments.quotes.single.complete(Ok(quote));
        await asking;
        final confirming = cubit.state.step;
        if (confirming is! BondPayConfirming) fail('$confirming');
        expect(read, [same(quote)]);
        expect(confirming.contract?.escrow, quote.total);
        // A tap drawn for another confirmation pays nothing.
        await cubit.confirm(
          shown: BondPayConfirming(quote, contract: contractOf(quote)),
        );
        expect(payments.pays, isEmpty);
        unawaited(cubit.confirm(shown: confirming));
        await settle();
        expect(payments.accepted, [same(quote)]);
        expect(payments.contracts, [same(confirming.contract)]);
        await cubit.close();
      },
    );

    test(
      'more out under the payment\'s lock: the confirmation again, for the same quote, with the contract the refusal carries; its « Pay » passes it',
      () async {
        final payments = Payments();
        final cubit = EscrowPaymentCubit(
          TradeScreenStatuses.record,
          payments.balance,
          payments.check,
          payments.quote,
          payments.pay,
          payments.follow,
          (record) => null,
          step: InvoiceStep.escrow,
          contract: (record, walletQuote) async => Ok(contractOf(walletQuote)),
        )..start();
        payments.follows.single.add(const BondPaymentNone());
        await settle();
        final asking = cubit.ask(seen);
        final quote = walletQuote();
        payments.quotes.single.complete(Ok(quote));
        await asking;
        final paying = cubit.confirm();
        final now = EscrowContract(
          take: 0,
          escrow: quote.total,
          earlier: const [
            EarlierEscrow(
              take: 0,
              state: EarlierEscrowCase.kept,
              sats: null,
              progress: P2pWalletPaymentPaid(),
            ),
          ],
        );
        payments.pays.single.complete(Err(BondPayConfirmAgain(now)));
        await paying;
        final again = cubit.state.step;
        if (again is! BondPayConfirming) fail('$again');
        expect(again.again, isTrue);
        expect(again.walletQuote, same(quote));
        expect(again.contract, same(now));
        unawaited(cubit.confirm(shown: again));
        await settle();
        expect(payments.contracts, [isNotNull, same(now)]);
        expect(payments.accepted, [same(quote), same(quote)]);
        await cubit.close();
      },
    );

    test(
      'a contract for another take than the one shown: the confirmation said stale, at once and when it is shown again (functional review of #188, R3)',
      () async {
        final payments = Payments();
        final cubit = EscrowPaymentCubit(
          TradeScreenStatuses.record,
          payments.balance,
          payments.check,
          payments.quote,
          payments.pay,
          payments.follow,
          (record) => null,
          step: InvoiceStep.escrow,
          // The order read taken again while the quote was asked: the contract of take 1, the screen still at take 0.
          contract: (record, walletQuote) async =>
              Ok(contractOf(walletQuote, take: 1)),
        )..start();
        payments.follows.single.add(const BondPaymentNone());
        await settle();
        final asking = cubit.ask(seen);
        final quote = walletQuote();
        payments.quotes.single.complete(Ok(quote));
        await asking;
        final confirming = cubit.state.step;
        if (confirming is! BondPayConfirming) fail('$confirming');
        expect(confirming.stale, isTrue);
        // Shown again for a contract of another take: stale too.
        final paying = cubit.confirm(shown: confirming);
        payments.pays.single.complete(
          Err(BondPayConfirmAgain(contractOf(quote, take: 2))),
        );
        await paying;
        final again = cubit.state.step;
        if (again is! BondPayConfirming) fail('$again');
        expect(again.again, isTrue);
        expect(again.stale, isTrue);
        await cubit.close();
      },
    );

    test(
      '« Retry » on a stale confirmation keeps it stale: never payable from it (security review of #188, M17)',
      () async {
        final payments = Payments();
        var reads = 0;
        final cubit = EscrowPaymentCubit(
          TradeScreenStatuses.record,
          payments.balance,
          payments.check,
          payments.quote,
          payments.pay,
          payments.follow,
          (record) => null,
          step: InvoiceStep.escrow,
          contract: (record, walletQuote) async =>
              Ok(contractOf(walletQuote, take: 1)),
          rate: (record, walletQuote) async {
            reads += 1;
            return Ok(unverifiedRate);
          },
        )..start();
        payments.follows.single.add(const BondPaymentNone());
        await settle();
        final asking = cubit.ask(seen);
        payments.quotes.single.complete(Ok(walletQuote()));
        await asking;
        final before = cubit.state.step;
        if (before is! BondPayConfirming) fail('$before');
        expect(before.stale, isTrue);
        await cubit.retryRate();
        expect(reads, 2);
        final after = cubit.state.step;
        if (after is! BondPayConfirming) fail('$after');
        expect(after.stale, isTrue);
        await cubit.close();
      },
    );
  });

  test(
    'a trade taken over whose first follow found nothing, and whose check finds a payment of the invoice the wallet now holds (#359, PR B; security review of PR 363, R5): the refusal that carries the payment becomes a follow, never « Pay with this wallet » beside the other wallet open; a payment that may have left, or left signed, is followed; one that moved nothing leaves the panel idle',
    () async {
      const payment = P2pWalletPayment(id: 'swap-race', paymentHash: 'aa');
      for (final (progress, offered) in [
        (const P2pWalletPaymentPending() as P2pWalletPaymentProgress, false),
        (const P2pWalletPaymentSigned(), false),
        (const P2pWalletPaymentFailed(P2pWalletFunds.notSent), true),
      ]) {
        final reason = '$progress';
        final payments = Payments()
          ..offer = Err(
            BondPayWalletRefused(
              P2pWalletPaymentExists(progress: progress, payment: payment),
            ),
          );
        final cubit = payments.cubit()..start();
        // The follow at the start: nothing in the records, nor in the wallet's, yet.
        payments.follows.single.add(const BondPaymentNone());
        await settle();
        expect(cubit.state.step, isA<BondPayIdle>(), reason: reason);
        await cubit.offerFor(seen);
        await settle();
        // Followed again, never left idle with the refusal shown.
        expect(payments.follows, hasLength(2), reason: reason);
        expect(cubit.state.step, isA<BondPayLooking>(), reason: reason);
        payments.follows.last.add(BondPaymentFollowed(payment, progress));
        await settle();
        expect(
          cubit.state.step,
          offered ? isA<BondPayIdle>() : isA<BondPayFollowing>(),
          reason: reason,
        );
        expect(payments.quotes, isEmpty, reason: reason);
        await cubit.close();
      }
    },
  );
}
