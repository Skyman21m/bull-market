import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/trade/active_trade.dart';
import 'package:p2p/src/domain/trade/trade_edges.dart';
import 'package:p2p/src/domain/trade/trade_storable.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/presentation/active_trades_cubit.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';

import 'support/trade_harness.dart' show tradeKey;

/// Which trade the card above the book shows (#346): a trade taken here whose stored trail stands at the bond step, while the trade screen's countdown of its deadline would show a second or more; the one whose time runs out first when several wait. From the records only: nothing here reads a coordinator.
void main() {
  final now = DateTime.utc(2026, 12, 2, 9);
  final fingerprint = switch (GarageKeyFingerprint.of(tradeKey)) {
    Ok(:final value) => value,
    Err(:final failure) => throw StateError('$failure'),
  };

  TradeRecord recordOf(int index, {TradeOrigin origin = TradeOrigin.takenHere}) =>
      TradeRecord(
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
    // A trade made here or recovered, at whatever position, and a trail without its deadline.
    for (final origin in [TradeOrigin.madeHere, TradeOrigin.recovered]) {
      expect(
        at(TradePosition.bondStep, origin: origin).takerBondDeadline,
        isNull,
        reason: origin.name,
      );
    }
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
}
