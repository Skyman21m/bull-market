import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/data/garage_key_book_repository_impl.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/domain/garage_keyring.dart';
import 'package:p2p/src/domain/repositories/words_note_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/testing.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/fakes.dart' show FakeTransport;
import 'support/garage_words.dart';
import 'support/harness.dart';
import 'support/note_relays.dart';

/// The note of the words on the app's real composition (#81, design note `docs/design/garage-key-from-the-words.md` § 4): `setUpP2pForTesting` registers `WordsNoteSync` through the locator's own lines over relays played in memory (never a real relay), with the keys of the public test phrase « abandon ×11 about » derived by the real package. A « reinstall »: a new book, the same words, relays that hold the note another installation wrote. After the first showing of the P2P tab, the links read are in the book, the key number is found again, and no binding is written.
const _net = RobosatsNetwork.testnet;

/// The `no_screenshot` plugin behind the Garage's `PrivacyScreen`.
const _privacyChannel = MethodChannel('com.flutterplaza.no_screenshot_methods');

void main() {
  testWidgets(
    'a reinstall: after the first showing of the tab, the links are read, the key number is back, and robot_bindings is empty',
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
      final now = DateTime.utc(2026, 12, 1, 12);
      final words = TestWordsPort(noteKey: true);
      final relays = FakeNoteRelays();
      final noteRelays = nostrRelaysOfNetwork(Federation.robosats, _net);
      final temple = Federation.robosats.coordinators.firstWhere(
        (coordinator) => coordinator.shortAlias == 'temple',
      );
      final lake = Federation.robosats.coordinators.firstWhere(
        (coordinator) => coordinator.shortAlias == 'lake',
      );
      WordsNoteCoordinator tagOf(Coordinator coordinator) {
        final identity =
            CoordinatorIdentity.of(coordinator, _net) ??
            (throw StateError('a coordinator without an onion address'));
        return WordsNoteCoordinator.ofIdentity(
          network: _net,
          alias: identity.alias,
          onion: identity.onion,
          nodeKeys: identity.nodeKeys,
          nostrKey: identity.nostrKey,
        );
      }

      // The keys the Garage and the note need, derived for real before the fake clock runs; the note another installation wrote, held by both relays of testnet.
      await tester.runAsync(() async {
        await words.precompute(
          [(_net, 0), (_net, 1), (_net, 2)],
          noteKeys: [_net],
        );
        final material = switch (await words.wordsNoteKey(_net)) {
          Ok(:final value) => value,
          Err(:final failure) => throw StateError('$failure'),
        };
        final note = WordsNote.compose(
          WordsNoteKeys.fromNoteKey(material.bytes),
          WordsNoteContent(
            index: 2,
            coordinators: [tagOf(temple), tagOf(lake)],
            links: [
              WordsNoteLink.internal(0, 0, tagOf(temple)),
              WordsNoteLink.internal(1, 3, tagOf(lake), open: true),
              WordsNoteLink.external(
                '1df8c2da915a1a13${'cd' * 24}',
                4,
                tagOf(temple),
              ),
            ],
          ),
          now: now.subtract(const Duration(days: 3)),
          random: Random(7),
        );
        for (final relay in noteRelays) {
          relays.on(relay).add(eventOf(note));
        }
      });
      words.noteKeysAsked.clear();

      final locator = GetIt.asNewInstance();
      addTearDown(locator.reset);
      setUpP2pForTesting(
        locator,
        transport: FakeTransport(network: _net),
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
      List<WordsNoteLinkRead> links = const [];
      for (var i = 0; i < 200 && links.length < 3; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        links = await _wait(
          tester,
          () async =>
              switch (await locator<WordsNoteRepository>().linksOf(_net)) {
                Ok(:final value) => value,
                Err() => const <WordsNoteLinkRead>[],
              },
        );
      }
      expect(
        links.map((link) => (link.link.key, link.link.robot, link.link.open)),
        unorderedEquals([
          ('0', 0, false),
          ('1', 3, true),
          ('x1df8c2da915a1a13', 4, false),
        ]),
      );
      // The key number is back: keys 0 to 2 activated, the key of new trades untouched.
      final book = GarageKeyBookRepositoryImpl(database, clock: () => now);
      List<ActivatedGarageKey> activated = const [];
      for (var i = 0; i < 100 && activated.length < 3; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        activated = await _wait(
          tester,
          () async => switch (await book.activatedKeys(_net)) {
            Ok(:final value) => value,
            Err() => const <ActivatedGarageKey>[],
          },
        );
      }
      expect(activated.map((key) => key.index), [0, 1, 2]);
      expect(
        await _wait(tester, () => book.selected(_net)),
        isA<Ok<GarageKeySelection?, Failure>>().having(
          (ok) => ok.value,
          'selected',
          anyOf(isNull, const SelectedWordsKey(0)),
        ),
      );
      // And robot_bindings is empty: no binding comes from a link in this step.
      final bindings = await _wait(
        tester,
        () => database
            .customSelect('SELECT count(*) AS n FROM robot_bindings')
            .getSingle(),
      );
      expect(bindings.read<int>('n'), 0);
      expect(words.noteKeysAsked, isNotEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      // The robots bound again are read in the background one after the other, each after its wait (#365): let the last one end.
      await tester.pump(const Duration(seconds: 181));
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
