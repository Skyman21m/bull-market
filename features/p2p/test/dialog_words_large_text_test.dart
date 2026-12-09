import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bull_ui/bull_ui.dart' show BullDialog;
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/src/data/garage_key_book_repository_impl.dart';
import 'package:p2p/src/data/garage_key_repository_impl.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:p2p/src/data/robot_binding_repository_impl.dart';
import 'package:p2p/src/domain/order_search.dart';
import 'package:p2p/src/domain/robot_host.dart';
import 'package:p2p/src/domain/taker_estimate.dart';
import 'package:p2p/src/domain/usecases/delete_garage_key_usecase.dart';
import 'package:p2p/src/domain/usecases/fetch_coordinator_info_usecase.dart';
import 'package:p2p/src/domain/usecases/import_garage_key_usecase.dart';
import 'package:p2p/src/domain/usecases/needs_pin_to_delete_garage_key_usecase.dart';
import 'package:p2p/src/domain/usecases/new_garage_key_usecase.dart';
import 'package:p2p/src/domain/usecases/read_garage_key_usecase.dart';
import 'package:p2p/src/presentation/coordinator_details_cubit.dart';
import 'package:p2p/src/presentation/garage_cubit.dart';
import 'package:p2p/src/ui/coordinator_details_dialog.dart';
import 'package:p2p/src/ui/order_details_screen.dart'
    show PublicOrderDetailsCard;
import 'package:p2p/src/ui/garage/recovery_dialog.dart';
import 'package:p2p/src/ui/garage/robot_history_dialog.dart';
import 'package:p2p/src/ui/garage/select_host_sheet.dart';
import 'package:p2p/src/ui/garage/send_robot_dialog.dart';
import 'package:p2p/src/ui/search_order_dialog.dart';
import 'package:p2p/src/ui/trade/chat_actions.dart';
import 'package:p2p/src/ui/trade/trade_order_details.dart';
import 'package:p2p/src/ui/widgets/add_payment_method_dialog.dart';
import 'package:p2p/src/ui/widgets/coordinator_avatar.dart';
import 'package:p2p/src/ui/widgets/coordinator_link_sheet.dart';
import 'package:p2p/src/ui/widgets/filter_sheet.dart';
import 'package:p2p/src/ui/widgets/no_robot_dialog.dart';
import 'package:p2p/src/ui/widgets/order_detail_row.dart';
import 'package:p2p/src/ui/widgets/order_search_miss_dialog.dart';
import 'package:p2p/src/ui/widgets/reversible_payments_dialog.dart';
import 'package:p2p/src/ui/widgets/store_token_dialog.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/fakes.dart';
import 'support/garage_words.dart';
import 'support/harness.dart';
import 'support/lean_confirmation.dart' show loadAppFont;
import 'support/trade_orders.dart' show orderJson, readOrder, tradeNow;
import 'support/words_whole.dart';

/// The titles and texts of the feature's dialogs and sheets at a large text (#388): on a phone of 320 × 568 points with the text two and three times as large, in English and in French and in the app's font, each opened as the app opens it (its own `show`), no word is broken in its middle (« Coordin / ator »), a word too wide for its line drawn smaller rather than cut (`WordFitText`), and nothing overflows; « Description » of an order's details too, on a page 208 points wide, and a coordinator's details with its info read, each section opened in turn. A value no line can hold even at the usual size (an onion address) still breaks, as before, at the user's size. The big buttons of the dialogs are in `big_buttons_large_text_test.dart`.
void main() {
  /// A cubit « Robot recovery » only watches: « Recover » is never tapped here.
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

  final never = Completer<void>().future;

  /// Each dialog or sheet, opened by the function the app opens it with.
  final cases = <(String, void Function(BuildContext))>[
    (
      '« You do not have a Garage Key »',
      (context) => BullDialog.show<void>(
        context: context,
        builder: (_) => NoRobotDialog(onOpenGarage: () {}),
      ),
    ),
    (
      '« Send {nickname} to {coordinator}? »',
      (context) => SendRobotDialog.show(
        context,
        nickname: 'UnsightlyPinkTurtle',
        coordinator: coordinator('lake'),
        closeWhen: never,
      ),
    ),
    (
      '« Robots from elsewhere »',
      (context) => RobotHistoryDialog.show(context, closeWhen: never),
    ),
    (
      '« Reversible payments »',
      (context) => ReversiblePaymentsDialog.show(
        context,
        PaymentMethods.parse('Revolut PayPal'),
      ),
    ),
    (
      '« Coordinator offline » of « Search order »',
      (context) => OrderSearchMissDialog.show(
        context,
        settle: (_) async => const OrderSearchMissOffline(),
      ),
    ),
    (
      '« This order is not available » of « Search order »',
      (context) => OrderSearchMissDialog.show(
        context,
        settle: (_) async => const OrderSearchMissNotAvailable(),
      ),
    ),
    ('« Robot recovery »', (context) => RecoveryDialog.show(context, garage())),
    (
      '« Store your garage key »',
      (context) => StoreTokenDialog.show(context, copy: null),
    ),
    (
      '« Add custom payment method »',
      (context) => AddPaymentMethodDialog.show(context),
    ),
    (
      '« Search order »',
      (context) =>
          SearchOrderDialog.show(context, (_) => throw UnimplementedError()),
    ),
    (
      '« Don\'t trust, verify » of the chat',
      (context) => ChatAuditDialog.show(
        context,
        exported: () async => null,
        coordinator: 'temple',
      ),
    ),
    (
      '« Select Host »',
      (context) => SelectHostSheet.show(
        context,
        hosts: [
          for (final alias in ['temple', 'lake', 'freeport', 'gumpellite'])
            RobotHost(
              coordinator(alias),
              refusesFirstContacts: alias == 'freeport',
            ),
        ],
        offline: {'gumpellite'},
        network: RobosatsNetwork.testnet,
        coordinatorDetails: (_) => throw UnimplementedError(),
        closeWhen: never,
      ),
    ),
    (
      'the sheet of a coordinator\'s link, « Coordinator hosted web app »',
      (context) => CoordinatorLinkSheet.show(
        context,
        title: P2pLocalizations.of(context).p2pCoordinatorHostedWebApp,
        value: coordinator('temple').origins(RobosatsNetwork.mainnet).onion!,
      ),
    ),
    (
      'the sheet of the « Hosts » filter, the coordinators beside their images',
      (context) => FilterSheet.show<Coordinator>(
        context,
        title: P2pLocalizations.of(context).p2pBookFilterSelectHost,
        anyLabel: null,
        options: [
          for (final alias in ['lake', 'freeport', 'ammanaya', 'gumpellite'])
            coordinator(alias),
        ],
        selected: const [],
        label: (host) => host.longAlias,
        leading: (host) => CoordinatorAvatar(coordinator: host, size: 32),
        onChanged: (_) {},
      ),
    ),
    (
      '« Description » of an order\'s details, on a page 208 points wide',
      (context) => Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(
            body: Padding(
              padding: EdgeInsets.symmetric(horizontal: 56, vertical: 16),
              child: OrderDescriptionRow('Revolut or SEPA, quickly.'),
            ),
          ),
        ),
      ),
    ),
    (
      'a coordinator\'s details, its info not read',
      (context) => CoordinatorDetailsDialog.show(
        context,
        () => CoordinatorDetailsCubit(
          CoordinatorDetailsRequest(
            coordinator('temple'),
            RobosatsNetwork.mainnet,
          ),
          FetchCoordinatorInfoUsecase(
            CoordinatorClient(
              FakeTransport(
                failures: {'temple': const CoordinatorUnreachable()},
              ),
            ),
          ),
          now: testNow,
        ),
      ),
    ),
  ];

  Future<void> open(
    WidgetTester tester,
    void Function(BuildContext) opener, {
    required double scale,
    required Locale locale,
  }) async {
    // In the app's font: in the tests' own, every glyph a square of the text's size, words are about twice as wide as the app draws them.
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
          body: Builder(
            builder: (context) => Center(
              child: TextButton(
                onPressed: () => opener(context),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  for (final locale in const [Locale('en'), Locale('fr')]) {
    final code = locale.languageCode;
    for (final scale in const [2.0, 3.0]) {
      testWidgets(
        'a coordinator\'s details, its info read, each section opened in turn (policies, summary, stats), at text ×${scale.toInt()} on 320 points, in $code: no word broken in its middle, nothing overflows (review of #388)',
        (tester) async {
          // Temple's recorded `/api/info/` of the mainnet: a notice, its policies, fees and stats.
          final info =
              jsonDecode(
                    File(
                      '../../packages/robosats/test/fixtures/coordinator/temple-mainnet-info.json',
                    ).readAsStringSync(),
                  )
                  as Map<String, Object?>;
          final l10n = lookupP2pLocalizations(locale);
          final errors = <String>[];
          final previous = FlutterError.onError;
          FlutterError.onError = (details) => errors.add('$details');
          try {
            await open(
              tester,
              (context) => CoordinatorDetailsDialog.show(
                context,
                () => CoordinatorDetailsCubit(
                  CoordinatorDetailsRequest(
                    coordinator('temple'),
                    RobosatsNetwork.mainnet,
                  ),
                  FetchCoordinatorInfoUsecase(
                    CoordinatorClient(FakeTransport(infos: {'temple': info})),
                  ),
                  now: testNow,
                ),
              ),
              scale: scale,
              locale: locale,
            );
            expect(find.text(l10n.p2pCoordinatorPolicies), findsOneWidget);
            expect(wordsBroken(tester, fittingOnly: true), isEmpty);
            final dialog = find
                .descendant(
                  of: find.byType(CoordinatorDetailsDialog),
                  matching: find.byType(Scrollable),
                )
                .first;
            for (final title in [
              l10n.p2pCoordinatorPolicies,
              l10n.p2pCoordinatorSummary,
              l10n.p2pCoordinatorStatsForNerds,
            ]) {
              await tester.scrollUntilVisible(
                find.text(title),
                200,
                scrollable: dialog,
              );
              await tester.tap(find.text(title));
              for (var i = 0; i < 10; i++) {
                await tester.pump(const Duration(milliseconds: 100));
              }
              expect(
                wordsBroken(tester, fittingOnly: true),
                isEmpty,
                reason: title,
              );
            }
          } finally {
            FlutterError.onError = previous;
          }
          expect(errors, isEmpty);
          expect(tester.takeException(), isNull);
        },
      );
      for (final (name, opener) in cases) {
        testWidgets(
          '$name at text ×${scale.toInt()} on 320 points, in $code: no word broken in its middle, nothing overflows',
          (tester) async {
            final errors = <String>[];
            final previous = FlutterError.onError;
            FlutterError.onError = (details) => errors.add('$details');
            try {
              await open(tester, opener, scale: scale, locale: locale);
            } finally {
              FlutterError.onError = previous;
            }
            expect(errors, isEmpty);
            expect(wordsBroken(tester, fittingOnly: true), isEmpty);
            expect(tester.takeException(), isNull);
          },
        );
      }
    }
  }

  // The order's details at a large text (#270, follow-ups of #269): « Price and premium » and its figure, « Amount of Satoshis » of an order priced in sats, « Accepted payment methods », on the order's page and in the « Order » tab of a trade, at ×1, ×2 and ×3 on 320 points: no word broken in its middle, and the rate's unit « USD/BTC » never cut at its slash.
  group('the order\'s details on 320 points', () {
    late PublicOrder priced;
    late PublicOrder inSats;
    late CoordinatorOrder traded;

    setUpAll(() async {
      traded = await readOrder(orderJson(1));
      priced = (await parseOrders([
        bookOrder(id: 1, currency: 1, price: 60010, premium: 5),
      ])).single;
      inSats = (await parseOrders([
        bookOrder(
          id: 2,
          currency: 1,
          price: null,
          isExplicit: true,
          satoshis: 250000,
          satoshisNow: 250000,
        ),
      ])).single;
    });

    for (final locale in const [Locale('en'), Locale('fr')]) {
      final code = locale.languageCode;
      for (final scale in const [1.0, 2.0, 3.0]) {
        for (final (name, order) in [
          ('priced at the market', () => priced),
          ('priced in sats', () => inSats),
        ]) {
          testWidgets(
            'an order $name, at text ×${scale.toInt()}, in $code: no word broken in its middle, « USD/BTC » whole, nothing overflows',
            (tester) async {
              final shown = order();
              await open(
                tester,
                (context) => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => Scaffold(
                      body: ListView(
                        padding: const EdgeInsets.all(16),
                        children: [
                          PublicOrderDetailsCard(
                            order: shown,
                            estimate: TakerEstimate.of(
                              shown,
                              takerFee: 0.00175,
                            ),
                            now: testNow,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                scale: scale,
                locale: locale,
              );
              final l10n = lookupP2pLocalizations(locale);
              expect(find.text(l10n.p2pOrderAcceptedMethods), findsOneWidget);
              expect(
                find.text(
                  shown.price == null
                      ? l10n.p2pOrderAmountOfSatoshis
                      : l10n.p2pOrderPriceAndPremium,
                ),
                findsOneWidget,
              );
              expect(wordsBroken(tester, fittingOnly: true), isEmpty);
              expect(rateUnitsCut(tester), isEmpty);
              expect(tester.takeException(), isNull);
            },
          );
        }
        testWidgets(
          'the « Order » tab of a trade, at text ×${scale.toInt()}, in $code: no word broken in its middle, « EUR/BTC » whole, nothing overflows',
          (tester) async {
            await open(
              tester,
              (context) => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => Scaffold(
                    body: ListView(
                      padding: const EdgeInsets.all(16),
                      children: [
                        TradeOrderDetails(order: traded, now: tradeNow),
                      ],
                    ),
                  ),
                ),
              ),
              scale: scale,
              locale: locale,
            );
            final l10n = lookupP2pLocalizations(locale);
            expect(find.text(l10n.p2pOrderPriceAndPremium), findsOneWidget);
            expect(wordsBroken(tester, fittingOnly: true), isEmpty);
            expect(rateUnitsCut(tester), isEmpty);
            expect(tester.takeException(), isNull);
          },
        );
      }
    }
  });
}
