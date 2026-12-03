import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/trade/active_trade.dart';
import 'package:p2p/src/domain/trade/bolt11.dart';
import 'package:p2p/src/domain/trade/trade_edges.dart';
import 'package:p2p/src/domain/trade/trade_status.dart';
import 'package:p2p/src/domain/trade/trade_storable.dart';
import 'package:p2p/src/domain/trade/trade_watch.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/presentation/active_trades_cubit.dart';
import 'package:p2p/src/presentation/p2p_formats.dart';
import 'package:p2p/src/testing/bolt11_test_invoice.dart';
import 'package:p2p/src/ui/bond_waiting_card.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';

import 'support/harness.dart';
import 'support/trade_harness.dart' show tradeKey;
import 'support/trade_orders.dart'
    show bondInvoice, bookBond, orderJson, takeStarted, tradeNow, tradeTerms;

/// Which trade the card above the book shows (#346): a trade taken here whose stored trail stands at the bond step, while the trade screen's countdown of its deadline would show a second or more; the one whose time runs out first when several wait. From the records only: nothing here reads a coordinator.
void main() {
  final now = DateTime.utc(2026, 12, 2, 9);
  final fingerprint = switch (GarageKeyFingerprint.of(tradeKey)) {
    Ok(:final value) => value,
    Err(:final failure) => throw StateError('$failure'),
  };

  TradeRecord recordOf(
    int index, {
    TradeOrigin origin = TradeOrigin.takenHere,
  }) => TradeRecord(
    robot: RobotSlot(RobosatsNetwork.testnet, fingerprint, index),
    coordinatorAlias: 'temple',
    coordinatorOnion: 'http://temple.onion',
    orderId: 40 + index,
    role: TradeRole.buyer,
    origin: origin,
    takenAt: now.subtract(const Duration(seconds: 30)),
    confirmedAt: now.subtract(const Duration(seconds: 29)),
    closedAt: null,
  );

  ActiveTrade at(
    TradePosition position, {
    int index = 0,
    TradeOrigin origin = TradeOrigin.takenHere,
    Duration? left = const Duration(seconds: 160),
  }) => ActiveTrade(
    recordOf(index, origin: origin),
    ActiveTradeAt(
      position,
      deadline: left == null ? null : now.add(left),
      breached: false,
      historyUnknown: false,
    ),
  );

  test('a take at the bond step waits for its bond, until its deadline', () {
    final trade = at(TradePosition.bondStep);
    expect(trade.takerBondDeadline, now.add(const Duration(seconds: 160)));
    expect(trade.takerBondLeftAt(now), const Duration(seconds: 160));
    // The countdown at one second: still shown.
    expect(
      trade.takerBondLeftAt(now.add(const Duration(seconds: 159))),
      const Duration(seconds: 1),
    );
    // Under a second, the countdown reads zero: no more.
    expect(
      trade.takerBondLeftAt(
        now.add(const Duration(seconds: 159, milliseconds: 1)),
      ),
      isNull,
    );
    expect(trade.takerBondLeftAt(now.add(const Duration(minutes: 10))), isNull);
  });

  test('no other trade waits for a bond', () {
    for (final position in TradePosition.values) {
      if (position == TradePosition.bondStep) continue;
      expect(at(position).takerBondDeadline, isNull, reason: position.name);
      expect(at(position).takerBondLeftAt(now), isNull, reason: position.name);
    }
    // A trade made here, at whatever position, and a trail without its deadline.
    expect(
      at(
        TradePosition.bondStep,
        origin: TradeOrigin.madeHere,
      ).takerBondDeadline,
      isNull,
    );
    // A trade taken over after it was found again (#359) waits for its bond as a take does.
    expect(
      at(
        TradePosition.bondStep,
        origin: TradeOrigin.recovered,
      ).takerBondDeadline,
      now.add(const Duration(seconds: 160)),
    );
    expect(at(TradePosition.bondStep, left: null).takerBondDeadline, isNull);
    // A take whose answer was never read, and records that cannot be restored.
    expect(
      ActiveTrade(
        recordOf(0),
        const ActiveTradeTakeNeverSent(),
      ).takerBondDeadline,
      isNull,
    );
    expect(
      ActiveTrade(
        recordOf(0),
        const ActiveTradeUnrestorable(TradeRecordMalformed()),
      ).takerBondDeadline,
      isNull,
    );
  });

  test('the card shows the trade whose time runs out first', () {
    final later = at(TradePosition.bondStep, index: 1);
    final sooner = at(
      TradePosition.bondStep,
      index: 2,
      left: const Duration(seconds: 40),
    );
    final listed = ActiveTradesListed([
      at(TradePosition.chatting, index: 0),
      later,
      sooner,
      at(TradePosition.waitingForBoth, index: 3),
    ]);
    expect(listed.bondWaiting(now), sooner);
    // Once its time is over, the other.
    expect(listed.bondWaiting(now.add(const Duration(seconds: 45))), later);
    expect(listed.bondWaiting(now.add(const Duration(minutes: 3))), isNull);
    expect(const ActiveTradesListed([]).bondWaiting(now), isNull);
  });

  // Several trades: the card shows the bond whose time runs out first, which is not the first of the list, and a tap gives that trade, never another (review of #346, C3). The amount is the shown trade's own, when this run holds it.
  testWidgets(
    'the card of several trades: its tap opens the trade it shows, with that trade\'s amount',
    (tester) async {
      final chatting = at(TradePosition.chatting, index: 0);
      final later = at(TradePosition.bondStep, index: 1);
      final sooner = at(
        TradePosition.bondStep,
        index: 2,
        left: const Duration(seconds: 40),
      );
      final opened = <TradeRecord>[];
      final asked = <ActiveTrade>[];
      var clock = now;
      await tester.pumpWidget(
        harness(
          BondWaitingCard(
            activeTrades: ActiveTradesListed([chatting, later, sooner]),
            now: () => clock,
            onOpen: opened.add,
            takerBondOf: (trade) {
              asked.add(trade);
              return Sats.fromInt(trade.record.orderId * 100);
            },
          ),
        ),
      );
      final l10n = lookupP2pLocalizations(const Locale('en'));
      expect(
        find.text(l10n.p2pTradeTitleLockBond(P2pFormats(l10n).sats(4200))),
        findsOneWidget,
      );
      expect(asked.toSet(), {sooner});
      await tester.tap(find.byKey(BondWaitingCard.cardKey));
      await tester.pump();
      expect(opened, [sooner.record]);
      // Its time over, the other one, opened in turn.
      clock = clock.add(const Duration(seconds: 45));
      await tester.pump(const Duration(seconds: 1));
      expect(
        find.text(l10n.p2pTradeTitleLockBond(P2pFormats(l10n).sats(4100))),
        findsOneWidget,
      );
      await tester.tap(find.byKey(BondWaitingCard.cardKey));
      await tester.pump();
      expect(opened, [sooner.record, later.record]);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  // The amount comes only from a stored status of the pre-take whose deadline is the one the stored trail holds: one of another read (another deadline) gives none, never its amount (review of PR 348, R5).
  test(
    'the bond in memory is given only for the deadline the stored trail holds',
    () async {
      final terms = await tradeTerms();
      final decoder = Bolt11TestDecoder();
      final invoice = bondInvoice();
      decoder.add(invoice);
      final started = await takeStarted(orderJson(3, bond: invoice));
      final status = TradeStatus.afterTake(
        started,
        terms: terms,
        now: tradeNow,
        reader: Bolt11Reader(decoder),
      );
      expect(status, isA<WaitingForTakerBond>());
      final deadline = status.trail.deadline;
      expect(deadline, isNotNull);
      final kept = TradeSeen(status, order: started.order, stored: true);
      final cubit = ActiveTradesCubit(
        RobosatsNetwork.mainnet,
        (_) => const Stream.empty(),
        lastStored: (_) => kept,
      );
      addTearDown(cubit.close);
      ActiveTrade waiting(DateTime? until) => ActiveTrade(
        recordOf(0),
        ActiveTradeAt(
          TradePosition.bondStep,
          deadline: until,
          breached: false,
          historyUnknown: false,
        ),
      );
      // The same deadline: the coordinator's bond of that read.
      expect(cubit.takerBondOf(waiting(deadline)), Sats.fromInt(bookBond));
      // Another deadline, a microsecond or a pre-take away: none.
      for (final other in [
        deadline?.add(const Duration(microseconds: 1)),
        deadline?.add(const Duration(seconds: 160)),
      ]) {
        expect(cubit.takerBondOf(waiting(other)), isNull, reason: '$other');
      }
    },
  );

  testWidgets('without the amount, the title without one', (tester) async {
    await tester.pumpWidget(
      harness(
        BondWaitingCard(
          activeTrades: ActiveTradesListed([at(TradePosition.bondStep)]),
          now: () => now,
          onOpen: (_) {},
          takerBondOf: (_) => null,
        ),
      ),
    );
    final l10n = lookupP2pLocalizations(const Locale('en'));
    expect(find.text(l10n.p2pBookBondWaitingTitle), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
