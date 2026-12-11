import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/presentation/book_cubit.dart';
import 'package:p2p/src/ui/book_view.dart';
import 'package:p2p/src/ui/order_details_screen.dart';
import 'package:p2p/testing.dart';
import 'package:robosats/robosats.dart';

import 'support/fakes.dart';
import 'support/harness.dart';

/// The offers of a coordinator asked again for its book (#78, decided on 2026-12-10): in the list, dimmed, not taken away, still opened by a tap, and said « {coordinator}, awaited » to a screen reader, the text of its image in the row above; back to their look once it answered, gone when it no longer lists them. The reference empties the whole book while it is asked again (`Federation.loadBook`, `Coordinator.loadBook`: `this.book = {}`, commit babf62e).
void main() {
  late GetIt locator;
  late FakeTransport transport;
  late StreamController<P2pTorState> tor;

  final temple = Federation.robosats.byAlias('temple')!.longAlias;

  setUp(() {
    locator = GetIt.asNewInstance();
    tor = StreamController<P2pTorState>.broadcast();
    transport = FakeTransport(
      books: {
        'temple': [
          bookOrder(id: 1, type: 1, makerSeed: 1),
          bookOrder(id: 2, type: 1, makerSeed: 2),
        ],
        'lake': [bookOrder(id: 3, type: 1, makerSeed: 3)],
      },
    );
  });

  tearDown(() async {
    await tor.close();
    await locator.reset();
  });

  Future<void> openBook(
    WidgetTester tester, {
    Locale locale = const Locale('en'),
  }) async {
    setUpP2pForTesting(
      locator,
      transport: transport,
      torStates: () => tor.stream,
      clock: () => testNow,
    );
    usePhoneScreen(tester);
    final router = GoRouter(
      initialLocation: P2pFeature.path,
      routes: [
        const P2pFeature().route(
          locator,
          network: (_) => RobosatsNetwork.mainnet,
        ),
      ],
    );
    await tester.pumpWidget(routerHarness(router, locale: locale));
    await settle(tester);
    tor.add(P2pTorState.ready);
    await settle(tester);
  }

  Finder row(String alias, int id) => find.byKey(ValueKey((alias, id)));

  /// The opacity the row of [alias]'s order [id] is drawn with, its outermost [Opacity]: 1 when it is not dimmed.
  double opacityOf(WidgetTester tester, String alias, int id) => tester
      .widget<Opacity>(
        find
            .descendant(of: row(alias, id), matching: find.byType(Opacity))
            .first,
      )
      .opacity;

  /// Asks every coordinator again, as a pull does, with temple's answer held.
  Future<void> refreshHoldingTemple(WidgetTester tester) async {
    transport.held.add('temple');
    unawaited(
      tester.element(find.byType(BookView)).read<BookCubit>().refresh(),
    );
    await settle(tester);
  }

  testWidgets(
    'temple asked again: its two offers dimmed and kept, lake\'s not; its answer brings their look back',
    (tester) async {
      await openBook(tester);
      for (final (alias, id) in [('temple', 1), ('temple', 2), ('lake', 3)]) {
        expect(row(alias, id), findsOneWidget);
        expect(opacityOf(tester, alias, id), 1, reason: '$alias $id');
      }
      await refreshHoldingTemple(tester);
      expect(row('temple', 1), findsOneWidget);
      expect(row('temple', 2), findsOneWidget);
      expect(opacityOf(tester, 'temple', 1), lessThan(1));
      expect(opacityOf(tester, 'temple', 2), lessThan(1));
      expect(opacityOf(tester, 'lake', 3), 1);
      transport.release('temple');
      await settle(tester);
      expect(opacityOf(tester, 'temple', 1), 1);
      expect(opacityOf(tester, 'temple', 2), 1);
    },
  );

  testWidgets(
    'an offer temple no longer lists once it answered goes; the other comes back to its look',
    (tester) async {
      await openBook(tester);
      await refreshHoldingTemple(tester);
      transport.books['temple'] = [bookOrder(id: 1, type: 1, makerSeed: 1)];
      transport.release('temple');
      await settle(tester);
      expect(row('temple', 2), findsNothing);
      expect(opacityOf(tester, 'temple', 1), 1);
    },
  );

  testWidgets('a dimmed offer still opens at a tap', (tester) async {
    await openBook(tester);
    await refreshHoldingTemple(tester);
    await tester.tap(row('temple', 1));
    await settle(tester);
    expect(find.byType(OrderDetailsScreen), findsOneWidget);
    transport.release('temple');
    await settle(tester);
  });

  for (final (locale, said) in [
    (const Locale('en'), '$temple, awaited'),
    (const Locale('fr'), '$temple, en attente'),
  ]) {
    testWidgets(
      'a screen reader hears « $said » on a dimmed offer, nothing more on the others (${locale.languageCode})',
      (tester) async {
        final semantics = tester.ensureSemantics();
        await openBook(tester, locale: locale);
        await refreshHoldingTemple(tester);
        expect(
          tester.getSemantics(row('temple', 1)),
          isSemantics(hint: said, hasTapAction: true),
        );
        expect(tester.getSemantics(row('lake', 3)).hint, isEmpty);
        transport.release('temple');
        await settle(tester);
        expect(tester.getSemantics(row('temple', 1)).hint, isEmpty);
        semantics.dispose();
      },
    );
  }
}
