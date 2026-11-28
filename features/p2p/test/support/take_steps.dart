import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/src/ui/take_read_dialog.dart';
import 'package:p2p/src/ui/widgets/moved_tap_guard.dart';

import 'harness.dart';

/// After « Take Order »: the order read, then, when there is something to read, « Continue » of the dialog before the take once its guard is over (#319); until [done], « Done » of « Store your garage key », shows. [advance] moves the app's clock with the frames.
Future<void> passReadStep(
  WidgetTester tester,
  Finder done, {
  required void Function(Duration by) advance,
}) async {
  final go = find.byKey(TakeReadDialog.continueButton);
  for (var i = 0; i < 480; i++) {
    if (done.evaluate().isNotEmpty) {
      await settle(tester);
      return;
    }
    if (go.evaluate().isNotEmpty) {
      await tester.pump(MovedTapGuard.afterMove);
      await tester.ensureVisible(go);
      await tester.pump();
      await tester.tap(go);
      await settle(tester);
      continue;
    }
    advance(const Duration(milliseconds: 250));
    await tester.pump(const Duration(milliseconds: 250));
  }
  fail('never shown: $done');
}
