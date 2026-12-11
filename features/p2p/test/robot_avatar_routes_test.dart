import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:p2p/p2p.dart';
import 'package:p2p/src/p2p_router.dart';
import 'package:p2p/src/ui/create_order_screen.dart';
import 'package:p2p/src/ui/found_order_screen.dart';
import 'package:p2p/src/ui/order_details_screen.dart';
import 'package:p2p/src/ui/p2p_tab_screen.dart';
import 'package:p2p/src/ui/trade/trade_screen.dart';
import 'package:p2p/src/ui/unlisted_order_screen.dart';
import 'package:p2p/src/ui/widgets/robot_avatar.dart';
import 'package:p2p/testing.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/fakes.dart';
import 'support/harness.dart';
import 'support/robot_avatars.dart';
import 'support/trade_screens.dart';

const _privacyChannel = MethodChannel('com.flutterplaza.no_screenshot_methods');

/// Each page of the P2P tab is a route of its own, and each is lent the feature's avatars by the router (#22, review of the pull request): without them every robot would keep the provisional face, and no screen test, whose port draws nothing, would see it.
void main() {
  late GetIt locator;
  late StreamController<P2pTorState> tor;
  late RecordingAvatars port;

  setUp(() {
    // The pages of a trade and of an order found or protected need the Garage's vault, kept in a fake secure storage, and the protection from screen capture, answered here.
    FakeSecureStoragePlatform().install();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_privacyChannel, (call) async => true);
    locator = GetIt.asNewInstance();
    tor = StreamController<P2pTorState>.broadcast();
    port = RecordingAvatars();
    setUpP2pForTesting(
      locator,
      transport: FakeTransport(
        books: {
          'temple': [bookOrder(id: 48213, makerSeed: 7)],
        },
      ),
      torStates: () => tor.stream,
      clock: () => testNow,
      garageKeys: Secrets(scratchDirectory: () async => '.').garageKeys(),
      avatars: port,
    );
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_privacyChannel, null);
    await tor.close();
    await locator.reset();
  });

  Coordinator temple() =>
      Federation.robosats.byAlias('temple') ?? (throw StateError('temple'));

  testWidgets('the tab and every page it opens are lent the feature\'s avatars', (
    tester,
  ) async {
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
    await tester.pumpWidget(routerHarness(router));
    await settle(tester);
    tor.add(P2pTorState.ready);
    await settle(tester);
    final images = locator<RobotAvatarImages>();

    // The tab: the book's row draws its maker, through the port, from the maker's hash id.
    expect(lentTo(tester, find.byType(P2pTabScreen)), same(images));
    final row = find.byType(RobotAvatar).first;
    expect(lentTo(tester, row), same(images));
    expect(tester.widget<RobotAvatar>(row).seed, hashId(7));
    expect(port.asked, contains((hashId(7), RobotAvatarResolution.large)));

    // An order's page, opened from the book.
    await tester.tap(find.text('100 EUR', findRichText: true).first);
    await settle(tester);
    expect(lentTo(tester, find.byType(OrderDetailsScreen)), same(images));
    expect(seedsUnder(tester, find.byType(OrderDetailsScreen)), [hashId(7)]);
    router.pop();
    await settle(tester);

    final record = TradeScreenStatuses.record;
    for (final (name, extra, page) in <(String, Object, Type)>[
      (
        P2pRouter.unlistedOrderName,
        P2pUnlistedOrderRouteArgs(temple(), 48213, RobosatsNetwork.mainnet),
        UnlistedOrderScreen,
      ),
      (P2pRouter.tradeName, P2pTradeRouteArgs(record), TradeScreen),
      (
        P2pRouter.foundOrderName,
        P2pFoundOrderRouteArgs(record.robot, temple(), 48213),
        FoundOrderScreen,
      ),
      (
        P2pRouter.createName,
        P2pCreateRouteArgs(
          RobosatsNetwork.mainnet,
          currency:
              RobosatsCurrency.fromCode('EUR') ?? (throw StateError('EUR')),
        ),
        CreateOrderScreen,
      ),
    ]) {
      unawaited(router.pushNamed(name, extra: extra));
      await settle(tester);
      expect(find.byType(page), findsOneWidget, reason: name);
      expect(lentTo(tester, find.byType(page)), same(images), reason: name);
      router.pop();
      await settle(tester);
    }

    await tester.pumpWidget(const SizedBox());
    // The vault's reads of the pages opened, of slots left empty here, settle on timers of their own, with their full budget.
    for (var i = 0; i < 24; i++) {
      await tester.pump(const Duration(seconds: 5));
    }
  });
}
