import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/domain/map_marks.dart';
import 'package:p2p/src/domain/web_mercator.dart';
import 'package:p2p/src/ui/location_map_dialog.dart';
import 'package:p2p/src/ui/map_chart_view.dart';
import 'package:p2p/src/ui/order_details_screen.dart';
import 'package:p2p/src/ui/widgets/map_tiles_controls.dart';
import 'package:p2p/src/ui/widgets/trade_button.dart';
import 'package:p2p/testing.dart';
import 'package:robosats/robosats.dart' show OrderLocation, RobosatsNetwork;

import 'support/fakes.dart';
import 'support/harness.dart';
import 'support/log_lines.dart';
import 'support/map_tiles.dart';

/// The place of a « Cash F2F » offer of the book, on its page before the take (#395), as the reference's order details show it to a robot that takes no part (`components/OrderDetails/index.tsx:409-421`, `:286-298`, commit babf62e): the row and the line of a taken order's details (#262), and the same read-only map, opened from the book's list and from the book's map, on the app's real composition (`P2pFeature().route` over `setUpP2pForTesting`), with a tile provider of the test ([FakeMapTiles]): never a request, never a real tile.
///
/// The places are the test's own: 45.76° N and 4.83° E, and 35.68° N and 139.69° E; the coordinator gives them as its serializer writes a `DecimalField`, six decimals in a string (`api/models/order.py:148-167`).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const latitude = 45.76;
  const longitude = 4.83;

  late GetIt locator;
  late StreamController<P2pTorState> tor;
  late FakeMapTiles tiles;

  setUpAll(() async {
    expect(await MapChartView.worldOf(rootBundle), isNotNull);
  });

  setUp(() {
    locator = GetIt.asNewInstance();
    tor = StreamController<P2pTorState>.broadcast();
    tiles = FakeMapTiles();
  });

  tearDown(() async {
    await tor.close();
    await locator.reset();
  });

  /// temple's book: 100 EUR in cash face to face with a place, 200 EUR in cash face to face without one, 300 EUR paid online with a place.
  FakeTransport book() => FakeTransport(
    books: {
      'temple': [
        {
          ...bookOrder(id: 1, paymentMethod: 'Cash F2F', makerSeed: 1),
          'latitude': '45.760000',
          'longitude': '4.830000',
        },
        bookOrder(
          id: 2,
          amount: 200,
          paymentMethod: 'Cash F2F',
          makerSeed: 2,
        ),
        {
          ...bookOrder(id: 3, amount: 300, makerSeed: 3),
          'latitude': '35.680000',
          'longitude': '139.690000',
        },
      ],
    },
  );

  /// The tab over [book], Tor ready, on the list of the book.
  Future<P2pLocalizations> openTab(
    WidgetTester tester, {
    Locale locale = const Locale('en'),
  }) async {
    setUpP2pForTesting(
      locator,
      transport: book(),
      torStates: () => tor.stream,
      clock: () => testNow,
      tiles: tiles,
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
    return lookupP2pLocalizations(locale);
  }

  /// The page of the offer of [amount] EUR, from the list of the book.
  Future<void> openOffer(WidgetTester tester, int amount) async {
    await tester.tap(find.text('$amount EUR', findRichText: true).first);
    await settle(tester);
    expect(find.byType(OrderDetailsScreen), findsOneWidget);
  }

  Future<void> back(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.arrow_back));
    await settle(tester);
    // Lets the page's transition end.
    await tester.pump(const Duration(seconds: 1));
    await settle(tester);
    expect(find.byType(OrderDetailsScreen), findsNothing);
  }

  final dialog = find.byType(LocationMapDialog);
  final toggle = find.descendant(
    of: find.byType(MapTilesSwitch),
    matching: find.byType(Switch),
  );

  bool switchOn(WidgetTester tester) =>
      tester.widget<Switch>(toggle.last).value;

  /// What a screen reader reads of the read-only map: the place.
  String? pinnedValue(WidgetTester tester) => tester
      .widget<Semantics>(
        find
            .ancestor(
              of: find.byKey(LocationMapDialog.mapKey),
              matching: find.byType(Semantics),
            )
            .first,
      )
      .properties
      .value;

  /// The tiles the read-only map shows when it opens: at zoom 6, on the place.
  List<MapTile> opening(WidgetTester tester) {
    final at = WebMercator.project(latitude, longitude);
    if (at == null) throw StateError('no place');
    final size = tester.getSize(find.byKey(LocationMapDialog.mapKey));
    return MapTile.covering(
      zoom: 6,
      x: at.x,
      y: at.y,
      width: size.width,
      height: size.height,
    );
  }

  /// Lets the tiles that came be decoded: the pictures are decoded out of the test's fake time.
  Future<void> settleTiles(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> closeMap(WidgetTester tester, P2pLocalizations l10n) async {
    await tester.tap(
      find.descendant(
        of: dialog,
        matching: find.widgetWithText(TradeButton, l10n.p2pMapTilesClose),
      ),
    );
    await settle(tester);
    expect(dialog, findsNothing);
  }

  for (final locale in const [Locale('en'), Locale('fr')]) {
    testWidgets(
      '${locale.languageCode}: the page of a « Cash F2F » offer shows its place as a taken order\'s details do, and its map button opens the map read-only on it; nothing without a place nor without « Cash F2F »',
      (tester) async {
        final l10n = await openTab(tester, locale: locale);
        final mapButton = find.byTooltip(l10n.p2pTradeMeetingPoint);
        await openOffer(tester, 100);

        // « F2F location » and the place as numbers, under the payment methods, and the reference's line under the details.
        expect(find.text(l10n.p2pTradeMeetingPoint), findsOneWidget);
        expect(find.text('$latitude, $longitude'), findsOneWidget);
        expect(find.text(l10n.p2pTradeMeetingPointApproximate), findsOneWidget);
        double top(String text) => tester.getTopLeft(find.text(text)).dy;
        expect(
          top(l10n.p2pOrderAcceptedMethods),
          lessThan(top(l10n.p2pTradeMeetingPoint)),
        );
        expect(
          top(l10n.p2pTradeMeetingPoint),
          lessThan(top(l10n.p2pOrderPriceAndPremium)),
        );
        expect(
          top(l10n.p2pOrderDeposit),
          lessThan(top(l10n.p2pTradeMeetingPointApproximate)),
        );
        // The map button in the row of the payment methods, as the reference's (`:409-421`).
        expect(mapButton, findsOneWidget);
        final methodsRow = find.ancestor(
          of: find.text(l10n.p2pOrderAcceptedMethods),
          matching: find.byWidgetPredicate((widget) => widget is Row),
        );
        expect(
          find.descendant(of: methodsRow.first, matching: mapButton),
          findsOneWidget,
        );

        // The same read-only map as a taken order's: « Map », on the place, the reference's line and « Close », the pin of a sell order in the primary colour.
        await tester.tap(mapButton);
        await settle(tester);
        expect(dialog, findsOneWidget);
        final map = tester.widget<LocationMapDialog>(dialog);
        expect(map.readOnly, isTrue);
        expect(map.primary, isTrue);
        expect(map.initial, OrderLocation.tryCreate(latitude, longitude));
        expect(
          find.descendant(of: dialog, matching: find.text(l10n.p2pBookViewMap)),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: dialog,
            matching: find.text(l10n.p2pTradeMeetingPointApproximate),
          ),
          findsOneWidget,
        );
        expect(find.text(l10n.p2pMapSave), findsNothing);
        expect(pinnedValue(tester), '$latitude, $longitude');
        // A tap away from the place pins nothing.
        await tester.tapAt(
          tester.getCenter(find.byKey(LocationMapDialog.mapKey)) +
              const Offset(80, -60),
        );
        await settle(tester);
        expect(pinnedValue(tester), '$latitude, $longitude');
        await closeMap(tester, l10n);
        await back(tester);

        // « Cash F2F » without a place: no row, no button, where the reference would open an empty map.
        await openOffer(tester, 200);
        expect(find.text(l10n.p2pTradeMeetingPoint), findsNothing);
        expect(find.text(l10n.p2pTradeMeetingPointApproximate), findsNothing);
        expect(mapButton, findsNothing);
        await back(tester);

        // A place, but paid online: nothing of it, as the reference (`:409`).
        await openOffer(tester, 300);
        expect(find.text(l10n.p2pTradeMeetingPoint), findsNothing);
        expect(find.textContaining('139.69'), findsNothing);
        expect(find.text(l10n.p2pTradeMeetingPointApproximate), findsNothing);
        expect(mapButton, findsNothing);
        await back(tester);
        expect(tiles.sessions, isEmpty);
      },
    );
  }

  testWidgets(
    'no tile before « Show tiles » and « Acknowledged », nor with the switch off, nor after the map closed; on again from the same page without the dialog, and a page opened anew asks it again; no protection from capture',
    (tester) async {
      final privacy = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('com.flutterplaza.no_screenshot_methods');
      messenger.setMockMethodCallHandler(channel, (call) async {
        privacy.add(call.method);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final l10n = await openTab(tester);
      final mapButton = find.byTooltip(l10n.p2pTradeMeetingPoint);
      await openOffer(tester, 100);
      await tester.tap(mapButton);
      await settle(tester);
      expect(switchOn(tester), isFalse);
      // Zoomed and dragged, the switch off: no session, nothing asked.
      await tester.tap(find.byTooltip(l10n.p2pChartZoomIn));
      await tester.drag(
        find.byKey(LocationMapDialog.mapKey),
        const Offset(40, 40),
      );
      await settle(tester);
      expect(tiles.sessions, isEmpty);

      // The reference's dialog; « Close » leaves the tiles off.
      await tester.tap(toggle);
      await settle(tester);
      expect(find.text(l10n.p2pMapTilesTitle), findsOneWidget);
      expect(find.text(l10n.p2pMapTilesText), findsOneWidget);
      await tester.tap(find.text(l10n.p2pMapTilesClose).last);
      await settle(tester);
      expect(find.text(l10n.p2pMapTilesTitle), findsNothing);
      expect(switchOn(tester), isFalse);
      expect(tiles.sessions, isEmpty);
      await closeMap(tester, l10n);

      // Opened again, « Acknowledged »: the tiles of zoom 6 on the place, and those only, with no protection from capture.
      await tester.tap(mapButton);
      await settle(tester);
      expect(switchOn(tester), isFalse);
      await tester.tap(toggle);
      await settle(tester);
      await tester.tap(find.text(l10n.p2pMapTilesAcknowledged));
      await settle(tester);
      await settleTiles(tester);
      expect(switchOn(tester), isTrue);
      expect(tiles.sessions, hasLength(1));
      expect(tiles.asked.map((tile) => tile.z).toSet(), {6});
      expect(tiles.asked.toSet(), opening(tester).toSet());
      expect(find.text(l10n.p2pMapTilesCredit), findsOneWidget);

      // Off: the session closed, nothing asked by a drag.
      await tester.tap(toggle);
      await settle(tester);
      expect(tiles.sessions.single.closed, isTrue);
      var asked = tiles.asked.length;
      await tester.drag(
        find.byKey(LocationMapDialog.mapKey),
        const Offset(-200, 0),
      );
      await settleTiles(tester);
      expect(tiles.asked, hasLength(asked));
      // On again without the dialog, then the map closed: every session closed, nothing asked after.
      await tester.tap(toggle);
      await settle(tester);
      await settleTiles(tester);
      expect(find.text(l10n.p2pMapTilesTitle), findsNothing);
      expect(tiles.sessions, hasLength(2));
      await closeMap(tester, l10n);
      expect(tiles.sessions.every((session) => session.closed), isTrue);
      asked = tiles.asked.length;
      await tester.pump(const Duration(seconds: 5));
      await settleTiles(tester);
      expect(tiles.asked, hasLength(asked));

      // Opened again from the same page: on without the dialog, in a new session, as the reference's dialog stays mounted in its order details.
      await tester.tap(mapButton);
      await settle(tester);
      await settleTiles(tester);
      expect(find.text(l10n.p2pMapTilesTitle), findsNothing);
      expect(switchOn(tester), isTrue);
      expect(tiles.sessions, hasLength(3));
      expect(tiles.sessions.last.asked, isNotEmpty);
      await closeMap(tester, l10n);
      expect(tiles.sessions.last.closed, isTrue);

      // The page left, then the offer opened again: a new page, off, and the dialog again; nothing asked meanwhile.
      await back(tester);
      await openOffer(tester, 100);
      await tester.tap(mapButton);
      await settle(tester);
      expect(switchOn(tester), isFalse);
      expect(tiles.sessions, hasLength(3));
      await tester.tap(toggle);
      await settle(tester);
      expect(find.text(l10n.p2pMapTilesTitle), findsOneWidget);
      await tester.tap(find.text(l10n.p2pMapTilesClose).last);
      await settle(tester);
      expect(switchOn(tester), isFalse);
      expect(tiles.sessions, hasLength(3));
      await closeMap(tester, l10n);
      expect(privacy, isEmpty);
    },
  );

  testWidgets(
    'from the book\'s map: the offer\'s page has its own « Show tiles », off and asking the dialog although the book\'s map has its tiles on',
    (tester) async {
      final l10n = await openTab(tester);
      await tester.tap(find.text(l10n.p2pBookViewMap));
      await settle(tester);
      // The book's map: its tiles on, in a session of its own.
      await tester.tap(toggle);
      await settle(tester);
      await tester.tap(find.text(l10n.p2pMapTilesAcknowledged));
      await settle(tester);
      await settleTiles(tester);
      expect(switchOn(tester), isTrue);
      expect(tiles.sessions, hasLength(1));

      // A tap on the pin of the offer in cash: its page.
      final paint = find.byWidgetPredicate(
        (widget) => widget is CustomPaint && widget.painter is MapChartPainter,
      );
      final painter = tester.widget<CustomPaint>(paint).painter;
      if (painter is! MapChartPainter) fail('no map');
      final tip = [
        for (final (mark, at) in painter.layout.drawn)
          if (mark case MapPin(:final order) when order.id == 1) at,
      ].single;
      await tester.tapAt(
        tester.getTopLeft(paint) +
            tip.translate(0, -MapChartPainter.pinHeight / 2),
      );
      await settle(tester);
      expect(find.byType(OrderDetailsScreen), findsOneWidget);
      expect(find.text('$latitude, $longitude'), findsOneWidget);

      // Its map: read-only, off, and the reference's dialog before any tile.
      await tester.tap(find.byTooltip(l10n.p2pTradeMeetingPoint));
      await settle(tester);
      expect(tester.widget<LocationMapDialog>(dialog).readOnly, isTrue);
      expect(switchOn(tester), isFalse);
      expect(tiles.sessions, hasLength(1));
      await tester.tap(toggle.last);
      await settle(tester);
      expect(find.text(l10n.p2pMapTilesTitle), findsOneWidget);
      await tester.tap(find.text(l10n.p2pMapTilesAcknowledged));
      await settle(tester);
      await settleTiles(tester);
      expect(tiles.sessions, hasLength(2));
      expect(tiles.sessions.last.asked.toSet(), opening(tester).toSet());
      await closeMap(tester, l10n);
      expect(tiles.sessions.last.closed, isTrue);

      // Back on the book's map: its own switch as it was.
      await back(tester);
      expect(switchOn(tester), isTrue);
    },
  );

  testWidgets(
    'nothing of the place nor of a tile in the log, the tiles loaded, failed or refused',
    (tester) async {
      final printed = <String>[];
      final original = debugPrint;
      debugPrint = (message, {wrapWidth}) => printed.add(message ?? '');
      try {
        var count = 0;
        tiles.answer = (tile) => switch (count++ % 3) {
          0 => MapTileImage(testTilePng(tile)),
          1 => const MapTileFailed(),
          _ => const MapTileRefused(),
        };
        final l10n = await openTab(tester);
        await openOffer(tester, 100);
        await tester.tap(find.byTooltip(l10n.p2pTradeMeetingPoint));
        await settle(tester);
        await tester.tap(toggle);
        await settle(tester);
        await tester.tap(find.text(l10n.p2pMapTilesAcknowledged));
        await settle(tester);
        await settleTiles(tester);
        await tester.drag(
          find.byKey(LocationMapDialog.mapKey),
          const Offset(-150, 80),
        );
        await settleTiles(tester);
        expect(tiles.asked, isNotEmpty);
        await closeMap(tester, l10n);
        await back(tester);
        final all = printed.map(afterLogTime).join('\n');
        for (final secret in [
          '45.76',
          '4.83',
          'openstreetmap',
          '.png',
          'MapTile',
          'OrderLocation',
          for (final tile in tiles.asked) ...[
            '${tile.z}/${tile.x}/${tile.y}',
            '${tile.x}, ${tile.y}',
            '${tile.x}/${tile.y}',
          ],
        ]) {
          expect(all, isNot(contains(secret)), reason: secret);
        }
      } finally {
        debugPrint = original;
      }
    },
  );
}
