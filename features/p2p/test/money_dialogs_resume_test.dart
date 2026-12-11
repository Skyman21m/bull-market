import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/src/ui/trade/cancel_order_dialog.dart';
import 'package:p2p/src/ui/trade/confirm_dispute_dialog.dart';
import 'package:p2p/src/ui/trade/confirm_fiat_received_dialog.dart';
import 'package:p2p/src/ui/trade/confirm_fiat_sent_dialog.dart';
import 'package:p2p/src/ui/widgets/moved_tap_guard.dart';
import 'package:p2p/src/ui/widgets/trade_button.dart';
import 'package:p2p/src/ui/widgets/trade_dialog_body.dart';

import 'support/harness.dart';
import 'support/system_window.dart';

/// The dialogs of a step of the trade after a window of the system closed over them (#299, decided on 2026-12-10: the buttons of money only): the seller's « Confirm … received », which releases the escrow, the buyer's « Confirm … sent » with its lines, and « Agree and open dispute » ignore a tap less than [MovedTapGuard.afterMove] after the app comes back to the foreground; « Confirm cancellation », guarded as it opens (#298) but no button of money, takes it at once. « Pay » and « Continue » of the dialog before a take are played on their screens (`escrow_payment_panel_test.dart`, `take_order_section_test.dart`).
void main() {
  final go = find.descendant(
    of: find.byType(MovedTapGuard),
    matching: find.byType(TradeButton),
  );

  /// Opens the dialog [show] gives, waits its delay once shown, then closes a window of the system over it and taps its guarded button [after] the return; whether the dialog then gave its answer, and which.
  Future<bool?> tapAfterReturn(
    WidgetTester tester,
    Future<bool> Function(BuildContext context) show, {
    required Duration after,
    bool hidden = false,
  }) async {
    bool? answer;
    await tester.pumpWidget(
      harness(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => unawaited(show(context).then((a) => answer = a)),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await settle(tester);
    expect(go, findsOneWidget);
    await tester.ensureVisible(go);
    await tester.pump(MovedTapGuard.afterMove);
    await returnFromSystemWindow(tester, hidden: hidden);
    await tester.pump(after);
    await tester.tap(go);
    await settle(tester);
    return answer;
  }

  final money = <String, Future<bool> Function(BuildContext)>{
    '« Confirm … received »': (context) => ConfirmFiatReceivedDialog.show(
      context,
      amount: '100',
      currencyCode: 'EUR',
    ),
    '« Confirm … sent » with its lines': (context) =>
        ConfirmFiatSentDialog.show(
          context,
          amount: '100',
          currencyCode: 'EUR',
          lines: LiveDialogLines(
            of: (_) => const [],
            changes: const Stream.empty(),
          ),
        ),
    '« Agree and open dispute »': (context) =>
        ConfirmDisputeDialog.show(context, closeWhen: Completer<void>().future),
  };

  for (final MapEntry(key: button, value: show) in money.entries) {
    for (final hidden in const [false, true]) {
      testWidgets(
        '$button: a tap 100 ms after a return from ${hidden ? 'the app switcher' : 'the notification shade'} is ignored, the dialog stays',
        (tester) async {
          final answer = await tapAfterReturn(
            tester,
            show,
            after: const Duration(milliseconds: 100),
            hidden: hidden,
          );
          expect(answer, isNull);
          expect(go, findsOneWidget);
          await tester.pump(MovedTapGuard.afterMove);
          await tester.tap(go);
          await settle(tester);
          expect(go, findsNothing);
        },
      );
    }

    testWidgets('$button: a tap the delay after the return goes on', (
      tester,
    ) async {
      final answer = await tapAfterReturn(
        tester,
        show,
        after: MovedTapGuard.afterMove,
      );
      expect(answer, isTrue);
    });
  }

  testWidgets(
    '« Confirm cancellation », no button of money: a tap 100 ms after a return goes on, as before',
    (tester) async {
      final answer = await tapAfterReturn(
        tester,
        CancelOrderDialog.show,
        after: const Duration(milliseconds: 100),
      );
      expect(answer, isTrue);
    },
  );
}
