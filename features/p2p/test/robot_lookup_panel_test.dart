import 'dart:async';
import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/repositories/words_note_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/robot_lookup_memory.dart';
import 'package:p2p/src/domain/usecases/acknowledge_garage_key_history_usecase.dart';
import 'package:p2p/src/domain/usecases/close_robot_sessions_usecase.dart';
import 'package:p2p/src/domain/usecases/fetch_coordinator_info_usecase.dart';
import 'package:p2p/src/domain/usecases/list_robot_hosts_usecase.dart';
import 'package:p2p/src/domain/usecases/look_up_robot_usecase.dart';
import 'package:p2p/src/domain/usecases/release_robot_usecase.dart';
import 'package:p2p/src/domain/usecases/watch_p2p_tor_state_usecase.dart';
import 'package:p2p/src/domain/words_note_links.dart';
import 'package:p2p/src/presentation/coordinator_details_cubit.dart';
import 'package:p2p/src/presentation/robot_coordinator_cubit.dart';
import 'package:p2p/src/presentation/robot_coordinator_state.dart';
import 'package:p2p/src/ui/garage/robot_coordinator_panel.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';

import 'support/fakes.dart' show FakeTor, FakeTransport;
import 'support/harness.dart';
import 'support/note_relays.dart';
import 'support/robot_coordinators.dart';
import 'support/words_note_device.dart';

/// The Garage's robot panel while a robot nothing on the device places is looked up at every coordinator (#360, step 8 of the design note; decided on 2026-12-01 with no button, and on 2026-12-03: as the reference client does, in the compact form of the mock-ups): the real cubit and panel over the feature's real database, repositories and use cases, coordinators played in memory (never real ones), in English.
///
/// When the lookup starts (two seconds after the robot is shown, never while the note of the words is read, never before Tor is ready, never for a robot left before), what the panel shows before, during and after it, the memory of the run, « Retry » on one line, and the panel at 320 × 568 with a large text.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  const network = RobosatsNetwork.mainnet;
  final now = DateTime.utc(2026, 12, 3, 12);
  // Fixed test bytes 0x01 to 0x20, standing for internal Garage Key 0 of the words; 0x41 to 0x60, for the external key.
  GarageKey keyOf(int first) => switch (GarageKey.fromBytes(
    Uint8List.fromList(List<int>.generate(32, (i) => i + first)),
  )) {
    Ok(:final value) => value,
    Err(:final failure) => throw StateError('$failure'),
  };
  final internalKey = NetworkGarageKey(network, keyOf(1));
  final externalKey = NetworkGarageKey(network, keyOf(0x41));
  NetworkRobot robotAt(int index) =>
      switch (internalKey.firstUsableRobot(index)) {
        Ok(:final value) when value.accountIndex == index => value,
        _ => throw StateError('no robot $index'),
      };
  Coordinator coordinator(String alias) =>
      Federation.robosats.byAlias(alias) ?? (throw StateError(alias));
  final six = Federation.robosats.on(network);
  String hostOf(String alias) => FakeRobotCoordinators.hostOf(alias, network);

  late Map<RobotHashId, RobotPgpKey> pairs;
  setUpAll(() {
    pairs = {
      for (final robot in [robotAt(0), robotAt(1)])
        robot.identity.hashId: pairOf(robot.identity),
    };
  });

  late FakeRobotCoordinators coordinators;
  late WordsNoteDevice phone;
  late FakeTor tor;
  late RobotLookupMemory memory;

  setUp(() {
    coordinators = FakeRobotCoordinators([
      for (var i = 0; i < 4; i++) robotAt(i).identity,
    ]);
    tor = FakeTor();
    memory = RobotLookupMemory();
  });

  /// Robot 0 kept by [alias] with its own pair, or robot [pairFrom]'s (a pair its token does not prove), and [fields] in every answer of that coordinator.
  void keptBy(String alias, Map<String, Object?> fields, {int pairFrom = 0}) {
    coordinators.keepFor(
      robotAt(0).identity,
      alias,
      network,
      pairs[robotAt(pairFrom).identity.hashId] ?? (throw StateError('no pair')),
    );
    coordinators.kept[(hostOf(alias), robotAt(0).identity.sessionKey)]?.addAll(
      fields,
    );
  }

  /// The requests each coordinator received, by alias.
  Map<String, int> received() {
    final byHost = {for (final each in six) hostOf(each.shortAlias): each};
    final sent = <String, int>{};
    for (final request in coordinators.requests) {
      expect(
        (request.headers['Authorization'] ?? '').split(' | '),
        hasLength(1),
        reason: 'the short header only',
      );
      final alias = byHost[request.url.host]?.shortAlias ?? '?';
      sent[alias] = (sent[alias] ?? 0) + 1;
    }
    return sent;
  }

  Map<String, int> everyone([int times = 1]) => {
    for (final each in six) each.shortAlias: times,
  };

  Future<void> pumpFor(WidgetTester tester, Duration duration) async {
    for (var i = 0; i < duration.inMilliseconds ~/ 50; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  /// [run] outside the fake clock.
  Future<T> real<T>(WidgetTester tester, Future<T> Function() run) async =>
      (await tester.runAsync(run)) as T;

  Future<void> book(WidgetTester tester) => real(tester, () async {
    phone = await WordsNoteDevice(
      P2pDatabase.forTesting(NativeDatabase.memory()),
      coordinators,
      FakeNoteRelays(),
      pairs,
      () => throw StateError('no note in this test'),
      now: () => now,
      internalKey: internalKey,
      externalKey: externalKey,
      delay: (_) => Completer<void>().future,
    ).withInternalKey();
    addTearDown(phone.database.close);
  });

  /// The panel of robot [index], Tor ready unless [torReady] is false; nothing pumped after it is built.
  Future<RobotCoordinatorCubit> showPanel(
    WidgetTester tester,
    int index, {
    Future<void>? Function(RobosatsNetwork network)? noteReading,
    double width = 390,
    double height = 844,
    double textScale = 1,
    bool torReady = true,
    Locale locale = const Locale('en'),
    DateTime Function()? clock,
  }) async {
    tester.view
      ..physicalSize = Size(width * 3, height * 3)
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final cubit = RobotCoordinatorCubit(
      internalKey,
      index,
      phone.standing,
      phone.put,
      phone.read,
      ReleaseRobotUsecase(
        phone.limiter,
        CloseRobotSessionsUsecase(RecordingSessions()),
      ),
      WatchP2pTorStateUsecase(() => tor),
      ListRobotHostsUsecase(Federation.robosats, phone.limiter),
      AcknowledgeGarageKeyHistoryUsecase(phone.bindingsRepository),
      notePasses: phone.bindings.passes,
      noteReading: noteReading,
      readAtNamed: phone.readAtNamed,
      lookUp: LookUpRobotUsecase(
        phone.fetch,
        phone.bindingsRepository,
        phone.limiter,
        Federation.robosats,
        memory,
        standing: phone.records.newTradeStandingOf,
        clock: () => now,
      ),
      // The test's fake clock, which the pumps move: the 40 s of a reading are measured from the first panel that said it (#352).
      now: clock ?? () => tester.binding.clock.now(),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: testTheme,
        locale: locale,
        localizationsDelegates: P2pLocalizations.localizationsDelegates,
        supportedLocales: P2pLocalizations.supportedLocales,
        home: Scaffold(
          body: BlocProvider(
            key: ValueKey(('panel', index, identityHashCode(cubit))),
            create: (_) => cubit..load(),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: RobotCoordinatorPanel(
                nickname: robotAt(index).identity.nickname,
                network: network,
                coordinatorDetails: (request) => CoordinatorDetailsCubit(
                  request,
                  FetchCoordinatorInfoUsecase(
                    CoordinatorClient(
                      FakeTransport(network: network),
                      clock: () => now,
                    ),
                  ),
                  now: now,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    if (torReady) tor.embedded.ready();
    await tester.pump(const Duration(milliseconds: 50));
    return cubit;
  }

  P2pLocalizations l10n(WidgetTester tester) =>
      P2pLocalizations.of(tester.element(find.byType(RobotCoordinatorPanel)));

  Finder inPanel(String text) => find.descendant(
    of: find.byType(RobotCoordinatorPanel),
    matching: find.text(text),
  );

  /// The lines [richText] takes in the width it was given, or the lines [only] takes alone in that width and style: more than one for a word broken inside.
  int linesOf(WidgetTester tester, Finder richText, {String? only}) {
    final widget = tester.widget<RichText>(richText);
    final box = tester.renderObject<RenderBox>(richText);
    final style = widget.text.style;
    final painter = TextPainter(
      text: only == null ? widget.text : TextSpan(text: only, style: style),
      textDirection: TextDirection.ltr,
      textScaler: widget.textScaler,
    )..layout(maxWidth: box.size.width + 0.01);
    final lines = painter.computeLineMetrics().length;
    painter.dispose();
    return lines;
  }

  testWidgets(
    'before two seconds: the title, one bar and the six coordinators, nothing under them, nothing sent; then one short request each, « Looking for orders! » under each; no coordinator knows the robot: the panel of today, « Select Host » enabled',
    (tester) async {
      await book(tester);
      final hold = Completer<void>();
      coordinators.hold = hold;
      final cubit = await showPanel(tester, 0);
      await pumpFor(tester, const Duration(milliseconds: 1500));
      final texts = l10n(tester);
      expect(cubit.state, isA<RobotLookingUp>());
      expect(inPanel(texts.p2pRobotCoordinatorsTitle), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      for (final each in six) {
        expect(inPanel(each.longAlias), findsOneWidget, reason: each.longAlias);
      }
      expect(inPanel(texts.p2pRobotLookingForOrders), findsNothing);
      expect(inPanel(texts.p2pRobotSelectHost), findsNothing);
      expect(coordinators.requests, isEmpty);
      await pumpFor(tester, const Duration(seconds: 1));
      expect(received(), everyone());
      expect(inPanel(texts.p2pRobotLookingForOrders), findsNWidgets(6));
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      hold.complete();
      await pumpFor(tester, const Duration(seconds: 1));
      expect(inPanel(texts.p2pRobotCoordinatorTitle), findsOneWidget);
      expect(inPanel(texts.p2pRobotNoCoordinator), findsOneWidget);
      expect(inPanel(texts.p2pRobotSelectHost), findsOneWidget);
      expect(
        (cubit.state as RobotWithoutCoordinator).lookedUp,
        isEmpty,
        reason: 'the panel of today, no line',
      );
      expect(inPanel(coordinator('temple').longAlias), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      // Over a minute more: nothing more sent.
      await pumpFor(tester, const Duration(seconds: 65));
      expect(received(), everyone());
      expect(await real(tester, phone.bindingRows), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('a robot left before two seconds is asked of nobody', (
    tester,
  ) async {
    await book(tester);
    await showPanel(tester, 0);
    await pumpFor(tester, const Duration(milliseconds: 1500));
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpFor(tester, const Duration(seconds: 5));
    expect(coordinators.requests, isEmpty);
  });

  testWidgets(
    'while the note of the words is read: « Reading your robots\' backup… », nothing sent; the reading over, the lookup starts',
    (tester) async {
      await book(tester);
      final reading = Completer<void>();
      final cubit = await showPanel(
        tester,
        0,
        noteReading: (_) => reading.isCompleted ? null : reading.future,
      );
      await pumpFor(tester, const Duration(seconds: 10));
      expect(cubit.state, isA<RobotReadingNote>());
      expect(inPanel(l10n(tester).p2pRobotReadingBackup), findsOneWidget);
      expect(coordinators.requests, isEmpty);
      reading.complete();
      await pumpFor(tester, const Duration(seconds: 2));
      expect(received(), everyone());
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'the 40 s of « Reading your robots\' backup… » count per reading, not per panel: another robot shown 30 s later says it 10 s more, then is looked up; one shown after the 40 s, at once (#352)',
    (tester) async {
      await book(tester);
      // A reading that does not end in this test.
      final reading = Completer<void>();
      Future<void>? underway(RobosatsNetwork _) => reading.future;
      final first = await showPanel(tester, 0, noteReading: underway);
      await pumpFor(tester, const Duration(seconds: 30));
      expect(first.state, isA<RobotReadingNote>());
      // Another robot shown, as with the arrows or the Garage opened again: the panel built anew, the same reading.
      final second = await showPanel(tester, 1, noteReading: underway);
      expect(second.state, isA<RobotReadingNote>());
      expect(inPanel(l10n(tester).p2pRobotReadingBackup), findsOneWidget);
      await pumpFor(tester, const Duration(seconds: 9));
      expect(second.state, isA<RobotReadingNote>());
      expect(coordinators.requests, isEmpty);
      // 40 s after the first panel said it: the line ends, the robot is looked up.
      await pumpFor(tester, const Duration(seconds: 3));
      expect(second.state, isNot(isA<RobotReadingNote>()));
      expect(inPanel(l10n(tester).p2pRobotReadingBackup), findsNothing);
      expect(received(), everyone());
      // A robot shown after the 40 s: no line at all.
      final third = await showPanel(tester, 2, noteReading: underway);
      await pumpFor(tester, const Duration(seconds: 1));
      expect(third.state, isA<RobotLookingUp>());
      expect(inPanel(l10n(tester).p2pRobotReadingBackup), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      reading.complete();
    },
  );

  testWidgets(
    'a clock set back while a reading is said counts as no time passed: another robot shown then says it 40 s from then, never longer (#425)',
    (tester) async {
      await book(tester);
      final reading = Completer<void>();
      Future<void>? underway(RobosatsNetwork _) => reading.future;
      var setBack = Duration.zero;
      DateTime clock() => tester.binding.clock.now().subtract(setBack);
      final first = await showPanel(
        tester,
        0,
        noteReading: underway,
        clock: clock,
      );
      await pumpFor(tester, const Duration(seconds: 10));
      expect(first.state, isA<RobotReadingNote>());
      // The device's clock set back an hour, then another robot shown: the same reading.
      setBack = const Duration(hours: 1);
      final second = await showPanel(
        tester,
        1,
        noteReading: underway,
        clock: clock,
      );
      expect(second.state, isA<RobotReadingNote>());
      await pumpFor(tester, const Duration(seconds: 39));
      expect(second.state, isA<RobotReadingNote>());
      expect(coordinators.requests, isEmpty);
      // 40 s after it was shown, not an hour more: the line ends, the robot is looked up.
      await pumpFor(tester, const Duration(seconds: 3));
      expect(second.state, isNot(isA<RobotReadingNote>()));
      expect(inPanel(l10n(tester).p2pRobotReadingBackup), findsNothing);
      expect(received(), everyone());
      await tester.pumpWidget(const SizedBox.shrink());
      reading.complete();
    },
  );

  testWidgets(
    'a new reading starts a full 40 s again: a robot shown when the first reading ended and another one runs says it 40 s from then (#425)',
    (tester) async {
      await book(tester);
      var reading = Completer<void>();
      Future<void>? underway(RobosatsNetwork _) =>
          reading.isCompleted ? null : reading.future;
      final first = await showPanel(tester, 0, noteReading: underway);
      await pumpFor(tester, const Duration(seconds: 30));
      expect(first.state, isA<RobotReadingNote>());
      // The Garage left, the first reading over, then another reading of the same network.
      await tester.pumpWidget(const SizedBox.shrink());
      reading.complete();
      reading = Completer<void>();
      final second = await showPanel(tester, 1, noteReading: underway);
      expect(second.state, isA<RobotReadingNote>());
      // 50 s after the first reading was first said, 20 s after the second: still said.
      await pumpFor(tester, const Duration(seconds: 20));
      expect(second.state, isA<RobotReadingNote>());
      expect(inPanel(l10n(tester).p2pRobotReadingBackup), findsOneWidget);
      expect(coordinators.requests, isEmpty);
      await pumpFor(tester, const Duration(seconds: 19));
      expect(second.state, isA<RobotReadingNote>());
      // 40 s after the second reading was first said: the line ends, the robot is looked up.
      await pumpFor(tester, const Duration(seconds: 3));
      expect(second.state, isNot(isA<RobotReadingNote>()));
      expect(received(), everyone());
      await tester.pumpWidget(const SizedBox.shrink());
      reading.complete();
    },
  );

  testWidgets(
    'Tor not ready: the coordinators and the Tor line, nothing sent; Tor ready, the lookup starts',
    (tester) async {
      await book(tester);
      final cubit = await showPanel(tester, 0, torReady: false);
      tor.embedded.connecting();
      await pumpFor(tester, const Duration(seconds: 5));
      expect(cubit.state, isA<RobotLookingUp>());
      expect(inPanel(l10n(tester).p2pTorConnecting), findsOneWidget);
      expect(coordinators.requests, isEmpty);
      tor.embedded.ready();
      await pumpFor(tester, const Duration(seconds: 2));
      expect(received(), everyone());
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'one coordinator knows the robot: bound there, the panel of a robot bound under the singular title; shown again, it is read at that coordinator only',
    (tester) async {
      keptBy('temple', {'active_order_id': 4242});
      await book(tester);
      await showPanel(tester, 0);
      await pumpFor(tester, const Duration(seconds: 3));
      final texts = l10n(tester);
      expect(inPanel(texts.p2pRobotCoordinatorTitle), findsOneWidget);
      expect(inPanel(coordinator('temple').longAlias), findsOneWidget);
      expect(inPanel(coordinator('lake').longAlias), findsNothing);
      expect(inPanel(texts.p2pRobotActiveOrder('4242')), findsOneWidget);
      expect(await real(tester, phone.bindingRows), [
        (0, 'temple', 'acknowledged'),
      ]);
      expect(received(), everyone());
      await tester.pumpWidget(const SizedBox.shrink());
      await showPanel(tester, 0);
      await pumpFor(tester, const Duration(seconds: 3));
      expect(received(), {...everyone(), 'temple': 2});
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'two coordinators know the robot, neither with an order in progress (#383: one alone with an order in progress would bind it): their lines with their orders, the sentence on a robot used in a trade once, nothing bound, no button; shown again in the run, nothing sent',
    (tester) async {
      keptBy('temple', {'last_order_id': 4241});
      keptBy('lake', {'last_order_id': 1717});
      await book(tester);
      final cubit = await showPanel(tester, 0);
      await pumpFor(tester, const Duration(seconds: 3));
      final texts = l10n(tester);
      expect(cubit.state, isA<RobotLookingUp>());
      expect(inPanel(texts.p2pRobotCoordinatorsTitle), findsOneWidget);
      expect(inPanel(texts.p2pRobotLastOrder('4241')), findsOneWidget);
      expect(inPanel(texts.p2pRobotLastOrder('1717')), findsOneWidget);
      expect(inPanel(texts.p2pRobotUnknownTitle), findsNWidgets(4));
      expect(inPanel(texts.p2pRobotUsedInTrade), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      for (final absent in [
        texts.p2pCommonRetry,
        texts.p2pRobotSelectHost,
        texts.p2pRobotNoCoordinator,
      ]) {
        expect(inPanel(absent), findsNothing, reason: absent);
      }
      expect(
        find.byKey(RobotCoordinatorPanel.activeOrderLink),
        findsNothing,
        reason: 'no binding to open it with',
      );
      expect(await real(tester, phone.bindingRows), isEmpty);
      // A pass of the links meanwhile: shown again, nothing sent.
      await real(tester, () => phone.bindings.linksRead(network));
      await pumpFor(tester, const Duration(seconds: 1));
      expect(inPanel(texts.p2pRobotLastOrder('1717')), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await showPanel(tester, 0);
      await pumpFor(tester, const Duration(seconds: 3));
      expect(inPanel(texts.p2pRobotLastOrder('1717')), findsOneWidget);
      expect(received(), everyone());
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a line in error while the others answer: its failure in red with « Retry », which asks it alone; known by none, the lines above « Select Host » until it answers',
    (tester) async {
      coordinators.scriptByHost[hostOf('freeport')] = [RobotReply.notJson];
      final slow = Completer<void>();
      coordinators.holdByHost[hostOf('bazaar')] = slow;
      await book(tester);
      final cubit = await showPanel(tester, 0);
      await pumpFor(tester, const Duration(seconds: 3));
      final texts = l10n(tester);
      final freeport = coordinator('freeport').longAlias;
      final bad = texts.p2pRobotBadAnswer(freeport);
      // The lookup still runs: bazaar is silent.
      expect(cubit.state, isA<RobotLookingUp>());
      expect(inPanel(bad), findsOneWidget);
      expect(inPanel(texts.p2pCommonRetry), findsOneWidget);
      expect(inPanel(texts.p2pRobotLookingForOrders), findsOneWidget);
      slow.complete();
      await pumpFor(tester, const Duration(seconds: 1));
      expect(cubit.state, isA<RobotWithoutCoordinator>());
      expect(inPanel(texts.p2pRobotCoordinatorsTitle), findsOneWidget);
      expect(inPanel(bad), findsOneWidget);
      expect(inPanel(texts.p2pRobotNoCoordinator), findsOneWidget);
      expect(inPanel(texts.p2pRobotSelectHost), findsOneWidget);
      expect(received(), everyone());
      final retry = inPanel(texts.p2pCommonRetry);
      await tester.ensureVisible(retry);
      await tester.tap(retry);
      await pumpFor(tester, const Duration(seconds: 1));
      expect(received(), {...everyone(), 'freeport': 2});
      // Now every coordinator said it does not know the robot: the panel of today.
      expect((cubit.state as RobotWithoutCoordinator).lookedUp, isEmpty);
      expect(inPanel(texts.p2pRobotCoordinatorTitle), findsOneWidget);
      expect(inPanel(bad), findsNothing);
      expect(inPanel(texts.p2pRobotSelectHost), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a robot a link names, and the fresh robot of a key the device knows, are asked of nobody: the panel of today',
    (tester) async {
      await book(tester);
      final lake =
          WordsNoteLinks.tagOf(
            CoordinatorIdentity.of(coordinator('lake'), network) ??
                (throw StateError('no onion')),
          ) ??
          (throw StateError('no tag'));
      await real(
        tester,
        () => phone.recordLinks([
          WordsNoteLinkRead(
            WordsNoteLink(key: '0', robot: 0, handle: lake.handle),
            lake,
          ),
        ]),
      );
      final cubit = await showPanel(tester, 1);
      await pumpFor(tester, const Duration(seconds: 5));
      expect(cubit.state, isA<RobotWithoutCoordinator>());
      expect(inPanel(l10n(tester).p2pRobotSelectHost), findsOneWidget);
      expect(coordinators.requests, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    '« Retry » touched while the lookup runs: the line says « Looking for orders! » at once, and that coordinator alone is asked again at once (functional review of PR 362, C3)',
    (tester) async {
      coordinators.scriptByHost[hostOf('freeport')] = [RobotReply.notJson];
      final slow = Completer<void>();
      coordinators.holdByHost[hostOf('bazaar')] = slow;
      await book(tester);
      final cubit = await showPanel(tester, 0);
      await pumpFor(tester, const Duration(seconds: 3));
      final texts = l10n(tester);
      final bad = texts.p2pRobotBadAnswer(coordinator('freeport').longAlias);
      expect(inPanel(bad), findsOneWidget);
      expect(received(), everyone());
      // freeport's next answer waits, so that its line is seen while asked again.
      final again = Completer<void>();
      coordinators.holdByHost[hostOf('freeport')] = again;
      final retry = find.byKey(RobotCoordinatorPanel.lookupRetryButton);
      await tester.ensureVisible(retry);
      await tester.tap(retry);
      await tester.pump();
      expect(inPanel(bad), findsNothing);
      expect(inPanel(texts.p2pRobotLookingForOrders), findsNWidgets(2));
      expect(retry, findsNothing);
      await pumpFor(tester, const Duration(milliseconds: 500));
      expect(received(), {...everyone(), 'freeport': 2});
      expect(cubit.state, isA<RobotLookingUp>(), reason: 'bazaar still silent');
      again.complete();
      await pumpFor(tester, const Duration(milliseconds: 500));
      expect(inPanel(texts.p2pRobotUnknownTitle), findsNWidgets(5));
      expect(cubit.state, isA<RobotLookingUp>(), reason: 'bazaar still silent');
      slow.complete();
      await pumpFor(tester, const Duration(seconds: 1));
      expect(cubit.state, isA<RobotWithoutCoordinator>());
      expect((cubit.state as RobotWithoutCoordinator).lookedUp, isEmpty);
      expect(received(), {...everyone(), 'freeport': 2});
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    '« Still waiting for … » under each coordinator still asked after 30 s',
    (tester) async {
      final hold = Completer<void>();
      coordinators.hold = hold;
      await book(tester);
      await showPanel(tester, 0);
      await pumpFor(tester, const Duration(seconds: 3));
      final texts = l10n(tester);
      expect(inPanel(texts.p2pRobotLookingForOrders), findsNWidgets(6));
      await pumpFor(tester, const Duration(seconds: 31));
      for (final each in six) {
        expect(
          inPanel(texts.p2pRobotStillWaiting(each.longAlias)),
          findsOneWidget,
          reason: each.longAlias,
        );
      }
      expect(inPanel(texts.p2pRobotLookingForOrders), findsNothing);
      hold.complete();
      await pumpFor(tester, const Duration(seconds: 1));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final locale in const [Locale('en'), Locale('fr')]) {
    testWidgets(
      'a coordinator that answers with a pair the token does not prove, none other knowing the robot: the lines alone, as for several; no « Retry » on that line, no « Select Host », nothing bound (decided on 2026-12-03), in ${locale.languageCode}',
      (tester) async {
        keptBy('temple', {'active_order_id': 4242}, pairFrom: 1);
        await book(tester);
        final cubit = await showPanel(tester, 0, locale: locale);
        await pumpFor(tester, const Duration(seconds: 3));
        final texts = l10n(tester);
        expect(cubit.state, isA<RobotLookingUp>());
        expect((cubit.state as RobotLookingUp).running, isFalse);
        expect(inPanel(texts.p2pRobotCoordinatorsTitle), findsOneWidget);
        expect(inPanel(texts.p2pRobotUnknownTitle), findsNWidgets(5));
        for (final absent in [
          texts.p2pRobotNoCoordinator,
          texts.p2pRobotSelectHost,
          texts.p2pCommonRetry,
        ]) {
          expect(inPanel(absent), findsNothing, reason: absent);
        }
        expect(
          find.byKey(RobotCoordinatorPanel.lookupRetryButton),
          findsNothing,
        );
        expect(find.byType(LinearProgressIndicator), findsNothing);
        expect(await real(tester, phone.bindingRows), isEmpty);
        expect(received(), everyone());
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      '320 × 568, text ×3, in ${locale.languageCode}: « Retry » drawn whole inside its button, each coordinator\'s name on one line, never broken inside (functional review of PR 362, C1, C2)',
      (tester) async {
        coordinators.scriptByHost[hostOf('freeport')] = [RobotReply.notJson];
        await book(tester);
        await showPanel(
          tester,
          0,
          width: 320,
          height: 568,
          textScale: 3,
          locale: locale,
        );
        await pumpFor(tester, const Duration(seconds: 3));
        final button = find.byKey(RobotCoordinatorPanel.lookupRetryButton);
        expect(button, findsOneWidget);
        await tester.ensureVisible(button);
        await tester.pump();
        final label = find.descendant(
          of: button,
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is RichText &&
                widget.text.toPlainText() == l10n(tester).p2pCommonRetry,
          ),
        );
        expect(label, findsOneWidget);
        final frame = tester.getRect(button);
        final drawn = tester.getRect(label);
        expect(drawn.left, greaterThanOrEqualTo(frame.left - 0.01));
        expect(drawn.right, lessThanOrEqualTo(frame.right + 0.01));
        expect(drawn.top, greaterThanOrEqualTo(frame.top - 0.01));
        expect(drawn.bottom, lessThanOrEqualTo(frame.bottom + 0.01));
        expect(linesOf(tester, label), 1);
        expect(
          tester.widget<RichText>(label).text.toPlainText(),
          l10n(tester).p2pCommonRetry,
        );
        for (final each in six) {
          // A name of one word is drawn on one line; each word of a longer one is never broken inside.
          final name = find.descendant(
            of: find.text(each.longAlias),
            matching: find.byType(RichText),
          );
          if (name.evaluate().isEmpty) continue;
          for (final word in each.longAlias.split(' ')) {
            expect(
              linesOf(tester, name, only: word),
              1,
              reason: '$word of ${each.longAlias}',
            );
          }
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets(
    'what a lookup showed is shown again, with no request, after a pass of the links and Tor ready again; only « Retry » asks the failed line again (security review of PR 362, R4)',
    (tester) async {
      coordinators.scriptByHost[hostOf('freeport')] = [RobotReply.notJson];
      await book(tester);
      final cubit = await showPanel(tester, 0);
      await pumpFor(tester, const Duration(seconds: 3));
      expect(cubit.state, isA<RobotWithoutCoordinator>());
      expect((cubit.state as RobotWithoutCoordinator).lookedUp, hasLength(6));
      expect(received(), everyone());
      for (var i = 0; i < 2; i++) {
        await real(tester, () => phone.bindings.linksRead(network));
        await pumpFor(tester, const Duration(seconds: 3));
      }
      tor.embedded.connecting();
      await pumpFor(tester, const Duration(seconds: 1));
      tor.embedded.ready();
      await pumpFor(tester, const Duration(seconds: 3));
      expect(received(), everyone());
      expect((cubit.state as RobotWithoutCoordinator).lookedUp, hasLength(6));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'the robot shown again while its requests are in flight: no coordinator asked twice, six requests in all (reviews of PR 362, R1)',
    (tester) async {
      final hold = Completer<void>();
      coordinators.hold = hold;
      await book(tester);
      await showPanel(tester, 0);
      await pumpFor(tester, const Duration(seconds: 3));
      expect(received(), everyone());
      await tester.pumpWidget(const SizedBox.shrink());
      await pumpFor(tester, const Duration(milliseconds: 500));
      final cubit = await showPanel(tester, 0);
      await pumpFor(tester, const Duration(seconds: 3));
      expect(received(), everyone());
      expect(inPanel(l10n(tester).p2pRobotLookingForOrders), findsNWidgets(6));
      hold.complete();
      await pumpFor(tester, const Duration(seconds: 1));
      expect(cubit.state, isA<RobotWithoutCoordinator>());
      expect(received(), everyone());
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a lookup of the robot already in flight (the tab\'s, #360 PR 2): the panel says « Looking for orders! » under each coordinator at once, sends nothing of its own, and shows the outcome',
    (tester) async {
      final hold = Completer<void>();
      coordinators.hold = hold;
      await book(tester);
      // The tab's lookup of robot 0, over the same run's memory, its six requests held.
      unawaited(
        LookUpRobotUsecase(
          phone.fetch,
          phone.bindingsRepository,
          phone.limiter,
          Federation.robosats,
          memory,
          standing: phone.records.newTradeStandingOf,
          clock: () => now,
        ).execute(internalKey, robotAt(0)),
      );
      await tester.pump();
      await pumpFor(tester, const Duration(milliseconds: 200));
      expect(received(), everyone());
      final cubit = await showPanel(tester, 0);
      await pumpFor(tester, const Duration(milliseconds: 500));
      expect(cubit.state, isA<RobotLookingUp>());
      expect(inPanel(l10n(tester).p2pRobotLookingForOrders), findsNWidgets(6));
      expect(received(), everyone());
      hold.complete();
      await pumpFor(tester, const Duration(seconds: 1));
      expect(cubit.state, isA<RobotWithoutCoordinator>());
      expect(received(), everyone());
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a lookup of the robot partly in flight: the lines it waits for say « Looking for orders! » at once, before the panel\'s two seconds; the line that failed waits for them, then is asked again',
    (tester) async {
      final held = Completer<void>();
      for (final each in six) {
        if (each.shortAlias != 'freeport') {
          coordinators.holdByHost[hostOf(each.shortAlias)] = held;
        }
      }
      coordinators.scriptByHost[hostOf('freeport')] = [RobotReply.notJson];
      await book(tester);
      unawaited(
        LookUpRobotUsecase(
          phone.fetch,
          phone.bindingsRepository,
          phone.limiter,
          Federation.robosats,
          memory,
          standing: phone.records.newTradeStandingOf,
          clock: () => now,
        ).execute(internalKey, robotAt(0)),
      );
      await tester.pump();
      await pumpFor(tester, const Duration(milliseconds: 200));
      expect(received(), everyone());
      final cubit = await showPanel(tester, 0);
      await pumpFor(tester, const Duration(milliseconds: 500));
      final texts = l10n(tester);
      expect(cubit.state, isA<RobotLookingUp>());
      expect(inPanel(texts.p2pRobotLookingForOrders), findsNWidgets(5));
      expect(received(), everyone(), reason: 'before the two seconds');
      await pumpFor(tester, const Duration(seconds: 2));
      expect(received(), {...everyone(), 'freeport': 2});
      held.complete();
      await pumpFor(tester, const Duration(seconds: 1));
      expect(cubit.state, isA<RobotWithoutCoordinator>());
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a screen reader reads each line as one node, its name then what it said; only an answer is announced, « Looking for orders! » never; « Retry » a button of its own (functional review of PR 362, C5)',
    (tester) async {
      final semantics = tester.ensureSemantics();
      coordinators.scriptByHost[hostOf('freeport')] = [RobotReply.notJson];
      final slow = Completer<void>();
      coordinators.holdByHost[hostOf('bazaar')] = slow;
      await book(tester);
      await showPanel(tester, 0);
      await pumpFor(tester, const Duration(seconds: 3));
      final texts = l10n(tester);
      SemanticsNode nodeOf(String alias) =>
          tester.getSemantics(find.text(coordinator(alias).longAlias));
      final lake = nodeOf('lake');
      expect(
        lake.label,
        '${coordinator('lake').longAlias}\n${texts.p2pRobotUnknownTitle}',
      );
      expect(lake, isSemantics(isLiveRegion: true));
      final bazaar = nodeOf('bazaar');
      expect(
        bazaar.label,
        '${coordinator('bazaar').longAlias}\n${texts.p2pRobotLookingForOrders}',
      );
      expect(bazaar, isSemantics(isLiveRegion: false));
      final freeport = nodeOf('freeport');
      expect(
        freeport.label,
        '${coordinator('freeport').longAlias}\n${texts.p2pRobotBadAnswer(coordinator('freeport').longAlias)}',
      );
      expect(freeport, isSemantics(isLiveRegion: true));
      final retry = tester.getSemantics(
        find.byKey(RobotCoordinatorPanel.lookupRetryButton),
      );
      expect(
        retry,
        isSemantics(
          label: texts.p2pCommonRetry,
          isButton: true,
          hasTapAction: true,
        ),
      );
      expect(retry, isNot(same(freeport)));
      slow.complete();
      await pumpFor(tester, const Duration(seconds: 1));
      await tester.pumpWidget(const SizedBox.shrink());
      semantics.dispose();
    },
  );

  for (final (name, script) in [
    ('during the lookup', null),
    ('a line in error with « Retry »', RobotReply.notJson),
  ]) {
    testWidgets('320 × 568, text ×3, $name: every text within the screen', (
      tester,
    ) async {
      final hold = Completer<void>();
      if (script == null) {
        coordinators.hold = hold;
      } else {
        coordinators.scriptByHost[hostOf('freeport')] = [script];
      }
      await book(tester);
      await showPanel(tester, 0, width: 320, height: 568, textScale: 3);
      await pumpFor(tester, const Duration(seconds: 3));
      for (final element
          in find
              .descendant(
                of: find.byType(RobotCoordinatorPanel),
                matching: find.byType(RichText),
              )
              .evaluate()) {
        if (element.renderObject case final RenderBox box) {
          final right = box.localToGlobal(Offset(box.size.width, 0)).dx;
          expect(right, lessThanOrEqualTo(320 + 0.01));
        }
      }
      expect(tester.takeException(), isNull);
      if (!hold.isCompleted) hold.complete();
      await pumpFor(tester, const Duration(seconds: 1));
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
