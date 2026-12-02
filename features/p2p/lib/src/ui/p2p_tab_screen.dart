import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';

import '../../generated/l10n/p2p_localizations.dart';
import '../domain/map_tiles.dart';
import '../domain/p2p_shuffle.dart';
import '../domain/tor_wait.dart';
import '../domain/trade/active_trade.dart';
import '../domain/trade_record.dart';
import '../presentation/active_trades_cubit.dart';
import '../presentation/book_cubit.dart';
import '../presentation/book_state.dart';
import '../presentation/coordinator_details_cubit.dart';
import 'bond_waiting_card.dart';
import 'book_view.dart';
import 'tor_wait_view.dart';
import 'widgets/testnet_banner.dart';

/// The destinations of the P2P tab that can be shown: « Create » opens a page of its own (#182).
enum P2pDestination { offers, garage }

/// The P2P tab: « Offers », « Create » and « Garage » at the top, as the official client's bottom bar, then the destination chosen.
///
/// « Offers » is the wait for Tor, then the book; « Create » opens the create form ([onCreate], #182), disabled where the feature cannot make an order; « Garage » is [garage], which needs no network and so is there while Tor connects.
/// Without [garage], when the feature was set up without the vault's handle, « Garage » is disabled.
/// With an active trade on the network ([onOpenTrades] set), the middle entry is « Order » instead of « Create », as the middle button of the official client's phone bar becomes the order of the robot that has one (`basic/NavBar/AppBar/index.tsx:54-73`): it opens the trade, and is not a destination of its own.
/// Under the entries of « Offers », while a trade taken here waits for its bond ([activeTrades]), a red card says so and opens it ([BondWaitingCard], #346); it moves the book down, never covers it, and takes at most half the room under the entries.
class P2pTabScreen extends StatelessWidget {
  final DateTime Function() now;

  /// The order of the phrases of the Tor wait.
  final P2pShuffle shuffle;
  final ValueChanged<PublicOrder> onOpenOrder;

  /// Opens the page of an order the books do not list, for its robot to read (#245); `null` when the feature holds no robot.
  final void Function(Coordinator coordinator, int orderId)? onOpenProtected;

  /// The cubit of the dialog of a coordinator, which a tap on its image above the book opens.
  final CoordinatorDetailsCubit Function(CoordinatorDetailsRequest request)
  coordinatorDetails;
  final P2pDestination destination;
  final ValueChanged<P2pDestination> onDestination;
  final WidgetBuilder? garage;

  /// Opens the active trade, or the list of them: set while the network has one.
  final VoidCallback? onOpenTrades;

  /// The active trades of the network, for the card of a bond that waits ([BondWaitingCard], #346): `null` while they are read, when they cannot be read, or where the feature holds no trade, and then no card.
  final ActiveTradesListed? activeTrades;

  /// The bond a trade waits for, as its trade screen's title writes it, when this run of the app holds it: the title of the card of a bond that waits.
  final Sats? Function(ActiveTrade trade)? takerBondOf;

  /// Opens one trade, as « Order » opens it: the tap on the card of a bond that waits.
  final ValueChanged<TradeRecord>? onOpenTrade;

  /// Opens the create form (#182): set where the feature can make an order and the network has no active trade nor pending make (« Create order » is then in the list « Order » opens).
  final VoidCallback? onCreate;

  /// Whether a tap on an order of the book awaits the read of the active trades (at most 10 s, #182): a bar shows it under the entries (#207).
  final bool waitingForTrades;

  /// Opens the tiles of the book's map, once its « Show tiles » is on and its dialog acknowledged (#246).
  final MapTileSession Function() openTiles;

  /// The bar of [waitingForTrades].
  static const waitingForTradesKey = ValueKey('p2p-waiting-for-trades');

  const P2pTabScreen({
    super.key,
    required this.now,
    required this.shuffle,
    required this.onOpenOrder,
    required this.coordinatorDetails,
    required this.openTiles,
    required this.destination,
    required this.onDestination,
    required this.garage,
    this.onOpenTrades,
    this.activeTrades,
    this.takerBondOf,
    this.onOpenTrade,
    this.onCreate,
    this.waitingForTrades = false,
    this.onOpenProtected,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final l10n = P2pLocalizations.of(context);
    final network = context.select((BookCubit cubit) => cubit.state.network);
    final garage = this.garage;
    final showsGarage = destination == P2pDestination.garage && garage != null;
    final activeTrades = this.activeTrades;
    final onOpenTrade = this.onOpenTrade;
    return Material(
      color: colors.background,
      child: SafeArea(
        bottom: false,
        child: Column(
          children: [
            if (network == RobosatsNetwork.testnet) const TestnetBanner(),
            const Gap(BullSpacing.xs),
            BullTopBar(title: l10n.p2pTabLabel),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: BullSpacing.md),
              child: _Entries(
                showsGarage: showsGarage,
                hasGarage: garage != null,
                onDestination: onDestination,
                onOpenOrder: onOpenTrades,
                onCreate: onCreate,
              ),
            ),
            // Under the entries: a bond that waits (#346), then the destination; the card moves the book down, and never takes more than half the room, a large text scrolling inside it, so that the book stays usable under it.
            Expanded(
              child: LayoutBuilder(
                builder: (context, room) => Column(
                  children: [
                    if (!showsGarage &&
                        activeTrades != null &&
                        onOpenTrade != null)
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxHeight: room.maxHeight / 2,
                        ),
                        child: BondWaitingCard(
                          activeTrades: activeTrades,
                          now: now,
                          onOpen: onOpenTrade,
                          takerBondOf: takerBondOf,
                        ),
                      ),
                    // The gap under the entries, which shows the wait of a tap on an order for the active trades' read (#207).
                    SizedBox(
                      height: BullSpacing.sm,
                      child: waitingForTrades
                          ? Center(
                              child: LinearProgressIndicator(
                                key: waitingForTradesKey,
                                color: colors.primary,
                              ),
                            )
                          : null,
                    ),
                    Expanded(
                      child: showsGarage
                          ? garage(context)
                          : BlocBuilder<BookCubit, BookState>(
                              buildWhen: (previous, current) =>
                                  previous.tor != current.tor ||
                                  previous.torPercent != current.torPercent,
                              builder: (context, state) => switch (state.tor) {
                                TorWait.ready => BookView(
                                  now: now,
                                  onOpenOrder: onOpenOrder,
                                  onOpenProtected: onOpenProtected,
                                  coordinatorDetails: coordinatorDetails,
                                  openTiles: openTiles,
                                  onOpenGarage: garage == null
                                      ? null
                                      : () => onDestination(
                                          P2pDestination.garage,
                                        ),
                                ),
                                final tor => TorWaitView(
                                  tor: tor,
                                  percent: state.torPercent,
                                  shuffle: shuffle,
                                  onRetry: context.read<BookCubit>().retryTor,
                                ),
                              },
                            ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The entries at the top of the tab; « Order », which opens a page rather than showing a destination, puts the bar back on the destination shown once chosen.
class _Entries extends StatefulWidget {
  final bool showsGarage;
  final bool hasGarage;
  final ValueChanged<P2pDestination> onDestination;
  final VoidCallback? onOpenOrder;
  final VoidCallback? onCreate;

  const _Entries({
    required this.showsGarage,
    required this.hasGarage,
    required this.onDestination,
    required this.onOpenOrder,
    required this.onCreate,
  });

  @override
  State<_Entries> createState() => _EntriesState();
}

class _EntriesState extends State<_Entries> {
  /// How many times « Order » or « Create » was chosen, the key that puts the bar back on the destination shown.
  int _orders = 0;

  @override
  Widget build(BuildContext context) {
    final l10n = P2pLocalizations.of(context);
    final onOpenOrder = widget.onOpenOrder;
    final onCreate = widget.onCreate;
    final middle = onOpenOrder == null ? l10n.p2pNavCreate : l10n.p2pNavOrder;
    return BullSegmented(
      key: ValueKey(_orders),
      items: {l10n.p2pNavOffers, middle, l10n.p2pNavGarage},
      initialValue: widget.showsGarage ? l10n.p2pNavGarage : l10n.p2pNavOffers,
      disabledItems: {
        if (onOpenOrder == null && onCreate == null) l10n.p2pNavCreate,
        if (!widget.hasGarage) l10n.p2pNavGarage,
      },
      onSelected: (item) {
        if (item == l10n.p2pNavOffers) {
          widget.onDestination(P2pDestination.offers);
        } else if (item == l10n.p2pNavGarage) {
          widget.onDestination(P2pDestination.garage);
        } else if (onOpenOrder != null && item == l10n.p2pNavOrder) {
          setState(() => _orders++);
          onOpenOrder();
        } else if (onCreate != null && item == l10n.p2pNavCreate) {
          setState(() => _orders++);
          onCreate();
        }
      },
    );
  }
}
