import 'dart:async';
import 'dart:math';

import 'package:drift/drift.dart' show Variable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/domain/garage_keyring.dart';
import 'package:p2p/src/domain/repositories/garage_key_repository.dart';
import 'package:p2p/src/presentation/garage_cubit.dart';
import 'package:p2p/src/presentation/garage_state.dart';
import 'package:p2p/src/ui/garage/garage_key_card.dart';
import 'package:p2p/src/ui/garage/garage_profile.dart';
import 'package:p2p/src/ui/garage/robot_coordinator_panel.dart';
import 'package:p2p/testing.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/captures.dart';
import 'support/fakes.dart' show FakeTransport;
import 'support/garage_words.dart';
import 'support/harness.dart';
import 'support/note_relays.dart';

/// A restore, on the app's real composition (#364, decided on 2026-12-03): `P2pFeature().route` over `setUpP2pForTesting`, relays played in memory (never real ones), the keys of the public test phrase « abandon ×11 about » derived by the real package. The relays hold the note of a first installation whose last internal Garage Key is key 1, and answer after 15 s, as over Tor.
///
/// The real trial of 2026-12-03 had the Garage opened before the reading ended: it stayed on key 0, its arrows led nowhere until the Garage was left and shown again, and nothing on the key card said that the keys were being read.
const _net = RobosatsNetwork.mainnet;

/// The `no_screenshot` plugin behind the Garage's `PrivacyScreen`.
const _privacyChannel = MethodChannel('com.flutterplaza.no_screenshot_methods');

const _reading = "Reading your robots' backup…";

void main() {
  /// The app over the relays, the Garage not shown yet; with [chooseKey0First], key 0 chosen in the Garage before the tab is shown, as an arrow chooses it.
  Future<_App> start(
    WidgetTester tester, {
    Size size = const Size(390, 2600),
    double textScale = 1,
    bool chooseKey0First = false,
    Duration answerAfter = const Duration(seconds: 15),
  }) async {
    tester.view
      ..physicalSize = size * 3
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_privacyChannel, (call) async => true);
    addTearDown(
      () => messenger.setMockMethodCallHandler(_privacyChannel, null),
    );
    await loadCaptureFonts();
    FakeSecureStoragePlatform().install();
    final now = DateTime.utc(2026, 12, 3, 12);
    final words = TestWordsPort(noteKey: true);
    final relays = FakeNoteRelays();
    await tester.runAsync(() async {
      await words.precompute([(_net, 0), (_net, 1)], noteKeys: [_net]);
      final material = switch (await words.wordsNoteKey(_net)) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };
      final note = WordsNote.compose(
        WordsNoteKeys.fromNoteKey(material.bytes),
        WordsNoteContent(index: 1),
        now: now.subtract(const Duration(days: 2)),
        random: Random(7),
      );
      for (final relay in nostrRelaysOfNetwork(Federation.robosats, _net)) {
        relays.on(relay).add(eventOf(note));
        relays.answers[relay] = (stored, filters) async {
          await Future<void>.delayed(answerAfter);
          return NostrRelayRead(
            events: FakeNoteRelays.matching(stored, filters),
            complete: true,
            label: 'answered',
          );
        };
      }
    });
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
    final app = _App(tester, locator);
    if (chooseKey0First) {
      expect(
        await app.wait(() => locator<GarageKeyRepository>().keyring(_net)),
        isA<Ok<Object?, Failure>>(),
      );
      expect(
        await app.wait(
          () => locator<GarageKeyRepository>().select(
            _net,
            const SelectedWordsKey(0),
          ),
        ),
        isA<Ok<Object?, Failure>>(),
      );
    }
    final router = GoRouter(
      initialLocation: P2pFeature.path,
      routes: [const P2pFeature().route(locator, network: (_) => _net)],
    );
    await tester.pumpWidget(
      RepaintBoundary(
        key: captureFrame,
        child: MaterialApp.router(
          routerConfig: router,
          theme: testTheme,
          localizationsDelegates: P2pLocalizations.localizationsDelegates,
          supportedLocales: P2pLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              disableAnimations: true,
              textScaler: TextScaler.linear(textScale),
            ),
            child: child ?? const SizedBox.shrink(),
          ),
        ),
      ),
    );
    await app.pumpFor(const Duration(seconds: 1));
    return app;
  }

  for (final (size, textScale, name) in [
    (const Size(360, 800), 1.0, '360x800'),
    (const Size(320, 568), 3.0, '320x568-x3'),
  ]) {
    testWidgets(
      'the Garage opened before the reading ends ($name): key 0 with « Reading your robots\' backup… » on its card, then key 1 with no navigation, the arrows from 0 to 1, and key 1\'s robot',
      (tester) async {
        final app = await start(tester, size: size, textScale: textScale);
        await app.openGarage();
        expect(app.keyShown(), 0);
        expect(app.highest(), 0);
        // The card says the keys are being read: one line, read out once, and the robot panel says the same of robot 0 for its first 40 s.
        expect(app.onCard(_reading), findsOneWidget);
        expect(app.inPanel(_reading), findsOneWidget);
        await tester.ensureVisible(find.byType(GarageKeyCard));
        await app.pumpFor(const Duration(milliseconds: 300));
        expect(
          tester.getSemantics(
            find.descendant(
              of: find.byType(GarageKeyCard),
              matching: find.bySemanticsLabel(_reading),
            ),
          ),
          matchesSemantics(label: _reading, isLiveRegion: true),
        );
        expect(app.arrow('Next internal Garage Key'), isNull);
        await app.captureBoth('lot25-$name-pendant-la-lecture');

        // The relays answer: the card moves to key 1 by itself.
        await app.untilKey(1);
        expect(app.highest(), 1);
        expect(app.onCard(_reading), findsNothing);
        expect(app.robotShown(), await app.robotOf(1, 0));
        expect(find.text('Internal Garage Key #1'), findsOneWidget);
        await app.captureBoth('lot25-$name-apres-la-lecture');
        expect(app.arrow('Next internal Garage Key'), isNull);
        await tester.ensureVisible(find.byType(GarageKeyCard));
        await app.pumpFor(const Duration(milliseconds: 300));
        await tester.tap(find.byTooltip('Previous internal Garage Key'));
        // The keyring read again spends the budget of the vault's empty slot.
        await app.pumpFor(const Duration(seconds: 7));
        expect(app.keyShown(), 0);
        expect(app.robotShown(), await app.robotOf(0, 0));
        await tester.ensureVisible(find.byType(GarageKeyCard));
        await app.pumpFor(const Duration(milliseconds: 300));
        await tester.tap(find.byTooltip('Next internal Garage Key'));
        await app.pumpFor(const Duration(seconds: 7));
        expect(app.keyShown(), 1);
        expect(await app.selection(), (1, 0));
        await app.close();
      },
    );
  }

  testWidgets(
    '« New Garage Key » opened while the note is read closes when the card moves to the key of the note, and no key is made (functional review of PR 367, C1)',
    (tester) async {
      final app = await start(tester);
      await app.openGarage();
      expect(app.keyShown(), 0);
      await tester.ensureVisible(find.text('New internal Garage Key'));
      await app.pumpFor(const Duration(milliseconds: 300));
      await tester.tap(find.text('New internal Garage Key'));
      await app.pumpFor(const Duration(seconds: 1));
      expect(find.text('Create internal Garage Key #1'), findsOneWidget);
      await app.untilKey(1);
      expect(find.text('Create internal Garage Key #1'), findsNothing);
      expect(find.text('New Garage Key'), findsNothing);
      expect(app.highest(), 1);
      expect(await app.selection(), (1, 0));
      await app.close();
    },
  );

  testWidgets(
    'the Garage opened after the reading ended: key 1 at once, chosen, nothing on its card',
    (tester) async {
      // The relays answer after the opening of the tab wrote the selection of the key of new trades (its read of the vault's empty slot spends its whole budget, 4.5 s), as over Tor.
      final app = await start(tester, answerAfter: const Duration(seconds: 10));
      await app.pumpFor(const Duration(seconds: 25));
      await app.openGarage();
      expect(app.keyShown(), 1);
      expect(app.highest(), 1);
      expect(app.onCard(_reading), findsNothing);
      expect(app.robotShown(), await app.robotOf(1, 0));
      expect(await app.selection(), (1, 0));
      await app.close();
    },
  );

  testWidgets(
    'key 0 chosen before the reading: nothing on its card while the note is read, key 1 activated and key 0 kept',
    (tester) async {
      final app = await start(tester, chooseKey0First: true);
      await app.openGarage();
      expect(app.keyShown(), 0);
      expect(app.onCard(_reading), findsNothing);
      // The panel of robot 0 still waits for the note, as before #364.
      expect(app.inPanel(_reading), findsOneWidget);
      for (var i = 0; i < 40 && app.highest() < 1; i++) {
        await app.pumpFor(const Duration(seconds: 1));
      }
      // The arrows reach the key the note activated, the card stays on the key chosen.
      expect(app.highest(), 1);
      expect(app.keyShown(), 0);
      expect(app.arrow('Next internal Garage Key'), isNotNull);
      expect(await app.selection(), (0, 0));
      await app.close();
    },
  );

  testWidgets(
    '« New Garage Key » opened on key 0 chosen before the reading closes when the note activates key 1 under the same card, and no key is made (#368)',
    (tester) async {
      final app = await start(tester, chooseKey0First: true);
      await app.openGarage();
      expect(app.keyShown(), 0);
      expect(app.highest(), 0);
      final card = tester.state(find.byType(GarageKeyCard));
      await tester.ensureVisible(find.text('New internal Garage Key'));
      await app.pumpFor(const Duration(milliseconds: 300));
      await tester.tap(find.text('New internal Garage Key'));
      await app.pumpFor(const Duration(seconds: 1));
      expect(find.text('Create internal Garage Key #1'), findsOneWidget);
      for (var i = 0; i < 40 && app.highest() < 1; i++) {
        await app.pumpFor(const Duration(seconds: 1));
      }
      await app.pumpFor(const Duration(seconds: 2));
      // Key 1 is activated by the note while the card stays on key 0, the same card: only the highest key moved under the dialog.
      expect(app.highest(), 1);
      expect(app.keyShown(), 0);
      expect(tester.state(find.byType(GarageKeyCard)), same(card));
      // The dialog named a key « Create » would no longer activate: it is closed, and nothing was made.
      expect(find.text('Create internal Garage Key #1'), findsNothing);
      expect(find.text('New Garage Key'), findsNothing);
      expect(app.highest(), 1);
      expect(await app.selection(), (0, 0));
      // Opened again, it names the key after the note's.
      await tester.ensureVisible(find.text('New internal Garage Key'));
      await app.pumpFor(const Duration(milliseconds: 300));
      await tester.tap(find.text('New internal Garage Key'));
      await app.pumpFor(const Duration(seconds: 1));
      expect(find.text('Create internal Garage Key #2'), findsOneWidget);
      await app.close();
    },
  );
}

/// The app of one test: its container, and what the Garage shows.
final class _App {
  final WidgetTester tester;
  final GetIt locator;

  _App(this.tester, this.locator);

  Future<void> pumpFor(Duration duration) async {
    final steps = duration.inMilliseconds ~/ 100;
    for (var i = 0; i < steps; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// The Garage of the tab, once its vault's empty slot was settled with its whole budget.
  Future<void> openGarage() async {
    await tester.tap(find.text('Garage'));
    await pumpFor(const Duration(seconds: 8));
  }

  GarageWithKey _state() => switch (BlocProvider.of<GarageCubit>(
    tester.element(find.byType(GarageProfile, skipOffstage: false)),
  ).state) {
    final GarageWithKey state => state,
    final other => throw StateError('$other'),
  };

  int? keyShown() => _state().key.index;

  int highest() => _state().highest ?? -1;

  String robotShown() => _state().robot.nickname;

  /// The nickname of robot [robot] of internal Garage Key [key], derived as the Garage derives it.
  Future<String> robotOf(int key, int robot) async => switch (await wait(
    () => locator<GarageKeyRepository>().derived(_net, key),
  )) {
    Ok(value: final garageKey) => switch (garageKey.firstUsableRobot(robot)) {
      Ok(:final value) => value.identity.nickname,
      Err(:final failure) => throw StateError('$failure'),
    },
    Err(:final failure) => throw StateError('$failure'),
  };

  Finder onCard(String text) => find.descendant(
    of: find.byType(GarageKeyCard),
    matching: find.text(text),
  );

  Finder inPanel(String text) => find.descendant(
    of: find.byType(RobotCoordinatorPanel),
    matching: find.text(text),
  );

  /// The callback of the arrow of the card named [tooltip], `null` when it is disabled.
  VoidCallback? arrow(String tooltip) => tester
      .widget<IconButton>(
        find.ancestor(
          of: find.byTooltip(tooltip),
          matching: find.byType(IconButton),
        ),
      )
      .onPressed;

  /// Pumps until the card shows internal Garage Key [index], within a minute.
  Future<void> untilKey(int index) async {
    for (var i = 0; i < 60 && keyShown() != index; i++) {
      await pumpFor(const Duration(seconds: 1));
    }
    expect(keyShown(), index);
    await pumpFor(const Duration(seconds: 2));
  }

  /// The robot panel and the key card in one frame, scrolled so that both are on the screen when the screen holds them, when captures are asked.
  Future<void> captureBoth(String name) async {
    if (captureDirectory == null) return;
    await tester.ensureVisible(find.byType(RobotCoordinatorPanel));
    await pumpFor(const Duration(milliseconds: 300));
    await capture(tester, '$name-panneau');
    await tester.ensureVisible(find.byType(GarageKeyCard));
    await pumpFor(const Duration(milliseconds: 300));
    await capture(tester, '$name-carte');
  }

  /// The selection recorded on the network: its index and whether it is the default of a first opening.
  Future<(int?, int)> selection() async {
    final row = await wait(
      () => locator<P2pDatabase>()
          .customSelect(
            'SELECT key_index, by_default FROM selected_garage_keys WHERE network = ?',
            variables: [Variable.withString('mainnet')],
          )
          .getSingle(),
    );
    return (row.read<int?>('key_index'), row.read<int>('by_default'));
  }

  /// Runs [run] under the test's fake clock, pumping frames until it ends.
  Future<T> wait<T>(Future<T> Function() run) async {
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

  Future<void> close() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 61));
  }
}
