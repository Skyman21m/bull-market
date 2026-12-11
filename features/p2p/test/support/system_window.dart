import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// A window of the system opened over the app and closed (#299): the notification shade or a permission dialog (`inactive` then `resumed`), or, [hidden], the app switcher (`inactive`, `hidden`, `paused`, then back), as the engine tells them to the test's binding; a frame after each.
Future<void> returnFromSystemWindow(
  WidgetTester tester, {
  bool hidden = false,
}) async {
  for (final state in [
    AppLifecycleState.inactive,
    if (hidden) ...const [
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
    ],
    AppLifecycleState.resumed,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(state);
    await tester.pump();
  }
}
