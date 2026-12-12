import 'dart:async';
import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:p2p/src/domain/repositories/words_note_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/usecases/acknowledge_garage_key_history_usecase.dart';
import 'package:p2p/src/domain/usecases/close_robot_sessions_usecase.dart';
import 'package:p2p/src/domain/usecases/fetch_coordinator_info_usecase.dart';
import 'package:p2p/src/domain/usecases/list_robot_hosts_usecase.dart';
import 'package:p2p/src/domain/usecases/release_robot_usecase.dart';
import 'package:p2p/src/domain/usecases/watch_p2p_tor_state_usecase.dart';
import 'package:p2p/src/domain/words_note_links.dart';
import 'package:p2p/src/presentation/coordinator_details_cubit.dart';
import 'package:p2p/src/presentation/robot_coordinator_cubit.dart';
import 'package:p2p/src/ui/garage/robot_coordinator_panel.dart';
import 'package:p2p/src/ui/widgets/amount_row.dart';
import 'package:p2p/src/ui/widgets/coordinator_avatar.dart';
import 'package:p2p/src/ui/widgets/two_line_alert.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';

import 'support/fakes.dart' show FakeTor, FakeTransport;
import 'support/harness.dart';
import 'support/note_relays.dart';
import 'support/robot_coordinators.dart';
import 'support/words_note_device.dart';

/// What the robot panel of the Garage shows for a robot the links of the note of the words name (#81, the second half of step 5), with no text or screen of its own: the real cubit and panel over the feature's real database, repositories and robot use cases, coordinators played in memory (never real ones), in English. One case each: bound again and read, a conflict, a handle without identity, a coordinator changed, a binding set aside, and a panel shown while the note is read, which follows the pass that binds its robot.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  const network = RobosatsNetwork.mainnet;
  final now = DateTime.utc(2026, 12, 2, 12);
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
  CoordinatorIdentity identityOf(String alias) =>
      CoordinatorIdentity.of(coordinator(alias), network) ??
      (throw StateError('no onion'));
  WordsNoteCoordinator tagOf(CoordinatorIdentity identity) =>
      WordsNoteLinks.tagOf(identity) ?? (throw StateError('no tag'));
  WordsNoteLinkRead linkRead(
    int robot,
    WordsNoteCoordinator? tag, {
    bool open = false,
    String? handle,
  }) => WordsNoteLinkRead(
    WordsNoteLink(
      key: '0',
      robot: robot,
      handle: handle ?? tag?.handle ?? (throw StateError('no handle')),
      open: open,
    ),
    tag,
  );

  late Map<RobotHashId, RobotPgpKey> pairs;
  setUpAll(() {
    pairs = {robotAt(2).identity.hashId: pairOf(robotAt(2).identity)};
  });

  late FakeRobotCoordinators coordinators;
  late WordsNoteDevice phone;
  late FakeTor tor;

  setUp(() {
    coordinators = FakeRobotCoordinators([
      for (var i = 0; i < 8; i++) robotAt(i).identity,
    ]);
    // robot 2 kept by temple with an order in progress.
    coordinators.keepFor(
      robotAt(2).identity,
      'temple',
      network,
      pairs[robotAt(2).identity.hashId] ?? (throw StateError('no pair')),
    );
    coordinators.fields[robotAt(2).identity.sessionKey] = {
      'active_order_id': 4242,
    };
    tor = FakeTor();
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  /// [run] outside the fake clock.
  Future<T> real<T>(WidgetTester tester, Future<T> Function() run) async =>
      (await tester.runAsync(run)) as T;

  /// A new book with key 0, the links of [links] recorded.
  Future<void> book(
    WidgetTester tester,
    List<WordsNoteLinkRead> links,
  ) => real(tester, () async {
    phone = await WordsNoteDevice(
      P2pDatabase.forTesting(NativeDatabase.memory()),
      coordinators,
      FakeNoteRelays(),
      pairs,
      () => throw StateError('no note in this test'),
      now: () => now,
      internalKey: internalKey,
      externalKey: externalKey,
      // No background read in these tests: the panel's reads alone, and the one a test makes itself.
      delay: (_) => Completer<void>().future,
    ).withInternalKey();
    addTearDown(phone.database.close);
    if (links.isNotEmpty) await phone.recordLinks(links);
  });

  Future<RobotCoordinatorCubit> showPanel(
    WidgetTester tester,
    int index, {
    Future<void>? Function(RobosatsNetwork network)? noteReading,
    double width = 390,
    double height = 844,
    double textScale = 1,
    bool readsAtNamed = false,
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
      // The read of a robot in conflict at each coordinator the note names (#349), in the tests that ask for it.
      readAtNamed: readsAtNamed ? phone.readAtNamed : null,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: testTheme,
        locale: const Locale('en'),
        localizationsDelegates: P2pLocalizations.localizationsDelegates,
        supportedLocales: P2pLocalizations.supportedLocales,
        home: Scaffold(
          body: BlocProvider(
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
    await settle(tester);
    tor.embedded.ready();
    await settle(tester);
    return cubit;
  }

  P2pLocalizations l10n(WidgetTester tester) =>
      P2pLocalizations.of(tester.element(find.byType(RobotCoordinatorPanel)));

  testWidgets(
    'bound again from a note and read at its coordinator: its active order',
    (tester) async {
      await book(tester, [
        linkRead(2, tagOf(identityOf('temple')), open: true),
      ]);
      await real(tester, () => phone.bindings.linksRead(network));
      await showPanel(tester, 2);
      expect(
        find.text(l10n(tester).p2pRobotActiveOrder('4242')),
        findsOneWidget,
      );
      expect(find.text('Temple of Sats'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a conflict: the two coordinators the note names, under the plural title, from the note alone; nothing read or sent, no button (#345)',
    (tester) async {
      await book(tester, [
        linkRead(1, tagOf(identityOf('temple'))),
        linkRead(1, tagOf(identityOf('lake'))),
      ]);
      await real(tester, () => phone.bindings.linksRead(network));
      await showPanel(tester, 1);
      expect(find.text(l10n(tester).p2pRobotCoordinatorsTitle), findsOneWidget);
      expect(find.text(l10n(tester).p2pRobotCoordinatorTitle), findsNothing);
      expect(find.text('Temple of Sats'), findsOneWidget);
      expect(find.text(coordinator('lake').longAlias), findsOneWidget);
      expect(find.text(l10n(tester).p2pRobotBoundElsewhere), findsNothing);
      expect(find.text(l10n(tester).p2pRobotSelectHost), findsNothing);
      expect(find.text(l10n(tester).p2pCommonRetry), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(coordinators.requests, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a handle without identity: the robot lives on another coordinator, nothing sent, no « Select Host »',
    (tester) async {
      await book(tester, [linkRead(1, null, handle: '0123456789abcdef')]);
      await real(tester, () => phone.bindings.linksRead(network));
      await showPanel(tester, 1);
      expect(find.text(l10n(tester).p2pRobotBoundElsewhere), findsOneWidget);
      expect(find.text(l10n(tester).p2pRobotNoCoordinator), findsNothing);
      expect(find.text(l10n(tester).p2pRobotSelectHost), findsNothing);
      expect(coordinators.requests, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a coordinator changed since the note was written, a trade in progress: the red alert and « Details of {coordinator} », nothing sent (#345)',
    (tester) async {
      final lake = identityOf('lake');
      await book(tester, [
        linkRead(
          4,
          tagOf(
            CoordinatorIdentity(
              network: network,
              alias: 'lake',
              onion: 'http://${'a' * 56}.onion',
              nodeKeys: lake.nodeKeys,
              nostrKey: lake.nostrKey,
            ),
          ),
          open: true,
        ),
      ]);
      await real(tester, () => phone.bindings.linksRead(network));
      await showPanel(tester, 4);
      final name = coordinator('lake').longAlias;
      expect(
        find.text(l10n(tester).p2pRobotChangedInProgressTitle(name)),
        findsOneWidget,
      );
      expect(
        find.text(l10n(tester).p2pRobotChangedInProgressLine),
        findsOneWidget,
      );
      expect(find.text(l10n(tester).p2pRobotHostDetails(name)), findsOneWidget);
      expect(find.text(l10n(tester).p2pCommonRetry), findsNothing);
      expect(find.text(l10n(tester).p2pRobotSelectHost), findsNothing);
      expect(coordinators.requests, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a binding set aside, a trade in progress: « Does not know this robot » in red, « Retry » reads it back there only, never a first contact (#345)',
    (tester) async {
      await book(tester, [
        linkRead(0, tagOf(identityOf('temple')), open: true),
      ]);
      await real(tester, () async {
        await phone.bindings.linksRead(network);
        // The read of the binding bound again, as the background read makes it: temple does not know robot 0.
        await phone.read.execute(robotAt(0));
      });
      expect(coordinators.requests, hasLength(1));
      await showPanel(tester, 0);
      final text = l10n(tester).p2pRobotUnknownInProgressLine;
      expect(find.text(l10n(tester).p2pRobotUnknownTitle), findsOneWidget);
      expect(find.text(text), findsOneWidget);
      expect(
        find.text(l10n(tester).p2pRobotNotCreated('Temple of Sats')),
        findsNothing,
      );
      // Shown with no request: the binding is set aside.
      expect(coordinators.requests, hasLength(1));
      await tester.tap(find.text(l10n(tester).p2pCommonRetry));
      await settle(tester);
      expect(find.text(text), findsOneWidget);
      expect(coordinators.requests, hasLength(2));
      expect(coordinators.firstContacts, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'shown while the note is read: « No coordinator knows this robot yet. », then, once the pass binds it, its coordinator and its active order',
    (tester) async {
      await book(tester, const []);
      await showPanel(tester, 2);
      expect(find.text(l10n(tester).p2pRobotNoCoordinator), findsOneWidget);
      expect(coordinators.requests, isEmpty);
      // The note is read: its links recorded, then the pass that binds robot 2 again.
      await real(tester, () async {
        await phone.recordLinks([
          linkRead(2, tagOf(identityOf('temple')), open: true),
        ]);
        await phone.bindings.linksRead(network);
      });
      await settle(tester);
      expect(find.text(l10n(tester).p2pRobotNoCoordinator), findsNothing);
      expect(
        find.text(l10n(tester).p2pRobotActiveOrder('4242')),
        findsOneWidget,
      );
      expect(find.text('Temple of Sats'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  group('the review of PR 350 (#345): titles, tones, identities', () {
    final lake = identityOf('lake');
    // lake under another onion address than the list's: a coordinator that changed since.
    final otherLake = CoordinatorIdentity(
      network: network,
      alias: 'lake',
      onion: 'http://${'a' * 56}.onion',
      nodeKeys: lake.nodeKeys,
      nostrKey: lake.nostrKey,
    );

    /// The tone of the alert's bold line: its colour, as the order page's alert draws it.
    AmountRowTone toneOf(WidgetTester tester) => tester
        .widget<AmountRow>(
          find.descendant(
            of: find.byKey(RobotCoordinatorPanel.noteAlert),
            matching: find.byType(AmountRow),
          ),
        )
        .tone;

    void expectSingularTitle(WidgetTester tester) {
      expect(find.text(l10n(tester).p2pRobotCoordinatorTitle), findsOneWidget);
      expect(find.text(l10n(tester).p2pRobotCoordinatorsTitle), findsNothing);
    }

    testWidgets(
      'a conflict whose tags name one alias only (a handle without a tag): the line of a robot bound elsewhere, the singular title',
      (tester) async {
        await book(tester, [
          linkRead(1, tagOf(identityOf('temple'))),
          linkRead(1, null, handle: '0123456789abcdef'),
        ]);
        await real(tester, () => phone.bindings.linksRead(network));
        await showPanel(tester, 1);
        expectSingularTitle(tester);
        expect(find.text(l10n(tester).p2pRobotBoundElsewhere), findsOneWidget);
        expect(find.text('Temple of Sats'), findsNothing);
        expect(coordinators.requests, isEmpty);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'a conflict whose tag gives the alias of a listed coordinator with another identity: that alias as the note gives it, without an image (security review, R2)',
      (tester) async {
        await book(tester, [
          linkRead(1, WordsNoteCoordinator(alias: 'temple', hash: 'cd' * 32)),
          linkRead(1, tagOf(identityOf('lake'))),
        ]);
        await real(tester, () => phone.bindings.linksRead(network));
        await showPanel(tester, 1);
        expect(
          find.text(l10n(tester).p2pRobotCoordinatorsTitle),
          findsOneWidget,
        );
        expect(find.text('Temple of Sats'), findsNothing);
        expect(find.text('temple'), findsOneWidget);
        expect(find.text(coordinator('lake').longAlias), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(RobotCoordinatorPanel),
            matching: find.byType(CoordinatorAvatar),
          ),
          findsOneWidget,
          reason: 'lake only',
        );
        expect(coordinators.requests, isEmpty);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    for (final (name, seenClosed, tone, title) in [
      (
        'a trade in progress: red, « Trade in progress at … » and « Details of … »',
        false,
        AmountRowTone.alert,
        true,
      ),
      (
        'seen without an active order since: orange, « Address or keys changed »',
        true,
        AmountRowTone.warning,
        false,
      ),
    ]) {
      testWidgets(
        'a binding bound again from the note, whose coordinator changed afterwards, $name (review, C3)',
        (tester) async {
          final tag = tagOf(otherLake);
          await book(tester, [linkRead(4, tag, open: true)]);
          await real(tester, () async {
            // Bound again from the link, as the pass did under an earlier list that gave lake this identity.
            expect(
              await phone.notes.restoreBinding(
                robotAt(4).slot,
                otherLake,
                tag,
                at: now,
              ),
              isA<Ok<bool, P2pFailure>>().having(
                (ok) => ok.value,
                'written',
                isTrue,
              ),
            );
            if (seenClosed) {
              await phone.notes.recordSeenClosed(robotAt(4).slot, tag, at: now);
            }
          });
          await showPanel(tester, 4);
          final name = coordinator('lake').longAlias;
          expectSingularTitle(tester);
          expect(toneOf(tester), tone);
          expect(
            find.text(l10n(tester).p2pRobotChangedInProgressTitle(name)),
            title ? findsOneWidget : findsNothing,
          );
          expect(
            find.text(l10n(tester).p2pRobotChangedTitle),
            title ? findsNothing : findsOneWidget,
          );
          expect(
            find.text(l10n(tester).p2pRobotHostDetails(name)),
            title ? findsOneWidget : findsNothing,
          );
          expect(coordinators.requests, isEmpty);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    testWidgets(
      'a binding made on this device, whose coordinator changed, that a link read says open: orange, the note never decides (security review, C1)',
      (tester) async {
        await book(tester, const []);
        await real(tester, () async {
          await phone.reserve(robotAt(4), otherLake);
          await phone.recordLinks([linkRead(4, tagOf(otherLake), open: true)]);
        });
        await showPanel(tester, 4);
        expectSingularTitle(tester);
        expect(toneOf(tester), AmountRowTone.warning);
        expect(find.text(l10n(tester).p2pRobotChangedTitle), findsOneWidget);
        expect(
          find.text(
            l10n(
              tester,
            ).p2pRobotChangedInProgressTitle(coordinator('lake').longAlias),
          ),
          findsNothing,
        );
        expect(coordinators.requests, isEmpty);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });

  group(
    '320 points, text ×3: nothing overflows, every word on the screen (#345)',
    () {
      final lake = identityOf('lake');
      final otherLake = CoordinatorIdentity(
        network: network,
        alias: 'lake',
        onion: 'http://${'a' * 56}.onion',
        nodeKeys: lake.nodeKeys,
        nostrKey: lake.nostrKey,
      );
      for (final (name, index, links, detail) in [
        ('while the note is read', 6, () => <WordsNoteLinkRead>[], false),
        (
          'a conflict',
          1,
          () => [
            linkRead(1, tagOf(identityOf('temple'))),
            linkRead(1, tagOf(identityOf('lake'))),
          ],
          false,
        ),
        (
          'a coordinator changed, no trade',
          4,
          () => [linkRead(4, tagOf(otherLake))],
          true,
        ),
        (
          'a coordinator changed, a trade in progress',
          4,
          () => [linkRead(4, tagOf(otherLake), open: true)],
          true,
        ),
        (
          'a coordinator that does not know the robot, no trade',
          0,
          () => [linkRead(0, tagOf(identityOf('temple')))],
          true,
        ),
        (
          'a coordinator that does not know the robot, a trade in progress',
          0,
          () => [linkRead(0, tagOf(identityOf('temple')), open: true)],
          true,
        ),
      ]) {
        testWidgets(name, (tester) async {
          final semantics = tester.ensureSemantics();
          await book(tester, links());
          await real(tester, () async {
            await phone.bindings.linksRead(network);
            if (index == 0) await phone.read.execute(robotAt(0));
          });
          final reading = Completer<void>();
          await showPanel(
            tester,
            index,
            noteReading: (_) => reading.isCompleted ? null : reading.future,
            width: 320,
            textScale: 3,
          );
          if (index == 6) {
            expect(
              find.text(l10n(tester).p2pRobotReadingBackup),
              findsOneWidget,
            );
            expect(find.text(l10n(tester).p2pRobotSelectHost), findsNothing);
          } else {
            expect(find.text(l10n(tester).p2pRobotReadingBackup), findsNothing);
          }
          // To a screen reader the alert's title and line are one node, the title first (functional review of PR 358, C1).
          final alert = find.byType(TwoLineAlert);
          if (alert.evaluate().isNotEmpty) {
            final shown = tester.widget<TwoLineAlert>(alert);
            final node = tester.getSemantics(
              find.descendant(of: alert, matching: find.text(shown.label)),
            );
            expect(node.label, '${shown.label}\n${shown.line}');
            expect(
              tester.getSemantics(
                find.descendant(of: alert, matching: find.text(shown.line)),
              ),
              same(node),
            );
          }
          if (detail) {
            final toggle = find.byKey(RobotCoordinatorPanel.noteAlertToggle);
            await tester.ensureVisible(toggle);
            await tester.tap(
              find.descendant(of: toggle, matching: find.byType(TextButton)),
            );
            await settle(tester);
            expect(
              find.byKey(RobotCoordinatorPanel.noteAlertDetail),
              findsOneWidget,
            );
          }
          // Every text of the panel within the screen's width.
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
          reading.complete();
          await tester.pumpWidget(const SizedBox.shrink());
          semantics.dispose();
        });
      }
    },
  );

  group(
    '320 × 568, text ×3: a robot read at the two coordinators the note names (#349)',
    () {
      for (final (name, robot, lake, expected) in [
        // An order in progress at each: since #378 one alone in progress binds the robot there.
        ('both know it', 2, RobotReply.keep, 'Active order #1717'),
        ('neither knows it', 1, RobotReply.keep, null),
        ('one silent, with « Retry »', 2, RobotReply.unreachable, null),
      ]) {
        testWidgets(name, (tester) async {
          if (robot == 2 && lake == RobotReply.keep) {
            coordinators.keepFor(
              robotAt(2).identity,
              'lake',
              network,
              pairs[robotAt(2).identity.hashId] ??
                  (throw StateError('no pair')),
            );
            coordinators
                .kept[(
                  FakeRobotCoordinators.hostOf('lake', network),
                  robotAt(2).identity.sessionKey,
                )]
                ?.addAll({'active_order_id': 1717});
            // The order of each answer as each coordinator keeps it.
            coordinators.fields.remove(robotAt(2).identity.sessionKey);
            coordinators
                .kept[(
                  FakeRobotCoordinators.hostOf('temple', network),
                  robotAt(2).identity.sessionKey,
                )]
                ?.addAll({'active_order_id': 4242});
          }
          coordinators.scriptByHost[FakeRobotCoordinators.hostOf(
            'lake',
            network,
          )] = [
            lake,
          ];
          await book(tester, [
            linkRead(robot, tagOf(identityOf('temple'))),
            linkRead(robot, tagOf(identityOf('lake'))),
          ]);
          await real(tester, () => phone.bindings.linksRead(network));
          await showPanel(
            tester,
            robot,
            width: 320,
            height: 568,
            textScale: 3,
            readsAtNamed: true,
          );
          await real(
            tester,
            () => Future<void>.delayed(const Duration(milliseconds: 300)),
          );
          await settle(tester);
          final text = l10n(tester);
          switch (name) {
            case 'both know it':
              expect(find.text(text.p2pRobotCoordinatorsTitle), findsOneWidget);
              expect(
                find.text(text.p2pRobotActiveOrder('4242')),
                findsOneWidget,
              );
              expect(find.text(expected ?? ''), findsOneWidget);
            case 'neither knows it':
              expect(find.text(text.p2pRobotCoordinatorTitle), findsOneWidget);
              // Without « yet »: this robot will not serve again (#352).
              expect(find.text(text.p2pRobotKnownNowhere), findsOneWidget);
              expect(find.text(text.p2pRobotNoCoordinator), findsNothing);
              expect(find.text(text.p2pRobotSelectHost), findsNothing);
            default:
              expect(find.text(text.p2pRobotCoordinatorsTitle), findsOneWidget);
              expect(find.text(text.p2pCommonRetry), findsOneWidget);
          }
          // Every text of the panel within the screen's width.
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
          expect(coordinators.firstContacts, isEmpty);
          await tester.pumpWidget(const SizedBox.shrink());
        });
      }
    },
  );
}
