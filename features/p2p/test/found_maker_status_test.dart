import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/src/domain/trade/bolt11.dart';
import 'package:p2p/src/domain/trade/trade_answer.dart';
import 'package:p2p/src/domain/trade/trade_edges.dart';
import 'package:p2p/src/domain/trade/trade_status.dart';
import 'package:p2p/src/domain/trade/trade_storable.dart';
import 'package:p2p/src/domain/trade/trade_terms.dart';
import 'package:p2p/src/domain/trade/trade_warning.dart';
import 'package:p2p/src/domain/trade/wallet_payment.dart';
import 'package:p2p/src/testing/bolt11_test_invoice.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';

import 'support/maker_orders.dart';
import 'support/trade_orders.dart';

/// A trade found again whose robot made the order, in the state machine (#359, its third pull request's first part): its found terms, a maker's ([TradeTerms.found] of a read where the robot is the maker, nothing fabricated, no `MakerTerms`), followed along a maker's positions, edges and contracts as an order made here, with none of the checks that need what its maker asked; the wallet closed to it. Nothing here is reachable by the user yet: no take-over of a maker is written (`RecoverTradeUsecase`).
void main() {
  const b = TradeRole.buyer;
  const s = TradeRole.seller;
  late Bolt11TestDecoder decoder;
  late Bolt11Reader reader;

  setUp(() {
    decoder = Bolt11TestDecoder();
    reader = Bolt11Reader(decoder);
  });

  /// The maker's read of [status], as `maker_contracts_test.dart` plays it.
  Future<TradeAnswer> made(
    int status, {
    TradeRole role = b,
    bool range = false,
    int last = makerSats,
    RobotIdentity? taker,
    DateTime? deadline,
    double taken = 120,
    Bolt11TestInvoice? bond,
    Bolt11TestInvoice? escrow,
    int take = 0,
    Map<String, Object?> changes = const {},
  }) async {
    final bondInvoice = bond ?? makerBondInvoice();
    final escrowInvoice =
        escrow ?? makerEscrowInvoice(take: take, sats: makerEscrowOf(last));
    decoder
      ..add(bondInvoice)
      ..add(escrowInvoice);
    return readAnswer(
      makerOrderJson(
        status,
        role: role,
        range: range,
        last: last,
        taker: taker,
        deadline: deadline,
        taken: taken,
        bond: bondInvoice,
        escrow: escrowInvoice,
        changes: changes,
      ),
    );
  }

  /// The found terms of the maker's read of [status], at [tradeNow]: what the first read of a take-over gives.
  Future<TradeTerms<FoundSide>> foundOf(
    TradeRole role, {
    bool range = false,
    int status = 1,
  }) async => switch (TradeTerms.found(
    await readOrder(makerOrderJson(status, role: role, range: range)),
    readAt: tradeNow,
  )) {
    Ok(:final value) => value,
    Err(:final failure) => fail('$failure'),
  };

  TradeStatus next(
    TradeStatus previous,
    TradeAnswer answer,
    TradeTerms terms,
  ) => TradeStatus.from(
    previous: previous,
    answer: answer,
    terms: terms,
    now: tradeNow,
    reader: reader,
  );

  /// The first status of a take-over of [terms]: [answer] over a trail whose history is unknown.
  TradeStatus firstRead(TradeTerms<FoundSide> terms, TradeAnswer answer) =>
      next(
        TradeStatus.beforeFirstRead(TradeTrail.recovered(terms, tradeNow)),
        answer,
        terms,
      );

  CheckedInvoice checkedOf(TradeStatus status) => switch (status.invoice) {
    final CheckedInvoice invoice => invoice,
    final other => fail('expected a checked invoice, got $other'),
  };

  List<Type> typesOf(Iterable<TradeWarning> warnings) => [
    for (final warning in warnings) warning.runtimeType,
  ];

  group('the found terms of a maker', () {
    test(
      'a read where the robot is the maker gives a maker\'s found terms: its role of a maker, the fixed amount or the range, the read\'s premium, a record of the side `maker`; never a maker\'s terms of an order made here, never a ceiling; a taker\'s read keeps its terms',
      () async {
        for (final role in [b, s]) {
          for (final range in [false, true]) {
            final label = '$role, range $range';
            final terms = await foundOf(role, range: range);
            expect(terms, isA<TradeTerms<FoundSide>>(), reason: label);
            expect(terms, isNot(isA<TradeTerms<MadeSide>>()), reason: label);
            expect(terms.isMaker, isTrue, reason: label);
            expect(terms.role, role, reason: label);
            expect(
              terms.type,
              role == b ? OrderType.buy : OrderType.sell,
              reason: label,
            );
            expect(terms.readPremium?.percent, 2, reason: label);
            final amount = terms.side.makerAmount;
            if (range) {
              expect(amount, isA<RangeOrderAmount>(), reason: label);
              expect(amount?.min.value, 50, reason: label);
              expect(amount?.max.value, 200, reason: label);
            } else {
              expect(amount, isA<FixedOrderAmount>(), reason: label);
              expect(amount?.max.value, 100, reason: label);
            }
            final record = terms.record;
            expect(record.side, FoundTermsRecord.makerSide, reason: label);
            expect(record.isRange, range, reason: label);
            expect(record.amount, range ? 200 : 100, reason: label);
            expect(record.minAmount, range ? 50 : null, reason: label);
            expect(
              TradeTerms.restoreFound(record),
              isA<Ok<TradeTerms<FoundSide>, TradeRecordRefusal>>().having(
                (ok) => ok.value,
                'terms',
                terms,
              ),
              reason: label,
            );
            expect(() => terms.bondCeiling, throwsStateError, reason: label);
            expect(() => terms.expectedBond, throwsStateError, reason: label);
          }
        }
        // A taker's read, at any status the take-over reads it: a taker's found terms, as since #354.
        final taker = switch (TradeTerms.found(
          await readOrder(orderJson(9, role: s)),
          readAt: tradeNow,
        )) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        expect(taker.isMaker, isFalse);
        expect(taker.side.makerAmount, isNull);
        expect(taker.record.side, FoundTermsRecord.takerSide);
        expect(taker.record.minAmount, isNull);
      },
    );

    test(
      'restored only as written: a side listed, the role its side implies, a range\'s smallest amount for a maker\'s range only, never above its largest',
      () async {
        final maker = (await foundOf(s, range: true)).record;
        FoundTermsRecord edited({
          String? side,
          String? role,
          double? minAmount,
          bool clearMin = false,
          bool? isRange,
          double? amount,
          int? type,
        }) => FoundTermsRecord(
          version: maker.version,
          network: maker.network,
          coordinatorAlias: maker.coordinatorAlias,
          orderId: maker.orderId,
          role: role ?? maker.role,
          side: side ?? maker.side,
          type: type ?? maker.type,
          currencyId: maker.currencyId,
          amount: amount ?? maker.amount,
          isRange: isRange ?? maker.isRange,
          minAmount: clearMin ? null : minAmount ?? maker.minAmount,
          premiumPercent: maker.premiumPercent,
          explicitSatoshis: maker.explicitSatoshis,
          bondSizePercent: maker.bondSizePercent,
          escrowSeconds: maker.escrowSeconds,
          readAtMicros: maker.readAtMicros,
        );
        for (final (label, bad) in [
          ('a side not listed', edited(side: 'other')),
          ('a maker of a sell order who buys', edited(role: 'buyer')),
          (
            'a maker\'s range without its smallest amount',
            edited(clearMin: true),
          ),
          ('a smallest amount above the largest', edited(minAmount: 250)),
          ('a smallest amount of 0', edited(minAmount: 0)),
          ('a fixed order with a smallest amount', edited(isRange: false)),
          (
            'a taker with a smallest amount',
            edited(side: 'taker', role: 'buyer'),
          ),
        ]) {
          expect(
            TradeTerms.restoreFound(bad),
            isA<Err<TradeTerms<FoundSide>, TradeRecordRefusal>>().having(
              (err) => err.failure,
              'failure',
              isA<TradeRecordMalformed>(),
            ),
            reason: label,
          );
        }
        // The same figures as a taker's, who buys, without a smallest amount: a taker's terms.
        final asTaker = TradeTerms.restoreFound(
          edited(side: 'taker', role: 'buyer', clearMin: true),
        );
        expect(
          asTaker,
          isA<Ok<TradeTerms<FoundSide>, TradeRecordRefusal>>().having(
            (ok) => ok.value.isMaker,
            'isMaker',
            isFalse,
          ),
        );
      },
    );
  });

  group('each status a maker is shown, the first read of a take-over', () {
    test(
      'statuses 0 to 18 of a maker buyer and a maker seller, fixed and range: a maker\'s status, its trail a maker\'s with the history unknown, the contract the read shows kept from 6 on, the unknown history the only warning',
      () async {
        Matcher classOf(int wire) => switch (wire) {
          0 => isA<WaitingForMakerBond>(),
          1 => isA<MakerOrderPublic>().having((p) => p.paused, 'paused', false),
          2 => isA<MakerOrderPublic>().having((p) => p.paused, 'paused', true),
          5 => isA<Expired>(),
          6 => isA<WaitingForBoth>(),
          7 => isA<WaitingForEscrow>(),
          8 => isA<WaitingForPayout>(),
          9 => isA<Chatting>().having((c) => c.fiatSent, 'fiatSent', false),
          10 => isA<Chatting>().having((c) => c.fiatSent, 'fiatSent', true),
          11 => isA<InDispute>(),
          13 => isA<SendingSats>(),
          14 => isA<Succeeded>(),
          15 => isA<RoutingFailed>(),
          16 => isA<WaitingDisputeResolution>(),
          // For a maker, 17 « Maker lost dispute » is its loss and 18 its win.
          17 => isA<DisputeLost>(),
          18 => isA<DisputeWon>(),
          _ => fail('no status $wire for a maker'),
        };
        for (final role in [b, s]) {
          for (final range in [false, true]) {
            final terms = await foundOf(role, range: range);
            for (final wire in [
              0,
              1,
              2,
              5,
              6,
              7,
              8,
              9,
              10,
              11,
              13,
              14,
              15,
              16,
              17,
              18,
            ]) {
              final label = '$role, range $range, status $wire';
              final status = firstRead(
                terms,
                await made(wire, role: role, range: range),
              );
              expect(status, classOf(wire), reason: label);
              expect(typesOf(status.warnings), [
                TradeHistoryUnknown,
              ], reason: label);
              final trail = status.trail;
              expect(trail.made, isTrue, reason: label);
              expect(trail.historyUnknown, isTrue, reason: label);
              expect(trail.take, 0, reason: label);
              final contract = wire >= 6;
              expect(
                trail.takerHashId,
                contract ? peer.hashId.hex : null,
                reason: label,
              );
              expect(
                trail.takeDeadline,
                const [6, 7, 8].contains(wire) ? deadline0 : null,
                reason: label,
              );
              expect(
                trail.takenAmount,
                range && contract ? 120 : null,
                reason: label,
              );
              // An invoice at the maker's own steps only: its bond at 0, a seller's escrow at 6 and 7; the unknown history its only warning.
              final paid = wire == 0 || (role == s && (wire == 6 || wire == 7));
              if (paid) {
                expect(typesOf(checkedOf(status).warnings), [
                  TradeHistoryUnknown,
                ], reason: label);
              } else {
                expect(status.invoice, isNull, reason: label);
              }
              // Restored with its terms, contract and all, as the trail of a maker.
              expect(
                TradeTrail.restore(trail.record, terms: terms, now: tradeNow),
                isA<Ok<TradeTrail, TradeRecordRefusal>>(),
                reason: label,
              );
            }
          }
        }
      },
    );

    test(
      'never a taker\'s answer: a pre-take (3) is no read the package gives a maker, error 1044 is refused, a cancel is a maker\'s cancel whose bond may have been lost',
      () async {
        final terms = await foundOf(s);
        await expectLater(
          readOrder(makerOrderJson(3, role: s)),
          throwsStateError,
        );
        final public = firstRead(terms, await made(1, role: s));
        final notAvailable = next(
          public,
          const TradeOrderNotAvailable(),
          terms,
        );
        expect(notAvailable, isA<MakerOrderPublic>());
        expect(notAvailable.has<TradeStatusUnexpected>(), isTrue);
        expect(notAvailable.trail.breached, isTrue);
        final cancelled = next(public, const TradeOrderCancelled(), terms);
        expect(
          cancelled,
          isA<Cancelled>().having(
            (c) => c.bondMayHaveBeenLost,
            'bondMayHaveBeenLost',
            isTrue,
          ),
        );
      },
    );
  });

  group('the same machine as an order made here', () {
    test(
      'the reference\'s sequences and a coordinator\'s lies, read by an order made here and by a maker taken over at its first read: the same statuses, positions, contracts, hashes and breaches, the unknown history first in every warning list, never a rate of the creation',
      () async {
        for (final (label, role, range, reads)
            in <(String, TradeRole, bool, List<_Read>)>[
              (
                'a seller to the end',
                s,
                false,
                const [
                  _Read(1),
                  _Read(6),
                  _Read(7),
                  _Read(9),
                  _Read(10),
                  _Read(13),
                  _Read(14),
                ],
              ),
              (
                'a buyer of a range to the end',
                b,
                true,
                const [
                  _Read(1),
                  _Read(6),
                  _Read(8),
                  _Read(9),
                  _Read(10),
                  _Read(13),
                  _Read(14),
                ],
              ),
              (
                'paused, back public, taken',
                b,
                false,
                const [
                  _Read(1),
                  _Read(2),
                  _Read(1),
                  _Read(6),
                  _Read(8),
                  _Read(9),
                ],
              ),
              (
                'two contracts, the book seen between',
                s,
                false,
                [
                  const _Read(1),
                  const _Read(6),
                  const _Read(7),
                  const _Read(1),
                  _Read(6, taker: third, deadline: deadline1, take: 1),
                  _Read(7, taker: third, deadline: deadline1, take: 1),
                  _Read(9, taker: third, take: 1),
                ],
              ),
              (
                'two contracts, the book not seen',
                s,
                true,
                [
                  const _Read(1),
                  const _Read(6),
                  _Read(6, taker: third, deadline: deadline1, take: 1),
                  _Read(9, taker: third, take: 1),
                ],
              ),
              (
                'a next contract seen late',
                s,
                false,
                [
                  const _Read(1),
                  const _Read(6),
                  const _Read(1),
                  _Read(9, taker: third, take: 1),
                  _Read(10, taker: third, take: 1),
                ],
              ),
              (
                'an escrow of the earlier contract served again',
                s,
                false,
                [
                  const _Read(1),
                  const _Read(6),
                  const _Read(7),
                  _Read(6, taker: third, deadline: deadline1, escrowOf: 0),
                  _Read(7, taker: third, deadline: deadline1, escrowOf: 0),
                ],
              ),
              (
                'a contract\'s deadline moved back',
                s,
                false,
                [const _Read(1), _Read(6, deadline: deadline1), const _Read(6)],
              ),
              (
                'another taker at an earlier deadline',
                s,
                false,
                [
                  const _Read(1),
                  _Read(6, deadline: deadline1),
                  _Read(6, taker: third),
                ],
              ),
              (
                'after the book, a deadline not later',
                b,
                false,
                const [_Read(1), _Read(6), _Read(1), _Read(6)],
              ),
              (
                'a step back within a contract',
                s,
                false,
                const [_Read(1), _Read(6), _Read(8), _Read(7)],
              ),
              (
                'a dispute lost',
                s,
                false,
                const [
                  _Read(1),
                  _Read(6),
                  _Read(7),
                  _Read(9),
                  _Read(11),
                  _Read(16),
                  _Read(17),
                ],
              ),
              (
                'a dispute won, a routing failed',
                b,
                false,
                const [
                  _Read(1),
                  _Read(6),
                  _Read(8),
                  _Read(9),
                  _Read(10),
                  _Read(15),
                ],
              ),
              (
                'the bond step again after the order is public',
                s,
                false,
                const [_Read(1), _Read(0)],
              ),
            ]) {
          // The maker bond of the order's largest amount: 200 EUR for the range, twice the fixed order's.
          Bolt11TestInvoice bondOf(bool range) =>
              makerBondInvoice(sats: range ? makerBond * 2 : makerBond);
          final madeTerms0 = madeTerms(role: role, range: range);
          final found = await foundOf(role, range: range);
          var madeStatus = TradeStatus.afterMake(
            await made(0, role: role, range: range, bond: bondOf(range)),
            terms: madeTerms0,
            now: tradeNow,
            reader: reader,
          );
          var foundStatus = firstRead(
            found,
            await made(0, role: role, range: range, bond: bondOf(range)),
          );
          void same(String step) {
            final why = '$label, $step';
            expect(
              foundStatus.runtimeType,
              madeStatus.runtimeType,
              reason: why,
            );
            expect(typesOf(foundStatus.warnings), [
              TradeHistoryUnknown,
              ...typesOf(madeStatus.warnings),
            ], reason: why);
            final f = foundStatus.trail;
            final m = madeStatus.trail;
            expect(f.made, isTrue, reason: why);
            expect(f.historyUnknown, isTrue, reason: why);
            expect(
              [
                f.position,
                f.bondHash,
                f.escrowHash,
                f.deadline,
                f.breached,
                f.take,
                f.takeDeadline,
                f.takerHashId,
                f.takenAmount,
                f.earlierEscrows,
                f.seenLate,
                f.termsChangedAt,
              ],
              [
                m.position,
                m.bondHash,
                m.escrowHash,
                m.deadline,
                m.breached,
                m.take,
                m.takeDeadline,
                m.takerHashId,
                m.takenAmount,
                m.earlierEscrows,
                m.seenLate,
                m.termsChangedAt,
              ],
              reason: why,
            );
            switch ((foundStatus.invoice, madeStatus.invoice)) {
              case (null, null):
                break;
              case (final CheckedInvoice fi, final CheckedInvoice mi):
                expect(fi.paymentHash, mi.paymentHash, reason: why);
                expect(typesOf(fi.warnings), [
                  TradeHistoryUnknown,
                  ...typesOf(mi.warnings),
                ], reason: why);
              case (final fi, final mi):
                fail('$why: invoices $fi and $mi');
            }
            // Never a rate of the creation for found terms: this device never saw it.
            final rateGap = switch (foundStatus) {
              WaitingForBoth(:final rateGap) ||
              WaitingForEscrow(:final rateGap) ||
              WaitingForPayout(:final rateGap) ||
              Chatting(:final rateGap) => rateGap,
              _ => null,
            };
            expect(rateGap, isNull, reason: why);
          }

          same('0');
          for (final (index, read) in reads.indexed) {
            final answer = await made(
              read.wire,
              role: role,
              range: range,
              taker: read.taker,
              deadline: read.deadline,
              take: read.take,
              escrow: read.escrowOf == null
                  ? null
                  : makerEscrowInvoice(take: read.escrowOf ?? 0),
            );
            final previousFound = foundStatus;
            madeStatus = next(madeStatus, answer, madeTerms0);
            foundStatus = next(foundStatus, answer, found);
            same('read ${index + 1} (${read.wire})');
            expect(
              foundStatus.trail.record.whyNotReplace(
                previousFound.trail.record,
                madeHere: true,
              ),
              isNull,
              reason:
                  '$label, read ${index + 1}: storable after the one before',
            );
          }
        }
      },
    );
  });

  group('a maker taken over: contracts after the take-over', () {
    test(
      'public, taken, back to the book, taken again: two contracts the trail keeps, the escrow of the first never one of the second, stored only as a maker\'s trail',
      () async {
        final terms = await foundOf(s);
        final public = firstRead(terms, await made(1, role: s));
        final six = next(public, await made(6, role: s), terms);
        final first = checkedOf(six).paymentHash;
        final back = next(six, await made(1, role: s), terms);
        expect(back, isA<MakerOrderPublic>());
        expect(
          (back as MakerOrderPublic).backInBook,
          isTrue,
          reason: 'the contract seen before the book',
        );
        final again = next(
          back,
          await made(6, role: s, taker: third, deadline: deadline1, take: 1),
          terms,
        );
        expect(again, isA<WaitingForBoth>());
        expect(typesOf(again.warnings), [TradeHistoryUnknown]);
        expect(again.trail.take, 1);
        expect(again.trail.takeDeadline, deadline1);
        expect(again.trail.takerHashId, third.hashId.hex);
        expect(again.trail.earlierEscrows, [first]);
        expect(checkedOf(again).paymentHash, isNot(first));
        // By the side: a maker's trail moves its contract; the same record asked as a taker's is refused.
        expect(
          again.trail.record.whyNotReplace(back.trail.record, madeHere: true),
          isNull,
        );
        expect(
          again.trail.record.whyNotReplace(back.trail.record, madeHere: false),
          TrailReplacementRefusal.contractMoved,
        );
        // The first contract's escrow served at the second: refused, never pinned, a breach.
        final served = next(
          again,
          await made(
            7,
            role: s,
            taker: third,
            deadline: deadline1,
            escrow: makerEscrowInvoice(take: 0),
          ),
          terms,
        );
        expect(
          checkedOf(served).warnings.whereType<EscrowNotOfThisContract>(),
          hasLength(1),
        );
        // The second contract's escrow stays the one pinned.
        expect(served.trail.escrowHash, checkedOf(again).paymentHash);
        expect(served.trail.breached, isTrue);
      },
    );

    test(
      'a contract that goes back: its deadline moved back is said, another taker at an earlier deadline refused, a deadline not later after the book refused',
      () async {
        final terms = await foundOf(s);
        final public = firstRead(terms, await made(1, role: s));
        final late = next(
          public,
          await made(6, role: s, deadline: deadline1),
          terms,
        );
        final movedBack = next(late, await made(6, role: s), terms);
        expect(movedBack.has<DeadlineMovedBack>(), isTrue);
        expect(movedBack.trail.take, 0);
        final otherTaker = next(
          late,
          await made(6, role: s, taker: third),
          terms,
        );
        expect(otherTaker.has<TradeTakerChanged>(), isTrue);
        expect(otherTaker.trail.takerHashId, peer.hashId.hex);
        expect(otherTaker.trail.breached, isTrue);
        final six = next(public, await made(6, role: s), terms);
        final back = next(six, await made(1, role: s), terms);
        final notLater = next(back, await made(6, role: s), terms);
        expect(notLater, isA<MakerOrderPublic>());
        expect(notLater.has<TradeStatusUnexpected>(), isTrue);
        expect(notLater.trail.take, 0);
        expect(notLater.trail.breached, isTrue);
      },
    );
  });

  group('the guards of a maker taken over', () {
    test(
      'nothing checked against what the device never saw: a bond of any amount at 0 (no ceiling of the creation, G4), a fee above any announced (G7), no rate of the creation; an order made here keeps each',
      () async {
        final found = await foundOf(s);
        final madeSeller = madeTerms(role: s);
        final bigBond = makerBondInvoice(sats: makerBond * 10, seed: 12);
        final zero = await made(0, role: s, bond: bigBond);
        final foundZero = firstRead(found, zero);
        expect(typesOf(checkedOf(foundZero).warnings), [TradeHistoryUnknown]);
        final madeZero = TradeStatus.afterMake(
          zero,
          terms: madeSeller,
          now: tradeNow,
          reader: reader,
        );
        expect(madeZero.has<BondAmountOutsideOrder>(), isTrue);
        // An escrow that adds twice the trade's sats: no fee announced to compare with.
        final greedy = makerSats * 2;
        final six = await made(
          6,
          role: s,
          escrow: makerEscrowInvoice(sats: greedy),
          changes: {'trade_satoshis': greedy},
        );
        final foundSix = firstRead(found, six);
        expect(typesOf(foundSix.warnings), [TradeHistoryUnknown]);
        final madeSix = next(
          next(madeZero, await made(1, role: s), madeSeller),
          six,
          madeSeller,
        );
        expect(madeSix.has<MakerFeeAboveAnnounced>(), isTrue);
        // A buyer's rate: none for found terms, one for an order made here.
        final buyerSix = await made(6);
        expect(
          (firstRead(await foundOf(b), buyerSix) as WaitingForBoth).rateGap,
          isNull,
        );
        final madeBuyer = madeTerms();
        final madeBuyerSix = next(
          next(
            TradeStatus.afterMake(
              await made(0),
              terms: madeBuyer,
              now: tradeNow,
              reader: reader,
            ),
            await made(1),
            madeBuyer,
          ),
          buyerSix,
          madeBuyer,
        );
        expect((madeBuyerSix as WaitingForBoth).rateGap, isNotNull);
      },
    );

    test(
      'other terms than the first read\'s after the take-over (G5): each term the first read keeps (the currency, the fixed amount, the premium, the sats of an order priced in sats, the bond size, the escrow duration), the range\'s bounds, an amount taken before any take, an amount taken outside the range; never what the first read keeps nothing of, nor the same terms read again',
      () async {
        final fixed = await foundOf(s);
        // The same terms read again: nothing changed.
        expect(
          next(
            firstRead(fixed, await made(1, role: s)),
            await made(1, role: s),
            fixed,
          ).has<TradeTermsChanged>(),
          isFalse,
        );
        // Each term the first read keeps, changed alone (security review of PR 369, C1: the only defence once the coordinator changes the order after the take-over). The type is not changed alone: an answer whose type is not the one its robot's side implies (`is_buyer`) is refused as malformed by the package before any comparison.
        for (final (label, changes) in [
          ('the currency', <String, Object?>{'currency': 1}),
          ('the fixed amount', <String, Object?>{'amount': '110.00000000'}),
          ('the bond size', <String, Object?>{'bond_size': '4.00'}),
          ('the escrow duration', <String, Object?>{'escrow_duration': 14400}),
        ]) {
          expect(
            next(
              firstRead(fixed, await made(1, role: s)),
              await made(1, role: s, changes: changes),
              fixed,
            ).has<TradeTermsChanged>(),
            isTrue,
            reason: label,
          );
        }
        // An order priced in sats: its sats changed, or the same read again.
        const inSats = <String, Object?>{
          'is_explicit': true,
          'satoshis': 150000,
          'premium': null,
        };
        final sats = switch (TradeTerms.found(
          await readOrder(makerOrderJson(1, role: s, changes: inSats)),
          readAt: tradeNow,
        )) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        expect(sats.explicitSatoshis, isNotNull);
        final satsPublic = firstRead(
          sats,
          await made(1, role: s, changes: inSats),
        );
        expect(
          next(
            satsPublic,
            await made(1, role: s, changes: inSats),
            sats,
          ).has<TradeTermsChanged>(),
          isFalse,
        );
        expect(
          next(
            satsPublic,
            await made(1, role: s, changes: {...inSats, 'satoshis': 160000}),
            sats,
          ).has<TradeTermsChanged>(),
          isTrue,
        );
        final premium = next(
          firstRead(fixed, await made(1, role: s)),
          await made(1, role: s, changes: {'premium': '5.00'}),
          fixed,
        );
        expect(premium.has<TradeTermsChanged>(), isTrue);
        expect(premium.trail.termsChangedAt, tradeNow);
        expect(premium.trail.termsChangedPremiumLow, 5);
        expect(premium.trail.termsChangedPremiumHigh, 5);
        final range = await foundOf(b, range: true);
        final publicRange = firstRead(range, await made(1, range: true));
        expect(publicRange.warnings, [isA<TradeHistoryUnknown>()]);
        for (final (label, changes) in [
          ('the smallest amount', {'min_amount': '60.00000000'}),
          ('the largest amount', {'max_amount': '190.00000000'}),
          ('an amount taken while public', {'amount': '120.00000000'}),
        ]) {
          expect(
            next(
              publicRange,
              await made(1, range: true, changes: changes),
              range,
            ).has<TradeTermsChanged>(),
            isTrue,
            reason: label,
          );
        }
        final outside = next(
          publicRange,
          await made(6, range: true, taken: 300),
          range,
        );
        expect(outside, isA<MakerOrderPublic>(), reason: 'refused as a whole');
        expect(outside.has<TradeTermsChanged>(), isTrue);
        expect(outside.trail.breached, isTrue);
        expect(outside.trail.takenAmount, isNull);
        // Nothing of these is kept by the first read: no check against them.
        for (final changes in [
          {'payment_method': 'Wise'},
          {'description': 'Another text'},
          {'has_password': true},
        ]) {
          expect(
            next(
              firstRead(fixed, await made(1, role: s)),
              await made(1, role: s, changes: changes),
              fixed,
            ).has<TradeTermsChanged>(),
            isFalse,
            reason: '$changes',
          );
        }
      },
    );

    test(
      'the answer\'s own agreements (G8), an invoice replaced within its step after the take-over (G10), an edge the history refuses once known (G11)',
      () async {
        final seller = await foundOf(s);
        final mismatch = firstRead(
          seller,
          await made(
            6,
            role: s,
            changes: {'trade_satoshis': makerEscrowOf(makerSats) + 1},
          ),
        );
        expect(mismatch.has<EscrowAmountMismatch>(), isTrue);
        final buyer = await foundOf(b);
        final payout = firstRead(
          buyer,
          await made(
            6,
            changes: {'invoice_amount': makerPayoutOf(makerSats) - 5},
          ),
        );
        expect(payout.has<PayoutAmountMismatch>(), isTrue);
        final zero = firstRead(seller, await made(0, role: s));
        final replaced = next(
          zero,
          await made(0, role: s, bond: makerBondInvoice(seed: 12)),
          seller,
        );
        expect(
          checkedOf(replaced).warnings.whereType<InvoiceHashChanged>(),
          hasLength(1),
        );
        expect(replaced.trail.breached, isTrue);
        expect(replaced.trail.bondHash, zero.trail.bondHash);
        final chatting = next(
          next(
            firstRead(seller, await made(1, role: s)),
            await made(6, role: s),
            seller,
          ),
          await made(9, role: s),
          seller,
        );
        final bondAgain = next(chatting, await made(0, role: s), seller);
        expect(bondAgain, isA<Chatting>());
        expect(bondAgain.has<TradeStatusRegressed>(), isTrue);
        expect(
          TradeEdges.allowsMade(
            s,
            TradePosition.chatting,
            TradePosition.makerBondStep,
          ),
          isFalse,
        );
      },
    );

    test(
      'the wallet\'s gate open to a maker taken over (#359, last pull request; G12 of the first part, now open): its bond at 0, buyer or seller, and a seller\'s escrow at 6 and 7 offered with the unknown history alone, for the invoice\'s own amount; without the terms, or beside any other warning, refused; a taker taken over offered as before',
      () async {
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
        final seller = await foundOf(s);
        final buyer = await foundOf(b);
        final sellerZero = firstRead(seller, await made(0, role: s));
        final buyerZero = firstRead(buyer, await made(0));
        final six = firstRead(seller, await made(6, role: s));
        final seven = firstRead(seller, await made(7, role: s));
        for (final (label, status, step, terms) in [
          ('a seller\'s bond at 0', sellerZero, InvoiceStep.bond, seller),
          ('a buyer\'s bond at 0', buyerZero, InvoiceStep.bond, buyer),
          ('escrow at 6', six, InvoiceStep.escrow, seller),
          ('escrow at 7', seven, InvoiceStep.escrow, seller),
        ]) {
          expect(status.warnings, [
            isA<TradeHistoryUnknown>(),
          ], reason: label);
          final invoice = checkedOf(status);
          final offered = decide(
            status,
            step,
            terms: terms,
            accepted: invoice.amount,
          );
          expect(offered, isA<WalletPaymentOffered>(), reason: label);
          expect(
            (offered as WalletPaymentOffered).walletInvoice.amount,
            invoice.amount,
            reason: label,
          );
          expect(offered.take, 0, reason: label);
          // One sat less accepted than the invoice asks, or no terms: refused.
          expect(
            decide(
              status,
              step,
              terms: terms,
              accepted: Sats(invoice.amount.value - BigInt.one),
            ),
            isA<WalletPaymentRefused>(),
            reason: label,
          );
          expect(
            decide(status, step),
            isA<WalletPaymentRefused>().having(
              (r) => r.reason,
              'reason',
              WalletPaymentRefusal.checkFailed,
            ),
            reason: label,
          );
        }
        // A buyer's status holds no escrow invoice: nothing at its 6 for the escrow.
        final buyerSix = firstRead(buyer, await made(6));
        expect(
          decide(buyerSix, InvoiceStep.escrow, terms: buyer),
          isA<WalletPaymentRefused>(),
        );
        // Beside another warning: the premium changed after the take-over, at 0 and at 6.
        for (final (label, first, wire, step) in [
          ('bond at 0', sellerZero, 0, InvoiceStep.bond),
          ('escrow at 6', six, 6, InvoiceStep.escrow),
        ]) {
          final changed = next(
            first,
            await made(wire, role: s, changes: {'premium': '5.00'}),
            seller,
          );
          expect(changed.has<TradeTermsChanged>(), isTrue, reason: label);
          expect(
            decide(changed, step, terms: seller),
            isA<WalletPaymentRefused>().having(
              (r) => r.reason,
              'reason',
              WalletPaymentRefusal.checkFailed,
            ),
            reason: label,
          );
        }
        // A taker taken over, a seller at 6: offered, as since #359's second pull request.
        final escrow = escrowInvoice();
        decoder.add(escrow);
        final takerJson = orderJson(6, role: s, escrow: escrow);
        final taker = switch (TradeTerms.found(
          await readOrder(takerJson),
          readAt: tradeNow,
        )) {
          Ok(:final value) => value,
          Err(:final failure) => fail('$failure'),
        };
        final takerSix = next(
          TradeStatus.beforeFirstRead(TradeTrail.recovered(taker, tradeNow)),
          TradeOrderRead(await readOrder(takerJson)),
          taker,
        );
        expect(
          decide(takerSix, InvoiceStep.escrow, terms: taker),
          isA<WalletPaymentOffered>(),
        );
      },
    );
  });
}

/// One read of a sequence: the order's status, the contract's taker and deadline (`makerOrderJson`'s defaults when `null`), the contract the escrow invoice belongs to ([take], or [escrowOf] for an escrow of another contract).
final class _Read {
  final int wire;
  final RobotIdentity? taker;
  final DateTime? deadline;
  final int take;
  final int? escrowOf;

  const _Read(
    this.wire, {
    this.taker,
    this.deadline,
    this.take = 0,
    this.escrowOf,
  });
}
