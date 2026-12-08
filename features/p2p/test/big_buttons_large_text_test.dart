import 'package:bull_ui/bull_ui.dart' show BullButton, BullDialog, BullThemeX;
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/src/data/garage_key_book_repository_impl.dart';
import 'package:p2p/src/data/garage_key_repository_impl.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/data/robot_binding_repository_impl.dart';
import 'package:p2p/src/domain/order_search.dart';
import 'package:p2p/src/domain/p2p_shuffle.dart';
import 'package:p2p/src/domain/tor_wait.dart';
import 'package:p2p/src/domain/usecases/delete_garage_key_usecase.dart';
import 'package:p2p/src/domain/usecases/import_garage_key_usecase.dart';
import 'package:p2p/src/domain/usecases/needs_pin_to_delete_garage_key_usecase.dart';
import 'package:p2p/src/domain/usecases/new_garage_key_usecase.dart';
import 'package:p2p/src/domain/usecases/read_garage_key_usecase.dart';
import 'package:p2p/src/presentation/garage_cubit.dart';
import 'package:p2p/src/ui/garage/recovery_dialog.dart';
import 'package:p2p/src/ui/garage/robot_history_dialog.dart';
import 'package:p2p/src/ui/garage/send_robot_dialog.dart';
import 'package:p2p/src/ui/tor_wait_view.dart';
import 'package:p2p/src/ui/widgets/big_button.dart';
import 'package:p2p/src/ui/widgets/big_button_height.dart';
import 'package:p2p/src/ui/widgets/no_robot_dialog.dart';
import 'package:p2p/src/ui/widgets/order_search_miss_dialog.dart';
import 'package:p2p/src/ui/widgets/reversible_payments_dialog.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/big_buttons.dart';
import 'support/fakes.dart' show coordinator;
import 'support/garage_words.dart';
import 'support/harness.dart';
import 'support/lean_confirmation.dart' show loadAppFont;

/// The big buttons of the feature's dialogs and of the wait for Tor at a large text (#379, #381), in English and in French: on a phone of 320 × 568 points with the text two and three times as large, each label is drawn whole inside its button, neither cut at the bottom nor ended with « … » (`BigButton`: Bull's button, as tall as the label's line needs, while Bull would not cut the label; the label wrapped when it would), the dialogs in Bull's own card and margins (`BullDialog`); with the text at its usual size each is Bull's own `BullButton.big` of 52 points. Then an outlined button at the limit its border makes, and « Récupérer » wrapped, tapped dimmed and not. The buttons of the Garage's robot panel are in `garage_screens_test.dart`, the found order's « Retry » in `found_order_route_test.dart`.
void main() {
  /// A cubit the recovery dialog only watches: « Recover » is never tapped here.
  GarageCubit garage() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    FakeSecureStoragePlatform().install();
    final vault = Secrets(scratchDirectory: () async => '.').garageKeys();
    final database = P2pDatabase.forTesting(NativeDatabase.memory());
    addTearDown(database.close);
    final recorded = RobotBindingRepositoryImpl(database, clock: DateTime.now);
    final repository = GarageKeyRepositoryImpl(
      vault,
      TestWordsPort(),
      GarageKeyBookRepositoryImpl(database, clock: DateTime.now),
    );
    final cubit = GarageCubit(
      RobosatsNetwork.testnet,
      ReadGarageKeyUsecase(repository),
      NewGarageKeyUsecase(repository),
      ImportGarageKeyUsecase(repository, recorded),
      DeleteGarageKeyUsecase(repository),
      NeedsPinToDeleteGarageKeyUsecase(recorded),
    );
    addTearDown(cubit.close);
    return cubit;
  }

  /// [child] on a phone of 320 × 568 points at [scale], in [locale] and in the app's font: a dialog ([BullDialog]) in the room it has when it is opened, Bull's card and margins round its content; anything else 16 points from the edges.
  Future<void> show(
    WidgetTester tester,
    Widget child, {
    required double scale,
    required Locale locale,
  }) async {
    // In the app's font: in the tests' own, every glyph a square of the text's size, the labels are about twice as wide as the app draws them.
    await loadAppFont();
    tester.view
      ..physicalSize = const Size(320, 568) * 3
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: testTheme,
        locale: locale,
        localizationsDelegates: P2pLocalizations.localizationsDelegates,
        supportedLocales: P2pLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            disableAnimations: true,
            textScaler: TextScaler.linear(scale),
          ),
          child: child ?? const SizedBox.shrink(),
        ),
        home: Scaffold(
          body: child is BullDialog
              ? child
              : Padding(padding: const EdgeInsets.all(16), child: child),
        ),
      ),
    );
    await settle(tester);
  }

  final cases = <(String, int, Widget Function())>[
    (
      '« You do not have a Garage Key »',
      2,
      () => BullDialog(child: NoRobotDialog(onOpenGarage: () {})),
    ),
    (
      '« Send {nickname} to {coordinator}? »',
      2,
      () => BullDialog(
        child: SendRobotDialog(
          nickname: 'TestRobot',
          coordinator: coordinator('temple'),
        ),
      ),
    ),
    (
      '« Robots from elsewhere »',
      2,
      () => const BullDialog(child: RobotHistoryDialog()),
    ),
    (
      '« Reversible payments »',
      1,
      () => BullDialog(
        child: ReversiblePaymentsDialog(
          methods: PaymentMethods.parse('Revolut'),
        ),
      ),
    ),
    (
      '« Coordinator offline » of « Search order »',
      1,
      () => BullDialog(
        child: OrderSearchMissDialog(
          settle: (_) async => const OrderSearchMissOffline(),
        ),
      ),
    ),
    (
      'the wait for Tor, failed',
      1,
      () => TorWaitView(
        tor: TorWait.failed,
        shuffle: P2pShuffle.unshuffled,
        onRetry: () {},
      ),
    ),
  ];

  for (final locale in const [Locale('en'), Locale('fr')]) {
    final code = locale.languageCode;
    for (final scale in const [1.0, 2.0, 3.0]) {
      for (final (name, count, build) in cases) {
        testWidgets(
          '$name at text ×${scale.toInt()}, in $code: ${scale == 1 ? 'Bull\'s 52 points' : 'each label drawn whole inside its button, never ended with « … »'}',
          (tester) async {
            await show(tester, build(), scale: scale, locale: locale);
            expect(
              expectBigButtonsWhole(
                tester,
                find.byType(BigButton),
                scale: scale,
              ),
              count,
            );
            expect(tester.takeException(), isNull);
          },
        );
      }

      testWidgets(
        '« Robot recovery » at text ×${scale.toInt()}, in $code: « Recover » ${scale == 1 ? 'of Bull\'s 52 points' : 'drawn whole inside its button'}',
        (tester) async {
          await show(
            tester,
            BullDialog(
              child: BlocProvider.value(
                value: garage(),
                child: const RecoveryDialog(),
              ),
            ),
            scale: scale,
            locale: locale,
          );
          final recover = find.byType(BigButton);
          await tester.ensureVisible(recover);
          await tester.pump();
          expect(expectBigButtonsWhole(tester, recover, scale: scale), 1);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets(
    'an outlined button with room for its label\'s line at Bull\'s smallest size but not for its border too: the label wrapped, never ended with « … » (#381)',
    (tester) async {
      const scale = 2.0;
      const english = Locale('en');
      late BuildContext measured;
      await show(
        tester,
        Builder(
          builder: (context) {
            measured = context;
            return const SizedBox.shrink();
          },
        ),
        scale: scale,
        locale: english,
      );
      final label = P2pLocalizations.of(measured).p2pNoRobotHaveKey;
      // The narrowest whole width that holds the label's line at Bull's smallest size.
      var width = 1.0;
      while (bigButtonLabelCut(measured, label, width)) {
        width++;
      }
      // One point wider: room for that line, not for that line and the border's point on each side, which Bull's button takes from its label.
      await show(
        tester,
        Builder(
          builder: (context) => Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              width: width + 1,
              child: BigButton(
                label: label,
                onPressed: () {},
                outlined: true,
                bgColor: context.bull.surface,
                textColor: context.bull.primary,
              ),
            ),
          ),
        ),
        scale: scale,
        locale: english,
      );
      expect(
        expectBigButtonsWhole(tester, find.byType(BigButton), scale: scale),
        1,
      );
      expect(tester.takeException(), isNull);
    },
  );

  for (final disabled in const [true, false]) {
    testWidgets(
      '« Récupérer » wrapped at text ×3, in fr: ${disabled ? 'dimmed, a tap does nothing' : 'a tap calls it once'}, as Bull\'s button (#381)',
      (tester) async {
        const scale = 3.0;
        var taps = 0;
        await show(
          tester,
          BullDialog(
            child: Builder(
              builder: (context) => Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // As in « Robot recovery », dimmed there while the field holds no Garage Key.
                  BigButton(
                    label: P2pLocalizations.of(context).p2pRecoveryRecover,
                    iconData: Icons.key,
                    iconFirst: true,
                    disabled: disabled,
                    onPressed: () => taps++,
                    bgColor: context.bull.primary,
                    textColor: context.bull.onPrimary,
                  ),
                ],
              ),
            ),
          ),
          scale: scale,
          locale: const Locale('fr'),
        );
        final button = find.byType(BigButton);
        expect(expectBigButtonsWhole(tester, button, scale: scale), 1);
        expect(
          find.descendant(of: button, matching: find.byType(InkWell)),
          findsOneWidget,
        );
        // Wrapped, not Bull's button: the tap goes through the wrapped drawing.
        expect(
          find.descendant(
            of: button,
            matching: find.byType(BullButton),
          ),
          findsNothing,
        );
        await tester.tap(button, warnIfMissed: false);
        await settle(tester);
        expect(taps, disabled ? 0 : 1);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
