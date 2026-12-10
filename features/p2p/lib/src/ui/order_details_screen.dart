import 'dart:async';

import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:primitives/primitives.dart' show Sats;
import 'package:robosats/robosats.dart';

import '../../generated/l10n/p2p_localizations.dart';
import '../domain/map_tiles.dart';
import '../domain/taker_estimate.dart';
import '../presentation/coordinator_details_cubit.dart';
import '../presentation/order_details_cubit.dart';
import '../presentation/p2p_formats.dart';
import 'coordinator_details_dialog.dart';
import 'location_map_dialog.dart' show OrderPlaceMap, meetingPointText;
import 'take_order_section.dart';
import 'widgets/offer_row.dart';
import 'widgets/order_detail_row.dart';
import 'widgets/reversible_payments_dialog.dart';
import 'widgets/testnet_banner.dart';

/// The details of a public order, in the order of the official client: host and number, fees, then the order details, the maker and « Take Order ».
///
/// The host opens the dialog of its coordinator, as in the official client.
/// The place of a face-to-face order opens its map, read-only, as the details of a taken order do (#395, [openTiles]): the reference's order details show the same map button before the take (`components/OrderDetails/index.tsx:409-421`, commit babf62e).
/// « Take Order » is [TakeOrderSection] (#88): with [canTake], a `TakeOrderCubit` above this screen takes the order, and [onTaken] opens its trade; what the robot that takes it read is shown in a dialog over this page when there is something to read (`TakeReadDialog`, #319), the order details staying the book's.
class OrderDetailsScreen extends StatefulWidget {
  final DateTime Function() now;

  /// Builds the cubit of the coordinator dialog.
  final CoordinatorDetailsCubit Function(CoordinatorDetailsRequest request)
  coordinatorDetails;

  /// Whether a `TakeOrderCubit` is above this screen: the feature holds robots only when it was set up with the vault's handle.
  final bool canTake;

  /// Whether the records of this device's trades could not be read when the page was opened (#182, security review R3): the order may be one this device made, so « Take Order » is not offered and one line says why (#207).
  final bool recordsUnreadable;

  /// Opens the Garage from « You do not have a Garage Key », when the tab has one.
  final VoidCallback? onOpenGarage;

  /// Opens the trade a take started: always given by the route, which [canTake] needs.
  final OnTaken? onTaken;

  /// Opens the tiles of the read-only map of the order's place (#395), once its « Show tiles » is on and acknowledged; `null`, no map button, the place as numbers only.
  final MapTileSession Function()? openTiles;

  const OrderDetailsScreen({
    super.key,
    required this.now,
    required this.coordinatorDetails,
    this.canTake = false,
    this.recordsUnreadable = false,
    this.onOpenGarage,
    this.onTaken,
    this.openTiles,
  });

  @override
  State<OrderDetailsScreen> createState() => _OrderDetailsScreenState();
}

class _OrderDetailsScreenState extends State<OrderDetailsScreen> {
  late DateTime _now;

  /// Moves the countdown on, every second as in the official client.
  Timer? _ticker;

  /// The map of the order's place (#395) and its « Show tiles », for the page's life, as the reference's order details stay mounted in its order page (`basic/OrderPage/index.tsx:263`, `:249-250` once taken): opened again from the same page, on without the dialog; a page newly opened, off and the dialog again.
  late final OrderPlaceMap? _placeMap = switch (widget.openTiles) {
    final open? => OrderPlaceMap(open),
    null => null,
  };

  @override
  void initState() {
    super.initState();
    _now = widget.now();
    _ticker = Timer.periodic(
      const Duration(seconds: 1),
      (_) => setState(() => _now = widget.now()),
    );
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final l10n = P2pLocalizations.of(context);
    final state = context.watch<OrderDetailsCubit>().state;
    final order = state.order;
    return Material(
      color: colors.background,
      child: SafeArea(
        bottom: false,
        child: Column(
          children: [
            if (state.network == RobosatsNetwork.testnet) const TestnetBanner(),
            const Gap(BullSpacing.xs),
            BullTopBar(
              title: l10n.p2pNavOrder,
              onBack: () {
                if (context.canPop()) context.pop();
              },
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.all(BullSpacing.md),
                children: [
                  OrderHostRow(
                    coordinator: order.coordinator,
                    orderId: order.id,
                    // The fees the page already read are shown at once in the dialog, which asks the coordinator only when the page has none.
                    onTap: () => CoordinatorDetailsDialog.show(
                      context,
                      () => widget.coordinatorDetails(
                        CoordinatorDetailsRequest(
                          order.coordinator,
                          state.network,
                          known: context.read<OrderDetailsCubit>().state.info,
                        ),
                      ),
                    ),
                  ),
                  const Gap(BullSpacing.sm),
                  OrderFeeRow(info: state.info),
                  const Gap(BullSpacing.sm),
                  PublicOrderDetailsCard(
                    order: order,
                    estimate: state.estimate,
                    now: _now,
                    placeMap: _placeMap,
                  ),
                  const Gap(BullSpacing.md),
                  OrderMakerRow(
                    maker: order.maker,
                    activity: order.makerActivity,
                  ),
                  const Gap(BullSpacing.md),
                  // The records unread, the order may be this device's: why « Take Order » is not there, rather than « You do not have a Garage Key » at its press (#207).
                  if (widget.recordsUnreadable)
                    Semantics(
                      container: true,
                      liveRegion: true,
                      child: Text(
                        l10n.p2pOrderRecordsUnreadable,
                        textAlign: TextAlign.center,
                        style: Theme.of(
                          context,
                        ).textTheme.bodyMedium?.copyWith(color: colors.warning),
                      ),
                    )
                  else
                    TakeOrderSection(
                      order: order,
                      takerFee: state.info?.takerFee ?? 0,
                      shownTakerFee: state.info?.takerFee,
                      canTake: widget.canTake,
                      onOpenGarage: widget.onOpenGarage,
                      onTaken: widget.onTaken ?? (_, {freshRobot}) {},
                      now: widget.now,
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// « Order Details » of an order of the book: the amount, what the taker sends and receives, the payment methods, price and premium, expiry and deposit time; also the trade screen's for an order public again, so that what it shows and what « Take Order » takes are the same order.
///
/// It shows the order as the book listed it, before and during a take: what the robot that takes it reads otherwise, and the maker's description, are shown in a dialog before the take (`TakeReadDialog`, #319).
///
/// The place of a face-to-face order is shown as the details of a taken order show it (#262, `TradeOrderDetails`): « F2F location » with the point as numbers under the payment methods, under the details the line that the place is approximate, which in the reference is the message of its map dialog (`message`, `components/OrderDetails/index.tsx:292-294`) and is placed here under the details as #245 and #262 place it on a taken order's (a deviation already admitted there), and the reference's map button in the row of the payment methods (`components/OrderDetails/index.tsx:409-421`, commit babf62e), for an order whose method holds « Cash F2F » (`:409`) and that has a place (#395).
/// The reference shows it before the take from its robot's read of the order (`basic/OrderPage/index.tsx:75-96`), which carries the very place the book lists and the take's answers repeat: the coordinator stores it once, at the make, and gives it from the same field to all three (`api/views.py:195-196` at the make; `ListOrderSerializer`, `:247` and `:805`; `:320-321` for a participant); a protected order is in no book and its read hides the place until the take (`:788-789`, `:294-298`).
class PublicOrderDetailsCard extends StatelessWidget {
  final PublicOrder order;

  /// The sats a taker would trade ([TakerEstimate.of]), `null` when the order gives none.
  final TakerEstimate? estimate;
  final DateTime now;

  /// The read-only map of the order's place, held by the page that shows these details (#395); `null`, no map button, the place as numbers only.
  final OrderPlaceMap? placeMap;

  const PublicOrderDetailsCard({
    super.key,
    required this.order,
    required this.estimate,
    required this.now,
    this.placeMap,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final l10n = P2pLocalizations.of(context);
    final formats = P2pFormats.of(context);
    final code = order.currency.code;
    // A swap order is given in BTC, which the official client writes in sats.
    final amount = order.currency.isBitcoin
        ? l10n.p2pAmountSats(formats.btcAmountInSats(order.amount))
        : '${formats.orderAmount(order.amount)} $code';
    final shown = _Figures.ofBook(order, estimate, l10n, formats);
    final paymentMethods = order.paymentMethods;
    final methods = paymentMethods.text;
    // The place, for a face-to-face order only, as on the details of a taken order (#262, #395).
    final location = methods.contains('Cash F2F') ? order.location : null;
    final placeMap = this.placeMap;
    final (send, receive) = switch (order.type) {
      // The taker of a sell order buys bitcoin: pays fiat, receives sats.
      OrderType.sell => (
        OrderSentence.split(
          l10n.p2pOrderYouSendVia(methods, OrderSentence.mark),
          amount,
        ),
        OrderSentence.split(
          l10n.p2pOrderYouReceiveSats(OrderSentence.mark),
          shown.sats,
        ),
      ),
      OrderType.buy => (
        OrderSentence.split(
          l10n.p2pOrderYouSendLightning(OrderSentence.mark),
          shown.sats,
        ),
        OrderSentence.split(
          l10n.p2pOrderYouReceiveVia(methods, OrderSentence.mark),
          amount,
        ),
      ),
    };
    final total = shown.expiresAt.difference(order.createdAt);
    final left = shown.expiresAt.difference(now);
    final share = total.inMilliseconds <= 0 || left.isNegative
        ? 0.0
        : (left.inMilliseconds / total.inMilliseconds).clamp(0.0, 1.0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.p2pOrderDetailsDivider,
          style: text.labelLarge?.copyWith(color: colors.textMuted),
        ),
        const Gap(BullSpacing.xs),
        BullDetailsTable(
          items: [
            OrderDetailRow(
              order.amount is RangeOrderAmount
                  ? l10n.p2pOrderAmountRange
                  : l10n.p2pBookColumnAmount,
              amount,
            ),
            OrderDetailRow(send.label, send.value),
            OrderDetailRow(receive.label, receive.value),
            OrderDetailRow(
              order.currency.isBitcoin
                  ? l10n.p2pOrderSwapDestination
                  : l10n.p2pOrderAcceptedMethods,
              OfferRow.paymentMethodsLine(paymentMethods, l10n),
              warning: paymentMethods.hasReversible
                  ? () => ReversiblePaymentsDialog.show(context, paymentMethods)
                  : null,
              map: location != null && placeMap != null
                  ? () => unawaited(
                      placeMap.show(context, location, type: order.type),
                    )
                  : null,
            ),
            if (location != null)
              OrderDetailRow(
                l10n.p2pTradeMeetingPoint,
                meetingPointText(location.latitude, location.longitude),
              ),
            OrderDetailRow(shown.priceLabel, shown.priceValue),
            OrderDetailRow(
              l10n.p2pOrderExpiresIn,
              left.isNegative ? l10n.p2pOrderExpired : formats.countdown(left),
              color: share < 0.10
                  ? colors.error
                  : share < 0.25
                  ? colors.warning
                  : null,
              bold: share < 0.25,
            ),
            // The time left closes the card, under its last row, as in the official client.
            Column(
              children: [
                OrderDetailRow(l10n.p2pOrderDeposit, shown.deposit),
                const Gap(BullSpacing.sm),
                ClipRRect(
                  borderRadius: BorderRadius.circular(BullRadius.xxs),
                  child: LinearProgressIndicator(
                    value: share,
                    minHeight: 4,
                    color: colors.primary,
                    backgroundColor: colors.surfaceContainer,
                  ),
                ),
              ],
            ),
          ],
        ),
        // The line that the place is approximate: in the reference, the message of its map dialog (`message`, `:292-294`); placed under the details as #245 and #262 place it on a taken order's.
        if (location != null) ...[
          const Gap(BullSpacing.xs),
          Text(
            l10n.p2pTradeMeetingPointApproximate,
            style: text.bodyMedium?.copyWith(color: colors.textMuted),
          ),
        ],
      ],
    );
  }
}

/// The values the order details show of the book's order, as text.
final class _Figures {
  final String sats;
  final String priceLabel;
  final String priceValue;
  final DateTime expiresAt;
  final String deposit;

  const _Figures({
    required this.sats,
    required this.priceLabel,
    required this.priceValue,
    required this.expiresAt,
    required this.deposit,
  });

  static (String, String) _price(
    double? price,
    Premium premium,
    Sats? explicit,
    String code,
    P2pLocalizations l10n,
    P2pFormats formats,
  ) => price != null
      ? (
          l10n.p2pOrderPriceAndPremium,
          // « USD/BTC » never cut at its slash (follow-ups of #270).
          P2pFormats.rateUnitWhole(
            l10n.p2pOrderPriceAndPremiumValue(
              formats.price(price),
              code,
              formats.premiumNumber(premium),
            ),
          ),
        )
      : explicit != null
      ? (l10n.p2pOrderAmountOfSatoshis, formats.sats(explicit.value.toInt()))
      : (l10n.p2pOrderPremiumOverMarket, formats.premiumOverMarket(premium));

  static _Figures ofBook(
    PublicOrder order,
    TakerEstimate? estimate,
    P2pLocalizations l10n,
    P2pFormats formats,
  ) {
    final (label, value) = _price(
      order.price,
      order.premium,
      order.explicitSatoshis,
      order.currency.code,
      l10n,
      formats,
    );
    return _Figures(
      sats: estimate == null ? '-' : formats.estimate(estimate),
      priceLabel: label,
      priceValue: value,
      expiresAt: order.expiresAt,
      deposit: formats.depositTime(order.escrowDuration),
    );
  }
}
