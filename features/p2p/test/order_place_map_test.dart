import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/generated/l10n/p2p_localizations.dart';
import 'package:p2p/src/domain/trade_record.dart' show TradeRole;
import 'package:p2p/src/domain/web_mercator.dart';
import 'package:p2p/src/ui/location_map_dialog.dart';
import 'package:p2p/src/ui/trade/trade_order_details.dart';
import 'package:p2p/src/ui/widgets/map_tiles_controls.dart';
import 'package:p2p/src/ui/widgets/trade_button.dart';
import 'package:p2p/testing.dart';
import 'package:robosats/robosats.dart' show CoordinatorOrder;

import 'support/harness.dart';
import 'support/log_lines.dart';
import 'support/map_tiles.dart';
import 'support/trade_orders.dart';

/// The read-only map of an order's place, opened from its details (#262), as the reference opens its `F2fMapDialog` from `OrderDetails` (`components/OrderDetails/index.tsx:286-298`, `:409-421`, commit babf62e), with a tile provider of the test ([FakeMapTiles]): never a request, never a real tile.
///
/// The place is the test's own, 45.76° N and 4.83° E; the order is the trade tests' order 42, taken as buyer of a sell order.
void main() {
  const latitude = 45.76;
  const longitude = 4.83;
  final l10n = lookupP2pLocalizations(const Locale('en'));

  /// The trade's order at 9, a sell order taken by a buyer unless [role] says a seller (a buy order), paid by [method], with the place unless [located] is `false`.
  Future<CoordinatorOrder> orderOf(
    WidgetTester tester, {
    String method = 'Cash F2F',
    bool located = true,
    TradeRole role = TradeRole.buyer,
  }) async {
    final order = await tester.runAsync(
      () => readOrder(
        orderJson(
          9,
          role: role,
          changes: {
            'payment_method': method,
            if (located) ...{'latitude': latitude, 'longitude': longitude},
          },
        ),
      ),
    );
    if (order == null) throw StateError('no order');
    return order;
  }

  Future<void> show(
    WidgetTester tester,
    CoordinatorOrder order,
    OrderPlaceMap? placeMap,
  ) async {
    usePhoneScreen(tester);
    await tester.pumpWidget(
      harness(
        ListView(
          children: [
            TradeOrderDetails(order: order, now: tradeNow, placeMap: placeMap),
          ],
        ),
      ),
    );
    await settle(tester);
  }

  final mapButton = find.byTooltip(l10n.p2pTradeMeetingPoint);
  final dialog = find.byType(LocationMapDialog);
  final toggle = find.descendant(
    of: find.byType(MapTilesSwitch),
    matching: find.byType(Switch),
  );

  bool switchOn(WidgetTester tester) => tester.widget<Switch>(toggle).value;

  /// What a screen reader reads of the map: the place pinned.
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

  /// The tiles the map shows when it opens: at zoom 6, on the place.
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

  Future<void> settleTiles(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> acknowledge(WidgetTester tester) async {
    await tester.tap(toggle);
    await settle(tester);
    await tester.tap(find.text(l10n.p2pMapTilesAcknowledged));
    await settle(tester);
    await settleTiles(tester);
  }

  Future<void> closeMap(WidgetTester tester) async {
    await tester.tap(
      find.descendant(
        of: dialog,
        matching: find.widgetWithText(TradeButton, l10n.p2pMapTilesClose),
      ),
    );
    await settle(tester);
    expect(dialog, findsNothing);
  }

  testWidgets(
    'the map button of the payment methods opens the map read-only: « Map », at zoom 6 on the place, the reference\'s line and « Close »; a tap or a drag moves no pin; the pin coloured by the order\'s type',
    (tester) async {
      final tiles = FakeMapTiles();
      await show(tester, await orderOf(tester), OrderPlaceMap(tiles.open));
      // The place as numbers stays, and the button sits in the row of the payment methods, as the reference's.
      expect(find.text('$latitude, $longitude'), findsOneWidget);
      expect(mapButton, findsOneWidget);
      final methodsRow = find.ancestor(
        of: find.text(l10n.p2pOrderAcceptedMethods),
        matching: find.byWidgetPredicate((widget) => widget is Row),
      );
      expect(
        find.descendant(of: methodsRow.first, matching: mapButton),
        findsOneWidget,
      );
      await tester.tap(mapButton);
      await settle(tester);

      expect(dialog, findsOneWidget);
      expect(tester.widget<LocationMapDialog>(dialog).readOnly, isTrue);
      // A sell order's pin in the primary colour, as the reference's `orderType === 1` (review R4).
      expect(tester.widget<LocationMapDialog>(dialog).primary, isTrue);
      expect(
        find.descendant(of: dialog, matching: find.text(l10n.p2pBookViewMap)),
        findsOneWidget,
      );
      expect(find.text(l10n.p2pMapChooseLocation), findsNothing);
      expect(find.text(l10n.p2pMapSave), findsNothing);
      expect(
        find.descendant(
          of: dialog,
          matching: find.text(l10n.p2pTradeMeetingPointApproximate),
        ),
        findsOneWidget,
      );
      expect(find.text(l10n.p2pMakeLocationRandomized), findsNothing);
      // A screen reader hears « F2F location » and the place, as the details write it.
      final semantics = tester.ensureSemantics();
      final node = tester.getSemantics(find.byKey(LocationMapDialog.mapKey));
      expect(node.label, l10n.p2pTradeMeetingPoint);
      expect(node.value, '$latitude, $longitude');
      semantics.dispose();
      expect(pinnedValue(tester), '$latitude, $longitude');

      // A tap away from the place, then a drag of the map: the pin stays where the order is.
      final map = find.byKey(LocationMapDialog.mapKey);
      await tester.tapAt(tester.getCenter(map) + const Offset(80, -60));
      await settle(tester);
      expect(pinnedValue(tester), '$latitude, $longitude');
      await tester.drag(map, const Offset(-120, 90));
      await settle(tester);
      expect(pinnedValue(tester), '$latitude, $longitude');
      expect(find.text(l10n.p2pMapSave), findsNothing);

      // At zoom 6 on the place: once the tiles are on, those of that view, and those only.
      await closeMap(tester);
      await tester.tap(mapButton);
      await settle(tester);
      await acknowledge(tester);
      expect(tiles.asked.map((tile) => tile.z).toSet(), {6});
      expect(tiles.asked.toSet(), opening(tester).toSet());
      await closeMap(tester);

      // A buy order's pin in the secondary colour.
      await tester.pumpWidget(const SizedBox.shrink());
      await show(
        tester,
        await orderOf(tester, role: TradeRole.seller),
        OrderPlaceMap(tiles.open),
      );
      await tester.tap(mapButton);
      await settle(tester);
      expect(tester.widget<LocationMapDialog>(dialog).primary, isFalse);
      await closeMap(tester);
    },
  );

  testWidgets(
    'no tile before « Acknowledged » nor with the switch off, none after the map closed; opened again from the same details as the reference keeps it, and a new page asks the dialog again',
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
      final tiles = FakeMapTiles();
      final order = await orderOf(tester);
      await show(tester, order, OrderPlaceMap(tiles.open));
      await tester.tap(mapButton);
      await settle(tester);
      expect(switchOn(tester), isFalse);
      // Zoomed and dragged, the switch off: nothing asked, no session.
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

      // « Acknowledged »: the tiles come, with no protection from capture taken (the place shown is the coordinator's, already moved).
      await acknowledge(tester);
      expect(switchOn(tester), isTrue);
      expect(tiles.sessions, hasLength(1));
      expect(tiles.asked, isNotEmpty);
      expect(find.text(l10n.p2pMapTilesCredit), findsOneWidget);
      expect(privacy, isEmpty);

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
      // On again, then the map closed: its session closed, nothing asked after.
      await tester.tap(toggle);
      await settle(tester);
      await settleTiles(tester);
      expect(find.text(l10n.p2pMapTilesTitle), findsNothing);
      expect(tiles.sessions, hasLength(2));
      await closeMap(tester);
      expect(tiles.sessions.every((session) => session.closed), isTrue);
      asked = tiles.asked.length;
      await tester.pump(const Duration(seconds: 5));
      await settleTiles(tester);
      expect(tiles.asked, hasLength(asked));

      // Opened again from the same details: on without the dialog, as the reference's dialog stays mounted in its order details, its tiles asked in a new session.
      await tester.tap(mapButton);
      await settle(tester);
      await settleTiles(tester);
      expect(find.text(l10n.p2pMapTilesTitle), findsNothing);
      expect(switchOn(tester), isTrue);
      expect(tiles.sessions, hasLength(3));
      expect(tiles.sessions.last.asked, isNotEmpty);
      await closeMap(tester);
      expect(tiles.sessions.last.closed, isTrue);

      // A new page of the order: off, and the dialog again.
      await tester.pumpWidget(const SizedBox.shrink());
      await show(tester, order, OrderPlaceMap(tiles.open));
      await tester.tap(mapButton);
      await settle(tester);
      expect(switchOn(tester), isFalse);
      expect(tiles.sessions, hasLength(3));
      await tester.tap(toggle);
      await settle(tester);
      expect(find.text(l10n.p2pMapTilesTitle), findsOneWidget);
      await tester.tap(find.text(l10n.p2pMapTilesClose).last);
      await settle(tester);
      expect(tiles.sessions, hasLength(3));
      expect(privacy, isEmpty);
      await closeMap(tester);
    },
  );

  testWidgets(
    'no map button without a place, without « Cash F2F » (`OrderDetails/index.tsx:409`), or without a map given',
    (tester) async {
      final tiles = FakeMapTiles();
      // « Cash F2F » with no place: nothing to show, where the reference would open an empty map.
      await show(
        tester,
        await orderOf(tester, located: false),
        OrderPlaceMap(tiles.open),
      );
      expect(find.text(l10n.p2pTradeMeetingPoint), findsNothing);
      expect(mapButton, findsNothing);
      // A place, but paid online: no place shown, no button, as the reference.
      await show(
        tester,
        await orderOf(tester, method: 'Revolut Instant SEPA'),
        OrderPlaceMap(tiles.open),
      );
      expect(find.text(l10n.p2pTradeMeetingPoint), findsNothing);
      expect(mapButton, findsNothing);
      // No map given: the place as numbers only.
      await show(tester, await orderOf(tester), null);
      expect(find.text(l10n.p2pTradeMeetingPoint), findsOneWidget);
      expect(find.text('$latitude, $longitude'), findsOneWidget);
      expect(mapButton, findsNothing);
      expect(tiles.sessions, isEmpty);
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
        final tiles = FakeMapTiles(
          answer: (tile) => switch (count++ % 3) {
            0 => MapTileImage(testTilePng(tile)),
            1 => const MapTileFailed(),
            _ => const MapTileRefused(),
          },
        );
        await show(tester, await orderOf(tester), OrderPlaceMap(tiles.open));
        await tester.tap(mapButton);
        await settle(tester);
        await acknowledge(tester);
        await tester.drag(
          find.byKey(LocationMapDialog.mapKey),
          const Offset(-150, 80),
        );
        await settleTiles(tester);
        expect(tiles.asked, isNotEmpty);
        await closeMap(tester);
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
