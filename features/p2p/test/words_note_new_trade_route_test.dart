import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/trade_robots.dart';
import 'package:p2p/testing.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/fakes.dart' show FakeTransport;
import 'support/garage_words.dart';
import 'support/harness.dart';
import 'support/note_relays.dart';

/// The robot of a link is never taken by a new trade (#81, design note `docs/design/garage-key-from-the-words.md` § 4, « A robot of a link is in use: no new trade ever takes it »), on the app's real composition (`P2pFeature().route` over `setUpP2pForTesting`, coordinators and relays played in memory, never real ones). A « reinstall »: a new book, the same words « abandon ×11 about », no RoboSats note, relays that hold the note of the words another installation wrote, naming robot 0 of key 0 at temple and robot 1 of key 0 at temple and at lake (a conflict). Before the second half of step 5, the first new trade after the reading took robot 0 again, at lake: its credential went to a second coordinator. It now takes robot 2.
///
/// It names nothing that the first half of step 5 did not have, so that it plays on that code too.
const _net = RobosatsNetwork.mainnet;

/// The `no_screenshot` plugin behind the Garage's `PrivacyScreen`.
const _privacyChannel = MethodChannel('com.flutterplaza.no_screenshot_methods');

void main() {
  testWidgets(
    'after a reinstall, the first new trade takes neither the robot a link bound nor the one two links name, and binds no robot of a link to another coordinator',
    (tester) async {
      tester.view
        ..physicalSize = const Size(390 * 3, 2600 * 3)
        ..devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_privacyChannel, (call) async => true);
      addTearDown(
        () => messenger.setMockMethodCallHandler(_privacyChannel, null),
      );
      FakeSecureStoragePlatform().install();
      final now = DateTime.utc(2026, 12, 2, 12);
      final words = TestWordsPort(noteKey: true);
      final relays = FakeNoteRelays();
      final noteRelays = nostrRelaysOfNetwork(Federation.robosats, _net);
      Coordinator coordinator(String alias) =>
          Federation.robosats.byAlias(alias) ?? (throw StateError(alias));
      WordsNoteCoordinator tagOf(String alias) {
        final identity =
            CoordinatorIdentity.of(coordinator(alias), _net) ??
            (throw StateError('a coordinator without an onion address'));
        return WordsNoteCoordinator.ofIdentity(
          network: _net,
          alias: identity.alias,
          onion: identity.onion,
          nodeKeys: identity.nodeKeys,
          nostrKey: identity.nostrKey,
        );
      }

      await tester.runAsync(() async {
        await words.precompute([(_net, 0)], noteKeys: [_net]);
        final material = switch (await words.wordsNoteKey(_net)) {
          Ok(:final value) => value,
          Err(:final failure) => throw StateError('$failure'),
        };
        final note = WordsNote.compose(
          WordsNoteKeys.fromNoteKey(material.bytes),
          WordsNoteContent(
            index: 0,
            coordinators: [tagOf('temple'), tagOf('lake')],
            links: [
              WordsNoteLink.internal(0, 0, tagOf('temple'), open: true),
              WordsNoteLink.internal(0, 1, tagOf('temple')),
              WordsNoteLink.internal(0, 1, tagOf('lake')),
            ],
          ),
          now: now.subtract(const Duration(days: 2)),
          random: Random(11),
        );
        for (final relay in noteRelays) {
          relays.on(relay).add(eventOf(note));
        }
      });

      final transport = FakeTransport(network: _net);
      final locator = GetIt.asNewInstance();
      addTearDown(locator.reset);
      setUpP2pForTesting(
        locator,
        transport: transport,
        torStates: () => Stream.value(P2pTorState.ready),
        clock: () => now,
        garageKeys: Secrets(scratchDirectory: () async => '.').garageKeys(),
        derivedGarageKeys: words,
        noteRelays: relays,
        noteCompute: InlineNoteCompute(),
      );
      final router = GoRouter(
        initialLocation: P2pFeature.path,
        routes: [const P2pFeature().route(locator, network: (_) => _net)],
      );
      await tester.pumpWidget(routerHarness(router));
      final database = locator<P2pDatabase>();
      Future<int> linksRead() async => (await _wait(
        tester,
        () => database
            .customSelect('SELECT count(*) AS n FROM words_note_links')
            .getSingle(),
      )).read<int>('n');
      for (var i = 0; i < 200 && await linksRead() < 3; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(await linksRead(), 3);

      // The first new trade of the key, at lake.
      final reserved = await _wait(
        tester,
        () => locator<TradeRobots>().robotForNewTrade(_net, coordinator('lake')),
      );
      final index = switch (reserved) {
        Ok(:final value) => value.robot.accountIndex,
        Err(:final failure) => throw StateError('$failure'),
      };
      final bindings = await _wait(
        tester,
        () => database
            .customSelect(
              'SELECT robot_index, coordinator_alias FROM robot_bindings '
              'ORDER BY robot_index',
            )
            .get(),
      );
      final bound = {
        for (final row in bindings)
          row.read<int>('robot_index'): row.read<String>('coordinator_alias'),
      };
      // Robot 0 never goes to lake; robot 1, which two links name, is bound nowhere; the trade takes robot 2.
      expect(bound[0], isNot('lake'));
      expect(bound.containsKey(1), isFalse);
      expect(index, 2);
      expect(bound[2], 'lake');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 61));
    },
  );
}

/// Runs [run] under the test's fake clock, pumping frames until it ends.
Future<T> _wait<T>(WidgetTester tester, Future<T> Function() run) async {
  late T value;
  Object? error;
  var done = false;
  unawaited(
    run().then(
      (v) {
        value = v;
        done = true;
      },
      onError: (Object e) {
        error = e;
        done = true;
      },
    ),
  );
  for (var i = 0; i < 400 && !done; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
  if (error case final error?) throw error;
  if (!done) throw StateError('never done');
  return value;
}
