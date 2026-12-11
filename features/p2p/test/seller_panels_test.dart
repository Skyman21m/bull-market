import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bull_ui/bull_ui.dart' show BullThemeX;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/domain/trade/trade_cancel.dart';
import 'package:p2p/src/domain/trade/trade_chat_step.dart';
import 'package:p2p/src/domain/trade/trade_status.dart';
import 'package:p2p/src/domain/trade/trade_watch.dart';
import 'package:p2p/src/domain/trade_record.dart';
import 'package:p2p/src/domain/usecases/fetch_coordinator_info_usecase.dart';
import 'package:p2p/src/domain/usecases/find_public_order_usecase.dart';
import 'package:p2p/src/presentation/trade_cubit.dart';
import 'package:p2p/src/presentation/trade_order_page_cubit.dart';
import 'package:p2p/src/ui/trade/bond_panel.dart';
import 'package:p2p/src/ui/trade/trade_screen.dart';
import 'package:p2p/src/ui/widgets/trade_button.dart';
import 'package:robosats/robosats.dart';

import 'support/fakes.dart' show FakeTransport, coordinator, testNow;
import 'support/harness.dart';
import 'support/trade_orders.dart';
import 'support/trade_screens.dart';

/// The seller's screens (#96): the bond's « You are SELLING BTC », the escrow to lock at 6 and 7, the wait at 8, the chat's lines and « Confirm {{amount}} {{currencyCode}} received » at 9 and 10 with the reference's dialog, and « Trade finished! » at 13 and 15; each drawn from statuses the state machine made from the reference coordinator's answers.
void main() {
  final record = TradeScreenStatuses.recordFor(TradeRole.seller);
  late TradeScreenStatuses statuses;
  late Map<String, TradeSeen> seen;

  setUpAll(() async {
    statuses = await TradeScreenStatuses.make(role: TradeRole.seller);
    final eight = await statuses.waitingForPayout();
    final ten = await statuses.fiatSent();
    final badEscrow = await TradeScreenStatuses.make(
      role: TradeRole.seller,
      escrow: escrowInvoice(sats: escrowOf(bookSats) + 500),
    );
    seen = {
      'three': await statuses.bondStep(),
      'six': await statuses.waitingForBoth(),
      'seven': await statuses.waitingForEscrow(),
      'sixBad': await badEscrow.waitingForBoth(),
      'eight': eight,
      'nine': await statuses.chatting(),
      'ten': ten,
      'thirteen': await statuses.sendingSats(),
      'fifteen': await statuses.read(
        ten,
        orderJson(15, role: TradeRole.seller),
      ),
      // « fiat sent » recorded, the coordinator now giving another amount than the one taken: the last screen before the escrow is released.
      'ten200': await statuses.read(
        eight,
        orderJson(
          10,
          role: TradeRole.seller,
          changes: {'amount': '200.00000000'},
        ),
      ),
      // 9, the coordinator now giving another amount than the one taken: the seller's prompt says the coordinator's figure (#410).
      'nine200': await statuses.read(
        eight,
        orderJson(
          9,
          role: TradeRole.seller,
          changes: {'amount': '200.00000000'},
        ),
      ),
    };
  });

  TradeSeen at(String name) => seen[name] ?? (throw StateError(name));

  Future<(TradeCubit, List<TradeSeen>, List<TradeSeen>)> show(
    WidgetTester tester,
    String status, {
    Completer<Result<ChatStepOutcome, ChatStepRefusal>>? received,
    Locale locale = const Locale('en'),
    FakeTransport? reads,
    double textScale = 1,
    Size size = const Size(390, 844),
    _Watch? watch,
  }) async {
    tester.view
      ..physicalSize = size * 3
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final asked = <TradeSeen>[];
    final cancels = <TradeSeen>[];
    watch ??= _Watch();
    final cubit = TradeCubit(
      record,
      watch.call,
      (record, seen, {bondLoss}) async {
        cancels.add(seen);
        return Ok(CancelDone(record, seen));
      },
      confirmFiatSent: (record, seen, {onProgress}) async =>
          throw StateError('the seller never sends « fiat sent »'),
      confirmFiatReceived: (record, seen, {onProgress}) {
        asked.add(seen);
        return (received ?? Completer()).future;
      },
      rate: (record, seen, rating, {onProgress}) async =>
          Ok(ChatStepDone(record, seen)),
    )..start();
    addTearDown(cubit.close);
    final transport = reads ?? FakeTransport();
    final page = TradeOrderPageCubit(
      coordinator('temple'),
      RobosatsNetwork.mainnet,
      FetchCoordinatorInfoUsecase(CoordinatorClient(transport)).execute,
      FindPublicOrderUsecase(
        CoordinatorClient(transport, clock: () => testNow),
      ).execute,
    );
    addTearDown(page.close);
    // As the route does when the trade's page opens.
    unawaited(page.loadInfo());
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
              BlocProvider.value(value: cubit),
              BlocProvider.value(value: page),
            ],
            child: TradeScreen(
              now: () => tradeNow.add(const Duration(minutes: 1)),
              coordinatorDetails: (_) => throw StateError('not opened'),
              moneyActionRunning: (_) => false,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    watch.emit(TradeScreenStatuses.watched(at(status), of: record));
    await tester.pump();
    await tester.pump();
    return (cubit, asked, cancels);
  }

  Future<void> reveal(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pump();
  }

  void expectNothingCut(WidgetTester tester, String reason) {
    expect(tester.takeException(), isNull, reason: reason);
    for (final paragraph in tester.renderObjectList<RenderParagraph>(
      find.byType(RichText),
    )) {
      expect(
        paragraph.didExceedMaxLines,
        isFalse,
        reason: '$reason: ${paragraph.text.toPlainText()}',
      );
    }
  }

  TradeButton button(WidgetTester tester, String label) => tester.widget(
    find.ancestor(of: find.text(label), matching: find.byType(TradeButton)),
  );

  const received = 'Confirm 100 EUR received';

  testWidgets(
    '3 for an order in bitcoin: « SWAPPING OUT of Lightning » for the seller',
    (tester) async {
      final three = at('three');
      final bond = three.status;
      if (bond is! WaitingForTakerBond) fail('not the bond step');
      await tester.pumpWidget(
        MaterialApp(
          theme: testTheme,
          localizationsDelegates: P2pLocalizations.localizationsDelegates,
          supportedLocales: P2pLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              child: BondPanel(
                record: record,
                status: bond,
                seen: three,
                walletPayment: null,
                now: tradeNow,
                swap: true,
                seller: true,
              ),
            ),
          ),
        ),
      );
      expect(find.text('SWAPPING OUT of Lightning'), findsOneWidget);
      expect(find.text('SWAPPING INTO Lightning'), findsNothing);
    },
  );

  testWidgets(
    'the « Order » tab at 3: the reference\'s estimate for a seller, the taker fee off',
    (tester) async {
      final info =
          jsonDecode(
                File(
                  '../../packages/robosats/test/fixtures/coordinator/temple-mainnet-info.json',
                ).readAsStringSync(),
              )
              as Map<String, Object?>;
      await show(
        tester,
        'three',
        reads: FakeTransport(infos: {'temple': info}),
      );
      await settle(tester);
      await tester.tap(find.text('Order').last);
      await settle(tester);
      // `computeSats` with the taker fee (0.175 %) as a positive fee and no routing budget, at the pre-take's `satoshis_now` (111,221): 111,026.
      expect(find.textContaining('111,026'), findsOneWidget);
      expect(find.textContaining('You send via Lightning'), findsOneWidget);
    },
  );

  testWidgets(
    'refused with 1028: said as the coordinator\'s refusal, never as an order that moved on',
    (tester) async {
      final answer = Completer<Result<ChatStepOutcome, ChatStepRefusal>>();
      await show(tester, 'ten', received: answer);
      await reveal(tester, find.text(received));
      await tester.tap(find.text(received));
      await tester.pumpAndSettle();
      await reveal(tester, find.text('Confirm'));
      await tester.tap(find.text('Confirm'));
      await tester.pump();
      answer.complete(
        Ok(
          ChatStepNotDone(
            record,
            at('ten'),
            cause: const EscrowBelowPayout(fromLastRead: false),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(
        find.text('Temple of Sats did not record your confirmation.'),
        findsOneWidget,
      );
      expect(find.textContaining('moved on'), findsNothing);
    },
  );

  for (final (locale, label, confirm, terms, movedOn, refused) in const [
    (
      Locale('en'),
      received,
      'Confirm',
      "The order's terms have changed: your confirmation was not sent.",
      'The order moved on: your confirmation was not sent.',
      "The coordinator refused the request: nothing was done. The time of this device is too far from Temple of Sats's. Turn on automatic time and try again.",
    ),
    (
      Locale('fr'),
      'Confirmer la réception de 100 EUR',
      'Confirmer',
      'Les conditions de l’ordre ont changé\u00a0: votre confirmation n’a pas été envoyée.',
      'L’ordre a changé\u00a0: votre confirmation n’a pas été envoyée.',
      "Le coordinateur a refusé la demande\u00a0: rien n’a été fait. L'heure de ce téléphone est trop éloignée de celle de Temple of Sats. Activez l'heure automatique et réessayez.",
    ),
  ]) {
    /// « Confirm … received » tapped and confirmed, then answered [answer].
    Future<void> confirmedThen(
      WidgetTester tester,
      Result<ChatStepOutcome, ChatStepRefusal> answer,
    ) async {
      final completer = Completer<Result<ChatStepOutcome, ChatStepRefusal>>();
      await show(tester, 'ten', received: completer, locale: locale);
      await reveal(tester, find.text(label));
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
      await reveal(tester, find.text(confirm));
      await tester.tap(find.text(confirm));
      await tester.pump();
      completer.complete(answer);
      await tester.pump();
      await tester.pump();
    }

    testWidgets(
      '${locale.languageCode}: refused for other trade sats at the same take: the order\'s terms changed, never an order that moved on (#235)',
      (tester) async {
        await confirmedThen(
          tester,
          Err(ChatStepStatusMoved(at('ten'), termsChanged: true)),
        );
        expect(find.text(terms), findsOneWidget);
        expect(find.text(movedOn), findsNothing);
      },
    );

    testWidgets(
      '${locale.languageCode}: the signature refused by the coordinator (1060): the request refused and nothing done, then the reason, never « not sent » (#306)',
      (tester) async {
        await confirmedThen(
          tester,
          Ok(
            ChatStepNotDone(
              record,
              at('ten'),
              cause: const ActionSignatureRefused(
                ActionSignatureRefusal.clockSkew,
              ),
            ),
          ),
        );
        expect(find.text(refused), findsOneWidget);
        expect(find.textContaining('not sent'), findsNothing);
        expect(find.textContaining('pas été envoyée'), findsNothing);
      },
    );

    testWidgets(
      '${locale.languageCode}: refused for another take or another status: the order moved on, as before (#235)',
      (tester) async {
        await confirmedThen(tester, Err(ChatStepStatusMoved(at('ten'))));
        expect(find.text(movedOn), findsOneWidget);
        expect(find.text(terms), findsNothing);
      },
    );
  }

  testWidgets(
    '10, the coordinator giving another amount for the same contract: the button and the dialog say the coordinator\'s figure, the line still gives both figures; « Confirm » asks for the status read with that figure (#405)',
    (tester) async {
      final answer = Completer<Result<ChatStepOutcome, ChatStepRefusal>>();
      final (_, asked, _) = await show(tester, 'ten200', received: answer);
      const now = 'Confirm 200 EUR received';
      expect(find.text(now), findsOneWidget);
      expect(find.text(received), findsNothing);
      expect(
        find.text(
          'Temple of Sats now gives 200 EUR; the order was taken for 100 EUR.',
        ),
        findsOneWidget,
      );
      await reveal(tester, find.text(now));
      expect(button(tester, now).onPressed, isNotNull);
      await tester.tap(find.text(now));
      await tester.pumpAndSettle();
      expect(find.text('✅ Confirm you received 200 EUR?'), findsOneWidget);
      expect(
        find.text('Only confirm after 200 EUR have arrived to your account.'),
        findsOneWidget,
      );
      expect(find.text('✅ Confirm you received 100 EUR?'), findsNothing);
      await reveal(tester, find.text('Confirm'));
      await tester.tap(find.text('Confirm'));
      await tester.pump();
      await tester.pump();
      // The status handed to the use case, which compares its contract with the order read again, is the one whose read gives the figure shown.
      expect(asked, hasLength(1));
      expect(identical(asked.single, at('ten200')), isTrue);
      expect(asked.single.order?.amount, isA<FixedOrderAmount>());
      expect(
        (asked.single.order?.amount as FixedOrderAmount?)?.amount.value,
        200,
      );
      answer.complete(Ok(ChatStepDone(record, at('thirteen'))));
      await tester.pump();
      await tester.pump();
    },
  );

  testWidgets(
    'the coordinator\'s figure moving while the dialog is open: the button follows the read, the dialog keeps the figure it opened with, and « Confirm » asks for the status read with that figure, which the use case compares (#405)',
    (tester) async {
      final watch = _Watch();
      final answer = Completer<Result<ChatStepOutcome, ChatStepRefusal>>();
      final (_, asked, _) = await show(
        tester,
        'ten',
        watch: watch,
        received: answer,
      );
      await reveal(tester, find.text(received));
      await tester.tap(find.text(received));
      await tester.pumpAndSettle();
      expect(find.text('✅ Confirm you received 100 EUR?'), findsOneWidget);
      // A read meanwhile gives 200: the screen under the dialog says it.
      watch.emit(TradeScreenStatuses.watched(at('ten200'), of: record));
      await tester.pump();
      await tester.pump();
      expect(find.text('Confirm 200 EUR received'), findsOneWidget);
      expect(find.text('✅ Confirm you received 100 EUR?'), findsOneWidget);
      await reveal(tester, find.text('Confirm'));
      // Past the tap guard of the dialog (#293).
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.text('Confirm'));
      await tester.pump();
      await tester.pump();
      expect(asked, hasLength(1));
      expect(identical(asked.single, at('ten')), isTrue);
      answer.complete(Ok(ChatStepDone(record, at('thirteen'))));
      await tester.pump();
      await tester.pump();
    },
  );

  testWidgets(
    '10, a read in another currency, or a range read without its amount: the button says the read\'s currency, or the terms\' figure when the read gives none; the coordinator\'s line as before (#405)',
    (tester) async {
      final ten = at('ten');
      for (final (name, range, changes, label, line) in [
        (
          'tenUsd',
          false,
          {'currency': 1},
          'Confirm 100 USD received',
          'Temple of Sats now gives 100 USD; the order was taken for 100 EUR.',
        ),
        (
          'tenNoAmount',
          true,
          {'amount': null},
          received,
          'Temple of Sats gives no amount for this order; it was taken for 100 EUR.',
        ),
      ]) {
        seen[name] = TradeSeen(
          ten.status,
          order: await readOrder(
            orderJson(
              10,
              role: TradeRole.seller,
              range: range,
              changes: changes,
            ),
          ),
          stored: true,
        );
        await show(tester, name);
        expect(find.text(label), findsOneWidget, reason: name);
        expect(find.text(line), findsOneWidget, reason: name);
      }
    },
  );

  testWidgets('3: the bond, « You are SELLING BTC »', (tester) async {
    await show(tester, 'three');
    expect(find.text('You are SELLING BTC'), findsOneWidget);
    expect(find.text('You are BUYING BTC'), findsNothing);
  });

  for (final status in ['six', 'seven']) {
    testWidgets(
      '$status: « Lock … Sats as collateral », the reference\'s lines, the QR code and the copy; no other wallet\'s section',
      (tester) async {
        await show(tester, status);
        expect(find.textContaining('Sats as collateral'), findsOneWidget);
        expect(
          find.text(
            'You risk losing your bond if you do not lock the collateral. Total time available is 3h 0m.',
          ),
          findsOneWidget,
        );
        expect(
          find.text(
            'This is a hold invoice, it will freeze in your wallet. It will be released to the buyer once you confirm to have received the EUR.',
          ),
          findsOneWidget,
        );
        expect(
          find.bySemanticsLabel('QR code of the escrow invoice'),
          findsOneWidget,
        );
        expect(find.text('Copy to clipboard'), findsOneWidget);
        expect(find.text('Pay with another wallet'), findsNothing);
        expect(find.text('See Compatible Wallets'), findsNothing);
        // The bond is locked, and lost if the seller cancels now.
        expect(find.text('Your taker bond is locked'), findsOneWidget);
      },
    );
  }

  testWidgets(
    'the « Order » tab for the seller: the sats sent over Lightning, the fiat received',
    (tester) async {
      await show(tester, 'six');
      await tester.tap(find.text('Order').last);
      await tester.pump();
      expect(find.textContaining('You send via Lightning'), findsOneWidget);
      expect(find.textContaining('You receive via'), findsOneWidget);
      expect(find.textContaining('You receive '), findsOneWidget);
    },
  );

  testWidgets(
    'the escrow\'s title is in the warning colour and states the escrow',
    (tester) async {
      await show(tester, 'six');
      final title = tester.widget<Text>(
        find.textContaining('Sats as collateral'),
      );
      expect(
        title.style?.color,
        tester.element(find.textContaining('Sats as collateral')).bull.warning,
      );
      final sats = escrowOf(bookSats);
      expect(
        title.data,
        contains('${sats ~/ 1000},${'${sats % 1000}'.padLeft(3, '0')}'),
      );
    },
  );

  testWidgets(
    'an escrow invoice not of the trade\'s sats and fee: no QR code, no copy, only « Show anyway » and the warning',
    (tester) async {
      await show(tester, 'sixBad');
      expect(
        find.bySemanticsLabel('QR code of the escrow invoice'),
        findsNothing,
      );
      expect(find.text('Copy to clipboard'), findsNothing);
      expect(find.text('Show anyway'), findsOneWidget);
    },
  );

  testWidgets(
    'an escrow from a status not marked stored: no QR code, no copy',
    (tester) async {
      seen['sixUnstored'] = TradeSeen(at('six').status, order: at('six').order);
      await show(tester, 'sixUnstored');
      expect(find.textContaining('Sats as collateral'), findsOneWidget);
      expect(
        find.bySemanticsLabel('QR code of the escrow invoice'),
        findsNothing,
      );
      expect(find.text('Copy to clipboard'), findsNothing);
      expect(find.text('Show anyway'), findsNothing);
    },
  );

  testWidgets(
    'Cancel at 6 is the reference\'s loss of the bond, never a free cancel',
    (tester) async {
      final (_, _, cancels) = await show(tester, 'six');
      await reveal(tester, find.text('Cancel'));
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await reveal(tester, find.text('Go back'));
      expect(
        find.text('If the order is cancelled now you will lose your bond.'),
        findsOneWidget,
      );
      expect(
        find.text(
          'If the order is cancelled now but you already tried to pay the invoice, you might lose your bond.',
        ),
        findsNothing,
      );
      await tester.tap(find.text('Go back'));
      await tester.pumpAndSettle();
      expect(cancels, isEmpty);
    },
  );

  testWidgets('8: the collateral locked, the wait, no Cancel', (tester) async {
    await show(tester, 'eight');
    expect(
      find.textContaining('The trade collateral is locked!'),
      findsOneWidget,
    );
    expect(
      find.text(
        'We are waiting for the buyer to post a lightning invoice. Once he does, you will be able to directly communicate the payment details.',
      ),
      findsOneWidget,
    );
    expect(find.text('Cancel'), findsNothing);
  });

  testWidgets(
    '9: « Chat with the buyer », the seller\'s line, the button shown off',
    (tester) async {
      await show(tester, 'nine');
      expect(find.textContaining('Chat with the buyer'), findsOneWidget);
      expect(
        find.text(
          'Say hi! Be helpful and concise. Let them know how to send you 100 EUR.',
        ),
        findsOneWidget,
      );
      expect(button(tester, received).onPressed, isNull);
      expect(find.textContaining('Confirm 100 EUR sent'), findsNothing);
      expect(find.text('Payment failed?'), findsNothing);
    },
  );

  testWidgets(
    '9, the coordinator now giving 200 EUR for a trade taken for 100: the seller\'s prompt and the button shown off say the coordinator\'s 200, as the official client (`order.amount`, `Prompts/Chat.tsx:125-128`), the line both figures (#410)',
    (tester) async {
      await show(tester, 'nine200');
      expect(
        find.text(
          'Say hi! Be helpful and concise. Let them know how to send you 200 EUR.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('how to send you 100 EUR'), findsNothing);
      expect(button(tester, 'Confirm 200 EUR received').onPressed, isNull);
      expect(
        find.text(
          'Temple of Sats now gives 200 EUR; the order was taken for 100 EUR.',
        ),
        findsOneWidget,
      );
      await show(tester, 'nine200', locale: const Locale('fr'));
      expect(
        find.text(
          'Dites bonjour! Soyez serviable et concis. Faites-leur savoir comment vous envoyer les 200 EUR.',
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    '10: the button on; the reference\'s dialog; « Go back » sends nothing; « Confirm » sends once',
    (tester) async {
      final answer = Completer<Result<ChatStepOutcome, ChatStepRefusal>>();
      final (_, asked, _) = await show(tester, 'ten', received: answer);
      expect(
        find.text(
          "The buyer has sent the fiat. Click 'Confirm Received' once you receive it.",
        ),
        findsOneWidget,
      );
      await reveal(tester, find.text(received));
      expect(button(tester, received).onPressed, isNotNull);
      await tester.tap(find.text(received));
      await tester.pumpAndSettle();
      expect(find.text('✅ Confirm you received 100 EUR?'), findsOneWidget);
      for (final line in [
        'Confirming will finalize the trade.',
        '⚠️ This action cannot be undone!',
        'The satoshis in the escrow will be released to the buyer:',
        'Only confirm after 100 EUR have arrived to your account.',
        'If you have received the payment and do not click confirm, you risk losing your bond.',
        'Some fiat payment methods might reverse their transactions up to 80 days after they are completed. Please keep this token and your order data in case you need to use them as proof.',
      ]) {
        expect(find.text(line), findsOneWidget, reason: line);
      }
      await reveal(tester, find.text('Go back'));
      await tester.tap(find.text('Go back'));
      await tester.pumpAndSettle();
      expect(asked, isEmpty);

      await reveal(tester, find.text(received));
      await tester.tap(find.text(received));
      await tester.pumpAndSettle();
      await reveal(tester, find.text('Confirm'));
      await tester.tap(find.text('Confirm'));
      await tester.pump();
      await tester.pump();
      expect(asked, hasLength(1));
      expect(asked.single.status, isA<Chatting>());
      // While it runs, the button is busy: a second tap sends nothing.
      await tester.tap(find.byType(TradeButton).last, warnIfMissed: false);
      await tester.pump();
      expect(asked, hasLength(1));
      answer.complete(Ok(ChatStepOutcomeUnknown(record, at('ten'))));
      await tester.pump();
      await tester.pump();
      expect(
        find.text(
          'Bull Market does not know yet whether your confirmation went through. It keeps reading the order; if the trade does not finish, confirm again: a second confirmation cannot release more than the one escrow.',
        ),
        findsOneWidget,
      );
      expect(asked, hasLength(1));
    },
  );

  testWidgets('10 from a status not marked stored: the button off, and why', (
    tester,
  ) async {
    seen['tenUnstored'] = TradeSeen(at('ten').status, order: at('ten').order);
    await show(tester, 'tenUnstored');
    expect(button(tester, received).onPressed, isNull);
    expect(find.text('Wait until the order is read again.'), findsOneWidget);
  });

  for (final status in ['thirteen', 'fifteen']) {
    testWidgets(
      '$status: « Trade finished! » for the seller, the stars, no bond line',
      (tester) async {
        await show(tester, status);
        expect(find.text('Trade finished!'), findsOneWidget);
        expect(find.text('Rate your trade experience'), findsOneWidget);
        expect(find.text('Attempting Lightning Payment'), findsNothing);
        expect(find.textContaining('bond is'), findsNothing);
      },
    );
  }

  testWidgets('the French of the seller\'s panels', (tester) async {
    await show(tester, 'six', locale: const Locale('fr'));
    expect(find.textContaining('sats en garantie'), findsOneWidget);
    expect(
      find.text(
        "Ceci est une facture en attente, elle sera gelée dans votre portefeuille. Elle sera remise à l'acheteur une fois que vous aurez confirmé avoir reçu les EUR.",
      ),
      findsOneWidget,
    );
    await show(tester, 'ten', locale: const Locale('fr'));
    expect(find.text('Confirmer la réception de 100 EUR'), findsOneWidget);
    // The coordinator's figure (#405), and its line.
    await show(tester, 'ten200', locale: const Locale('fr'));
    expect(find.text('Confirmer la réception de 200 EUR'), findsOneWidget);
    expect(
      find.text(
        'Temple of Sats indique maintenant 200 EUR\u00a0; l’ordre a été pris pour 100 EUR.',
      ),
      findsOneWidget,
    );
    await reveal(tester, find.text('Confirmer la réception de 200 EUR'));
    await tester.tap(find.text('Confirmer la réception de 200 EUR'));
    await tester.pumpAndSettle();
    expect(find.text('✅ Confirmez-vous avoir reçu 200 EUR?'), findsOneWidget);
  });

  for (final locale in const [Locale('en'), Locale('fr')]) {
    for (final scale in const [2.0, 3.0]) {
      testWidgets(
        'at ${scale}x in ${locale.languageCode}: the escrow, the wait, the chat step and the dialog, nothing cut',
        (tester) async {
          for (final status in ['six', 'eight', 'thirteen', 'ten']) {
            await show(
              tester,
              status,
              locale: locale,
              textScale: scale,
              size: const Size(320, 640),
            );
            expectNothingCut(tester, '$status ${scale}x');
          }
          final label = locale.languageCode == 'fr'
              ? 'Confirmer la réception de 100 EUR'
              : received;
          await reveal(tester, find.text(label));
          await tester.tap(find.text(label));
          await tester.pumpAndSettle();
          expectNothingCut(tester, 'dialog ${scale}x');
        },
      );
    }
  }
}

/// The watch of the trade, played by the test, as `chat_step_panel_test.dart`'s.
final class _Watch {
  final _states = StreamController<TradeWatchState>.broadcast();

  Stream<TradeWatchState> call(
    TradeRecord record, {
    Stream<TradeWatchSignal> signals = const Stream.empty(),
    bool onScreen = true,
  }) {
    late final StreamController<TradeWatchState> out;
    StreamSubscription<TradeWatchState>? forwarded;
    StreamSubscription<TradeWatchSignal>? told;
    out = StreamController(
      onListen: () {
        told = signals.listen((_) {});
        forwarded = _states.stream.listen(out.add);
      },
      onCancel: () async {
        await told?.cancel();
        await forwarded?.cancel();
      },
    );
    return out.stream;
  }

  void emit(TradeWatchState state) => _states.add(state);
}
