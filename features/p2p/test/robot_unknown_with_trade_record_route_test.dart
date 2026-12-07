import 'dart:async';

import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/repositories/garage_key_repository.dart';
import 'package:p2p/src/domain/repositories/trade_record_repository.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/presentation/garage_cubit.dart';
import 'package:p2p/src/presentation/garage_state.dart';
import 'package:p2p/src/presentation/robot_coordinator_cubit.dart';
import 'package:p2p/src/presentation/robot_coordinator_state.dart';
import 'package:p2p/src/ui/garage/garage_profile.dart';
import 'package:p2p/src/ui/garage/robot_coordinator_panel.dart';
import 'package:p2p/testing.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/fakes.dart' show FakeTransport;
import 'support/garage_words.dart';
import 'support/harness.dart';
import 'support/robot_coordinators.dart';

/// A robot this device holds a trade record of, whose coordinator no longer knows it (#352, seen in a real trial of 2026-12-03: a take whose bond was never locked, the robot deleted at the coordinator's nightly cleaning), on the app's real composition: `P2pFeature().route` over `setUpP2pForTesting`, the coordinators played in memory (never real ones), the keys of the public test phrase « abandon ×11 about » derived by the real package, in English and in French.
///
/// Robot 0 of internal Garage Key 0, bound to temple for a new trade, its take recorded then closed with its bond never locked, as the take's path records them: temple answers 7001 and the panel says « Does not know this robot » in grey, with no « Retry », after one short read and never a first contact. The same robot bound without a record keeps the panel of before: « {coordinator} does not know this robot yet. » in red with « Retry », whose put makes the first contact.
const _net = RobosatsNetwork.mainnet;

/// The `no_screenshot` plugin behind the Garage's `PrivacyScreen`.
const _privacyChannel = MethodChannel('com.flutterplaza.no_screenshot_methods');

/// The coordinators played in memory: a robot's request goes to [robots], which knows the robots of key 0 once the test derived them (a short header for a robot it does not keep is error 7001, as the reference answers), and is kept; the anonymous requests (the book, the information) go to an empty book.
final class _Coordinators implements CoordinatorTransport {
  late final FakeRobotCoordinators robots;
  final FakeTransport rest = FakeTransport(network: _net);

  /// Every robot request, in order: the coordinator's onion host, and whether it carried the short header (no key).
  final List<(String, bool)> robotRequests = [];

  @override
  Future<Result<CoordinatorResponse, CoordinatorTransportFailure>> send(
    CoordinatorRequest request,
  ) async {
    if (request.robot == null) return rest.send(request);
    robotRequests.add((
      request.url.host,
      (request.headers['Authorization'] ?? '').split(' | ').length == 1,
    ));
    return robots.send(request);
  }
}

Coordinator _coordinator(String alias) =>
    Federation.robosats.byAlias(alias) ?? (throw StateError(alias));

/// One app over internal Garage Key 0 of the test phrase, robot 0 bound to temple for a new trade, its take recorded and closed when [recorded]; no coordinator knows it. The Garage shown on robot 0.
final class _Scene {
  final WidgetTester tester;
  final GetIt locator;
  final _Coordinators transport;
  final P2pLocalizations l10n;

  _Scene._(this.tester, this.locator, this.transport, this.l10n);

  static Future<_Scene> open(
    WidgetTester tester, {
    required Locale locale,
    required bool recorded,
    bool offline = false,
  }) async {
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
    final now = DateTime.utc(2026, 12, 3, 12);
    final words = TestWordsPort();
    await tester.runAsync(() => words.precompute([(_net, 0)]));
    final locator = GetIt.asNewInstance();
    addTearDown(locator.reset);
    final pairs = <RobotHashId, RobotPgpKey>{};
    final transport = _Coordinators();
    setUpP2pForTesting(
      locator,
      transport: transport,
      torStates: () => Stream.value(P2pTorState.ready),
      clock: () => now,
      garageKeys: Secrets(scratchDirectory: () async => '.').garageKeys(),
      derivedGarageKeys: words,
      robotKeys: PairsByRobot(pairs),
    );
    expect(
      await _wait(tester, () => locator<GarageKeyRepository>().keyring(_net)),
      isA<Ok<Object?, Failure>>(),
    );
    final key0 = switch (await _wait(
      tester,
      () => locator<GarageKeyRepository>().derived(_net, 0),
    )) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    };
    // The coordinators know the robots of key 0 (the robots of the test), and keep none of them: each answers that it does not know robot 0, or, [offline], cannot be reached.
    transport.robots = FakeRobotCoordinators([
      for (var i = 0; i < 3; i++) _robotOf(key0, i).identity,
    ]);
    if (offline) {
      transport.robots.script.addAll(List.filled(20, RobotReply.unreachable));
    }
    // The pair a first contact of robot 0 would send, made in the test.
    await tester.runAsync(() async {
      final robot0 = _robotOf(key0, 0).identity;
      pairs[robot0.hashId] = pairOf(robot0);
    });
    // Robot 0 bound to temple as a new trade binds it; its take recorded, then closed: its bond never locked.
    await tester.runAsync(() async {
      final records = locator<TradeRecordRepository>();
      final reservation = switch (await records.reserveForNewTrade(
        _robotOf(key0, 0).slot,
        CoordinatorIdentity.of(_coordinator('temple'), _net) ??
            (throw StateError('temple without an onion address')),
      )) {
        Ok(value: final reserved?) => reserved,
        final other => throw StateError('$other'),
      };
      if (!recorded) return;
      final take = switch (await records.recordPendingTake(
        reservation,
        orderId: 1717,
        role: TradeRole.buyer,
      )) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };
      expect(await records.closeTrade(take), isA<Ok<Object?, Failure>>());
    });
    final router = GoRouter(
      initialLocation: P2pFeature.path,
      routes: [const P2pFeature().route(locator, network: (_) => _net)],
    );
    await tester.pumpWidget(routerHarness(router, locale: locale));
    final scene = _Scene._(
      tester,
      locator,
      transport,
      lookupP2pLocalizations(locale),
    );
    await scene._garageOnRobot0();
    return scene;
  }

  static NetworkRobot _robotOf(NetworkGarageKey key, int index) =>
      switch (key.firstUsableRobot(index)) {
        Ok(:final value) when value.accountIndex == index => value,
        _ => throw StateError('no robot $index'),
      };

  /// The Garage, a second after the tab, the vault's empty slot of the external key settled with its whole budget, moved to robot 0 by its arrow when it opened on another one (the fresh robot of the next trade).
  Future<void> _garageOnRobot0() async {
    await pumpFor(const Duration(seconds: 1));
    await tester.tap(find.text(l10n.p2pNavGarage));
    await pumpFor(const Duration(seconds: 8));
    for (var i = 0; i < 3 && shown() != 0; i++) {
      final previous = find.byTooltip(l10n.p2pGaragePreviousAccount);
      await tester.ensureVisible(previous);
      await tester.tap(previous);
      await pumpFor(const Duration(seconds: 1));
    }
    expect(shown(), 0);
    await pumpFor(const Duration(seconds: 3));
  }

  int shown() {
    final profile = find.byType(GarageProfile, skipOffstage: false);
    if (profile.evaluate().isEmpty) {
      throw StateError(
        'no Garage profile: ${[for (final text in find.byType(Text).evaluate()) (text.widget as Text).data].join(' | ')}',
      );
    }
    return _shownIn(profile);
  }

  int _shownIn(Finder profile) =>
      switch (BlocProvider.of<GarageCubit>(tester.element(profile)).state) {
        GarageWithKey(:final robot) => robot.index,
        final other => throw StateError('$other'),
      };

  RobotCoordinatorState get panel => BlocProvider.of<RobotCoordinatorCubit>(
    tester.element(find.byType(RobotCoordinatorPanel)),
  ).state;

  Future<void> pumpFor(Duration duration) async {
    final steps = duration.inMilliseconds ~/ 100;
    for (var i = 0; i < steps; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// The robot requests each coordinator received, by short alias, each `short` (the short header, no key) or `long` (a first contact, with a key pair).
  Map<String, List<String>> received() {
    final byHost = {
      for (final listed in Federation.robosats.on(_net))
        FakeRobotCoordinators.hostOf(listed.shortAlias, _net):
            listed.shortAlias,
    };
    final requests = <String, List<String>>{};
    for (final (host, short) in transport.robotRequests) {
      (requests[byHost[host] ?? host] ??= []).add(short ? 'short' : 'long');
    }
    return requests;
  }

  /// [text] inside the robot's panel.
  Finder inPanel(String text) => find.descendant(
    of: find.byType(RobotCoordinatorPanel),
    matching: find.text(text),
  );

  Future<void> close() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 61));
  }
}

void main() {
  for (final locale in const [Locale('en'), Locale('fr')]) {
    final lang = locale.languageCode;

    group('a robot whose coordinator does not know it, in $lang', () {
      testWidgets(
        'with a take recorded, its bond never locked: « Does not know this robot » in grey, no « Retry », one short read, never a first contact',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            recorded: true,
          );
          final l10n = scene.l10n;
          expect(scene.panel, isA<RobotOnCoordinator>());
          expect(
            (scene.panel as RobotOnCoordinator).activity,
            isA<RobotUnknownWithTradeRecord>(),
          );
          expect(scene.inPanel('Temple of Sats'), findsOneWidget);
          final unknown = scene.inPanel(l10n.p2pRobotUnknownTitle);
          expect(unknown, findsOneWidget);
          final colors = tester
              .element(find.byType(RobotCoordinatorPanel))
              .bull;
          expect(tester.widget<Text>(unknown).style?.color, colors.textMuted);
          expect(find.text(l10n.p2pCommonRetry), findsNothing);
          expect(
            find.text(l10n.p2pRobotNotCreated('Temple of Sats')),
            findsNothing,
          );
          expect(find.text(l10n.p2pRobotSelectHost), findsNothing);
          expect(scene.received(), {
            'temple': ['short'],
          });
          // A « Retry » no button offers does nothing either; nothing more is sent, the panel shown a minute.
          await tester.runAsync(
            () => BlocProvider.of<RobotCoordinatorCubit>(
              tester.element(find.byType(RobotCoordinatorPanel)),
            ).retry(),
          );
          await scene.pumpFor(const Duration(seconds: 60));
          expect(scene.received(), {
            'temple': ['short'],
          });
          expect(scene.inPanel(l10n.p2pRobotUnknownTitle), findsOneWidget);
          await scene.close();
        },
      );

      testWidgets(
        'with a take recorded, its coordinator offline: the failure in red with « Retry », as before',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            recorded: true,
            offline: true,
          );
          final l10n = scene.l10n;
          expect(
            (scene.panel as RobotOnCoordinator).activity,
            isA<RobotFailed>(),
          );
          expect(scene.inPanel(l10n.p2pRobotUnknownTitle), findsNothing);
          expect(find.text(l10n.p2pCommonRetry), findsOneWidget);
          expect(scene.received().keys, ['temple']);
          expect(scene.received()['temple'], everyElement('short'));
          await scene.close();
        },
      );

      testWidgets(
        'without a record: as before, « {coordinator} does not know this robot yet. » in red with « Retry », whose put makes the first contact',
        (tester) async {
          final scene = await _Scene.open(
            tester,
            locale: locale,
            recorded: false,
          );
          final l10n = scene.l10n;
          expect(
            (scene.panel as RobotOnCoordinator).activity,
            isA<RobotFailed>(),
          );
          final notCreated = find.text(
            l10n.p2pRobotNotCreated('Temple of Sats'),
          );
          expect(notCreated, findsOneWidget);
          final colors = tester
              .element(find.byType(RobotCoordinatorPanel))
              .bull;
          expect(tester.widget<Text>(notCreated).style?.color, colors.error);
          expect(scene.inPanel(l10n.p2pRobotUnknownTitle), findsNothing);
          final retry = find.text(l10n.p2pCommonRetry);
          expect(retry, findsOneWidget);
          expect(scene.received(), {
            'temple': ['short'],
          });
          await tester.ensureVisible(retry);
          await tester.tap(retry);
          await scene.pumpFor(const Duration(seconds: 3));
          expect(scene.received()['temple'], contains('long'));
          expect(scene.received().keys, ['temple']);
          await scene.close();
        },
      );
    });
  }
}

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
