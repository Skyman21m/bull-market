import 'dart:async';

import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';
import 'package:robosats/robosats.dart';

import '../../../generated/l10n/p2p_localizations.dart';
import '../../domain/taker_estimate.dart';
import '../../presentation/p2p_formats.dart';
import '../location_map_dialog.dart' show OrderPlaceMap, meetingPointText;
import '../widgets/offer_row.dart';
import '../widgets/order_detail_row.dart';
import '../widgets/reversible_payments_dialog.dart';

/// The « Order » tab of the trade screen: the order as its coordinator describes it to the trade's robot, as the official client's order details on the order page (`components/OrderDetails/index.tsx` at commit ff1998c), read from the last read of the trade, nothing asked for it.
///
/// The maker's description and the order's place follow the payment methods, as the reference's order details show them to a participant (`components/OrderDetails/index.tsx:409-433`: the description when it is not empty, the place for an order whose method holds « Cash F2F »), the coordinator giving both to a participant at every read (`api/views.py:280`, `:320-321`), from the take's own answer on (`:248-252`; #245): the description as plain text, cleaned and bounded as on the order's page (`OrderDescriptionRow`), and « F2F location » with the point as numbers and, under the details, the reference's line that it is approximate (`:286-294`, `:411`). For a password-protected order this is where the user first sees them, hidden before the take (`:294-298`).
///
/// The order's place also opens its map, read-only (#262, [placeMap]): the reference's map button in the row of the payment methods, under the tooltip « F2F location », before the warning (`:409-421`), for an order whose method holds « Cash F2F » (`:409`) and that has a place, where the reference shows the button for « Cash F2F » alone and opens an empty map without a place.
///
/// Host and number, the coordinator's fees, then « Order Details »: the amount (the amount taken once there is one), what this robot sends and receives (the sats once the coordinator gives them, `invoice_amount` or `trade_satoshis` for a buyer, `trade_satoshis` or `escrow_satoshis` for a seller, and until then the reference's estimate with the coordinator's fee of this robot's side, the taker's or, for an order made here, the maker's, `TakerEstimate.ofTrade` or `ofTradeAsSeller`), the payment methods, the price and premium, then, while the order's status expires (`:494`: not 4, 5, 12 to 18), « Expires in » with the countdown (orange under a quarter of the time, red under a tenth, bold under a quarter), « Deposit » and the bar of the time left; then the maker with how recently its coordinator saw it, as the order details of the book show them (`OrderFeeRow`, `OrderMakerRow`).
class TradeOrderDetails extends StatelessWidget {
  final CoordinatorOrder order;
  final DateTime now;

  /// What the coordinator says about itself, `null` until it answers: the fee row stays empty and the estimate counts no fee, as the reference does without its info.
  final CoordinatorInfo? info;

  /// Opens the dialog of the coordinator, as a tap on the host does in the official client.
  final VoidCallback? onOpenCoordinator;

  /// Whether the sats this robot sends or receives may be read from an invoice of the answer (the escrow's, when the coordinator gives no `trade_satoshis`); `false` on the read-only sheet of a found order (#354), which never reads anything of an invoice, and falls back on the reference's estimate.
  final bool readsInvoices;

  /// The read-only map of the order's place, held by the page that shows these details (#262); `null`, no map button, the place as numbers only.
  final OrderPlaceMap? placeMap;

  const TradeOrderDetails({
    super.key,
    required this.order,
    required this.now,
    this.info,
    this.onOpenCoordinator,
    this.readsInvoices = true,
    this.placeMap,
  });

  /// The statuses whose order shows no countdown (`components/OrderDetails/index.tsx:494`).
  static const _noCountdown = {4, 5, 12, 13, 14, 15, 16, 17, 18};

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final l10n = P2pLocalizations.of(context);
    final formats = P2pFormats.of(context);
    final code = order.currency.code;
    final taken = order.takenAmount;
    final amount = order.currency.isBitcoin
        ? l10n.p2pAmountSats(
            taken == null
                ? formats.btcAmountInSats(order.amount)
                : formats.sats((taken.value * 100000000).round()),
          )
        : '${taken == null ? formats.orderAmount(order.amount) : formats.amount(taken)} $code';
    // The taker of a buy order sells (#96), the maker of a buy order buys (#182): the seller sends the sats and receives the fiat (`isBuyer`, `components/OrderDetails/index.tsx:193`, `:237-265`).
    final seller = order.isMaker
        ? order.type == OrderType.sell
        : order.type == OrderType.buy;
    final given = seller
        ? order.tradeSatoshis ??
              (readsInvoices ? order.escrowInvoice?.satoshis : null)
        : order.payoutInvoiceAmount ?? order.tradeSatoshis;
    // The fee of this robot's side: the maker's for a maker (`tradeFee`, `components/OrderDetails/index.tsx:194-196`, #182).
    final fee = (order.isMaker ? info?.makerFee : info?.takerFee) ?? 0;
    final estimate = given != null
        ? null
        : seller
        ? TakerEstimate.ofTradeAsSeller(order, takerFee: fee)
        : TakerEstimate.ofTrade(order, takerFee: fee);
    final sats = given != null
        ? formats.sats(given.value.toInt())
        : estimate != null
        ? formats.estimate(estimate)
        : null;
    final methods = order.paymentMethods.text;
    // The description and the place, as the reference shows them to a participant (#245).
    final description = switch (order.description) {
      final words? when words.trim().isNotEmpty => words,
      _ => null,
    };
    final location = order.paymentMethods.text.contains('Cash F2F')
        ? order.location
        : null;
    final placeMap = this.placeMap;
    final fiat = OrderSentence.split(
      seller
          ? l10n.p2pOrderYouReceiveVia(methods, OrderSentence.mark)
          : l10n.p2pOrderYouSendVia(methods, OrderSentence.mark),
      amount,
    );
    final bitcoin = sats == null
        ? null
        : OrderSentence.split(
            seller
                ? l10n.p2pOrderYouSendLightning(OrderSentence.mark)
                : l10n.p2pOrderYouReceiveSats(OrderSentence.mark),
            sats,
          );
    // What is sent first, then what is received, as the reference lists them.
    final (send, receive) = seller ? (bitcoin, fiat) : (fiat, bitcoin);
    final price = order.priceNow;
    final premium = order.premiumNow ?? order.premium;
    final explicit = order.explicitSatoshis;
    final (priceLabel, priceValue) = price != null && premium != null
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
        : premium != null
        ? (l10n.p2pOrderPremiumOverMarket, formats.premiumOverMarket(premium))
        : (null, null);
    final total = order.stepDuration;
    final left = order.expiresAt.difference(now);
    final share = total.inMilliseconds <= 0 || left.isNegative
        ? 0.0
        : (left.inMilliseconds / total.inMilliseconds).clamp(0.0, 1.0);
    final countdown = !_noCountdown.contains(order.status.wire);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        OrderHostRow(
          coordinator: order.coordinator,
          orderId: order.id,
          onTap: onOpenCoordinator,
        ),
        const Gap(BullSpacing.sm),
        OrderFeeRow(info: info),
        const Gap(BullSpacing.sm),
        Text(
          l10n.p2pOrderDetailsDivider,
          style: text.labelLarge?.copyWith(color: colors.textMuted),
        ),
        const Gap(BullSpacing.xs),
        BullDetailsTable(
          items: [
            OrderDetailRow(
              taken == null && order.amount is RangeOrderAmount
                  ? l10n.p2pOrderAmountRange
                  : l10n.p2pBookColumnAmount,
              amount,
            ),
            if (send != null) OrderDetailRow(send.label, send.value),
            if (receive != null) OrderDetailRow(receive.label, receive.value),
            OrderDetailRow(
              order.currency.isBitcoin
                  ? l10n.p2pOrderSwapDestination
                  : l10n.p2pOrderAcceptedMethods,
              OfferRow.paymentMethodsLine(order.paymentMethods, l10n),
              warning: order.paymentMethods.hasReversible
                  ? () => ReversiblePaymentsDialog.show(
                      context,
                      order.paymentMethods,
                    )
                  : null,
              map: location != null && placeMap != null
                  ? () => unawaited(
                      placeMap.show(context, location, type: order.type),
                    )
                  : null,
            ),
            if (description != null) OrderDescriptionRow(description),
            if (location != null)
              OrderDetailRow(
                l10n.p2pTradeMeetingPoint,
                meetingPointText(location.latitude, location.longitude),
              ),
            if (priceLabel != null && priceValue != null)
              OrderDetailRow(priceLabel, priceValue),
            if (countdown) ...[
              OrderDetailRow(
                l10n.p2pOrderExpiresIn,
                left.isNegative
                    ? l10n.p2pOrderExpired
                    : formats.countdown(left),
                color: share < 0.10
                    ? colors.error
                    : share < 0.25
                    ? colors.warning
                    : null,
                bold: share < 0.25,
              ),
              Column(
                children: [
                  OrderDetailRow(
                    l10n.p2pOrderDeposit,
                    formats.depositTime(order.escrowDuration),
                  ),
                  const Gap(BullSpacing.sm),
                  // The bar repeats the countdown above it: a screen reader reads the countdown, not the bar.
                  ExcludeSemantics(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(BullRadius.xxs),
                      child: LinearProgressIndicator(
                        value: share,
                        minHeight: 4,
                        color: share < 0.25 ? colors.secondary : colors.primary,
                        backgroundColor: colors.surfaceContainer,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
        if (location != null) ...[
          const Gap(BullSpacing.xs),
          Text(
            l10n.p2pTradeMeetingPointApproximate,
            style: text.bodyMedium?.copyWith(color: colors.textMuted),
          ),
        ],
        const Gap(BullSpacing.md),
        OrderMakerRow(maker: order.maker, activity: order.makerActivity),
      ],
    );
  }
}
