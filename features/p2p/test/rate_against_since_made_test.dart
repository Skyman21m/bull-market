import 'package:p2p/p2p.dart';
import 'package:p2p/src/domain/trade/trade_terms.dart';
import 'package:p2p/src/domain/trade/trade_tolerances.dart';
import 'package:robosats/robosats.dart';
import 'package:test/test.dart';

import 'support/fakes.dart' show coordinator;

/// For a currency the Bull wallet does not price, an order made here (#237, the owner's decision of 2026-11-20; design note `docs/design/phase-3-making-an-order.md` § 3.3 bis): the contract's sats fixed at the take against its amount's sats at the rate of the creation, said only beyond the owner's threshold against the maker, both sides.
///
/// Every figure is computed by hand: 100 GBP at 50,000 GBP/BTC and a premium of 0 are 200,000 sats exactly; 10 % of them is 20,000.
void main() {
  T some<T>(T? value) => value ?? (throw StateError('missing'));

  /// The terms of a make of 100 GBP (or the range 50 to [max]) at [premium] %, bought (or [sell] sold), made at the coordinator's [createdPrice], the create form having shown [shownPrice] (#282; none for terms made before schema 16).
  MakerTerms terms({
    bool sell = false,
    double premium = 0,
    double createdPrice = 50000,
    double? shownPrice,
    double? max,
  }) {
    final request = some(
      MakeOrderRequest.tryCreate(
        type: sell ? OrderType.sell : OrderType.buy,
        currency: some(RobosatsCurrency.fromCode('GBP')),
        amount: max == null
            ? FixedOrderAmount(some(FiatAmount.tryCreate(100)))
            : some(
                RangeOrderAmount.tryCreate(
                  some(FiatAmount.tryCreate(50)),
                  some(FiatAmount.tryCreate(max)),
                ),
              ),
        paymentMethod: 'Revolut',
        premium: some(Premium.tryCreate(premium)),
        publicDuration: const Duration(seconds: 86340),
        escrowDuration: const Duration(seconds: 10800),
        bondSize: some(BondSize.tryCreate(3)),
      ),
    );
    return switch (MakerTerms.create(
      network: RobosatsNetwork.mainnet,
      coordinator: coordinator('temple'),
      request: request,
      createdPrice: createdPrice,
      makerFee: 0.00025,
      shownPrice: shownPrice,
    )) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    };
  }

  /// The gap against a maker of [role] when the take fixed [sats] sats for 100 GBP (or [range] of a range).
  BigInt? against(
    MakerTerms maker,
    TradeRole role,
    int sats, {
    double? range,
  }) => some(
    maker.rateGap(
      rangeAmount: range == null ? null : FiatAmount.tryCreate(range),
      tradeSatoshis: Sats.fromInt(sats),
    ),
  ).againstFor(role);

  test('the threshold is the owner\'s one, 10 %', () {
    expect(TradeTolerances.walletRateGap, 0.10);
  });

  group('a maker buyer: fewer sats is against it', () {
    final maker = terms();
    test(
      'taken at 56,000 GBP/BTC, 178,571 sats: 10.7145 % fewer, said 10.72',
      () {
        expect(against(maker, TradeRole.buyer, 178571), BigInt.from(1072));
      },
    );
    test('179,999 sats, just beyond: 10.0005 %, said 10.01, never 10.00', () {
      expect(against(maker, TradeRole.buyer, 179999), BigInt.from(1001));
    });
    test('180,000 sats, exactly 10 % fewer: nothing', () {
      expect(against(maker, TradeRole.buyer, 180000), isNull);
    });
    test('taken at 55,500, 180,180 sats, 9.91 % fewer: nothing', () {
      expect(against(maker, TradeRole.buyer, 180180), isNull);
    });
    test('200,000 sats, the very rate: nothing', () {
      expect(against(maker, TradeRole.buyer, 200000), isNull);
    });
    test('taken at 45,000, 222,222 sats, more for the buyer: nothing', () {
      expect(against(maker, TradeRole.buyer, 222222), isNull);
    });
    test('a hundred times more sats, in its favour: nothing', () {
      expect(against(maker, TradeRole.buyer, 20000000), isNull);
    });
  });

  group('a maker seller: more sats to lock is against it', () {
    final maker = terms(sell: true);
    test(
      'taken at 45,000 GBP/BTC, 222,222 sats: 11.111 % more, said 11.12',
      () {
        expect(against(maker, TradeRole.seller, 222222), BigInt.from(1112));
      },
    );
    test('220,001 sats, just beyond: 10.0005 %, said 10.01', () {
      expect(against(maker, TradeRole.seller, 220001), BigInt.from(1001));
    });
    test('220,000 sats, exactly 10 % more: nothing', () {
      expect(against(maker, TradeRole.seller, 220000), isNull);
    });
    test('taken at 45,500, 219,780 sats, 9.89 % more: nothing', () {
      expect(against(maker, TradeRole.seller, 219780), isNull);
    });
    test('taken at 56,000, 178,571 sats, fewer to lock: nothing', () {
      expect(against(maker, TradeRole.seller, 178571), isNull);
    });
  });

  test(
    'the premium of the creation counts: at +5 % the creation\'s rate is 52,500, 190,476.19… sats; 171,428 sats is just beyond 10 % fewer (10.0002 %, said 10.01), 171,429 just within',
    () {
      final maker = terms(premium: 5);
      expect(against(maker, TradeRole.buyer, 171428), BigInt.from(1001));
      expect(against(maker, TradeRole.buyer, 171429), isNull);
    },
  );

  test(
    'a range: the amount its take chose, 120 GBP of 50 to 200, 240,000 sats at the creation\'s rate; 215,999 sats is against a buyer, 216,000 not',
    () {
      final maker = terms(max: 200);
      expect(
        against(maker, TradeRole.buyer, 215999, range: 120),
        BigInt.from(1001),
      );
      expect(against(maker, TradeRole.buyer, 216000, range: 120), isNull);
    },
  );

  group(
    '#282 (decided on 2026-12-10, option 2): measured from the price the create form showed, the bond still from the price read at the make',
    () {
      test(
        'a buyer: shown 48,000 (208,333.33… sats), read again 50,000 (200,000): 185,185 sats are 11.112 % fewer than seen, said 11.12; 7.41 % from the price read again, which said nothing before',
        () {
          expect(
            against(terms(shownPrice: 48000), TradeRole.buyer, 185185),
            BigInt.from(1112),
          );
          expect(against(terms(), TradeRole.buyer, 185185), isNull);
        },
      );

      test(
        'a buyer: shown 52,000 (192,307.69… sats): 178,571 sats are 7.14 % fewer than seen, nothing, where the price read again (50,000) says 10.72; the threshold at the price seen, 173,076.92… sats: 173,076 warns, 173,077 not',
        () {
          final seen = terms(shownPrice: 52000);
          expect(against(seen, TradeRole.buyer, 178571), isNull);
          expect(against(terms(), TradeRole.buyer, 178571), BigInt.from(1072));
          expect(against(seen, TradeRole.buyer, 173076), BigInt.from(1001));
          expect(against(seen, TradeRole.buyer, 173077), isNull);
        },
      );

      test(
        'a seller: shown 52,000, 215,053 sats to lock are 11.83 % more than seen; 7.53 % from 50,000, nothing; the threshold at the price seen, 211,538.46… sats: 211,539 warns, 211,538 not',
        () {
          final seen = terms(sell: true, shownPrice: 52000);
          expect(against(seen, TradeRole.seller, 215053), BigInt.from(1183));
          expect(against(terms(sell: true), TradeRole.seller, 215053), isNull);
          expect(against(seen, TradeRole.seller, 211539), BigInt.from(1001));
          expect(against(seen, TradeRole.seller, 211538), isNull);
        },
      );

      test(
        'the premium of the creation counts at the price seen too: at +5 % and shown 50,000 while read again 40,000, 171,428 sats are just beyond 10 % fewer, 171,429 just within (as at a creation of 50,000)',
        () {
          final seen = terms(
            premium: 5,
            createdPrice: 40000,
            shownPrice: 50000,
          );
          expect(against(seen, TradeRole.buyer, 171428), BigInt.from(1001));
          expect(against(seen, TradeRole.buyer, 171429), isNull);
        },
      );

      test(
        'terms made before schema 16 (no price shown kept): exactly the gap of the price of the creation, as before',
        () {
          final old = terms();
          expect(old.shownPrice, isNull);
          for (final sats in [178571, 179999, 180000, 200000, 222222]) {
            expect(
              against(old, TradeRole.buyer, sats),
              against(terms(shownPrice: 50000), TradeRole.buyer, sats),
              reason: '$sats',
            );
          }
          expect(against(old, TradeRole.buyer, 178571), BigInt.from(1072));
        },
      );

      test(
        'the bond, its ceiling, its check and the line\'s own figures stay those of the price read again: a price shown changes none of them',
        () {
          final seen = terms(shownPrice: 48000);
          final read = terms();
          expect(seen.expectedBond, read.expectedBond);
          expect(seen.bondCeiling, read.bondCeiling);
          expect(seen.createdRate, read.createdRate);
          for (final bond in [5880, 6000, 6121, 6122, 6250]) {
            expect(
              seen.bondAgrees(Sats.fromInt(bond)),
              read.bondAgrees(Sats.fromInt(bond)),
              reason: '$bond',
            );
          }
          final gapSeen = some(
            seen.rateGap(
              rangeAmount: null,
              tradeSatoshis: Sats.fromInt(185185),
            ),
          );
          final gapRead = some(
            read.rateGap(
              rangeAmount: null,
              tradeSatoshis: Sats.fromInt(185185),
            ),
          );
          expect(gapSeen.createdRate, gapRead.createdRate);
          expect(gapSeen.percent, gapRead.percent);
          expect(gapSeen, isNot(gapRead));
        },
      );

      test(
        'a price shown that the terms would not take as a price is refused, as the price read again is; the record keeps the price shown, and restores it',
        () {
          for (final shown in [double.nan, double.infinity, 0.0, -1.0, 1e15]) {
            expect(
              MakerTerms.create(
                network: RobosatsNetwork.mainnet,
                coordinator: coordinator('temple'),
                request: terms().request,
                createdPrice: 50000,
                makerFee: 0.00025,
                shownPrice: shown,
              ),
              isA<Err<MakerTerms, MakerTermsRefusal>>(),
              reason: '$shown',
            );
          }
          final seen = terms(shownPrice: 48000);
          expect(seen.record.shownPrice, 48000);
          expect(terms().record.shownPrice, isNull);
          expect(switch (MakerTerms.restore(seen.record)) {
            Ok(:final value) => value.shownPrice,
            Err() => -1,
          }, 48000);
          expect(switch (MakerTerms.restore(terms().record)) {
            Ok(:final value) => value.shownPrice,
            Err() => -1,
          }, isNull);
        },
      );
    },
  );

  test('a figure never says an amount nor a rate', () {
    final gap = some(
      terms().rateGap(rangeAmount: null, tradeSatoshis: Sats.fromInt(178571)),
    );
    expect(gap.toString(), 'TradeRateGap');
  });

  group(
    'equality (#283): the two sats [TradeRateGap.againstFor] compares are part of a gap',
    () {
      final ranged = terms(max: 200);

      /// The gap of the contract of [range] GBP of the range 50 to 200 (or the order's 100 GBP) taken for [sats] sats.
      TradeRateGap gapOf(MakerTerms maker, int sats, {double? range}) => some(
        maker.rateGap(
          rangeAmount: range == null ? null : FiatAmount.tryCreate(range),
          tradeSatoshis: Sats.fromInt(sats),
        ),
      );

      void expectSameDoubles(TradeRateGap one, TradeRateGap other) {
        expect(one.fixedRate, other.fixedRate);
        expect(one.createdRate, other.createdRate);
        expect(one.percent, other.percent);
      }

      test('the same contract and sats: equal, the same hash', () {
        final one = gapOf(ranged, 200000, range: 100);
        final other = gapOf(ranged, 200000, range: 100);
        expect(one, other);
        expect(one.hashCode, other.hashCode);
      });

      test(
        '100 GBP for 200,000 sats and 200 GBP for 400,000: the same three figures in doubles, another gap (both sats differ)',
        () {
          final one = gapOf(ranged, 200000, range: 100);
          final other = gapOf(ranged, 400000, range: 200);
          expectSameDoubles(one, other);
          expect(one, isNot(other));
        },
      );

      test(
        'the contract\'s sats alone differ (2^60 and 2^60 + 1 sats, the same doubles): another gap',
        () {
          final one = gapOf(terms(), 1 << 60);
          final other = gapOf(terms(), (1 << 60) + 1);
          expectSameDoubles(one, other);
          expect(one, isNot(other));
        },
      );

      test(
        'the sats at the rate of the creation alone differ (100 GBP and the next double above it, the same 9,999,999,000 sats, the same doubles): another gap',
        () {
          const next = 100.0 + 1.4210854715202004e-14;
          expect(next, greaterThan(100.0));
          final one = gapOf(ranged, 9999999000, range: 100);
          final other = gapOf(ranged, 9999999000, range: next);
          expectSameDoubles(one, other);
          expect(one, isNot(other));
        },
      );
    },
  );
}
