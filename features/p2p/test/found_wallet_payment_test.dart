import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/public/p2p_wallet_port.dart';
import 'package:p2p/src/domain/trade/bolt11.dart';
import 'package:p2p/src/domain/trade/trade_answer.dart';
import 'package:p2p/src/domain/trade/trade_status.dart';
import 'package:p2p/src/domain/trade/trade_terms.dart';
import 'package:p2p/src/domain/trade/trade_warning.dart';
import 'package:p2p/src/domain/trade/wallet_payment.dart';
import 'package:p2p/src/domain/trade/wallet_rate_check.dart';
import 'package:p2p/src/testing/bolt11_test_invoice.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart' show FiatAmount;

import 'support/maker_orders.dart' show makerOrderJson;
import 'support/trade_orders.dart';

/// The wallet's gate for a trade found again and taken over (#359, PR B, decided on 2026-12-03): `walletPaymentFor` lets the unknown history alone through, for found terms only, for the invoice's own amount; any other warning beside it still refuses; a trade taken here whose history is unknown (« already taken by this robot ») keeps its refusal; nothing changes without the terms. And the comparison with the Bull price that the card of such a trade shows, with the figures of its first read.
void main() {
  late Bolt11TestDecoder decoder;
  late Bolt11Reader reader;
  late TradeTerms<TakenSide> takenSeller;

  setUpAll(() async {
    takenSeller = await tradeTerms(role: TradeRole.seller);
  });

  setUp(() {
    decoder = Bolt11TestDecoder();
    reader = Bolt11Reader(decoder);
  });

  /// The found terms of the read of [json], at [tradeNow].
  Future<TradeTerms<FoundSide>> foundOf(Map<String, Object?> json) async =>
      switch (TradeTerms.found(await readOrder(json), readAt: tradeNow)) {
        Ok(:final value) => value,
        Err(:final failure) => fail('$failure'),
      };

  /// The first status of a take-over of [terms] read as [json], with [invoices] readable.
  Future<TradeStatus> firstRead(
    TradeTerms terms,
    Map<String, Object?> json, {
    List<Bolt11TestInvoice> invoices = const [],
    TradeStatus? previous,
  }) async {
    invoices.forEach(decoder.add);
    return TradeStatus.from(
      previous:
          previous ??
          TradeStatus.beforeFirstRead(TradeTrail.recovered(terms, tradeNow)),
      answer: TradeOrderRead(await readOrder(json)),
      terms: terms,
      now: tradeNow,
      reader: reader,
    );
  }

  WalletPaymentDecision decide(
    TradeStatus status,
    InvoiceStep step, {
    TradeTerms? terms,
    Sats? accepted,
  }) => walletPaymentFor(
    accepted: accepted ?? Sats.fromInt(1 << 40),
    status: status,
    step: step,
    now: tradeNow,
    terms: terms,
  );

  test(
    'a seller\'s escrow at 6 and a bond at 3 of found terms: offered with the unknown history alone, for the invoice\'s own amount; without the terms, never',
    () async {
      final escrow = escrowInvoice();
      final sellerJson = orderJson(6, role: TradeRole.seller, escrow: escrow);
      final seller = await foundOf(sellerJson);
      final six = await firstRead(seller, sellerJson, invoices: [escrow]);
      expect(six.warnings, [isA<TradeHistoryUnknown>()]);
      final offered = decide(
        six,
        InvoiceStep.escrow,
        terms: seller,
        accepted: escrow.facts.amount,
      );
      expect(offered, isA<WalletPaymentOffered>());
      expect(
        (offered as WalletPaymentOffered).walletInvoice.amount,
        escrow.facts.amount,
      );
      expect(decide(six, InvoiceStep.escrow), isA<WalletPaymentRefused>());
      // One sat less accepted than the invoice asks: refused, as for any trade.
      expect(
        decide(
          six,
          InvoiceStep.escrow,
          terms: seller,
          accepted: Sats(escrow.facts.amount.value - BigInt.one),
        ),
        isA<WalletPaymentRefused>(),
      );
      final bond = bondInvoice();
      final buyerJson = orderJson(3, bond: bond);
      final buyer = await foundOf(buyerJson);
      final three = await firstRead(buyer, buyerJson, invoices: [bond]);
      expect(
        decide(three, InvoiceStep.bond, terms: buyer),
        isA<WalletPaymentOffered>(),
      );
      expect(decide(three, InvoiceStep.bond), isA<WalletPaymentRefused>());
    },
  );

  test(
    'a taker\'s terms whose history is unknown (« already taken by this robot »): still refused, with or without the terms',
    () async {
      final escrow = escrowInvoice();
      final json = orderJson(6, role: TradeRole.seller, escrow: escrow);
      final six = await firstRead(takenSeller, json, invoices: [escrow]);
      expect(six.has<TradeHistoryUnknown>(), isTrue);
      expect(
        decide(six, InvoiceStep.escrow, terms: takenSeller),
        isA<WalletPaymentRefused>(),
      );
      expect(decide(six, InvoiceStep.escrow), isA<WalletPaymentRefused>());
    },
  );

  test(
    'a buyer taken over at 6: no escrow invoice in its status, the collateral never offered to it; a read that would give it one is refused by the package (functional review of PR 363, R2)',
    () async {
      final escrow = escrowInvoice();
      // A coordinator that cheats, an escrow invoice in a buyer's answer: the package refuses the read itself.
      await expectLater(
        readOrder(
          orderJson(
            6,
            changes: {
              'escrow_invoice': escrow.text,
              'escrow_satoshis': escrow.facts.amount.value.toInt(),
            },
          ),
        ),
        throwsA(isA<StateError>()),
      );
      final json = orderJson(6);
      final buyer = await foundOf(json);
      expect(buyer.role, TradeRole.buyer);
      final six = await firstRead(buyer, json);
      expect(switch (six.invoice) {
        CheckedInvoice(:final step) => step,
        _ => null,
      }, isNot(InvoiceStep.escrow));
      for (final step in InvoiceStep.values) {
        expect(
          decide(six, step, terms: buyer, accepted: escrow.facts.amount),
          isA<WalletPaymentRefused>(),
          reason: '$step',
        );
      }
    },
  );

  test(
    'a trade taken over after a breach: a clean read beside the unknown history still carries the breach, and the wallet stays refused (security review of PR 363, R2)',
    () async {
      final escrow = escrowInvoice();
      final json = orderJson(6, role: TradeRole.seller, escrow: escrow);
      final seller = await foundOf(json);
      final first = await firstRead(seller, json, invoices: [escrow]);
      // Another invoice for the step: refused as a breach.
      final other = escrowInvoice(seed: 43);
      final breached = await firstRead(
        seller,
        orderJson(6, role: TradeRole.seller, escrow: other),
        invoices: [other],
        previous: first,
      );
      // The first invoice again: a read with nothing wrong of its own.
      final clean = await firstRead(seller, json, previous: breached);
      expect(clean.has<CoordinatorInconsistent>(), isTrue);
      expect(clean.has<TradeHistoryUnknown>(), isTrue);
      expect(
        decide(
          clean,
          InvoiceStep.escrow,
          terms: seller,
          accepted: escrow.facts.amount,
        ),
        isA<WalletPaymentRefused>(),
      );
    },
  );

  test(
    'the comparison with the Bull price of a trade taken over: the first read\'s amount and premium, within the threshold quiet, beyond it red, never a refusal; nothing for an order priced in sats',
    () async {
      final seller = await foundOf(orderJson(6, role: TradeRole.seller));
      // 100 EUR at +2 % at the wallet's 91,711 EUR/BTC: 106,900 sats expected, rounded down.
      final wallet = P2pWalletRateRead(91711);
      final fair = WalletRateCheck.ofFoundEscrow(
        seller,
        asked: Sats.fromInt(106900),
        wallet: wallet,
      );
      expect(fair, isA<WalletRateCompared>());
      expect((fair as WalletRateCompared).expected, Sats.fromInt(106900));
      expect(fair.warns, isFalse);
      final high = WalletRateCheck.ofFoundEscrow(
        seller,
        asked: Sats.fromInt(120000),
        wallet: wallet,
      );
      expect((high as WalletRateCompared).warns, isTrue);
      // The bond: the bond size of the read, 3 % of the same sats.
      final buyer = await foundOf(orderJson(3, bond: bondInvoice()));
      final bond = WalletRateCheck.ofFoundBond(
        buyer,
        asked: Sats.fromInt(3207),
        wallet: wallet,
      );
      expect((bond as WalletRateCompared).expected, Sats.fromInt(3207));
      expect(bond.warns, isFalse);
      expect(
        WalletRateCheck.ofFoundBond(
          buyer,
          asked: Sats.fromInt(3600),
          wallet: wallet,
        )?.warns,
        isTrue,
      );
      // The price not read: unverified, said as such; never a refusal here.
      expect(
        WalletRateCheck.ofFoundEscrow(
          seller,
          asked: Sats.fromInt(106900),
          wallet: const P2pWalletRateUnavailable(),
        ),
        isA<WalletRateUnverified>(),
      );
      // An order priced in sats: a participant's read of it carries no premium, nothing compared.
      final explicit = await foundOf(
        orderJson(
          6,
          role: TradeRole.seller,
          changes: {'is_explicit': true, 'satoshis': 106900, 'premium': null},
        ),
      );
      expect(explicit.readPremium, isNull);
      expect(
        WalletRateCheck.ofFoundEscrow(
          explicit,
          asked: Sats.fromInt(106900),
          wallet: wallet,
        ),
        isNull,
      );
    },
  );

  test(
    'the comparison of a maker taken over (#359, last pull request): its bond against the bond of the order\'s largest amount, as for an order made here; its collateral against the sats of the contract\'s amount given, never the range\'s largest',
    () async {
      final range = switch (TradeTerms.found(
        await readOrder(
          makerOrderJson(1, role: TradeRole.seller, range: true),
        ),
        readAt: tradeNow,
      )) {
        Ok(:final value) => value,
        Err(:final failure) => fail('$failure'),
      };
      expect(range.isMaker, isTrue);
      expect(range.amount.value, 200);
      final wallet = P2pWalletRateRead(91711);
      // 200 EUR at +2 % at the wallet's 91,711 EUR/BTC: 213,800 sats; its bond of 3 %, 6,414.
      final bond = WalletRateCheck.ofFoundBond(
        range,
        asked: Sats.fromInt(6414),
        wallet: wallet,
      );
      expect((bond as WalletRateCompared).expected, Sats.fromInt(6414));
      expect(bond.warns, isFalse);
      // A contract of 100 EUR: 106,900 sats expected; asked 120,000, it warns, which the range's largest would hide.
      final contract = WalletRateCheck.ofFoundEscrow(
        range,
        asked: Sats.fromInt(120000),
        wallet: wallet,
        amount: FiatAmount.tryCreate(100),
      );
      expect((contract as WalletRateCompared).expected, Sats.fromInt(106900));
      expect(contract.warns, isTrue);
      final largest = WalletRateCheck.ofFoundEscrow(
        range,
        asked: Sats.fromInt(120000),
        wallet: wallet,
      );
      expect((largest as WalletRateCompared).warns, isFalse);
    },
  );

  test(
    'found terms with any other warning beside the unknown history: refused, each one',
    () async {
      final escrow = escrowInvoice();
      final json = orderJson(6, role: TradeRole.seller, escrow: escrow);
      final seller = await foundOf(json);
      Future<void> refused(
        Map<String, Object?> read,
        String reason, {
        List<Bolt11TestInvoice> invoices = const [],
        TradeStatus? previous,
      }) async {
        final status = await firstRead(
          seller,
          read,
          invoices: invoices,
          previous: previous,
        );
        expect(
          status.warnings.whereType<TradeHistoryUnknown>(),
          hasLength(1),
          reason: reason,
        );
        expect(
          status.warnings.length > 1 ||
              switch (status.invoice) {
                CheckedInvoice(:final warnings) => warnings.length > 1,
                _ => true,
              },
          isTrue,
          reason: reason,
        );
        expect(
          decide(status, InvoiceStep.escrow, terms: seller),
          isA<WalletPaymentRefused>(),
          reason: reason,
        );
      }

      // The escrow not the trade's sats.
      final wrong = escrowInvoice(sats: 200000, seed: 40);
      await refused(
        orderJson(6, role: TradeRole.seller, escrow: wrong),
        'escrow amount',
        invoices: [wrong],
      );
      // Other terms than the first read's.
      await refused(
        orderJson(
          6,
          role: TradeRole.seller,
          escrow: escrow,
          changes: {'premium': '5.00'},
        ),
        'terms changed',
        invoices: [escrow],
      );
      // The invoice expires within the margin.
      final short = Bolt11TestInvoice(
        network: Bolt11Network.mainnet,
        sats: escrowOf(bookSats),
        seed: 41,
        createdAt: tradeNow.subtract(const Duration(minutes: 1)),
        expiry: const Duration(seconds: 90),
        description: "temple - Escrow amount for 'Order 42'",
      );
      await refused(
        orderJson(6, role: TradeRole.seller, escrow: short),
        'expiring',
        invoices: [short],
      );
      // Another invoice for the step after the first one was pinned.
      final first = await firstRead(seller, json, invoices: [escrow]);
      final other = escrowInvoice(seed: 42);
      await refused(
        orderJson(6, role: TradeRole.seller, escrow: other),
        'invoice replaced',
        invoices: [other],
        previous: first,
      );
    },
  );
}
