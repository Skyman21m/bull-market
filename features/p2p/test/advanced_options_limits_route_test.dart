import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/repositories/garage_key_repository.dart';
import 'package:p2p/src/domain/repositories/robot_binding_repository.dart';
import 'package:p2p/src/domain/robot_request_limiter.dart';
import 'package:p2p/src/domain/trade/maker_form.dart';
import 'package:p2p/src/presentation/make_order_cubit.dart';
import 'package:p2p/src/ui/create_order_screen.dart';
import 'package:p2p/src/ui/widgets/trade_button.dart';
import 'package:p2p/testing.dart';
import 'package:p2p/src/ui/widgets/moved_tap_guard.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/harness.dart';
import 'support/trade_harness.dart' show HarnessKeys, TradeHarness, tradeKey;

/// « Enable advanced options » of the create form while the chosen coordinator's limits are being read or could not be read (#321, seen in a real trial), on the app's real composition (`P2pFeature().route` over `setUpP2pForTesting`): the real router, use cases, cubit and form, by the user's gestures; the coordinators played by `ScriptedMakerCoordinator` (never a real one), each read of the limits held or failed as the test says.
///
/// While the limits are read, the switch is closed with its spinner, as the reference's (`MakerForm.tsx:710-718`); once their read failed, « The coordinator limits are not available. » and « Retry » under it, which reads them again; the switch can be used as soon as they are read. The answer of a coordinator no longer chosen changes nothing, and nothing shows while a make is sent. When no coordinator can be chosen, the switch is closed with no spinner, « No coordinator can be chosen right now. » and its « Retry » at the coordinator's place saying why (#326).
const _net = RobosatsNetwork.testnet;

/// The coordinators: [maker] for the limits, the make and every robot's request, whatever the host, each read of the limits held or failed as the test says for its host; each coordinator's `/api/info/` under its own alias; the book empty.
final class _Coordinators implements CoordinatorTransport {
  final ScriptedMakerCoordinator maker;
  final Map<String, ScriptedMakerCoordinator> _infos = {};

  /// Whether each read of the limits that arrives is held until the test releases it ([release]).
  bool holdLimits = false;
  final Map<String, List<Completer<void>>> _held = {};

  /// The faults the next reads of the limits of a host meet, in order.
  final Map<String, List<ScriptedFault>> limitFaults = {};

  /// The hosts whose limits were asked, in order.
  final List<String> limitsAsked = [];

  _Coordinators(this.maker);

  /// Lets the first held read of [alias]'s limits go on, failed with [fault] when given.
  void release(String alias, {ScriptedFault? fault}) {
    final held = _held[alias] ?? const [];
    if (held.isEmpty) throw StateError('no read held');
    if (fault != null) (limitFaults[alias] ??= []).add(fault);
    held.removeAt(0).complete();
  }

  bool holds(String alias) => _held[alias]?.isNotEmpty ?? false;

  @override
  Future<Result<CoordinatorResponse, CoordinatorTransportFailure>> send(
    CoordinatorRequest request,
  ) async {
    final path = request.url.path;
    if (path.startsWith('/api/book')) {
      return Ok(
        CoordinatorResponse(
          statusCode: 404,
          headers: const {'content-type': 'application/json'},
          body: utf8.encode(
            jsonEncode({
              'not_found': 'No orders found, be the first to make one',
            }),
          ),
        ),
      );
    }
    if (path == '/api/info/' && request.robot == null) {
      final alias = _aliasOf(request.url.host);
      final info = _infos[alias] ??= ScriptedMakerCoordinator(
        network: _net,
        robots: const [],
        clock: () => DateTime.utc(2026, 11, 20, 9),
        alias: alias,
      );
      return info.send(request);
    }
    if (path == '/api/limits/' && request.robot == null) {
      final alias = _aliasOf(request.url.host);
      limitsAsked.add(alias);
      if (holdLimits) {
        final held = Completer<void>();
        (_held[alias] ??= []).add(held);
        await held.future;
      }
      if (limitFaults[alias] case final faults? when faults.isNotEmpty) {
        maker.failNext(ScriptedMakerRequest.limits, faults.removeAt(0));
      }
    }
    return maker.send(request);
  }

  static String _aliasOf(String host) {
    for (final coordinator in Federation.robosats.on(_net)) {
      if (Uri.parse(coordinator.origins(_net).onion ?? '').host == host) {
        return coordinator.shortAlias;
      }
    }
    throw StateError('unknown host');
  }
}

final class _Form {
  final WidgetTester tester;
  final _Coordinators coordinators;
  final P2pLocalizations l10n;

  /// The first contacts held on every coordinator before the form opened, when it opened with none that can be chosen.
  final List<FirstContactSlot> held;

  _Form(this.tester, this.coordinators, this.l10n, this.held);

  ScriptedMakerCoordinator get maker => coordinators.maker;

  Finder inForm(Finder finder) =>
      find.descendant(of: find.byType(CreateOrderScreen), matching: finder);

  MakeOrderState get state => BlocProvider.of<MakeOrderCubit>(
    tester.element(find.byType(CreateOrderScreen)),
  ).state;

  /// The short alias of the coordinator the form shows.
  String get chosen => state.coordinator?.shortAlias ?? fail('none chosen');

  Finder get optionsSwitch => inForm(find.byType(Switch)).first;

  Switch get options => tester.widget<Switch>(optionsSwitch);

  /// Whether the switch of « Enable advanced options » can be used.
  bool get optionsUsable => options.onChanged != null;

  /// The spinner beside the switch.
  Finder get spinner => find.descendant(
    of: find.ancestor(of: optionsSwitch, matching: find.byType(Row)).first,
    matching: find.byType(CircularProgressIndicator),
  );

  Finder get reason => inForm(find.text(l10n.p2pMakeWhyLimitsUnavailable));

  Finder get retry =>
      inForm(find.widgetWithText(TradeButton, l10n.p2pCommonRetry));

  /// The top of « Buy or Sell Bitcoin? * », the field under the switch.
  double get sideTop =>
      tester.getTopLeft(inForm(find.text('${l10n.p2pMakeBuyOrSell} *'))).dy;

  /// The reason and « Retry » shown between the switch and « Buy or Sell Bitcoin? * », « Retry » once.
  void expectRetryUnderSwitch() {
    expect(optionsUsable, isFalse);
    expect(spinner, findsNothing);
    expect(retry, findsOneWidget);
    expect(reason, findsWidgets);
    final switchBottom = tester.getBottomLeft(optionsSwitch).dy;
    final underSwitch = tester.getTopLeft(reason.first).dy;
    expect(underSwitch, greaterThanOrEqualTo(switchBottom - 1));
    expect(underSwitch, lessThan(sideTop));
    final retryTop = tester.getTopLeft(retry).dy;
    expect(retryTop, greaterThan(underSwitch));
    expect(tester.getBottomLeft(retry).dy, lessThanOrEqualTo(sideTop));
  }

  /// The button's own reason, under « Create order », as before: the same text twice on the form.
  Future<void> expectButtonReasonToo() async {
    final create = inForm(find.text(l10n.p2pMakeCreateOrder));
    await tester.ensureVisible(create);
    await tester.pump();
    expect(reason, findsNWidgets(2));
    expect(
      tester.getTopLeft(reason.last).dy,
      greaterThan(tester.getTopLeft(create).dy),
    );
  }

  Finder get noHostLine => inForm(find.text(l10n.p2pMakeNoHost));

  /// « Retry » of « No coordinator can be chosen right now. », the only one on the form then.
  Finder get noHostRetry => retry;

  /// « No coordinator can be chosen right now. » twice: under the switch, without « Retry », and at the coordinator's place, under « Premium over Market (%) * », with its « Retry », the only one; the reason of the limits never under the switch. On a view tall enough for the whole form to be built.
  void expectNoHostReasons() {
    expect(noHostLine, findsNWidgets(2));
    expect(retry, findsOneWidget);
    final switchBottom = tester.getBottomLeft(optionsSwitch).dy;
    final underSwitch = tester.getTopLeft(noHostLine.first).dy;
    expect(underSwitch, greaterThanOrEqualTo(switchBottom - 1));
    expect(tester.getBottomLeft(noHostLine.first).dy, lessThan(sideTop));
    final premium = tester
        .getTopLeft(inForm(find.text('${l10n.p2pMakePremium} *')))
        .dy;
    expect(tester.getTopLeft(noHostLine.last).dy, greaterThan(premium));
    expect(tester.getTopLeft(retry).dy, greaterThan(premium));
    for (var i = 0; i < reason.evaluate().length; i++) {
      expect(tester.getTopLeft(reason.at(i)).dy, greaterThan(sideTop));
    }
  }

  /// The first contacts held on every coordinator end, none refused: each can be chosen again.
  void freeHosts() {
    for (final slot in held) {
      slot.end(refused: false);
    }
  }

  /// Nothing under the switch: no reason there, no « Retry ».
  void expectNothingUnderSwitch() {
    expect(retry, findsNothing);
    for (var i = 0; i < reason.evaluate().length; i++) {
      expect(tester.getTopLeft(reason.at(i)).dy, greaterThan(sideTop));
    }
  }

  Future<void> tap(Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pump();
    await tester.tap(finder);
    await settle(tester);
  }

  /// The form scrolled back to its top, where the switch is: a tap brings its target to the top of the form, which at a large text can leave the switch out of the built part of the list.
  Future<void> toTop() async {
    tester
        .state<ScrollableState>(inForm(find.byType(Scrollable)).first)
        .position
        .jumpTo(0);
    await tester.pump();
  }

  /// « Select Host », then [coordinator].
  Future<void> choose(Coordinator coordinator) async {
    await tap(inForm(find.byIcon(Icons.arrow_drop_down)));
    await tap(find.text(coordinator.longAlias).last);
    await settle(tester);
  }

  /// A coordinator of the list other than the one shown.
  Coordinator get another => Federation.robosats
      .on(_net)
      .firstWhere((coordinator) => coordinator.shortAlias != chosen);

  /// « Buy », 100 USD, « Revolut » as a custom method, 2 %.
  Future<void> fill() async {
    await tap(inForm(find.text(l10n.p2pMakeBuy)));
    await tester.enterText(inForm(find.byType(TextField)).at(0), '100');
    await settle(tester);
    await tap(inForm(find.byTooltip(l10n.p2pMakeAddCustomMethod)));
    await tester.enterText(find.byType(TextField).last, 'Revolut');
    await tester.pump();
    await tap(find.text(l10n.p2pMakeAddPaymentMethod));
    await tester.enterText(inForm(find.byType(TextField)).at(1), '2');
    await settle(tester);
  }

  /// The form opened from « Create » on the tab, on a phone of [width] points at the text size [scale], the limits of the coordinator drawn held when [hold]; the test key imported, so that a make can be sent.
  static Future<_Form> open(
    WidgetTester tester, {
    bool hold = false,
    bool noHost = false,
    double width = 390,
    double height = 3600,
    double scale = 1,
    Locale locale = const Locale('en'),
  }) async {
    tester.view
      ..physicalSize = Size(width * 3, height * 3)
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    if (scale != 1) {
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    }
    FakeSecureStoragePlatform().install();
    final clock = DateTime.utc(2026, 11, 20, 9);
    final maker = ScriptedMakerCoordinator(
      network: _net,
      robots: TradeHarness.robotsOf(_net),
      clock: () => clock,
    );
    maker.prices[1] = 50000;
    final coordinators = _Coordinators(maker)..holdLimits = hold;
    final locator = GetIt.asNewInstance();
    addTearDown(locator.reset);
    final tor = StreamController<P2pTorState>.broadcast();
    addTearDown(tor.close);
    setUpP2pForTesting(
      locator,
      transport: coordinators,
      torStates: () => tor.stream,
      clock: () => clock,
      garageKeys: Secrets(scratchDirectory: () async => '.').garageKeys(),
      wallet: FakeP2pWalletPort(Ok(Sats.fromInt(5000000)))
        ..rate = P2pWalletRateRead(50000),
      robotKeys: HarnessKeys(),
      bolt11Decoder: maker.decoder,
    );
    final router = GoRouter(
      initialLocation: P2pFeature.path,
      routes: [const P2pFeature().route(locator, network: (_) => _net)],
    );
    final fingerprint = switch (GarageKeyFingerprint.of(tradeKey)) {
      Ok(:final value) => value,
      Err(:final failure) => throw StateError('$failure'),
    };
    await tester.runAsync(
      () async => (
        await locator<GarageKeyRepository>().import(_net, tradeKey),
        await locator<RobotBindingRepository>().recordGeneratedKey(
          _net,
          fingerprint,
        ),
      ),
    );
    // No coordinator can be chosen: each one has as many first contacts running as the nicknames it may refuse in a run (`RobotRequestLimiter.refusesFirstContacts`), which the form reads when it lists them.
    final limiter = locator<RobotRequestLimiter>();
    final held = [
      if (noHost)
        for (final coordinator in Federation.robosats.on(_net))
          for (var i = 0; i < RobotRequestLimiter.maxNicknameRefusals; i++)
            limiter.holdFirstContactSlot(_net, coordinator) ??
                fail('refused already'),
    ];
    await tester.pumpWidget(routerHarness(router, locale: locale));
    tor.add(P2pTorState.ready);
    await settle(tester);
    await settle(tester);
    final l10n = lookupP2pLocalizations(locale);
    final form = _Form(tester, coordinators, l10n, held);
    await form.tap(find.text(l10n.p2pNavCreate));
    await settle(tester);
    expect(find.byType(CreateOrderScreen), findsOneWidget);
    return form;
  }

  /// The form opened with the limits of the coordinator drawn held, then failed with [fault]; the reads after it answered at once.
  static Future<_Form> failed(
    WidgetTester tester, {
    ScriptedFault fault = ScriptedFault.timedOut,
    double width = 390,
    double scale = 1,
    Locale locale = const Locale('en'),
  }) async {
    final form = await open(
      tester,
      hold: true,
      width: width,
      scale: scale,
      locale: locale,
    );
    form.coordinators.holdLimits = false;
    form.coordinators.release(form.chosen, fault: fault);
    await settle(tester);
    expect(form.state.limits, isA<MakerFormLimitsUnreadable>());
    return form;
  }
}

void main() {
  testWidgets(
    'the limits being read: the switch closed with its spinner, nothing under it; once read, it can be used, as before',
    (tester) async {
      final form = await _Form.open(tester, hold: true);
      final alias = form.chosen;
      expect(form.coordinators.holds(alias), isTrue);
      expect(form.state.limits, isA<MakerFormLimitsLoading>());
      expect(form.optionsUsable, isFalse);
      expect(form.spinner, findsOneWidget);
      form.expectNothingUnderSwitch();
      expect(form.reason, findsNothing);

      form.coordinators.release(alias);
      await settle(tester);
      expect(form.state.limits, isA<MakerFormLimitsRead>());
      expect(form.optionsUsable, isTrue);
      expect(form.spinner, findsNothing);
      expect(form.reason, findsNothing);
      expect(form.retry, findsNothing);
      await form.tap(form.optionsSwitch);
      expect(form.options.value, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  for (final (fault, how) in [
    (ScriptedFault.timedOut, 'no answer in time'),
    (ScriptedFault.unreachable, 'the coordinator unreachable'),
    (ScriptedFault.refused, 'a refusal'),
  ]) {
    testWidgets(
      'the read failed ($how): the reason and « Retry » under the switch, never read again by itself; « Retry » reads them, and the switch can be used',
      (tester) async {
        final form = await _Form.failed(tester, fault: fault);
        final alias = form.chosen;
        form.expectRetryUnderSwitch();
        await form.expectButtonReasonToo();
        expect(form.coordinators.limitsAsked, [alias]);

        // Not read again by itself: ten minutes go by.
        for (var i = 0; i < 60; i++) {
          await tester.pump(const Duration(seconds: 10));
        }
        expect(form.coordinators.limitsAsked, [alias]);

        // « Retry », its read held: the spinner, nothing under the switch.
        form.coordinators.holdLimits = true;
        await form.tap(form.retry);
        expect(form.coordinators.limitsAsked, [alias, alias]);
        expect(form.state.limits, isA<MakerFormLimitsLoading>());
        expect(form.optionsUsable, isFalse);
        expect(form.spinner, findsOneWidget);
        form.expectNothingUnderSwitch();

        // Read: the switch can be used by itself, the line gone.
        form.coordinators.release(alias);
        await settle(tester);
        expect(form.optionsUsable, isTrue);
        expect(form.reason, findsNothing);
        expect(form.retry, findsNothing);
        await form.tap(form.optionsSwitch);
        expect(form.options.value, isTrue);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'read again and failed again: the reason and « Retry » again, and « Retry » reads once more',
    (tester) async {
      final form = await _Form.failed(tester);
      final alias = form.chosen;
      form.coordinators.limitFaults[alias] = [ScriptedFault.unreachable];
      await form.tap(form.retry);
      expect(form.coordinators.limitsAsked, [alias, alias]);
      form.expectRetryUnderSwitch();

      await form.tap(form.retry);
      expect(form.coordinators.limitsAsked, [alias, alias, alias]);
      expect(form.optionsUsable, isTrue);
      expect(form.retry, findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  for (final (late, how) in [
    (ScriptedFault.timedOut, 'its failure'),
    (null, 'its limits'),
  ]) {
    testWidgets(
      'another coordinator chosen while the first\'s limits are read: the first\'s answer ($how) neither closes nor opens the second\'s switch; the second\'s own failure is said, and « Retry » reads the second\'s',
      (tester) async {
        final form = await _Form.open(tester, hold: true);
        final first = form.chosen;
        final second = form.another;
        await form.choose(second);
        expect(form.chosen, second.shortAlias);
        expect(form.coordinators.holds(second.shortAlias), isTrue);

        form.coordinators.release(first, fault: late);
        await settle(tester);
        expect(form.chosen, second.shortAlias);
        expect(form.state.limits, isA<MakerFormLimitsLoading>());
        expect(form.optionsUsable, isFalse);
        expect(form.spinner, findsOneWidget);
        form.expectNothingUnderSwitch();
        expect(form.reason, findsNothing);

        form.coordinators.holdLimits = false;
        form.coordinators.release(
          second.shortAlias,
          fault: ScriptedFault.refused,
        );
        await settle(tester);
        form.expectRetryUnderSwitch();
        await form.tap(form.retry);
        expect(form.coordinators.limitsAsked, [
          first,
          second.shortAlias,
          second.shortAlias,
        ]);
        expect(form.optionsUsable, isTrue);
        expect(form.retry, findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'the read failed, then another coordinator chosen: the line goes while its limits are read, and its switch can be used once they are',
    (tester) async {
      final form = await _Form.failed(tester);
      form.coordinators.holdLimits = true;
      final second = form.another;
      await form.choose(second);
      expect(form.spinner, findsOneWidget);
      form.expectNothingUnderSwitch();
      form.coordinators.release(second.shortAlias);
      await settle(tester);
      expect(form.optionsUsable, isTrue);
      expect(form.reason, findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  for (final (late, how) in [
    (null, 'its limits'),
    (ScriptedFault.timedOut, 'its failure'),
  ]) {
    testWidgets(
      'another coordinator chosen during a « Retry »: the first\'s late answer ($how) neither opens nor closes the second\'s switch, which can be used once its own limits are read',
      (tester) async {
        final form = await _Form.failed(tester);
        final first = form.chosen;
        form.coordinators.holdLimits = true;
        await form.tap(form.retry);
        expect(form.coordinators.holds(first), isTrue);
        final second = form.another;
        await form.choose(second);
        expect(form.chosen, second.shortAlias);

        form.coordinators.release(first, fault: late);
        await settle(tester);
        expect(form.chosen, second.shortAlias);
        expect(form.state.limits, isA<MakerFormLimitsLoading>());
        expect(form.optionsUsable, isFalse);
        expect(form.spinner, findsOneWidget);
        form.expectNothingUnderSwitch();
        expect(form.reason, findsNothing);

        form.coordinators.release(second.shortAlias);
        await settle(tester);
        expect(form.optionsUsable, isTrue);
        expect(form.reason, findsNothing);
        expect(form.retry, findsNothing);
        expect(form.coordinators.limitsAsked, [
          first,
          first,
          second.shortAlias,
        ]);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    '« Retry » pressed twice before the form is built again: one read',
    (tester) async {
      final form = await _Form.failed(tester);
      final alias = form.chosen;
      form.coordinators.holdLimits = true;
      await tester.ensureVisible(form.retry);
      await tester.pump();
      await tester.tap(form.retry);
      await tester.tap(form.retry, warnIfMissed: false);
      await settle(tester);
      expect(form.coordinators.limitsAsked, [alias, alias]);
      form.coordinators.release(alias);
      await settle(tester);
      expect(form.coordinators.limitsAsked, [alias, alias]);
      expect(form.optionsUsable, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'the reason under the switch is not read out; the same reason under « Create order » is, so that a screen reader says it once (review of #321, C1)',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final form = await _Form.failed(tester);
      await form.expectButtonReasonToo();
      final text = form.l10n.p2pMakeWhyLimitsUnavailable;
      expect(
        tester.getSemantics(form.reason.first),
        isSemantics(label: text, isLiveRegion: false),
      );
      expect(
        tester.getSemantics(form.reason.last),
        isSemantics(label: text, isLiveRegion: true),
      );
      expect(tester.takeException(), isNull);
      semantics.dispose();
    },
  );

  // The switch's guard on a locked form (`fieldsLocked`) cannot be reached by a creation with limits that could not be read: « Create order » needs them read, `choose` and `retryLimits` do nothing once a make runs, and the read again at the press (`refreshIfStale`) ends before the press unlocks the form, in the same turn. A renewal reaches it, its fields always locked (`renew_order_screen_test.dart`, « Retry » shown once). Here, a make sent with the limits read.
  testWidgets(
    'while a make is sent, the limits read: the switch stays closed, nothing under it, as before',
    (tester) async {
      final form = await _Form.open(tester);
      await form.fill();
      expect(form.optionsUsable, isTrue);
      final held = Completer<void>();
      form.maker.holdMake = held.future;
      await form.tap(form.inForm(find.text(form.l10n.p2pMakeCreateOrder)));
      // « Done » of « Store your garage key » once its guard is over (#330, security review of PR 336, C1).
      await tester.pump(MovedTapGuard.afterMove);
      await form.tap(find.text('Done'));
      await settle(tester);
      expect(form.state.progress, isA<MakeSending>());
      expect(form.optionsUsable, isFalse);
      expect(form.spinner, findsNothing);
      form.expectNothingUnderSwitch();
      expect(form.reason, findsNothing);
      held.complete();
      await settle(tester);
      await settle(tester);
      expect(tester.takeException(), isNull);
    },
  );

  for (final locale in const [Locale('en'), Locale('fr')]) {
    for (final scale in const [2.0, 3.0]) {
      testWidgets(
        'on a phone of 320 points, the text at ×$scale, ${locale.languageCode}: the reason and « Retry » under the switch, nothing overflows, « Retry » reads the limits',
        (tester) async {
          final form = await _Form.failed(
            tester,
            width: 320,
            scale: scale,
            locale: locale,
          );
          expect(tester.takeException(), isNull);
          form.expectRetryUnderSwitch();
          final size = tester.getSize(form.retry);
          expect(size.height, greaterThanOrEqualTo(44));
          expect(size.width, lessThanOrEqualTo(320));
          await form.tap(form.retry);
          expect(form.coordinators.limitsAsked, hasLength(2));
          await form.toTop();
          expect(form.optionsUsable, isTrue);
          expect(form.reason, findsNothing);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  group('no coordinator can be chosen (#326)', () {
    testWidgets(
      'no spinner beside the closed switch, after a long time too; the reason under it, and at the coordinator\'s place with its « Retry », the only one',
      (tester) async {
        final form = await _Form.open(tester, noHost: true);
        for (var minute = 0; minute <= 5; minute++) {
          expect(form.state.noHost, isTrue);
          expect(form.state.limits, isA<MakerFormLimitsLoading>());
          expect(form.optionsUsable, isFalse);
          expect(form.options.value, isFalse);
          expect(form.spinner, findsNothing);
          form.expectNoHostReasons();
          for (var i = 0; i < 6; i++) {
            await tester.pump(const Duration(seconds: 10));
          }
        }
        expect(form.coordinators.limitsAsked, isEmpty);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '« Retry » once a coordinator can be chosen: its limits read with the spinner, then the switch can be used, closed, and opens',
      (tester) async {
        final form = await _Form.open(tester, noHost: true);
        form.freeHosts();
        form.coordinators.holdLimits = true;
        await form.tap(form.noHostRetry);
        await form.toTop();
        final alias = form.chosen;
        expect(form.coordinators.limitsAsked, [alias]);
        expect(form.state.limits, isA<MakerFormLimitsLoading>());
        expect(form.optionsUsable, isFalse);
        expect(form.spinner, findsOneWidget);
        expect(form.noHostLine, findsNothing);

        form.coordinators.release(alias);
        await settle(tester);
        expect(form.optionsUsable, isTrue);
        expect(form.options.value, isFalse);
        expect(form.spinner, findsNothing);
        expect(form.noHostLine, findsNothing);
        expect(form.retry, findsNothing);
        await form.tap(form.optionsSwitch);
        expect(form.options.value, isTrue);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '« Retry » while still none can be chosen: the reasons and « Retry » again, no spinner; a later « Retry » that finds one opens the switch',
      (tester) async {
        final form = await _Form.open(tester, noHost: true);
        await form.tap(form.noHostRetry);
        await form.toTop();
        expect(form.state.noHost, isTrue);
        expect(form.optionsUsable, isFalse);
        expect(form.spinner, findsNothing);
        form.expectNoHostReasons();
        expect(form.coordinators.limitsAsked, isEmpty);

        form.freeHosts();
        await form.tap(form.noHostRetry);
        await form.toTop();
        expect(form.coordinators.limitsAsked, [form.chosen]);
        expect(form.optionsUsable, isTrue);
        expect(form.spinner, findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    for (final locale in const [Locale('en'), Locale('fr')]) {
      for (final scale in const [2.0, 3.0]) {
        testWidgets(
          'on a phone of 320 points, the text at ×$scale, ${locale.languageCode}: no spinner, nothing overflows, « Retry » reads the coordinators again',
          (tester) async {
            final form = await _Form.open(
              tester,
              noHost: true,
              width: 320,
              scale: scale,
              locale: locale,
            );
            expect(tester.takeException(), isNull);
            expect(form.optionsUsable, isFalse);
            expect(form.spinner, findsNothing);
            form.expectNoHostReasons();
            final size = tester.getSize(form.noHostRetry);
            expect(size.height, greaterThanOrEqualTo(44));
            expect(size.width, lessThanOrEqualTo(320));
            form.freeHosts();
            await form.tap(form.noHostRetry);
            expect(form.coordinators.limitsAsked, hasLength(1));
            await form.toTop();
            expect(form.optionsUsable, isTrue);
            expect(form.spinner, findsNothing);
            expect(tester.takeException(), isNull);
          },
        );
      }
    }

    // At the size of real phones, the form at its top (review of #326, C1, R1): the reason starts right under the switch's row, never after « Retry » or another field. At ×1 the greyed switch and the whole reason are seen without scrolling; at ×2, and at ×3 on a 390 × 844 phone, the switch and at least the first line of the reason. At ×3 on a 320 × 568 phone, the testnet banner and the title leave 268 points to the form (220 in French), which the switch's row, its label on many lines, fills: the reason starts right under it, one scroll away.
    for (final (width, height) in const [(320.0, 568.0), (390.0, 844.0)]) {
      for (final locale in const [Locale('en'), Locale('fr')]) {
        for (final scale in const [1.0, 2.0, 3.0]) {
          testWidgets(
            'a phone of ${width.toInt()} × ${height.toInt()} points, the text at ×$scale, ${locale.languageCode}: the greyed switch and its reason under it seen without scrolling, no spinner, nothing overflows',
            (tester) async {
              final form = await _Form.open(
                tester,
                noHost: true,
                width: width,
                height: height,
                scale: scale,
                locale: locale,
              );
              expect(tester.takeException(), isNull);
              await form.toTop();
              expect(form.optionsUsable, isFalse);
              expect(form.spinner, findsNothing);
              final view = tester.getRect(
                form.inForm(find.byType(Scrollable)).first,
              );
              final toggle = tester.getRect(form.optionsSwitch);
              final label = tester.getRect(
                form.inForm(find.text(form.l10n.p2pMakeEnableAdvanced)),
              );
              final line = tester.getRect(form.noHostLine.first);
              final seen =
                  'view $view, switch $toggle, label $label, reason $line';
              // Right under the switch's row: its label or its switch, the taller.
              final rowBottom = label.bottom > toggle.bottom
                  ? label.bottom
                  : toggle.bottom;
              expect(
                line.top,
                greaterThanOrEqualTo(rowBottom - 1),
                reason: seen,
              );
              expect(line.top, lessThanOrEqualTo(rowBottom + 8), reason: seen);
              // Before « Buy or Sell Bitcoin? * », when that field is built at all.
              final side = form.inForm(
                find.text('${form.l10n.p2pMakeBuyOrSell} *'),
              );
              if (side.evaluate().isNotEmpty) {
                expect(line.bottom, lessThan(form.sideTop), reason: seen);
              }
              if (scale < 3 || height > 600) {
                expect(
                  toggle.top,
                  greaterThanOrEqualTo(view.top),
                  reason: seen,
                );
                expect(
                  toggle.bottom,
                  lessThanOrEqualTo(view.bottom),
                  reason: seen,
                );
                // Its first line of text at least, at 14 points by the text scale.
                expect(
                  line.top + 14 * scale * 1.5,
                  lessThanOrEqualTo(view.bottom),
                  reason: seen,
                );
              }
              if (scale == 1) {
                expect(
                  line.bottom,
                  lessThanOrEqualTo(view.bottom),
                  reason: seen,
                );
              }
              // No « Retry » under the switch: the only one is at the coordinator's place, further down, when built at all.
              for (var i = 0; i < form.retry.evaluate().length; i++) {
                expect(
                  tester.getTopLeft(form.retry.at(i)).dy,
                  greaterThan(line.bottom),
                );
              }
              expect(tester.takeException(), isNull);
            },
          );
        }
      }
    }

    testWidgets(
      'both reasons on the screen, the one under the switch not read out, the one at the coordinator\'s place read out: a screen reader says it once',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final form = await _Form.open(tester, noHost: true, height: 844);
        await form.toTop();
        final view = tester.getRect(form.inForm(find.byType(Scrollable)).first);
        expect(form.noHostLine, findsNWidgets(2));
        for (var i = 0; i < 2; i++) {
          expect(
            tester.getRect(form.noHostLine.at(i)).bottom,
            lessThanOrEqualTo(view.bottom),
          );
        }
        final text = form.l10n.p2pMakeNoHost;
        expect(
          tester.getSemantics(form.noHostLine.first),
          isSemantics(label: text, isLiveRegion: false),
        );
        expect(
          tester.getSemantics(form.noHostLine.last),
          isSemantics(label: text, isLiveRegion: true),
        );
        expect(tester.takeException(), isNull);
        semantics.dispose();
      },
    );
  });
}
