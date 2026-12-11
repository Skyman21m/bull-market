import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bull_ui/bull_ui.dart' show BullBorderedTile;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart'
    show lookupP2pLocalizations;
import 'package:p2p/p2p.dart';
import 'package:p2p/src/domain/garage_key_fingerprint.dart';
import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:p2p/src/domain/robot_binding.dart';
import 'package:p2p/src/domain/trade/make_price_check.dart';
import 'package:p2p/src/domain/trade/take_changes.dart';
import 'package:p2p/src/domain/trade/taken_price_check.dart';
import 'package:p2p/src/domain/trade/trade_take.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/domain/usecases/fetch_coordinator_info_usecase.dart';
import 'package:p2p/src/presentation/order_details_cubit.dart';
import 'package:p2p/src/presentation/take_order_cubit.dart';
import 'package:p2p/src/ui/order_details_screen.dart';
import 'package:p2p/src/ui/take_order_section.dart';
import 'package:p2p/src/ui/take_read_dialog.dart';
import 'package:p2p/src/ui/take_steps_card.dart';
import 'package:p2p/src/ui/widgets/moved_tap_guard.dart';
import 'package:p2p/src/ui/widgets/no_robot_dialog.dart';
import 'package:p2p/src/ui/widgets/order_detail_row.dart';
import 'package:p2p/src/ui/widgets/price_check_lines.dart';
import 'package:p2p/src/ui/widgets/store_token_dialog.dart';
import 'package:p2p/src/ui/widgets/trade_button.dart';
import 'package:robosats/robosats.dart';

import 'support/fakes.dart' show FakeTransport, bookOrder, parseOrders;
import 'support/harness.dart';
import 'support/prepared_takes.dart';
import 'support/system_window.dart';
import 'support/trade_screens.dart';

/// « Take Order » and what is read before the take (#88, #119, #319, decided on 2026-11-28, on mock-ups), on the order details over a `TakeOrderCubit` whose use case the test plays: nothing to read sends the take at once (after « Store your garage key » for the external Garage Key, #318); something to read opens `TakeReadDialog`, whose « Go back », a tap outside or a system back abandons the read and whose « Continue » goes on. No wallet's port is lent here: the comparison with the Bull wallet's price is `taken_price_page_route_test.dart`'s.

/// The maker's description of the tests.
const _description = 'Revolut only, no notes in the transfer.';

/// The longest description the package lets through, 240 code points, of long words that cannot break between spaces.
final _longDescription = List.filled(
  6,
  'Bankueberweisungsbestaetigungsreferenznummer',
).join(' ').padRight(240, 'x').substring(0, 240);

/// The order as the robot reads it, by a robot of the external Garage Key: with the description, with none, with fresh figures (a price of 95,000 EUR, 105,263 sats) and another description, of a range order, and with the longest description; [_readInternal], with none, by a robot of a key of the wallet's words.
late PreparedTake _read;
late PreparedTake _readWithout;
late PreparedTake _readFresh;
late PreparedTake _readRange;
late PreparedTake _readLong;
late PreparedTake _readInternal;

/// The take in two steps, played by the test.
final class _Take {
  /// The amounts of the preparations asked, in order.
  final List<TakeAmount?> amounts = [];

  /// The taker fees the page showed, handed to each preparation, in order (review of #319, C3).
  final List<double?> shownFees = [];
  final List<PreparedTake> confirmed = [];
  final List<PreparedTake> abandoned = [];
  final List<PreparedTake> goneBack = [];
  int abandonedOrders = 0;

  /// The steps each preparation and confirmation says, before it waits for [preparing] or [confirming].
  List<TakeStep> preparingSteps = const [];
  List<TakeStep> confirmingSteps = const [];

  /// The answers of the preparations, in turn; the last one stays.
  List<Result<PreparedTake, TakeRefusal>> prepared;
  Completer<Result<PreparedTake, TakeRefusal>>? preparing;

  /// The answers of the confirmations, in turn; then a trade started whose outcome is unknown.
  List<Result<TakeOutcome, TakeRefusal>> answers = [];
  Completer<Result<TakeOutcome, TakeRefusal>>? confirming;

  _Take({List<Result<PreparedTake, TakeRefusal>>? prepared})
    : prepared = prepared ?? [Ok(_read)];

  TakeCalls get calls => TakeCalls(
    prepare:
        (
          shown, {
          required network,
          amount,
          onStep,
          garageRobot,
          shownTakerFee,
          previous,
          required orderChanged,
        }) async {
          amounts.add(amount);
          shownFees.add(shownTakerFee);
          preparingSteps.forEach(onStep ?? (_) {});
          final waiting = preparing;
          if (waiting != null) return waiting.future;
          return prepared.length > 1 ? prepared.removeAt(0) : prepared.single;
        },
    confirm: (prepared, {password, onStep}) async {
      confirmed.add(prepared);
      confirmingSteps.forEach(onStep ?? (_) {});
      final waiting = confirming;
      if (waiting != null) return waiting.future;
      if (answers.isNotEmpty) return answers.removeAt(0);
      return Ok(TakeOutcomeUnknown(TradeScreenStatuses.record));
    },
    abandon: abandoned.add,
    goBack: goneBack.add,
    abandonOrder: (shown, {required network}) => abandonedOrders++,
  );
}

Future<PublicOrder> _order({
  int type = 1,
  bool range = false,
  int currency = 2,
  String paymentMethod = 'Revolut Instant SEPA',
}) async => (await parseOrders([
  bookOrder(
    id: 42,
    type: type,
    currency: currency,
    amount: range ? null : 100,
    minAmount: range ? 50 : null,
    maxAmount: range ? 200 : null,
    paymentMethod: paymentMethod,
  ),
])).single;

/// What temple says of itself on mainnet, its fees included (a taker fee of 0.175 %).
Map<String, Object?> _templeInfo() =>
    jsonDecode(
          File(
            '../../packages/robosats/test/fixtures/coordinator/temple-mainnet-info.json',
          ).readAsStringSync(),
        )
        as Map<String, Object?>;

/// The trades opened, and the fresh robot each was said with.
typedef _Taken = List<(TradeRecord, String?)>;

Future<(_Taken, TakeOrderCubit)> _show(
  WidgetTester tester,
  PublicOrder order, {
  _Take? take,
  Result<bool, P2pFailure> keys = const Ok(true),
  bool withFees = false,
  bool canTake = true,
  Locale locale = const Locale('en'),
  Size size = const Size(390, 844),
  double textScale = 1,
  TakeOrderCubit Function(TakeCalls calls, HasGarageKey keys)? cubit,
}) async {
  tester.view
    ..physicalSize = size * 3
    ..devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  final details = OrderDetailsCubit(
    order,
    RobosatsNetwork.mainnet,
    FetchCoordinatorInfoUsecase(
      CoordinatorClient(
        FakeTransport(infos: {if (withFees) 'temple': _templeInfo()}),
      ),
    ),
  );
  addTearDown(details.close);
  if (withFees) await tester.runAsync(details.load);
  final calls = (take ?? _Take()).calls;
  Future<Result<bool, P2pFailure>> hasKey(RobosatsNetwork network) =>
      Future.value(keys);
  final taking =
      cubit?.call(calls, hasKey) ??
      TakeOrderCubit(order, RobosatsNetwork.mainnet, calls, hasKey);
  addTearDown(taking.close);
  final taken = <(TradeRecord, String?)>[];
  await tester.pumpWidget(
    MaterialApp(
      theme: testTheme,
      locale: locale,
      localizationsDelegates: P2pLocalizations.localizationsDelegates,
      supportedLocales: P2pLocalizations.supportedLocales,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          disableAnimations: true,
          textScaler: TextScaler.linear(textScale),
        ),
        child: child ?? const SizedBox.shrink(),
      ),
      home: Scaffold(
        body: MultiBlocProvider(
          providers: [
            BlocProvider.value(value: details),
            BlocProvider.value(value: taking),
          ],
          child: OrderDetailsScreen(
            now: () => DateTime.utc(2026, 11, 13, 8),
            coordinatorDetails: (_) => throw StateError('not opened'),
            canTake: canTake,
            onTaken: (record, {freshRobot}) => taken.add((record, freshRobot)),
          ),
        ),
      ),
    ),
  );
  await settle(tester);
  return (taken, taking);
}

Finder get _takeButton => find.text('Take Order');
Finder get _dialog => find.byType(TakeReadDialog);
Finder get _continueButton => find.byKey(TakeReadDialog.continueButton);
Finder get _dialogBack =>
    find.descendant(of: _dialog, matching: find.text('Go back'));

/// The list of the order details, built lazily: what is below the screen is built once scrolled to.
Finder get _details => find
    .descendant(
      of: find.byType(OrderDetailsScreen),
      matching: find.byType(Scrollable),
    )
    .first;

/// Scrolls the order details until [finder] is built and in view.
Future<void> _reveal(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(finder, 150, scrollable: _details);
  await tester.pump();
}

Future<void> _tap(WidgetTester tester, Finder button) async {
  await _reveal(tester, button);
  await tester.tap(button);
  await settle(tester);
}

/// « Take Order »: the order read, then what there is to read, or the take.
Future<void> _press(WidgetTester tester) => _tap(tester, _takeButton);

/// « Continue » of the dialog, once its guard is over, tapped where a finger takes it: its middle, or the band it keeps outside the place kept from taps when that place covers its middle (#330).
Future<void> _continue(WidgetTester tester) async {
  await tester.pump(MovedTapGuard.afterMove);
  await tester.ensureVisible(_continueButton);
  await tester.pump();
  await tester.tapAt(_continueAim(tester));
  await settle(tester);
}

/// Where a finger lands on « Continue » to take it: its middle, else the highest point of its middle line that the place kept from taps leaves free.
Offset _continueAim(WidgetTester tester) {
  final button = tester.getRect(_continueButton);
  final dialog = tester.widget<TakeReadDialog>(_dialog.last);
  bool taken(Offset at) => TakeReadDialog.continueTakes(
    button: button,
    takeOrderAt: dialog.takeOrderAt,
    stepsAt: dialog.stepsAt,
    downs: [at],
  );
  if (taken(button.center)) return button.center;
  for (var y = button.top + 2; y < button.bottom; y += 2) {
    if (taken(Offset(button.center.dx, y))) return Offset(button.center.dx, y);
  }
  return button.center;
}

/// « Done » of « Store your garage key », once its guard is over (#330, security review of PR 336, C1).
Future<void> _done(WidgetTester tester) async {
  expect(find.byType(StoreTokenDialog), findsOneWidget);
  final done = find.descendant(
    of: find.byType(StoreTokenDialog),
    matching: find.text('Done'),
  );
  await tester.ensureVisible(done);
  await tester.pump(MovedTapGuard.afterMove);
  await tester.tap(done);
  await settle(tester);
}

/// The texts drawn in the dialog, in their order on the screen.
List<String> _dialogTexts(WidgetTester tester) {
  final texts =
      tester
          .widgetList<RichText>(
            find.descendant(of: _dialog, matching: find.byType(RichText)),
          )
          .toList()
        ..removeWhere((text) => text.text.toPlainText().trim().isEmpty);
  return [for (final text in texts) text.text.toPlainText()];
}

/// The texts drawn under [of], in their order.
List<String> _textsIn(WidgetTester tester, Finder of) => [
  for (final text in tester.widgetList<RichText>(
    find.descendant(of: of, matching: find.byType(RichText)),
  ))
    if (text.text.toPlainText().trim().isNotEmpty) text.text.toPlainText(),
];

/// What each row of the steps shows, as drawn (#330): empty when the steps are not shown.
List<TakeStepMark> _marks(WidgetTester tester) {
  if (find.byType(TakeStepsCard).evaluate().isEmpty) return const [];
  bool holds(int row, Finder what) => find
      .descendant(of: find.byKey(TakeStepsCard.rowKey(row)), matching: what)
      .evaluate()
      .isNotEmpty;
  return [
    for (var row = 0; row < TakeStepRows.steps.length; row++)
      if (holds(row, find.byType(CircularProgressIndicator)))
        TakeStepMark.running
      else if (holds(row, find.byIcon(Icons.check_circle)))
        TakeStepMark.done
      else if (holds(row, find.byIcon(Icons.radio_button_unchecked)))
        TakeStepMark.toCome,
  ];
}

/// The rows before [row] done, [row] running, the others to come.
List<TakeStepMark> _running(int row) => [
  for (var at = 0; at < TakeStepRows.steps.length; at++)
    at < row
        ? TakeStepMark.done
        : at == row
        ? TakeStepMark.running
        : TakeStepMark.toCome,
];

/// The rows while the read waits for the user: the first three done, none running.
const _read3 = [
  TakeStepMark.done,
  TakeStepMark.done,
  TakeStepMark.done,
  TakeStepMark.toCome,
];

/// A read like [of] with [changes] found from the page.
PreparedTake _withChanges(PreparedTake of, List<TakeChange> changes) =>
    PreparedTake(
      order: of.order,
      terms: of.terms,
      amount: of.amount,
      readAt: of.readAt,
      externalKey: of.externalKey,
      freshRobot: of.freshRobot,
      changes: changes,
      satsSeen: of.satsSeen,
    );

void main() {
  setUpAll(() async {
    _read = await preparedTake(description: _description);
    _readWithout = await preparedTake();
    _readFresh = await preparedTake(
      description: 'Revolut only. Pay within 30 minutes.',
      changes: {'price_now': 95000.0, 'satoshis_now': 105263},
    );
    _readRange = await preparedTake(
      range: true,
      amount: TakeAmount.tryCreate(120.5),
      changes: {'satoshis_now': 100000},
    );
    _readLong = await preparedTake(description: _longDescription);
    _readInternal = await preparedTake(externalKey: false);
  });

  group('nothing to read (#319)', () {
    testWidgets(
      'a robot of a key of the wallet\'s words: « Take Order » is the only confirmation, the take sent once, no dialog, and the trade opens',
      (tester) async {
        final take = _Take(prepared: [Ok(_readInternal)]);
        final (taken, cubit) = await _show(tester, await _order(), take: take);
        await _press(tester);
        expect(_dialog, findsNothing);
        expect(find.byType(StoreTokenDialog), findsNothing);
        expect(take.amounts, [null]);
        expect(take.confirmed, [_readInternal]);
        expect(taken, [(TradeScreenStatuses.record, null)]);
        expect(cubit.state, isA<TakeSent>());
      },
    );

    testWidgets(
      'a robot of the external Garage Key: « Store your garage key » first, whose « Done » sends the take once',
      (tester) async {
        final take = _Take(prepared: [Ok(_readWithout)]);
        final (taken, _) = await _show(tester, await _order(), take: take);
        await _press(tester);
        expect(_dialog, findsNothing);
        expect(take.confirmed, isEmpty);
        await _done(tester);
        expect(take.confirmed, [_readWithout]);
        expect(taken, [(TradeScreenStatuses.record, null)]);
      },
    );

    for (final exit in const [
      'its « Go back »',
      'a tap beside it',
      'a system back',
    ]) {
      testWidgets(
        '« Store your garage key » closed by $exit: the read given up, nothing sent, « Take Order » again',
        (tester) async {
          final take = _Take(prepared: [Ok(_readWithout)]);
          final (taken, cubit) = await _show(
            tester,
            await _order(),
            take: take,
          );
          await _press(tester);
          expect(find.byType(StoreTokenDialog), findsOneWidget);
          switch (exit) {
            case 'its « Go back »':
              await tester.tap(
                find.descendant(
                  of: find.byType(StoreTokenDialog),
                  matching: find.text('Go back'),
                ),
              );
            case 'a tap beside it':
              await tester.tapAt(const Offset(4, 4));
            default:
              await tester.binding.handlePopRoute();
          }
          await settle(tester);
          expect(find.byType(StoreTokenDialog), findsNothing);
          // Given up, its robot kept for « Take Order » again (#324).
          expect(take.goneBack, [_readWithout]);
          expect(take.abandoned, isEmpty);
          expect(take.confirmed, isEmpty);
          expect(taken, isEmpty);
          expect(cubit.state, isA<TakeIdle>());
          // Pressed again: read anew.
          await _press(tester);
          expect(take.amounts, [null, null]);
        },
      );
    }

    for (final hidden in const [false, true]) {
      testWidgets(
        '« Take Order », whose one tap sends the take, after ${hidden ? 'the app switcher' : 'the notification shade'} (#299, review of its first pull request, C1): a tap 100 ms after the return is ignored, nothing read or sent; the next one after the delay sends the take',
        (tester) async {
          final take = _Take(prepared: [Ok(_readInternal)]);
          final (taken, _) = await _show(tester, await _order(), take: take);
          await _reveal(tester, _takeButton);
          await returnFromSystemWindow(tester, hidden: hidden);
          await tester.pump(const Duration(milliseconds: 100));
          await tester.tap(_takeButton);
          await settle(tester);
          expect(take.amounts, isEmpty);
          expect(take.confirmed, isEmpty);
          expect(taken, isEmpty);
          expect(_takeButton, findsOneWidget);
          await tester.pump(MovedTapGuard.afterMove);
          await tester.tap(_takeButton);
          await settle(tester);
          expect(take.amounts, [null]);
          expect(take.confirmed, [_readInternal]);
          expect(taken, hasLength(1));
        },
      );
    }

    testWidgets('« Take Order » tapped twice: one read, one take', (
      tester,
    ) async {
      final take = _Take(prepared: [Ok(_readInternal)]);
      final (taken, _) = await _show(tester, await _order(), take: take);
      await _reveal(tester, _takeButton);
      final at = tester.getCenter(_takeButton);
      await tester.tapAt(at);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.tapAt(at);
      await settle(tester);
      await tester.tapAt(at);
      await settle(tester);
      expect(take.amounts, [null]);
      expect(take.confirmed, [_readInternal]);
      expect(taken, hasLength(1));
    });

    testWidgets(
      'the take sent: the steps in place of « Take Order », never pressable, while the trade\'s screen opens (#330)',
      (tester) async {
        final take = _Take(prepared: [Ok(_readInternal)])
          ..confirming = Completer();
        await _show(tester, await _order(), take: take);
        await _reveal(tester, _takeButton);
        final at = tester.getCenter(_takeButton);
        await tester.tap(_takeButton);
        await settle(tester);
        expect(take.confirmed, hasLength(1));
        expect(_takeButton, findsNothing);
        // Nothing to read: confirmed at once, the robot reading the order again.
        expect(_marks(tester), _running(2));
        expect(
          find.text('Your robot is reading the order again'),
          findsOneWidget,
        );
        await tester.tapAt(at);
        await settle(tester);
        expect(take.amounts, [null]);
        take.confirming?.complete(
          Ok(TakeOutcomeUnknown(TradeScreenStatuses.record)),
        );
        await settle(tester);
      },
    );

    testWidgets(
      'the fresh robot of the take is handed to the trade\'s page, for its bond\'s line (#251)',
      (tester) async {
        final fresh = PreparedTake(
          order: _readInternal.order,
          terms: _readInternal.terms,
          amount: null,
          readAt: _readInternal.readAt,
          externalKey: false,
          // A fictional nickname, as on the owner's mock-up: never a real robot.
          freshRobot: 'SilentOtter218',
          satsSeen: const SatsSeenOwn(),
        );
        final (taken, _) = await _show(
          tester,
          await _order(),
          take: _Take(prepared: [Ok(fresh)]),
        );
        await _press(tester);
        expect(taken, [(TradeScreenStatuses.record, 'SilentOtter218')]);
        expect(find.textContaining('SilentOtter218'), findsNothing);
      },
    );
  });

  group('something to read: the dialog (#319)', () {
    testWidgets(
      'the description alone: the reference\'s « Order description », its words only, « Go back » then « Continue »; « Continue » goes on to the take',
      (tester) async {
        final take = _Take();
        final (taken, _) = await _show(tester, await _order(), take: take);
        await _press(tester);
        expect(_dialog, findsOneWidget);
        expect(_dialogTexts(tester), [
          'Order description',
          _description,
          'Continue',
          'Go back',
        ]);
        expect(take.confirmed, isEmpty);
        await _continue(tester);
        expect(_dialog, findsNothing);
        await _done(tester);
        expect(take.confirmed, [_read]);
        expect(taken, hasLength(1));
      },
    );

    testWidgets(
      'after a window of the system closed over the dialog (#299): « Continue » 100 ms after the return is ignored, the dialog stays, the next one after the delay goes on; « Done » of « Store your garage key », which sends the take, a button of money too (review of #299\'s first pull request, C1): a tap 100 ms after a return is ignored, nothing sent, the next one after the delay sends the take',
      (tester) async {
        final take = _Take();
        final (taken, _) = await _show(tester, await _order(), take: take);
        await _press(tester);
        await tester.ensureVisible(_continueButton);
        await tester.pump(MovedTapGuard.afterMove);
        await returnFromSystemWindow(tester);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tapAt(_continueAim(tester));
        await settle(tester);
        expect(_dialog, findsOneWidget);
        expect(find.byType(StoreTokenDialog), findsNothing);
        await _continue(tester);
        expect(_dialog, findsNothing);
        final done = find.descendant(
          of: find.byType(StoreTokenDialog),
          matching: find.text('Done'),
        );
        await tester.ensureVisible(done);
        await tester.pump(MovedTapGuard.afterMove);
        await returnFromSystemWindow(tester);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tap(done);
        await settle(tester);
        expect(find.byType(StoreTokenDialog), findsOneWidget);
        expect(take.confirmed, isEmpty);
        expect(taken, isEmpty);
        await tester.pump(MovedTapGuard.afterMove);
        await tester.tap(done);
        await settle(tester);
        expect(take.confirmed, [_read]);
        expect(taken, hasLength(1));
      },
    );

    testWidgets(
      'the maker\'s description alone in a frame of its own, the kit\'s bordered surface: its words only in it, under the reference\'s title (#270, Q10)',
      (tester) async {
        final take = _Take();
        await _show(tester, await _order(), take: take);
        await _press(tester);
        final frame = find.ancestor(
          of: find.text(_description),
          matching: find.byType(MakerTextFrame),
        );
        expect(frame, findsOneWidget);
        expect(
          find.descendant(of: frame, matching: find.byType(BullBorderedTile)),
          findsOneWidget,
        );
        expect(_textsIn(tester, frame), [_description]);
        expect(
          find.ancestor(
            of: find.text('Order description'),
            matching: find.byType(MakerTextFrame),
          ),
          findsNothing,
        );
        await _continue(tester);
        await _done(tester);
        expect(take.confirmed, [_read]);
      },
    );

    testWidgets(
      'the description under the changes: its label outside the frame, its words alone in it, as they were drawn (#270, Q10)',
      (tester) async {
        final order = await _order(type: 1);
        final changed = _withChanges(_readFresh, [
          TakeChangedFromShown(TakeTerm.sats, order),
        ]);
        await _show(tester, order, take: _Take(prepared: [Ok(changed)]));
        await _press(tester);
        final row = find.byType(OrderDescriptionRow);
        expect(row, findsOneWidget);
        final frame = find.descendant(
          of: row,
          matching: find.byType(MakerTextFrame),
        );
        expect(frame, findsOneWidget);
        expect(
          find.descendant(of: frame, matching: find.byType(BullBorderedTile)),
          findsOneWidget,
        );
        expect(_textsIn(tester, frame), [
          'Revolut only. Pay within 30 minutes.',
        ]);
        for (final app in ['Order description', 'The order changed.']) {
          expect(
            find.ancestor(
              of: find.text(app),
              matching: find.byType(MakerTextFrame),
            ),
            findsNothing,
            reason: app,
          );
        }
      },
    );

    for (final exit in const [
      'its « Go back »',
      'a tap beside it',
      'a system back',
    ]) {
      testWidgets(
        'the dialog closed by $exit: the read given up, nothing sent, « Take Order » again',
        (tester) async {
          final take = _Take();
          final (taken, cubit) = await _show(
            tester,
            await _order(),
            take: take,
          );
          await _press(tester);
          // The barrier is inert for a moment once the dialog shows (review of #319, R6).
          await tester.pump(MovedTapGuard.afterMove);
          switch (exit) {
            case 'its « Go back »':
              await tester.tap(_dialogBack);
            case 'a tap beside it':
              await tester.tapAt(const Offset(4, 4));
            default:
              await tester.binding.handlePopRoute();
          }
          await settle(tester);
          expect(_dialog, findsNothing);
          expect(find.byType(StoreTokenDialog), findsNothing);
          // Given up, its robot kept for « Take Order » again (#324).
          expect(take.goneBack, [_read]);
          expect(take.abandoned, isEmpty);
          expect(take.confirmed, isEmpty);
          expect(taken, isEmpty);
          expect(cubit.state, isA<TakeIdle>());
          await _press(tester);
          expect(_dialog, findsOneWidget);
        },
      );
    }

    testWidgets(
      'the page left with the dialog open (its cubit closed): the read abandoned, nothing sent',
      (tester) async {
        final take = _Take();
        final (taken, cubit) = await _show(tester, await _order(), take: take);
        await _press(tester);
        await tester.runAsync(cubit.close);
        await settle(tester);
        expect(take.abandoned, contains(_read));
        expect(take.confirmed, isEmpty);
        expect(taken, isEmpty);
      },
    );

    testWidgets(
      'changes found at the first read: « Before taking the order », « The order changed. » with each term, its old value struck through and its new one marked, then the description under its label',
      (tester) async {
        final order = await _order(type: 1);
        final changed = _withChanges(_readFresh, [
          TakeChangedFromShown(TakeTerm.sats, order),
          TakeChangedFromShown(TakeTerm.paymentMethods, order),
        ]);
        final take = _Take(prepared: [Ok(changed)]);
        await _show(tester, order, take: take);
        await _press(tester);
        final texts = _dialogTexts(tester);
        expect(texts.first, 'Before taking the order');
        expect(texts[1], 'The order changed.');
        expect(texts.indexOf('You receive'), greaterThan(1));
        expect(
          texts.indexOf('Order description'),
          greaterThan(texts.indexOf('You receive')),
        );
        // « Continue » above « Go back », at the very bottom (security review of #319, C4).
        expect(texts.sublist(texts.length - 2), ['Continue', 'Go back']);
        // The old value struck through, the new one marked, as a changed row of the order page.
        final struck = tester.widgetList<Text>(
          find.descendant(
            of: find.byKey(TakeReadDialog.changeBlock),
            matching: find.byType(Text),
          ),
        );
        expect(
          struck.where(
            (text) => text.style?.decoration == TextDecoration.lineThrough,
          ),
          hasLength(2),
        );
        expect(
          struck.where((text) => text.semanticsLabel?.isNotEmpty ?? false),
          hasLength(2),
        );
        // The description is neutral: no alert colour.
        final description = tester.widget<OrderDescriptionRow>(
          find.byType(OrderDescriptionRow),
        );
        expect(description.changed, isFalse);
        expect(take.confirmed, isEmpty);
        // Accepted only by « Continue »: the take carries the read shown.
        await _continue(tester);
        await _done(tester);
        expect(take.confirmed, [changed]);
      },
    );

    testWidgets(
      'a change shown is never accepted without « Continue »: « Go back » sends nothing',
      (tester) async {
        final order = await _order();
        final changed = _withChanges(_readInternal, [
          TakeChangedFromShown(TakeTerm.premium, order),
        ]);
        final take = _Take(prepared: [Ok(changed)]);
        await _show(tester, order, take: take);
        await _press(tester);
        expect(_dialog, findsOneWidget);
        expect(find.text('Premium'), findsOneWidget);
        await tester.tap(_dialogBack);
        await settle(tester);
        expect(take.confirmed, isEmpty);
        expect(take.goneBack, [changed]);
      },
    );

    testWidgets(
      'a tap on « Continue » just as the dialog opens is ignored; the next one after the delay goes on',
      (tester) async {
        final take = _Take(prepared: [Ok(_withChanges(_readLong, const []))]);
        await _show(tester, await _order(), take: take);
        await _reveal(tester, _takeButton);
        await tester.tap(_takeButton);
        await tester.pump();
        await tester.pump();
        expect(_dialog, findsOneWidget);
        await tester.ensureVisible(_continueButton);
        await tester.pump();
        await tester.tap(_continueButton);
        await tester.pump();
        expect(_dialog, findsOneWidget);
        expect(find.byType(StoreTokenDialog), findsNothing);
        await _continue(tester);
        expect(find.byType(StoreTokenDialog), findsOneWidget);
      },
    );

    testWidgets('« Continue » tapped twice: one take', (tester) async {
      final take = _Take(prepared: [Ok(_withChanges(_readInternal, []))]);
      final described = await preparedTake(
        description: _description,
        externalKey: false,
      );
      take.prepared = [Ok(described)];
      final (taken, _) = await _show(tester, await _order(), take: take);
      await _press(tester);
      await tester.pump(MovedTapGuard.afterMove);
      final go = tester.getCenter(_continueButton);
      await tester.tapAt(go);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.tapAt(go);
      await settle(tester);
      expect(take.confirmed, [described]);
      expect(taken, hasLength(1));
    });

    testWidgets(
      'the order changed at the confirmation: « The order changed. » under « Take Order » from the start of the new read, then the dialog over the new read; taken only by « Continue » again',
      (tester) async {
        final again = Completer<Result<PreparedTake, TakeRefusal>>();
        final take = _Take()..answers = [const Err(TakeOrderChanged())];
        final (taken, cubit) = await _show(tester, await _order(), take: take);
        await _press(tester);
        take.preparing = again;
        await _continue(tester);
        await _done(tester);
        expect(take.confirmed, [_read]);
        await _reveal(tester, find.text('The order changed.'));
        expect(find.text('The order changed.'), findsOneWidget);
        expect(_dialog, findsNothing);
        take.preparing = null;
        again.complete(Ok(_readFresh));
        await settle(tester);
        expect(
          cubit.state,
          isA<TakeReady>()
              .having((s) => s.orderChanged, 'found changed', isTrue)
              .having((s) => s.prepared, 'prepared', same(_readFresh)),
        );
        expect(_dialog, findsOneWidget);
        final texts = _dialogTexts(tester);
        expect(texts.first, 'Before taking the order');
        expect(texts[1], 'The order changed.');
        expect(texts, contains('Revolut only. Pay within 30 minutes.'));
        expect(taken, isEmpty);
        await _continue(tester);
        await _done(tester);
        expect(take.confirmed, [_read, _readFresh]);
        expect(taken, hasLength(1));
      },
    );

    testWidgets(
      'the preparation gone at the confirmation, read again the same: sent again at once, once; gone again: the take stops, « The order was not taken. »',
      (tester) async {
        final take = _Take(prepared: [Ok(_readInternal)])
          ..answers = [const Err(TakePreparationGone())];
        final (taken, _) = await _show(tester, await _order(), take: take);
        await _press(tester);
        expect(_dialog, findsNothing);
        expect(take.confirmed, [_readInternal, _readInternal]);
        expect(taken, hasLength(1));

        final twice = _Take(prepared: [Ok(_readInternal)])
          ..answers = [
            const Err(TakePreparationGone()),
            const Err(TakePreparationGone()),
          ];
        final (none, _) = await _show(tester, await _order(), take: twice);
        await _press(tester);
        expect(twice.confirmed, hasLength(2));
        expect(none, isEmpty);
        await _reveal(tester, find.text('The order was not taken.'));
        expect(find.text('The order was not taken.'), findsOneWidget);
      },
    );
  });

  testWidgets(
    'the page left after a preparation that failed: the order abandoned, so that no robot stays kept',
    (tester) async {
      final take = _Take(
        prepared: [
          const Err(TakeCoordinatorUnreadable(CoordinatorUnreachable())),
        ],
      );
      final (_, cubit) = await _show(tester, await _order(), take: take);
      await _press(tester);
      await tester.runAsync(cubit.close);
      expect(take.abandonedOrders, 1);
    },
  );

  testWidgets(
    'the order details stay the book\'s while the order is read and the dialog is open: no read, no bond, no time of the read',
    (tester) async {
      await _show(
        tester,
        await _order(),
        take: _Take(prepared: [Ok(_readFresh)]),
      );
      await _press(tester);
      expect(find.textContaining('95,000'), findsNothing);
      expect(find.text('Taker bond'), findsNothing);
      expect(find.textContaining('Read by your robot'), findsNothing);
    },
  );

  testWidgets(
    'a range order: the amount field locked from « Take Order », the amount prepared the one shown',
    (tester) async {
      final take = _Take(prepared: [Ok(_readRange)])..confirming = Completer();
      await _show(tester, await _order(range: true), take: take);
      await _reveal(tester, _takeButton);
      expect(find.text('Amount EUR'), findsOneWidget);
      expect(
        find.byTooltip('You must specify an amount first'),
        findsOneWidget,
      );
      await tester.tap(_takeButton, warnIfMissed: false);
      await settle(tester);
      expect(take.amounts, isEmpty);
      final field = find.byType(TextField);
      await tester.enterText(field, '10');
      await tester.pump();
      expect(find.text('Too low'), findsOneWidget);
      await tester.enterText(field, '300');
      await tester.pump();
      expect(find.text('Too high'), findsOneWidget);
      await tester.enterText(field, '120,5');
      await tester.pump();
      // The book's estimate: 120.5 of 200 EUR for 106,900 sats, the fee unknown.
      expect(
        find.text('You will receive 64,407 Sats (Approx)'),
        findsOneWidget,
      );
      await _press(tester);
      expect(take.amounts.single?.amount.value, 120.5);
      await _reveal(tester, field);
      expect(tester.widget<TextField>(field).enabled, isFalse);
      expect(find.text('120,5'), findsOneWidget);
      take.confirming?.complete(
        Ok(TakeOutcomeUnknown(TradeScreenStatuses.record)),
      );
      await settle(tester);
    },
  );

  testWidgets(
    'the estimate is the reference take button\'s: the taker fee off, no routing budget',
    (tester) async {
      await _show(tester, await _order(range: true));
      await _reveal(tester, _takeButton);
      await tester.enterText(find.byType(TextField), '100');
      await tester.pump();
      // 100 of 200 EUR for 106,900 sats: 53,450 sats, the fee unknown (0) until the coordinator answers.
      expect(
        find.text('You will receive 53,450 Sats (Approx)'),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'a range order with no amount: a tap on « Take Order » shows « You must specify an amount first »',
    (tester) async {
      final take = _Take();
      await _show(tester, await _order(range: true), take: take);
      await _reveal(tester, _takeButton);
      await tester.tap(_takeButton, warnIfMissed: false);
      await settle(tester);
      expect(find.text('You must specify an amount first'), findsOneWidget);
      expect(take.amounts, isEmpty);
    },
  );

  testWidgets(
    'no Garage Key: « You do not have a Garage Key », nothing prepared',
    (tester) async {
      final take = _Take();
      await _show(tester, await _order(), take: take, keys: const Ok(false));
      await _press(tester);
      expect(find.byType(NoRobotDialog), findsOneWidget);
      expect(take.amounts, isEmpty);
    },
  );

  testWidgets(
    'without robots in the feature: « You do not have a Garage Key »',
    (tester) async {
      await _show(tester, await _order(), canTake: false);
      await _press(tester);
      expect(find.byType(NoRobotDialog), findsOneWidget);
    },
  );

  testWidgets(
    'while the order is read, the steps in place of « Take Order », which is never pressed again; no bar under them (#330)',
    (tester) async {
      final take = _Take()..preparing = Completer();
      await _show(tester, await _order(), take: take);
      await _reveal(tester, _takeButton);
      final at = tester.getCenter(_takeButton);
      await tester.tap(_takeButton);
      await settle(tester);
      expect(_takeButton, findsNothing);
      expect(_marks(tester), _running(0));
      // Only the bar of the order's time left: the bar of the step is gone with the button.
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      for (var i = 0; i < 3; i++) {
        await tester.tapAt(at);
        await settle(tester);
      }
      expect(take.amounts, hasLength(1));
      take.preparing?.complete(Ok(_read));
      await settle(tester);
      // The read waits for the user, in the dialog: the first three steps done, none running.
      expect(_dialog, findsOneWidget);
      expect(_marks(tester), _read3);
    },
  );

  testWidgets('a read that runs long says it still waits, under the steps', (
    tester,
  ) async {
    final take = _Take()..preparing = Completer();
    await _show(tester, await _order(), take: take);
    await _reveal(tester, _takeButton);
    await tester.tap(_takeButton);
    await tester.pump(const Duration(seconds: 31));
    final still = find.text(
      'Still waiting for Temple of Sats. Tor can take a minute.',
    );
    expect(
      find.descendant(of: find.byType(TakeStepsCard), matching: still),
      findsOneWidget,
    );
    expect(
      tester.getTopLeft(still).dy,
      greaterThan(tester.getBottomLeft(find.byKey(TakeStepsCard.rowKey(3))).dy),
    );
    expect(_marks(tester), _running(0));
    take.preparing?.complete(Ok(_read));
    await settle(tester);
  });

  testWidgets(
    'the steps: the one that runs spins, none that has not started is ticked; then the confirmation\'s (#330)',
    (tester) async {
      final steps = Completer<Result<PreparedTake, TakeRefusal>>();
      final take = _Take(prepared: [Ok(_readInternal)])
        ..preparing = steps
        ..preparingSteps = [TakeStep.checkingOrder];
      await _show(tester, await _order(), take: take);
      await _reveal(tester, _takeButton);
      await tester.tap(_takeButton);
      await tester.pump();
      await _reveal(
        tester,
        find.text('Checking the order with Temple of Sats'),
      );
      // The four lines, in their order, the first running.
      final lines = [
        'Checking the order with Temple of Sats',
        'Building your robot!',
        'Your robot is reading the order',
        'Taking the order with Temple of Sats',
      ];
      for (final (row, line) in lines.indexed) {
        expect(
          find.descendant(
            of: find.byKey(TakeStepsCard.rowKey(row)),
            matching: find.text(line),
          ),
          findsOneWidget,
        );
      }
      expect(_marks(tester), _running(0));
      final confirming = Completer<Result<TakeOutcome, TakeRefusal>>();
      take
        ..confirming = confirming
        ..confirmingSteps = [TakeStep.readingOrderAgain, TakeStep.sendingTake];
      steps.complete(Ok(_readInternal));
      await settle(tester);
      // The take sent: the read again done, said as the first read; the take runs.
      expect(_marks(tester), _running(3));
      expect(find.text('Your robot is reading the order again'), findsNothing);
      expect(find.text('Your robot is reading the order'), findsOneWidget);
      confirming.complete(Ok(TakeOutcomeUnknown(TradeScreenStatuses.record)));
      await settle(tester);
    },
  );

  for (final (step, en, fr) in [
    (
      TakeStep.checkingOrder,
      'Checking the order with Temple of Sats',
      'Vérification de l’ordre auprès de Temple of Sats',
    ),
    (
      TakeStep.creatingRobot,
      'Building your robot!',
      'Construction de votre robot !',
    ),
    (
      TakeStep.readingOrder,
      'Your robot is reading the order',
      'Votre robot lit l’ordre',
    ),
  ]) {
    testWidgets('« $en » / « $fr », read out when it shows', (tester) async {
      for (final locale in const [Locale('en'), Locale('fr')]) {
        final semantics = tester.ensureSemantics();
        final take = _Take()
          ..preparingSteps = [step]
          ..preparing = Completer();
        await _show(tester, await _order(), take: take, locale: locale);
        final takeOrder = find.text(
          locale.languageCode == 'fr' ? 'Prendre l\'ordre' : 'Take Order',
        );
        await _reveal(tester, takeOrder);
        await tester.tap(takeOrder);
        await tester.pump();
        final line = find.text(locale.languageCode == 'fr' ? fr : en);
        await _reveal(tester, line);
        expect(line, findsOneWidget);
        expect(tester.getSemantics(line), isSemantics(isLiveRegion: true));
        // « Take Order » in progress, as the bar under the button said it.
        expect(
          tester.getSemantics(
            find.descendant(
              of: find.byType(TakeStepsCard),
              matching: find.byType(CircularProgressIndicator),
            ),
          ),
          isSemantics(
            label: locale.languageCode == 'fr'
                ? 'Prendre l\'ordre'
                : 'Take Order',
            isLiveRegion: true,
          ),
        );
        // A step done or to come is never read out as running.
        for (var row = 0; row < TakeStepRows.steps.length; row++) {
          if (row == TakeStepRows.steps.indexOf(step)) continue;
          final other = find.descendant(
            of: find.byKey(TakeStepsCard.rowKey(row)),
            matching: find.byType(Text),
          );
          expect(
            tester.getSemantics(other),
            isSemantics(isLiveRegion: false),
            reason: 'row $row',
          );
        }
        // Nothing to read: no dialog left over the next page.
        take.preparing?.complete(Ok(_readInternal));
        await settle(tester);
        semantics.dispose();
      }
    });
  }

  testWidgets(
    'an open trade of the order found here, at the read or at the confirmation: its trade opens, and no step is said to run, the take sent by none (#330, functional review of PR 336, R6)',
    (tester) async {
      final found = Err<PreparedTake, TakeRefusal>(
        TakeOrderAlreadyTraded(TradeScreenStatuses.record),
      );
      // At the read: no step done.
      final take = _Take(prepared: [found]);
      final (taken, _) = await _show(tester, await _order(), take: take);
      await _press(tester);
      expect(taken, [(TradeScreenStatuses.record, null)]);
      expect(_marks(tester), List.filled(4, TakeStepMark.toCome));
      expect(take.confirmed, isEmpty);
    },
  );

  testWidgets(
    'an open trade of the order found at the confirmation: the steps as they were, none running (#330, functional review of PR 336, R6)',
    (tester) async {
      final confirming = Completer<Result<TakeOutcome, TakeRefusal>>();
      final take = _Take(prepared: [Ok(_readInternal)])
        ..confirming = confirming;
      final (taken, _) = await _show(tester, await _order(), take: take);
      await _press(tester);
      expect(take.confirmed, [_readInternal]);
      // The robot reads the order again: the third step runs.
      expect(_marks(tester), _running(2));
      confirming.complete(
        Err(TakeOrderAlreadyTraded(TradeScreenStatuses.record)),
      );
      await settle(tester);
      expect(taken, [(TradeScreenStatuses.record, null)]);
      expect(_marks(tester), [
        TakeStepMark.done,
        TakeStepMark.done,
        TakeStepMark.toCome,
        TakeStepMark.toCome,
      ]);
    },
  );

  for (final (refusal, text) in <(Result<PreparedTake, TakeRefusal>, String)>[
    (const Err(TakeOrderGone()), 'This order is not available'),
    (
      const Err(TakeOrderChanged()),
      'This order changed since it was shown. It was not taken: open it again from the book.',
    ),
    (
      const Err(TakeNotRecorded(P2pStorageFailure())),
      'Bull Market could not write its records on this device. The order was not taken.',
    ),
    (
      const Err(TakeCoordinatorUnreadable(CoordinatorUnreachable())),
      'Could not reach Temple of Sats. The order was not taken.',
    ),
  ]) {
    testWidgets('a preparation refused: « $text », no dialog', (tester) async {
      final take = _Take(prepared: [refusal]);
      final (taken, _) = await _show(tester, await _order(), take: take);
      await _press(tester);
      await _reveal(tester, find.text(text));
      expect(find.text(text), findsOneWidget);
      expect(taken, isEmpty);
      expect(_dialog, findsNothing);
    });
  }

  for (final (answer, text) in <(Result<TakeOutcome, TakeRefusal>, String)>[
    (
      Ok(TakeNotMade(TradeScreenStatuses.record, refusal: null)),
      'The order was not taken.',
    ),
    (
      Ok(
        TakeNotMade(
          TradeScreenStatuses.record,
          refusal: const OrderTakePenalty(42),
        ),
      ),
      'You need to wait 42 seconds to take an order',
    ),
  ]) {
    testWidgets('a take not made: « $text »', (tester) async {
      final take = _Take(prepared: [Ok(_readInternal)])..answers = [answer];
      final (taken, _) = await _show(tester, await _order(), take: take);
      await _press(tester);
      await _reveal(tester, find.text(text));
      expect(find.text(text), findsOneWidget);
      expect(taken, isEmpty);
    });
  }

  testWidgets(
    'the order gone at the confirmation: « This order is not available », and « Take Order » stays disabled',
    (tester) async {
      final take = _Take(prepared: [Ok(_readInternal)])
        ..answers = [const Err(TakeOrderGone())];
      await _show(tester, await _order(), take: take);
      await _press(tester);
      await _reveal(tester, find.text('This order is not available'));
      await tester.tap(_takeButton, warnIfMissed: false);
      await settle(tester);
      expect(take.amounts, hasLength(1));
    },
  );

  testWidgets(
    'a screen reader hears the dialog\'s title as a header, the description, and both buttons',
    (tester) async {
      final semantics = tester.ensureSemantics();
      await _show(tester, await _order(), take: _Take());
      await _press(tester);
      expect(
        tester.getSemantics(find.text('Order description')),
        isSemantics(label: 'Order description', isHeader: true),
      );
      expect(find.bySemanticsLabel(_description), findsOneWidget);
      expect(
        tester.getSemantics(
          find.descendant(of: _continueButton, matching: find.text('Continue')),
        ),
        isSemantics(label: 'Continue', isButton: true, isEnabled: true),
      );
      semantics.dispose();
    },
  );

  testWidgets('nothing is printed through a take', (tester) async {
    final printed = <String>[];
    final previous = debugPrint;
    debugPrint = (message, {wrapWidth}) => printed.add('$message');
    try {
      await runZoned(
        () async {
          final take = _Take(prepared: [Ok(_read), Ok(_readFresh)])
            ..answers = [const Err(TakeOrderChanged())];
          final (_, cubit) = await _show(tester, await _order(), take: take);
          await _press(tester);
          await _continue(tester);
          await _done(tester);
          await tester.tap(_dialogBack);
          await settle(tester);
          await tester.runAsync(cubit.close);
        },
        zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) => printed.add(line),
        ),
      );
    } finally {
      debugPrint = previous;
    }
    expect(printed, isEmpty);
  });

  group('on a phone of 320 points, the text larger', () {
    void nothingCut(WidgetTester tester, String reason) {
      expect(tester.takeException(), isNull, reason: reason);
      for (final paragraph in tester.renderObjectList<RenderParagraph>(
        find.descendant(
          of: find.byWidgetPredicate(
            (widget) =>
                widget is TakeOrderSection ||
                widget is StoreTokenDialog ||
                widget is TakeReadDialog ||
                widget is PublicOrderDetailsCard,
          ),
          matching: find.byType(RichText),
        ),
      )) {
        expect(
          paragraph.didExceedMaxLines,
          isFalse,
          reason: '$reason: ${paragraph.text.toPlainText()}',
        );
      }
    }

    for (final locale in const [Locale('en'), Locale('fr')]) {
      for (final scale in const [2.0, 3.0]) {
        testWidgets(
          '${locale.languageCode} at ×$scale: the dialog with changes and the longest description cuts nothing, « Continue » reached',
          (tester) async {
            final fr = locale.languageCode == 'fr';
            final order = await _order();
            final take = _Take(
              prepared: [
                Ok(
                  _withChanges(_readLong, [
                    TakeChangedFromShown(TakeTerm.premium, order),
                    TakeChangedFromShown(TakeTerm.sats, order),
                    TakeChangedFromShown(TakeTerm.paymentMethods, order),
                  ]),
                ),
              ],
            );
            await _show(
              tester,
              order,
              take: take,
              locale: locale,
              size: const Size(320, 568),
              textScale: scale,
            );
            final button = find.text(fr ? 'Prendre l\'ordre' : 'Take Order');
            await _reveal(tester, button);
            await tester.tap(button);
            await settle(tester);
            nothingCut(tester, 'dialog');
            await _continue(tester);
            nothingCut(tester, 'store your garage key');
            final done = find.text(fr ? 'Fait' : 'Done');
            await tester.ensureVisible(done);
            await tester.pump(MovedTapGuard.afterMove);
            await tester.tap(done);
            await settle(tester);
            expect(take.confirmed, hasLength(1));
          },
        );

        testWidgets(
          '${locale.languageCode} at ×$scale: the lines of a step and « Still waiting » are not cut',
          (tester) async {
            final fr = locale.languageCode == 'fr';
            final take = _Take()
              ..preparingSteps = [TakeStep.creatingRobot]
              ..preparing = Completer();
            await _show(
              tester,
              await _order(),
              take: take,
              locale: locale,
              size: const Size(320, 568),
              textScale: scale,
            );
            final button = find.text(fr ? 'Prendre l\'ordre' : 'Take Order');
            await _reveal(tester, button);
            await tester.tap(button);
            await tester.pump(const Duration(seconds: 31));
            final still = find.text(
              fr
                  ? 'Toujours en attente de Temple of Sats. Tor peut prendre une minute.'
                  : 'Still waiting for Temple of Sats. Tor can take a minute.',
            );
            await _reveal(tester, still);
            nothingCut(tester, 'still waiting');
            take.preparing?.complete(Ok(_read));
            await settle(tester);
          },
        );
      }
    }
  });

  group(
    '« Continue » never takes a tap where « Take Order » stood (security review of #319, C4)',
    () {
      const take = Rect.fromLTRB(16, 408, 304, 552);
      const button = Rect.fromLTRB(40, 349, 280, 430);

      test(
        'a tap that touched down where « Take Order » stood is not taken',
        () {
          expect(
            TakeReadDialog.continueTakes(
              button: button,
              takeOrderAt: take,
              downs: const [Offset(160, 420)],
            ),
            isFalse,
          );
        },
      );

      test('a tap on « Continue » outside that place is taken', () {
        expect(
          TakeReadDialog.continueTakes(
            button: button,
            takeOrderAt: take,
            downs: const [Offset(160, 360)],
          ),
          isTrue,
        );
      });

      test(
        'a press with no touch (a screen reader\'s action, a key) is always taken',
        () {
          expect(
            TakeReadDialog.continueTakes(
              button: button,
              takeOrderAt: take,
              downs: const [],
            ),
            isTrue,
          );
        },
      );

      test('« Take Order » not laid out: no place to keep from', () {
        expect(
          TakeReadDialog.continueTakes(
            button: button,
            takeOrderAt: null,
            downs: const [Offset(160, 420)],
          ),
          isTrue,
        );
      });

      test(
        'no dead end: when « Continue » keeps less than ${TakeReadDialog.minTarget} points outside that place across its width, the rule does not hold',
        () {
          // « Take Order » over the whole of « Continue », or over all but 40 points of it.
          for (final over in const [
            Rect.fromLTRB(0, 300, 320, 600),
            Rect.fromLTRB(0, 389, 320, 600),
          ]) {
            expect(
              TakeReadDialog.continueTakes(
                button: button,
                takeOrderAt: over,
                downs: const [Offset(160, 420)],
              ),
              isTrue,
              reason: '$over',
            );
          }
          // 48 points left free above: the rule holds.
          expect(
            TakeReadDialog.continueTakes(
              button: button,
              takeOrderAt: const Rect.fromLTRB(0, 397, 320, 600),
              downs: const [Offset(160, 420)],
            ),
            isFalse,
          );
        },
      );

      test(
        'two fingers: not taken while any finger on « Continue » touched down where « Take Order » stood (#328)',
        () {
          // One finger left where « Take Order » stood, another on the free band.
          expect(
            TakeReadDialog.continueTakes(
              button: button,
              takeOrderAt: take,
              downs: const [Offset(160, 420), Offset(160, 360)],
            ),
            isFalse,
          );
          expect(
            TakeReadDialog.continueTakes(
              button: button,
              takeOrderAt: take,
              downs: const [Offset(160, 360), Offset(160, 420)],
            ),
            isFalse,
          );
          // Both on the free band.
          expect(
            TakeReadDialog.continueTakes(
              button: button,
              takeOrderAt: take,
              downs: const [Offset(100, 360), Offset(200, 370)],
            ),
            isTrue,
          );
        },
      );

      test(
        'a band beside where « Take Order » stood is measured, never assumed (#328)',
        () {
          // « Take Order » over all of « Continue »'s height, and all of its width but a band of 1, 47, then 48 points on its left.
          for (final (free, holds) in const [
            (1.0, false),
            (47.0, false),
            (48.0, true),
          ]) {
            expect(
              TakeReadDialog.continueTakes(
                button: button,
                takeOrderAt: Rect.fromLTRB(40 + free, 300, 320, 600),
                downs: const [Offset(200, 400)],
              ),
              !holds,
              reason: '$free points free on the left',
            );
          }
          // The same on its right.
          expect(
            TakeReadDialog.continueTakes(
              button: button,
              takeOrderAt: const Rect.fromLTRB(0, 300, 279, 600),
              downs: const [Offset(200, 400)],
            ),
            isTrue,
          );
          expect(
            TakeReadDialog.continueTakes(
              button: button,
              takeOrderAt: const Rect.fromLTRB(0, 300, 232, 600),
              downs: const [Offset(200, 400)],
            ),
            isFalse,
          );
        },
      );

      test(
        'the steps (#330): a tap that touched down where they stood, or between them and where « Take Order » was pressed, is not taken while « Continue » keeps a way out',
        () {
          // « Take Order » pressed at the foot of the screen, the steps above it once the page scrolled, a gap between them.
          const pressed = Rect.fromLTRB(16, 560, 304, 612);
          const steps = Rect.fromLTRB(16, 400, 304, 520);
          const button = Rect.fromLTRB(40, 330, 280, 540);
          for (final (down, taken) in const [
            // In the steps, in the gap, where « Take Order » was pressed: not taken.
            (Offset(160, 450), false),
            (Offset(160, 530), false),
            // Above them, on « Continue »: taken.
            (Offset(160, 360), true),
          ]) {
            expect(
              TakeReadDialog.continueTakes(
                button: button,
                takeOrderAt: pressed,
                stepsAt: steps,
                downs: [down],
              ),
              taken,
              reason: '$down',
            );
          }
          // The steps alone, should the press not be known.
          expect(
            TakeReadDialog.continueTakes(
              button: button,
              takeOrderAt: null,
              stepsAt: steps,
              downs: const [Offset(160, 450)],
            ),
            isFalse,
          );
        },
      );

      test(
        'the steps leaving « Continue » no way out: where « Take Order » was pressed is still kept, while it leaves one (#330)',
        () {
          const button = Rect.fromLTRB(40, 349, 280, 430);
          // The steps over the whole of « Continue »; « Take Order » pressed over its lower part, 48 points left above.
          const steps = Rect.fromLTRB(16, 300, 304, 600);
          const pressed = Rect.fromLTRB(16, 397, 304, 449);
          expect(
            TakeReadDialog.continueTakes(
              button: button,
              takeOrderAt: pressed,
              stepsAt: steps,
              downs: const [Offset(160, 420)],
            ),
            isFalse,
          );
          // Above where it was pressed, in the steps: taken, the only way out.
          expect(
            TakeReadDialog.continueTakes(
              button: button,
              takeOrderAt: pressed,
              stepsAt: steps,
              downs: const [Offset(160, 360)],
            ),
            isTrue,
          );
          // Where « Take Order » was pressed leaves no way out either: no place kept.
          expect(
            TakeReadDialog.continueTakes(
              button: button,
              takeOrderAt: const Rect.fromLTRB(16, 389, 304, 600),
              stepsAt: steps,
              downs: const [Offset(160, 420)],
            ),
            isTrue,
          );
        },
      );

      testWidgets(
        'the dialog is given where « Take Order » stood when pressed and where the steps stood when it opened (#330); a press of « Continue » with no touch, a screen reader\'s action, is taken',
        (tester) async {
          final semantics = tester.ensureSemantics();
          final take = _Take()..preparing = Completer();
          await _show(tester, await _order(), take: take);
          await _reveal(tester, _takeButton);
          final pressed = tester.getRect(
            find.ancestor(of: _takeButton, matching: find.byType(TradeButton)),
          );
          await tester.tap(_takeButton);
          await settle(tester);
          // The order read while the steps are shown, as over Tor.
          take.preparing?.complete(Ok(_read));
          await settle(tester);
          final dialog = tester.widget<TakeReadDialog>(_dialog);
          final steps = tester.getRect(find.byType(TakeStepsCard));
          void same(Rect? given, Rect stood) {
            expect(given, isNotNull);
            final at = given ?? Rect.zero;
            // The page may have settled by a fraction of a point since.
            for (final (a, b) in [
              (at.left, stood.left),
              (at.top, stood.top),
              (at.width, stood.width),
              (at.height, stood.height),
            ]) {
              expect(a, moreOrLessEquals(b, epsilon: 1));
            }
          }

          same(dialog.takeOrderAt, pressed);
          same(dialog.stepsAt, steps);
          // The steps taller than « Take Order », the page scrolled to show them: they stand elsewhere.
          expect(steps.height, greaterThan(pressed.height));
          // A screen reader's action on « Continue »: no touch, taken.
          await tester.pump(MovedTapGuard.afterMove);
          tester.semantics.tap(find.semantics.byLabel('Continue'));
          await settle(tester);
          expect(_dialog, findsNothing);
          expect(find.byType(StoreTokenDialog), findsOneWidget);
          semantics.dispose();
        },
      );
    },
  );

  group('the review of #319', () {
    /// The take's cubit over [calls], the Bull wallet's price read by [rate] for each read (« Retry » included), in turn; the last one stays.
    TakeOrderCubit priced(
      PublicOrder order,
      TakeCalls calls,
      HasGarageKey keys,
      List<P2pWalletBitcoinRate> rates,
    ) => TakeOrderCubit(
      order,
      RobosatsNetwork.mainnet,
      calls,
      keys,
      checkPrice: (network, currency, coordinatorPrice) async =>
          MakePriceCheck.of(
            currency: currency,
            coordinatorPrice: coordinatorPrice,
            wallet: rates.length > 1 ? rates.removeAt(0) : rates.single,
          ),
    );

    testWidgets(
      'the taker fee the page showed is handed to the preparation, none when it showed none (C3)',
      (tester) async {
        final take = _Take(prepared: [Ok(_readInternal)]);
        await _show(tester, await _order(), take: take, withFees: true);
        await _press(tester);
        final none = _Take(prepared: [Ok(_readInternal)]);
        await _show(tester, await _order(), take: none);
        await _press(tester);
        expect(take.shownFees, [0.00175]);
        expect(none.shownFees, [null]);
      },
    );

    testWidgets(
      'a taker fee read otherwise than the page\'s: the dialog says it, the old fee struck through, the new one marked (C3)',
      (tester) async {
        final order = await _order();
        final dearer = await preparedTake(
          fee: 0.004,
          externalKey: false,
          takeChanges: [TakeChangedFromShown(TakeTerm.takerFee, order)],
        );
        final take = _Take(prepared: [Ok(dearer)]);
        await _show(tester, order, take: take, withFees: true);
        await _press(tester);
        expect(_dialog, findsOneWidget);
        final block = find.byKey(TakeReadDialog.changeBlock);
        expect(
          find.descendant(of: block, matching: find.text('Taker fee')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: block, matching: find.text('0.175%')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: block, matching: find.text('0.400%')),
          findsOneWidget,
        );
        expect(take.confirmed, isEmpty);
      },
    );

    testWidgets(
      'payment methods of free text changed: both drawn as they are compared, never the same line (C1)',
      (tester) async {
        final order = await _order(
          paymentMethod: 'Revolut Instant SEPA same-day',
        );
        final read = _withChanges(
          await preparedTake(
            externalKey: false,
            changes: {'payment_method': 'Revolut Instant SEPA cash-by-mail'},
          ),
          [TakeChangedFromShown(TakeTerm.paymentMethods, order)],
        );
        await _show(tester, order, take: _Take(prepared: [Ok(read)]));
        await _press(tester);
        final block = find.byKey(TakeReadDialog.changeBlock);
        expect(
          find.descendant(
            of: block,
            matching: find.text('Revolut Instant SEPA same-day'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: block,
            matching: find.text('Revolut Instant SEPA cash-by-mail'),
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'a description taken away between two reads: said changed, the old one struck through, and « Continue » waited for (R2)',
      (tester) async {
        final without = await preparedTake(externalKey: false);
        final take = _Take(prepared: [Ok(_read), Ok(without)])
          ..answers = [const Err(TakeOrderChanged())];
        await _show(tester, await _order(), take: take);
        await _press(tester);
        await _continue(tester);
        await _done(tester);
        expect(_dialog, findsOneWidget);
        final block = find.byKey(TakeReadDialog.changeBlock);
        expect(
          find.descendant(of: block, matching: find.text('Order description')),
          findsOneWidget,
        );
        final old = tester.widget<Text>(
          find.descendant(of: block, matching: find.text(_description)),
        );
        expect(old.style?.decoration, TextDecoration.lineThrough);
        // The maker's old words in their frame too, the label outside it (#270, Q10, functional review of PR 415, C5).
        _expectOldWordsFramed(tester, block);
        expect(take.confirmed, [_read]);
      },
    );

    testWidgets(
      'a description changed between two reads: the old one struck through on the row of the change, the new one under its own label (N1)',
      (tester) async {
        final other = await preparedTake(
          description: 'Pay first.',
          externalKey: false,
        );
        final take = _Take(prepared: [Ok(_read), Ok(other)])
          ..answers = [const Err(TakeOrderChanged())];
        await _show(tester, await _order(), take: take);
        await _press(tester);
        await _continue(tester);
        await _done(tester);
        final block = find.byKey(TakeReadDialog.changeBlock);
        final old = tester.widget<Text>(
          find.descendant(of: block, matching: find.text(_description)),
        );
        expect(old.style?.decoration, TextDecoration.lineThrough);
        // The maker's old words in their frame too, the label outside it (#270, Q10, functional review of PR 415, C5).
        _expectOldWordsFramed(tester, block);
        expect(
          find.descendant(of: block, matching: find.text('Pay first.')),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byType(OrderDescriptionRow),
            matching: find.text('Pay first.'),
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'a description given between two reads, where there was none: no empty row, the new one under « The order changed. » (N1)',
      (tester) async {
        final given = await preparedTake(
          description: 'Pay first.',
          externalKey: false,
        );
        final take = _Take(prepared: [Ok(_readInternal), Ok(given)])
          ..answers = [const Err(TakeOrderChanged())];
        await _show(tester, await _order(), take: take);
        await _press(tester);
        expect(take.confirmed, [_readInternal]);
        expect(_dialog, findsOneWidget);
        final block = find.byKey(TakeReadDialog.changeBlock);
        expect(
          find.descendant(of: block, matching: find.text('Order description')),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byType(OrderDescriptionRow),
            matching: find.text('Pay first.'),
          ),
          findsOneWidget,
        );
        expect(_dialogTexts(tester).take(2), [
          'Before taking the order',
          'The order changed.',
        ]);
      },
    );

    for (final (width, height) in const [(320.0, 568.0), (320.0, 640.0)]) {
      for (final scale in const [1.0, 2.0, 3.0]) {
        testWidgets(
          '$width × $height ×$scale, the longest description, an alert and three changes: « Go back » and « Continue » in view at the opening, nothing cut (C1)',
          (tester) async {
            final order = await _order();
            final read = _withChanges(_readLong, [
              TakeChangedFromShown(TakeTerm.premium, order),
              TakeChangedFromShown(TakeTerm.sats, order),
              TakeChangedFromShown(TakeTerm.paymentMethods, order),
            ]);
            final take = _Take(prepared: [Ok(read)]);
            await _show(
              tester,
              order,
              take: take,
              size: Size(width, height),
              textScale: scale,
              cubit: (calls, keys) =>
                  priced(order, calls, keys, [P2pWalletRateRead(70000)]),
            );
            await _reveal(tester, _takeButton);
            await tester.tap(_takeButton);
            await settle(tester);
            expect(find.byKey(TakeReadDialog.priceAlert), findsOneWidget);
            expect(tester.takeException(), isNull);
            final screen = Offset.zero & Size(width, height);
            for (final button in [_dialogBack, _continueButton]) {
              final rect = tester.getRect(button);
              expect(
                screen.contains(rect.topLeft) &&
                    screen.contains(rect.bottomRight - const Offset(1, 1)),
                isTrue,
                reason: '$button at $rect',
              );
            }
            await _continue(tester);
            await _done(tester);
            expect(take.confirmed, [read]);
          },
        );
      }
    }

    testWidgets(
      '« Hide details » folds the explanation and « Continue » moves up: a tap there at once is ignored, the next after the delay goes on (C1)',
      (tester) async {
        final order = await _order();
        final take = _Take(prepared: [Ok(_readInternal)]);
        await _show(
          tester,
          order,
          take: take,
          cubit: (calls, keys) =>
              priced(order, calls, keys, [P2pWalletRateRead(70000)]),
        );
        await _press(tester);
        await tester.pump(MovedTapGuard.afterMove);
        // The link itself, at the start of its line (review of #319, R3).
        final toggle = find.descendant(
          of: find.byKey(TakeReadDialog.priceDetailToggle),
          matching: find.byType(TextButton),
        );
        await tester.tap(toggle);
        await tester.pump();
        await tester.pump(MovedTapGuard.afterMove);
        final open = tester.getCenter(_continueButton);
        await tester.tap(toggle);
        await tester.pump();
        await tester.pump();
        final folded = tester.getCenter(_continueButton);
        expect(folded.dy, lessThan(open.dy));
        await tester.tapAt(folded);
        await tester.pump();
        await settle(tester);
        expect(_dialog, findsOneWidget);
        expect(take.confirmed, isEmpty);
        await _continue(tester);
        expect(take.confirmed, [_readInternal]);
      },
    );

    testWidgets(
      '« Price not checked » alone, « Retry » back within the threshold: the gap to the Bull price, « Continue » still waited for (C2)',
      (tester) async {
        final order = await _order();
        final take = _Take(prepared: [Ok(_readInternal)]);
        final rates = <P2pWalletBitcoinRate>[
          const P2pWalletRateUnavailable(),
          P2pWalletRateRead(
            TakenPriceCheck.coordinatorPrice(_readInternal.terms) ?? 0,
          ),
        ];
        await _show(
          tester,
          order,
          take: take,
          cubit: (calls, keys) => priced(order, calls, keys, rates),
        );
        await _press(tester);
        expect(find.text('Price not checked'), findsOneWidget);
        await tester.tap(find.byKey(PriceCheckLines.retryButton));
        await settle(tester);
        expect(_dialog, findsOneWidget);
        expect(find.text('Price not checked'), findsNothing);
        expect(find.byKey(PriceCheckLines.gapRow), findsOneWidget);
        expect(find.text('Gap to the Bull price (indicative)'), findsOneWidget);
        expect(take.confirmed, isEmpty);
        await _continue(tester);
        expect(take.confirmed, [_readInternal]);
      },
    );

    testWidgets(
      'a tap beside the dialog as it shows is ignored: the read kept; after the delay it is « Go back » (R6)',
      (tester) async {
        final take = _Take();
        final (_, cubit) = await _show(tester, await _order(), take: take);
        await _reveal(tester, _takeButton);
        await tester.tap(_takeButton);
        await tester.pump();
        await tester.pump();
        expect(_dialog, findsOneWidget);
        await tester.tapAt(const Offset(4, 4));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(_dialog, findsOneWidget);
        expect(take.goneBack, isEmpty);
        expect(cubit.state, isA<TakeReady>());
        await tester.pump(MovedTapGuard.afterMove);
        await tester.tapAt(const Offset(4, 4));
        await settle(tester);
        expect(_dialog, findsNothing);
        expect(take.goneBack, [_read]);
        expect(take.confirmed, isEmpty);
      },
    );
  });

  group('the Garage\'s robot (#251)', () {
    testWidgets(
      'the Garage\'s robot read before the preparation, and handed to it',
      (tester) async {
        final events = <String>[];
        final robot = RobotSlot(
          RobosatsNetwork.mainnet,
          switch (GarageKeyFingerprint.of(switch (GarageKey.fromBytes(
            Uint8List.fromList(List<int>.generate(32, (i) => i + 3)),
          )) {
            Ok(:final value) => value,
            Err(:final failure) => throw StateError('$failure'),
          })) {
            Ok(:final value) => value,
            Err(:final failure) => throw StateError('$failure'),
          },
          4,
        );
        final order = await _order();
        await _show(
          tester,
          order,
          cubit: (calls, keys) => TakeOrderCubit(
            order,
            RobosatsNetwork.mainnet,
            TakeCalls(
              prepare:
                  (
                    shown, {
                    required network,
                    amount,
                    onStep,
                    garageRobot,
                    shownTakerFee,
                    previous,
                    required orderChanged,
                  }) async {
                    events.add('prepare ${garageRobot?.accountIndex}');
                    return Ok(_read);
                  },
              confirm: calls.confirm,
              abandon: calls.abandon,
              goBack: calls.goBack,
              abandonOrder: calls.abandonOrder,
              garageRobot: (network) async {
                events.add('garage ${network.name}');
                return robot;
              },
            ),
            keys,
          ),
        );
        await _press(tester);
        expect(events, ['garage mainnet', 'prepare 4']);
      },
    );

    testWidgets(
      'the page left while the Garage\'s robot is read: nothing prepared, so no robot reserved and no order read',
      (tester) async {
        final events = <String>[];
        final reading = Completer<RobotSlot?>();
        final order = await _order();
        final cubit = TakeOrderCubit(
          order,
          RobosatsNetwork.mainnet,
          TakeCalls(
            prepare:
                (
                  shown, {
                  required network,
                  amount,
                  onStep,
                  garageRobot,
                  shownTakerFee,
                  previous,
                  required orderChanged,
                }) async {
                  events.add('prepare');
                  return Ok(_read);
                },
            confirm: (prepared, {password, onStep}) =>
                throw StateError('not taken'),
            abandon: (_) => events.add('abandon'),
            goBack: (_) => events.add('go back'),
            abandonOrder: (shown, {required network}) =>
                events.add('abandon order'),
            garageRobot: (network) {
              events.add('garage');
              return reading.future;
            },
          ),
          (network) async => const Ok(true),
        );
        final taking = cubit.take();
        await tester.pump();
        expect(events, ['garage']);
        await cubit.close();
        reading.complete(null);
        await taking;
        await tester.pump(const Duration(minutes: 1));
        expect(events, isNot(contains('prepare')));
      },
    );

    for (final locale in const [Locale('en'), Locale('fr')]) {
      testWidgets(
        'never said on the order page, in ${locale.languageCode}: its line is the bond\'s page\'s (#319)',
        (tester) async {
          final l10n = lookupP2pLocalizations(locale);
          final fresh = PreparedTake(
            order: _read.order,
            terms: _read.terms,
            amount: null,
            readAt: _read.readAt,
            externalKey: true,
            freshRobot: 'SilentOtter218',
            satsSeen: const SatsSeenOwn(),
          );
          await _show(
            tester,
            await _order(),
            locale: locale,
            take: _Take(prepared: [Ok(fresh)]),
          );
          await _tap(tester, find.text(l10n.p2pTakeOrder));
          expect(
            find.text(l10n.p2pTakeFreshRobot('SilentOtter218')),
            findsNothing,
          );
        },
      );
    }
  });
}

/// The old description, struck through in [block], alone in a [MakerTextFrame], the kit's bordered surface; its label « Order description » outside any frame (#270, Q10).
void _expectOldWordsFramed(WidgetTester tester, Finder block) {
  final frame = find.ancestor(
    of: find.descendant(of: block, matching: find.text(_description)),
    matching: find.byType(MakerTextFrame),
  );
  expect(frame, findsOneWidget);
  expect(
    find.descendant(of: frame, matching: find.byType(BullBorderedTile)),
    findsOneWidget,
  );
  expect(_textsIn(tester, frame), [_description]);
  expect(
    find.ancestor(
      of: find.descendant(of: block, matching: find.text('Order description')),
      matching: find.byType(MakerTextFrame),
    ),
    findsNothing,
  );
}
