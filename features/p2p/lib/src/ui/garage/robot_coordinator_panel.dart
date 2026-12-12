import 'dart:async';

import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:robosats/robosats.dart';

import '../../../generated/l10n/p2p_localizations.dart';
import '../../domain/p2p_failure.dart';
import '../../domain/robot_on_coordinator_face.dart';
import '../../domain/tor_wait.dart';
import '../../presentation/book_cubit.dart';
import '../../presentation/book_state.dart';
import '../../presentation/coordinator_details_cubit.dart';
import '../../presentation/coordinator_text.dart';
import '../../presentation/p2p_failure_l10n.dart';
import '../../presentation/p2p_formats.dart';
import '../../presentation/robot_coordinator_cubit.dart';
import '../../presentation/robot_coordinator_state.dart';
import '../coordinator_details_dialog.dart';
import '../widgets/big_button.dart';
import '../widgets/coordinator_avatar.dart';
import '../widgets/trade_button.dart';
import '../widgets/two_line_alert.dart';
import '../widgets/word_fit_text.dart';
import 'robot_history_dialog.dart';
import 'select_host_sheet.dart';
import 'send_robot_dialog.dart';

/// « Coordinator that knows your robot: », under the robot navigator of the Garage profile: the coordinator of the robot shown, and what it says of the robot.
///
/// The official client shows « Coordinators that know your robot: » in its profile dialog, one line per coordinator, since it sends every robot to all of them (`components/Dialogs/Profile.tsx` and `components/RobotInfo/index.tsx` at commit ff1998c), and the orders and rewards of the robot on its Garage profile (`basic/GaragePage/GarageKeyProfile.tsx`).
/// In Troc a robot lives on one coordinator only, so the panel shows one: none yet, with « Select Host », the user's choice and never a requirement; or the coordinator of its binding, read back as soon as Tor is ready.
/// A robot reaches a coordinator from here only through « Select Host », the choice and « Continue » on the confirmation; for a key of unknown history, « Select Host » first asks « Robots from elsewhere » ([RobotHistoryDialog]), once per key and network, which the reference has no need of since it sends every robot everywhere.
/// « Active order #N » and « Last order #N » of a robot bound to its coordinator are red text links with a chevron, as the reference's buttons (`basic/GaragePage/GarageKeyProfile.tsx:199-229`), which open the order's read-only sheet ([onOpenOrder], #354, decided on 2026-12-02); they stay text for a robot the note places at several coordinators, which has no binding to read the order with.
///
/// After a reinstall, where the note of the words (« your robots' backup ») is read (#345, decided on 2026-12-02): « Reading your robots' backup… » and a bar, with no « Select Host », while it is read for a robot the device knows nothing of; the coordinators it names for a robot in conflict, under the reference's plural title, from the note alone, with nothing read; a coordinator changed, and one that does not know a robot the note placed there, in an alert of two lines whose explanation is behind « Show details », as on the order page (#270).
class RobotCoordinatorPanel extends StatefulWidget {
  /// The alert of a coordinator changed or that does not know the robot, its toggle, its explanation and the button « Details of {coordinator} » (#345).
  static const noteAlert = ValueKey('robot-note-alert');
  static const noteAlertToggle = ValueKey('robot-note-alert-toggle');
  static const noteAlertDetail = ValueKey('robot-note-alert-detail');
  static const coordinatorDetailsButton = ValueKey('robot-coordinator-details');

  /// The nickname of the robot shown, for the confirmation.
  final String nickname;

  /// The network of the robot, the one of the Garage.
  final RobosatsNetwork network;

  /// Makes the cubit of the coordinator dialog, opened from « Select Host ».
  final CoordinatorDetailsCubit Function(CoordinatorDetailsRequest request)
  coordinatorDetails;

  /// The orders the Garage's « Last order #N » lines open (`LastOrderLines`, #216), as (coordinator's short alias, order number): the coordinator's last order of the robot shown is said here only when none of them is it, so that it is said once (functional review of #220, R4, and its verification).
  final Set<(String, int)> lastOrdersShown;

  /// Opens the order [orderId] that the coordinator of the robot's binding, [coordinator], names as the robot's active or last order (#354): the trade screen of a record this device holds of it, its read-only sheet otherwise; `null` where the Garage opens no order, and the lines stay text.
  final Future<void> Function(Coordinator coordinator, int orderId)?
  onOpenOrder;

  /// The orders of the robot shown, as (coordinator's short alias, order number), that this device holds finished with an end that has not served, an expiry or a take that never started (#251, `GarageWithKey.ordersNotServed`): the reference's sentence on a robot involved in a trade is not said for such a last order, as the reference says it only for a robot that is not reusable (`basic/GaragePage/GarageKeyProfile.tsx:171-179`, commit babf62e).
  final Set<(String, int)> ordersNotServed;

  const RobotCoordinatorPanel({
    super.key,
    required this.nickname,
    required this.network,
    required this.coordinatorDetails,
    this.lastOrdersShown = const {},
    this.ordersNotServed = const {},
    this.onOpenOrder,
  });

  /// The links « Last order #N » and « Active order #N » of the robot panel, for the tests.
  static const lastOrderLink = ValueKey('robot-last-order-link');
  static const activeOrderLink = ValueKey('robot-active-order-link');

  /// « Retry » under a line of a lookup of the robot at every coordinator (#360), for the tests.
  static const lookupRetryButton = ValueKey('robot-lookup-retry');

  @override
  State<RobotCoordinatorPanel> createState() => _RobotCoordinatorPanelState();
}

class _RobotCoordinatorPanelState extends State<RobotCoordinatorPanel> {
  /// Completes when this panel is gone (another robot, another key or network, the Garage left): the dialogs and the sheet it opened close with it ([ClosesWithPanel]).
  final _gone = Completer<void>();

  /// Whether « Last order #N » opened a page that has not ended yet: another tap does nothing meanwhile (one tap opens one page, as `LastOrderLines`).
  bool _opening = false;

  /// [RobotCoordinatorPanel.onOpenOrder] for [coordinator], or `null` where the panel opens no order.
  void Function(int orderId)? _opensOrderAt(Coordinator coordinator) {
    final open = widget.onOpenOrder;
    if (open == null) return null;
    return (orderId) {
      if (_opening) return;
      _opening = true;
      unawaited(
        open(coordinator, orderId).whenComplete(() {
          if (mounted) _opening = false;
        }),
      );
    };
  }

  @override
  void dispose() {
    _gone.complete();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final l10n = P2pLocalizations.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(BullSpacing.md),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(BullRadius.xxs),
        border: Border.all(color: colors.outline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // A word never broken inside: with a large text on a narrow phone the longest word is shrunk to the line, never cut nor elided (follow-ups of #270, #273 and #283). In the plural, the reference's own title, for the coordinators the note of the words names (#345).
          BlocSelector<RobotCoordinatorCubit, RobotCoordinatorState, bool>(
            // And for the coordinators of a lookup (#360).
            selector: (state) => switch (state) {
              RobotNamedAtSeveral() || RobotLookingUp() => true,
              RobotWithoutCoordinator(:final lookedUp) => lookedUp.isNotEmpty,
              _ => false,
            },
            builder: (context, several) => Semantics(
              header: true,
              child: WordFitText(
                several
                    ? l10n.p2pRobotCoordinatorsTitle
                    : l10n.p2pRobotCoordinatorTitle,
                style: text.bodyLarge?.copyWith(
                  color: colors.text,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
          const Gap(BullSpacing.sm),
          BlocBuilder<RobotCoordinatorCubit, RobotCoordinatorState>(
            builder: (context, state) => switch (state) {
              RobotStandingReading() => const _Progress(),
              RobotReadingNote() => const _ReadingNote(),
              RobotNamedAtSeveral(:final coordinators, :final retryKept) =>
                _NamedAtSeveral(
                  coordinators: coordinators,
                  retryKept: retryKept,
                  lastOrdersShown: widget.lastOrdersShown,
                  ordersNotServed: widget.ordersNotServed,
                ),
              // Every coordinator the note names said it does not know the robot (#349): the panel of a robot no coordinator knows, without « Select Host », since a link places it; without « yet », since it will not serve again (#352).
              RobotKnownNowhere() => _Line(l10n.p2pRobotKnownNowhere),
              RobotStandingUnreadable(:final failure, :final lastAttempt) =>
                switch (lastAttempt) {
                  // No request was made: nothing was sent.
                  null => _Failure(
                    message: switch (failure) {
                      P2pStorageFailure() => l10n.p2pRobotStorage,
                      _ => failure.toTranslated(context),
                    },
                    onRetry: context.read<RobotCoordinatorCubit>().retry,
                  ),
                  // A put the database refused, whose read back or first contact may have left before (a robot bound earlier, or a nickname taken read again): that the records cannot be read, never that nothing was sent (second security pass on step 5).
                  RobotAttempt(
                    problem: RobotRequestRefused(failure: P2pStorageFailure()),
                  ) =>
                    _Failure(
                      message: l10n.p2pRobotRecordsUnreadable,
                      onRetry: context.read<RobotCoordinatorCubit>().retry,
                    ),
                  // A first contact may have left: what it got, then that the records cannot be read, never that nothing was sent.
                  final attempt => Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _Line(
                        attempt.problem.toRobotText(
                          context,
                          coordinator: _nameOf(attempt.coordinator),
                        ),
                        color: context.bull.error,
                      ),
                      const Gap(BullSpacing.xs),
                      _Failure(
                        message: l10n.p2pRobotRecordsUnreadable,
                        onRetry: context.read<RobotCoordinatorCubit>().retry,
                      ),
                    ],
                  ),
                },
              // A robot nothing places, looked up at every coordinator (#360): the compact lines, one bar.
              RobotLookingUp(:final coordinators, :final running, :final tor) =>
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (running) ...[
                      const _Progress(),
                      const Gap(BullSpacing.sm),
                    ],
                    if (tor != TorWait.ready) ...[
                      _TorLine(tor: tor),
                      const Gap(BullSpacing.sm),
                    ],
                    _LookupLines(
                      coordinators: coordinators,
                      ordersNotServed: widget.ordersNotServed,
                      onRetry: context.read<RobotCoordinatorCubit>().retry,
                    ),
                  ],
                ),
              final RobotWithoutCoordinator state => _WithoutCoordinator(
                state: state,
                onSelectHost: _selectHost,
                onRetry: context.read<RobotCoordinatorCubit>().retry,
                ordersNotServed: widget.ordersNotServed,
              ),
              RobotOnCoordinator(:final coordinator, :final activity) =>
                _OnCoordinator(
                  coordinator: coordinator,
                  activity: activity,
                  lastOrdersShown: widget.lastOrdersShown,
                  ordersNotServed: widget.ordersNotServed,
                  // The coordinator of the robot's binding: its last order opens (#354).
                  onOpenOrder: _opensOrderAt(coordinator),
                ),
              RobotOnOtherNetwork(:final network) => _Line(
                l10n.p2pRobotOnOtherNetwork(network.name),
              ),
              RobotCoordinatorChanged(
                :final alias,
                :final listed,
                :final inProgress,
              ) =>
                _Changed(
                  alias: alias,
                  listed: listed,
                  inProgress: inProgress,
                  network: widget.network,
                  coordinatorDetails: widget.coordinatorDetails,
                  closeWhen: _gone.future,
                ),
            },
          ),
        ],
      ),
    );
  }

  /// « Select Host »: for a key of unknown history, « Robots from elsewhere » first, recorded only on « I understand »; then the sheet, the confirmation, and the first contact: nothing leaves before « Continue ».
  /// What it opens closes when the panel goes away, and nothing more is done then: a closed cubit records and sends nothing either.
  Future<void> _selectHost() async {
    final cubit = context.read<RobotCoordinatorCubit>();
    if (cubit.state case RobotWithoutCoordinator(needsAcknowledgement: true)) {
      if (!await RobotHistoryDialog.show(context, closeWhen: _gone.future) ||
          !mounted) {
        return;
      }
      await cubit.acknowledge();
      if (!mounted) return;
    }
    // The sheet only for a robot that may be given a coordinator now: not when the acknowledgement could not be recorded.
    final mayChooseHost = switch (cubit.state) {
      RobotWithoutCoordinator(:final mayChooseHost) => mayChooseHost,
      _ => false,
    };
    if (!mayChooseHost) return;
    final coordinator = await SelectHostSheet.show(
      context,
      hosts: cubit.hosts(),
      offline: _offline(context.read<BookCubit>().state),
      network: widget.network,
      coordinatorDetails: widget.coordinatorDetails,
      closeWhen: _gone.future,
    );
    if (coordinator == null || !mounted) return;
    final confirmed = await SendRobotDialog.show(
      context,
      nickname: widget.nickname,
      coordinator: coordinator,
      closeWhen: _gone.future,
    );
    if (!confirmed || !mounted) return;
    await cubit.putOn(coordinator);
  }

  /// The coordinators the book of the tab shows as offline: those it could not reach.
  static Set<String> _offline(BookState book) => {
    for (final MapEntry(:key, :value) in book.coordinators.entries)
      if (value case CoordinatorBookFailed(
        failure: CoordinatorNotOnNetwork() ||
            CoordinatorUnreachable() ||
            CoordinatorTimedOut() ||
            CoordinatorResponseTooLarge() ||
            CoordinatorTransportFailed(),
      ))
        key.shortAlias,
  };
}

/// The name of [coordinator] as the screens show it.
String _nameOf(Coordinator coordinator) => CoordinatorText.of(
  coordinator.longAlias,
  maxCodePoints: CoordinatorText.name,
);

class _WithoutCoordinator extends StatelessWidget {
  final RobotWithoutCoordinator state;
  final VoidCallback onSelectHost;

  /// « Retry » under a line of a lookup that failed (#360).
  final VoidCallback onRetry;
  final Set<(String, int)> ordersNotServed;

  const _WithoutCoordinator({
    required this.state,
    required this.onSelectHost,
    required this.onRetry,
    required this.ordersNotServed,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final l10n = P2pLocalizations.of(context);
    final attempt = state.lastAttempt;
    final acknowledgementFailure = state.acknowledgementFailure;
    // A robot a link of the note of the words names lives on a coordinator already (#81): said with the text of a robot bound elsewhere, and no « Select Host » (a conflict that names two coordinators lists them instead, #345).
    if (state.namedByNote) return _Line(l10n.p2pRobotBoundElsewhere);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // A lookup that found the robot nowhere while a coordinator did not answer (#360): its lines first, the one that failed with « Retry ».
        if (state.lookedUp.isNotEmpty) ...[
          _LookupLines(
            coordinators: state.lookedUp,
            ordersNotServed: ordersNotServed,
            onRetry: onRetry,
          ),
          const Gap(BullSpacing.md),
        ],
        _Line(l10n.p2pRobotNoCoordinator),
        if (attempt != null) ...[
          const Gap(BullSpacing.xs),
          _Line(
            attempt.problem.toRobotText(
              context,
              coordinator: _nameOf(attempt.coordinator),
            ),
            color: colors.error,
          ),
        ],
        // The acknowledgement was not recorded, and nothing was sent: « Select Host » asks it again.
        if (acknowledgementFailure != null) ...[
          const Gap(BullSpacing.xs),
          _Line(
            switch (acknowledgementFailure) {
              P2pStorageFailure() => l10n.p2pRobotStorage,
              _ => acknowledgementFailure.toTranslated(context),
            },
            color: colors.error,
            live: true,
          ),
        ],
        const Gap(BullSpacing.sm),
        BigButton(
          label: l10n.p2pRobotSelectHost,
          iconData: Icons.dns_outlined,
          iconFirst: true,
          // Disabled until Tor is ready; for a key whose history must be acknowledged, it asks that first.
          disabled: !state.maySelectHost,
          onPressed: () {
            if (state.maySelectHost) onSelectHost();
          },
          outlined: true,
          bgColor: colors.transparent,
          textColor: colors.primary,
          borderColor: colors.primary,
        ),
        if (state.tor != TorWait.ready) ...[
          const Gap(BullSpacing.xs),
          _TorLine(tor: state.tor),
        ],
      ],
    );
  }
}

class _OnCoordinator extends StatelessWidget {
  final Coordinator coordinator;
  final RobotActivity activity;
  final Set<(String, int)> lastOrdersShown;
  final Set<(String, int)> ordersNotServed;

  /// Whether the sentence on a robot involved in a trade is said here: under one coordinator; for a robot the note places at several, once under all of them (#349, functional review of PR 353, R4).
  final bool usedInTradeHere;

  /// Opens the robot's last order (#354): only under the coordinator of its binding, `null` under each coordinator of a robot the note places at several.
  final void Function(int orderId)? onOpenOrder;

  const _OnCoordinator({
    required this.coordinator,
    required this.activity,
    required this.lastOrdersShown,
    required this.ordersNotServed,
    this.usedInTradeHere = true,
    this.onOpenOrder,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final l10n = P2pLocalizations.of(context);
    final name = _nameOf(coordinator);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _CoordinatorRow(coordinator: coordinator),
        const Gap(BullSpacing.sm),
        ...switch (activity) {
          RobotWaitingForTor(:final tor) => [
            _TorLine(tor: tor),
            if (tor != TorWait.failed) ...[
              const Gap(BullSpacing.xs),
              const _Progress(),
            ],
          ],
          RobotContacting(:final kind, :final slow) => [
            Semantics(
              liveRegion: true,
              child: Text(
                switch (kind) {
                  RobotContactKind.create => l10n.p2pGarageBuildingRobot,
                  RobotContactKind.read => l10n.p2pRobotLookingForOrders,
                },
                style: text.bodyMedium?.copyWith(
                  color: colors.text,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const Gap(BullSpacing.xs),
            const _Progress(),
            if (slow) ...[
              const Gap(BullSpacing.xs),
              _Line(
                l10n.p2pRobotStillWaiting(name),
                color: colors.textMuted,
                live: true,
              ),
            ],
          ],
          RobotKnown(:final face) => [
            _Known(
              face: face,
              name: name,
              lastShownAbove: switch (face.lastOrderId) {
                final last? => lastOrdersShown.contains((
                  coordinator.shortAlias,
                  last,
                )),
                null => false,
              },
              lastNotServed: switch (face.lastOrderId) {
                final last? => ordersNotServed.contains((
                  coordinator.shortAlias,
                  last,
                )),
                null => false,
              },
              usedInTrade: usedInTradeHere,
              onOpenOrder: onOpenOrder,
            ),
          ],
          // A coordinator the note names for a robot in conflict does not know it (#349): an answer, with no button but « Retry » where the note says its trade is in progress there, which reads it there again (security review of PR 353, C1).
          RobotUnknownAtNamed(:final retry) => [
            _Line(
              l10n.p2pRobotUnknownTitle,
              color: colors.textMuted,
              live: true,
            ),
            if (retry) ...[
              const Gap(BullSpacing.sm),
              _RetryButton(
                onRetry: context.read<RobotCoordinatorCubit>().retry,
              ),
            ],
          ],
          // The coordinator of a robot this device holds a trade record of does not know it any more (#352): said in grey, with no button, since a first contact there would serve nothing.
          RobotUnknownWithTradeRecord() => [
            _Line(
              l10n.p2pRobotUnknownTitle,
              color: colors.textMuted,
              live: true,
            ),
          ],
          // A binding bound again from the note of the words whose coordinator does not know the robot (#345): « Retry » only while the note says its trade is in progress, and it reads the robot there again, never a first contact.
          RobotUnknownToNoteCoordinator(:final inProgress) => [
            _NoteAlert(
              key: ValueKey(('unknown', inProgress)),
              label: l10n.p2pRobotUnknownTitle,
              line: inProgress
                  ? l10n.p2pRobotUnknownInProgressLine
                  : l10n.p2pRobotUnknownLine,
              detail: inProgress
                  ? l10n.p2pRobotUnknownInProgressDetail(name)
                  : l10n.p2pRobotUnknownDetail,
              inProgress: inProgress,
            ),
            if (inProgress) ...[
              const Gap(BullSpacing.sm),
              _RetryButton(
                onRetry: context.read<RobotCoordinatorCubit>().retry,
              ),
            ],
          ],
          RobotFailed(:final problem, :final kind) => [
            _Failure(
              message: switch ((problem, kind)) {
                // A put the database refused may follow its read back or its first contact: never « Nothing was sent. » (second security pass on step 5).
                (
                  RobotRequestRefused(failure: P2pStorageFailure()),
                  RobotContactKind.create,
                ) =>
                  l10n.p2pRobotRecordsUnreadable,
                _ => problem.toRobotText(context, coordinator: name),
              },
              onRetry: problem.wayOut == RobotWayOut.none
                  ? null
                  : context.read<RobotCoordinatorCubit>().retry,
            ),
          ],
        },
      ],
    );
  }
}

/// What the coordinator says of the robot: its order, if any, then what the user should know.
class _Known extends StatelessWidget {
  final RobotOnCoordinatorFace face;
  final String name;

  /// Whether the robot's last order is one a « Last order #N » line above opens: not said again here.
  final bool lastShownAbove;

  /// Whether the robot's last order is one this device holds finished with an end that has not served: the sentence on a robot involved in a trade is not said (#251).
  final bool lastNotServed;

  /// Whether the sentence on a robot involved in a trade may be said here: not under each coordinator of a robot the note places at several, where it is said once under all of them (#349).
  final bool usedInTrade;

  /// Opens the robot's active or last order (#354): « Active order #N » and « Last order #N » are then links; text when `null`.
  final void Function(int orderId)? onOpenOrder;

  const _Known({
    required this.face,
    required this.name,
    required this.lastShownAbove,
    required this.lastNotServed,
    this.usedInTrade = true,
    this.onOpenOrder,
  });

  /// Whether the reference's sentence on a robot involved in a trade is said for [face]: no active order and a last order, but one this device holds finished with an end that has not served ([lastNotServed], #251).
  static bool saysUsedInTrade(
    RobotOnCoordinatorFace face,
    bool lastNotServed,
  ) => face.activeOrderId == null && face.lastOrderId != null && !lastNotServed;

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final l10n = P2pLocalizations.of(context);
    final active = face.activeOrderId;
    final last = face.lastOrderId;
    final rewards = face.earnedRewards.value;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // « Last order #N » said once (functional review of #220, R4, and its verification): not here when a line under the robot navigator opens it (`LastOrderLines`, #216); here, as the coordinator says it, for any other last order, such as a robot of a pasted key whose trade this device does not hold.
        if (active != null)
          switch (onOpenOrder) {
            final open? => _OrderLink(
              l10n.p2pRobotActiveOrder('$active'),
              linkKey: RobotCoordinatorPanel.activeOrderLink,
              onPressed: () => open(active),
            ),
            null => _Line(l10n.p2pRobotActiveOrder('$active'), live: true),
          }
        else if (last == null)
          _Line(l10n.p2pRobotNoOrders, live: true)
        else if (!lastShownAbove)
          switch (onOpenOrder) {
            final open? => _OrderLink(
              l10n.p2pRobotLastOrder('$last'),
              linkKey: RobotCoordinatorPanel.lastOrderLink,
              onPressed: () => open(last),
            ),
            null => _Line(l10n.p2pRobotLastOrder('$last'), live: true),
          },
        // As the official client, which says it for a robot that is not reusable (`GarageKeyProfile.tsx:171-179`, commit babf62e): any last order but one this device holds with an end that has not served (#251), a last order of unknown status counting as used.
        if (usedInTrade && _Known.saysUsedInTrade(face, lastNotServed)) ...[
          if (!lastShownAbove) const Gap(BullSpacing.sm),
          BullInfoBar(
            message: l10n.p2pRobotUsedInTrade,
            icon: Icons.info_outline,
          ),
        ],
        if (rewards > BigInt.zero) ...[
          const Gap(BullSpacing.sm),
          Row(
            children: [
              ExcludeSemantics(
                child: Icon(Icons.emoji_events, color: colors.bitcoinOrange),
              ),
              const Gap(BullSpacing.xs),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.p2pRobotRewards,
                      style: text.labelMedium?.copyWith(
                        color: colors.textMuted,
                      ),
                    ),
                    Text(
                      l10n.p2pAmountSats(
                        rewards.isValidInt
                            ? P2pFormats.of(context).sats(rewards.toInt())
                            : '$rewards',
                      ),
                      style: text.bodyLarge?.copyWith(color: colors.text),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
        // Only when the first contact this panel asked for came back with another pair, after « Select Host » or « Retry » alike: see `RobotOnCoordinatorFace.alreadyExisted`.
        if (face.alreadyExisted) ...[
          const Gap(BullSpacing.sm),
          _Line(l10n.p2pRobotAlreadyExisted(name), color: colors.textMuted),
        ],
        ...switch (face.nostrKey) {
          RobotNostrKeyStatus.current => const <Widget>[],
          RobotNostrKeyStatus.old => [
            const Gap(BullSpacing.sm),
            BullInfoBar(
              message: l10n.p2pRobotNostrOld(name),
              tone: BullInfoTone.warning,
              icon: Icons.warning_amber,
            ),
          ],
          RobotNostrKeyStatus.unknown => [
            const Gap(BullSpacing.sm),
            BullInfoBar(
              message: l10n.p2pRobotNostrUnknown(name),
              tone: BullInfoTone.warning,
              icon: Icons.warning_amber,
            ),
          ],
        },
      ],
    );
  }
}

/// The robot's coordinator changed its address or keys, or left the list: no request, no way out but another robot (#345, decided on 2026-12-02).
///
/// An alert in two lines whose explanation is behind « Show details »: orange, with no button, when the note of the words does not say the robot's trade is in progress there; red when it does, with « Details of {coordinator} », which opens the coordinator's dialog, when the list still has that coordinator.
class _Changed extends StatelessWidget {
  final String alias;
  final Coordinator? listed;
  final bool inProgress;
  final RobosatsNetwork network;
  final CoordinatorDetailsCubit Function(CoordinatorDetailsRequest request)
  coordinatorDetails;
  final Future<void> closeWhen;

  const _Changed({
    required this.alias,
    required this.listed,
    required this.inProgress,
    required this.network,
    required this.coordinatorDetails,
    required this.closeWhen,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = P2pLocalizations.of(context);
    final listed = this.listed;
    final name = listed == null
        ? CoordinatorText.of(alias, maxCodePoints: CoordinatorText.name)
        : _nameOf(listed);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (listed != null) ...[
          _CoordinatorRow(coordinator: listed),
          const Gap(BullSpacing.sm),
        ],
        _NoteAlert(
          key: ValueKey(('changed', inProgress)),
          label: inProgress
              ? l10n.p2pRobotChangedInProgressTitle(name)
              : l10n.p2pRobotChangedTitle,
          line: inProgress
              ? l10n.p2pRobotChangedInProgressLine
              : l10n.p2pRobotNothingSentLine,
          detail: inProgress
              ? l10n.p2pRobotChangedInProgressDetail(name)
              : l10n.p2pRobotChangedDetail,
          inProgress: inProgress,
        ),
        if (inProgress && listed != null) ...[
          const Gap(BullSpacing.sm),
          // A label that wraps rather than being cut: a coordinator's name is long at a large text size.
          TradeButton(
            key: RobotCoordinatorPanel.coordinatorDetailsButton,
            label: l10n.p2pRobotHostDetails(name),
            icon: Icons.info_outline,
            onPressed: () => CoordinatorDetailsDialog.show(
              context,
              () => coordinatorDetails(
                CoordinatorDetailsRequest(listed, network),
              ),
              closeWhen: closeWhen,
            ),
            outlined: true,
          ),
        ],
      ],
    );
  }
}

/// While the note of the words is read, for a robot the device knows nothing of (#345): one grey line and a bar, no button.
class _ReadingNote extends StatelessWidget {
  const _ReadingNote();

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _Line(
        P2pLocalizations.of(context).p2pRobotReadingBackup,
        color: context.bull.textMuted,
        live: true,
      ),
      const Gap(BullSpacing.xs),
      const _Progress(),
    ],
  );
}

/// The coordinators the note of the words names for a robot without a binding (#345): one row each, its image and its name, or the alias the note gives without an image when the list no longer gives it that very identity; under each one read (#349), what it says of the robot, as under the coordinator of a binding, with « Retry » after a failure that allows it; nothing under the others. Above them, the bar while a « Retry » pressed during a read waits for it (#352).
class _NamedAtSeveral extends StatelessWidget {
  final List<RobotNamedCoordinator> coordinators;

  /// A « Retry » pressed while a coordinator was still being read, which waits for that read: the bar under the title, as for a lookup (#352).
  final bool retryKept;
  final Set<(String, int)> lastOrdersShown;
  final Set<(String, int)> ordersNotServed;

  const _NamedAtSeveral({
    required this.coordinators,
    required this.retryKept,
    required this.lastOrdersShown,
    required this.ordersNotServed,
  });

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (retryKept) ...[const _Progress(), const Gap(BullSpacing.sm)],
      for (final (i, named) in coordinators.indexed) ...[
        if (i > 0) const Gap(BullSpacing.md),
        switch ((named.listed, named.activity)) {
          (final listed?, final activity?) => _OnCoordinator(
            coordinator: listed,
            activity: activity,
            lastOrdersShown: lastOrdersShown,
            ordersNotServed: ordersNotServed,
            usedInTradeHere: false,
          ),
          (final listed?, null) => _CoordinatorRow(coordinator: listed),
          (null, _) => _AliasRow(alias: named.alias),
        },
      ],
      // The sentence on a robot involved in a trade is about the robot: said once, under all of them, when a coordinator read says so (functional review of PR 353, R4); the compensations stay under the coordinator that owes them.
      if (_usedInTrade) ...[
        const Gap(BullSpacing.sm),
        BullInfoBar(
          message: P2pLocalizations.of(context).p2pRobotUsedInTrade,
          icon: Icons.info_outline,
        ),
      ],
    ],
  );

  bool get _usedInTrade => coordinators.any(
    (named) => switch ((named.listed, named.activity)) {
      (final listed?, RobotKnown(:final face)) => _Known.saysUsedInTrade(
        face,
        switch (face.lastOrderId) {
          final last? => ordersNotServed.contains((listed.shortAlias, last)),
          null => false,
        },
      ),
      _ => false,
    },
  );
}

/// A coordinator the list of the app no longer has, by the alias the note of the words gives: its name only, where a listed coordinator has its image.
class _AliasRow extends StatelessWidget {
  final String alias;

  const _AliasRow({required this.alias});

  @override
  Widget build(BuildContext context) => Text(
    CoordinatorText.of(alias, maxCodePoints: CoordinatorText.name),
    style: Theme.of(
      context,
    ).textTheme.headlineLarge?.copyWith(color: context.bull.text),
  );
}

/// The coordinators of a lookup of the robot at every coordinator (#360), in the compact form of the mock-ups decided on 2026-12-03: one line each, its image and its name, what it says under the name in a smaller text, nothing before it is asked; under all of them, once, the reference's sentence on a robot involved in a trade when a coordinator that knows the robot says so.
class _LookupLines extends StatelessWidget {
  final List<RobotNamedCoordinator> coordinators;
  final Set<(String, int)> ordersNotServed;
  final VoidCallback onRetry;

  const _LookupLines({
    required this.coordinators,
    required this.ordersNotServed,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (final (i, line) in coordinators.indexed)
        if (line.listed case final listed?) ...[
          if (i > 0) const Gap(BullSpacing.sm),
          _LookupRow(
            coordinator: listed,
            activity: line.activity,
            onRetry: onRetry,
          ),
        ],
      if (_usedInTrade) ...[
        const Gap(BullSpacing.sm),
        BullInfoBar(
          message: P2pLocalizations.of(context).p2pRobotUsedInTrade,
          icon: Icons.info_outline,
        ),
      ],
    ],
  );

  bool get _usedInTrade => coordinators.any(
    (line) => switch ((line.listed, line.activity)) {
      (final listed?, RobotKnown(:final face)) => _Known.saysUsedInTrade(
        face,
        switch (face.lastOrderId) {
          final last? => ordersNotServed.contains((listed.shortAlias, last)),
          null => false,
        },
      ),
      _ => false,
    },
  );
}

/// One coordinator of a lookup (#360): its image, its name, and under it, smaller, « Looking for orders! » while it is asked, then its answer (its active or last order, « No existing orders found », « Does not know this robot ») or its failure in red with « Retry » when one helps; nothing before it is asked, nor while Tor is not ready, which the panel says once.
class _LookupRow extends StatelessWidget {
  final Coordinator coordinator;
  final RobotActivity? activity;
  final VoidCallback onRetry;

  const _LookupRow({
    required this.coordinator,
    required this.activity,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final l10n = P2pLocalizations.of(context);
    final name = _nameOf(coordinator);
    final (
      String? said,
      Color color,
      bool bold,
      bool retry,
    ) = switch (activity) {
      null || RobotWaitingForTor() => (null, colors.text, false, false),
      RobotContacting(slow: false, :final kind) => (
        switch (kind) {
          RobotContactKind.create => l10n.p2pGarageBuildingRobot,
          RobotContactKind.read => l10n.p2pRobotLookingForOrders,
        },
        colors.text,
        false,
        false,
      ),
      RobotContacting(slow: true) => (
        l10n.p2pRobotStillWaiting(name),
        colors.textMuted,
        false,
        false,
      ),
      RobotUnknownAtNamed(:final retry) => (
        l10n.p2pRobotUnknownTitle,
        colors.textMuted,
        false,
        retry,
      ),
      RobotKnown(:final face) => (
        switch ((face.activeOrderId, face.lastOrderId)) {
          (final active?, _) => l10n.p2pRobotActiveOrder('$active'),
          (null, final last?) => l10n.p2pRobotLastOrder('$last'),
          (null, null) => l10n.p2pRobotNoOrders,
        },
        colors.text,
        true,
        false,
      ),
      RobotFailed(:final problem) => (
        problem.toRobotText(context, coordinator: name),
        colors.error,
        false,
        problem.wayOut != RobotWayOut.none,
      ),
      // Not lines of a lookup: said as the panel says them elsewhere.
      RobotUnknownToNoteCoordinator() || RobotUnknownWithTradeRecord() => (
        l10n.p2pRobotUnknownTitle,
        colors.textMuted,
        false,
        false,
      ),
    };
    // An answer is announced once, with the coordinator's name; « Looking for orders! » and « Still waiting » are not: the bar says the lookup runs (functional review of PR 362, C5).
    final answered = switch (activity) {
      RobotKnown() || RobotUnknownAtNamed() || RobotFailed() => true,
      _ => false,
    };
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: BullSpacing.xxs),
          child: CoordinatorAvatar(coordinator: coordinator, size: 32),
        ),
        const Gap(BullSpacing.sm),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // One node for the line, its name then what it said, as `TwoLineAlert`; « Retry » a button of its own.
              Semantics(
                container: true,
                liveRegion: answered,
                label: said == null ? name : '$name\n$said',
                child: ExcludeSemantics(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // A word never broken inside, at any text size (functional review of PR 362, C2).
                      WordFitText(
                        name,
                        style: text.bodyLarge?.copyWith(
                          color: colors.text,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      if (said != null)
                        WordFitText(
                          said,
                          style: text.bodyMedium?.copyWith(
                            color: color,
                            fontWeight: bold ? FontWeight.w700 : null,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (retry) ...[
                const Gap(BullSpacing.xs),
                _SmallRetryButton(onRetry: onRetry),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// « Retry » under a line of a lookup: outlined in the primary colour, as small as its label, growing with it at any text size, its label never cut nor broken inside (functional review of PR 362, C1); `BullButton.small` keeps a fixed height.
class _SmallRetryButton extends StatelessWidget {
  final VoidCallback onRetry;

  const _SmallRetryButton({required this.onRetry});

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final label = P2pLocalizations.of(context).p2pCommonRetry;
    final radius = BorderRadius.circular(BullRadius.xxs);
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: Semantics(
        container: true,
        button: true,
        label: label,
        onTap: onRetry,
        child: ExcludeSemantics(
          child: InkWell(
            key: RobotCoordinatorPanel.lookupRetryButton,
            onTap: onRetry,
            borderRadius: radius,
            child: Container(
              constraints: const BoxConstraints(minHeight: 40),
              padding: const EdgeInsets.symmetric(
                horizontal: BullSpacing.sm,
                vertical: BullSpacing.xs,
              ),
              decoration: BoxDecoration(
                border: Border.all(color: colors.primary),
                borderRadius: radius,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.refresh, size: 20, color: colors.primary),
                  const Gap(BullSpacing.xs),
                  Flexible(
                    child: WordFitText(
                      label,
                      style: Theme.of(
                        context,
                      ).textTheme.bodyMedium?.copyWith(color: colors.primary),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// An alert of the panel in two lines, its explanation behind « Show details », as the alert of the order page (#270): red when the note of the words says the robot's trade is in progress, orange otherwise; the shared [TwoLineAlert] with the panel's keys.
class _NoteAlert extends StatelessWidget {
  final String label;
  final String line;
  final String detail;
  final bool inProgress;

  const _NoteAlert({
    super.key,
    required this.label,
    required this.line,
    required this.detail,
    required this.inProgress,
  });

  @override
  Widget build(BuildContext context) => TwoLineAlert(
    label: label,
    line: line,
    detail: detail,
    red: inProgress,
    alertKey: RobotCoordinatorPanel.noteAlert,
    toggleKey: RobotCoordinatorPanel.noteAlertToggle,
    detailKey: RobotCoordinatorPanel.noteAlertDetail,
  );
}

/// The avatar and the long alias of the robot's coordinator.
class _CoordinatorRow extends StatelessWidget {
  final Coordinator coordinator;

  const _CoordinatorRow({required this.coordinator});

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    return Row(
      children: [
        CoordinatorAvatar(coordinator: coordinator, size: 40),
        const Gap(BullSpacing.sm),
        Expanded(
          child: WordFitText(
            _nameOf(coordinator),
            style: text.headlineLarge?.copyWith(color: colors.text),
          ),
        ),
      ],
    );
  }
}

/// What Tor is doing while the panel waits for it: the texts of the Tor states of the official client's menu.
class _TorLine extends StatelessWidget {
  final TorWait tor;

  const _TorLine({required this.tor});

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final l10n = P2pLocalizations.of(context);
    return _Line(
      tor == TorWait.failed
          ? l10n.p2pTorConnectionError
          : l10n.p2pTorConnecting,
      color: tor == TorWait.failed ? colors.error : colors.textMuted,
      live: true,
    );
  }
}

/// « Retry », outlined in the primary colour.
class _RetryButton extends StatelessWidget {
  final VoidCallback onRetry;

  const _RetryButton({required this.onRetry});

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    return BigButton(
      label: P2pLocalizations.of(context).p2pCommonRetry,
      iconData: Icons.refresh,
      iconFirst: true,
      onPressed: onRetry,
      outlined: true,
      bgColor: colors.transparent,
      textColor: colors.primary,
      borderColor: colors.primary,
    );
  }
}

/// Why the last request failed, and « Retry » when it helps.
class _Failure extends StatelessWidget {
  final String message;
  final VoidCallback? onRetry;

  const _Failure({required this.message, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final onRetry = this.onRetry;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Line(message, color: colors.error, live: true),
        if (onRetry != null) ...[
          const Gap(BullSpacing.sm),
          _RetryButton(onRetry: onRetry),
        ],
      ],
    );
  }
}

/// « Active order #N » or « Last order #N » as a link (#354, decided on 2026-12-02): a text button in the primary colour with a chevron, as the reference's `Button` of its Garage (`GarageKeyProfile.tsx:199-229`); the word never broken inside at any text size.
class _OrderLink extends StatelessWidget {
  final String label;
  final Key linkKey;
  final VoidCallback onPressed;

  const _OrderLink(
    this.label, {
    required this.linkKey,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final style = Theme.of(
      context,
    ).textTheme.bodyLarge?.copyWith(color: colors.primary);
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: Semantics(
        liveRegion: true,
        child: TextButton(
          key: linkKey,
          style: TextButton.styleFrom(
            padding: EdgeInsets.zero,
            minimumSize: const Size(48, 44),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          onPressed: onPressed,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(child: WordFitText(label, style: style)),
              const Gap(BullSpacing.xxs),
              ExcludeSemantics(
                child: Icon(
                  Icons.chevron_right,
                  size: 22,
                  color: colors.primary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A line of the panel, which wraps at any text size; a screen reader reads a [live] line out when it changes.
class _Line extends StatelessWidget {
  final String text;
  final Color? color;
  final bool live;

  const _Line(this.text, {this.color, this.live = false});

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: live,
    child: WordFitText(
      text,
      style: Theme.of(
        context,
      ).textTheme.bodyMedium?.copyWith(color: color ?? context.bull.text),
    ),
  );
}

/// The bar of a wait: it runs until the wait ends, with reduced motion too, as the waits of the tab do before they know a share.
class _Progress extends StatelessWidget {
  const _Progress();

  @override
  Widget build(BuildContext context) =>
      LinearProgressIndicator(color: context.bull.primary);
}
