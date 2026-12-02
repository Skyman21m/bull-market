import 'dart:async';

import 'package:bull_ui/bull_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:robosats/robosats.dart';

import '../../generated/l10n/p2p_localizations.dart';
import '../domain/taker_estimate.dart';
import '../domain/trade/trade_take.dart';
import '../domain/trade_record.dart';
import '../presentation/coordinator_text.dart';
import '../presentation/p2p_formats.dart';
import '../presentation/take_amount_input.dart';
import '../presentation/take_order_cubit.dart';
import '../presentation/trade_l10n.dart';
import 'take_read_dialog.dart';
import 'take_steps_card.dart';
import 'widgets/garage_key_backup.dart';
import 'widgets/no_robot_dialog.dart';
import 'widgets/store_token_dialog.dart';
import 'widgets/trade_button.dart';

/// Opens the trade a take started, with the nickname of the fresh robot that took it, when it is not the robot the Garage showed, for its bond's page to say (#251, #319).
typedef OnTaken = void Function(TradeRecord record, {String? freshRobot});

/// « Take Order » at the foot of the order details, as the official client's take button (`components/OrderDetails/TakeButton.tsx` at commit ff1998c).
///
/// - A range order first asks its amount: « Amount {{currencyCode}} », « Too low » / « Too high » under the field, « Take Order » disabled with « You must specify an amount first » until the amount fits, then « You will receive {{satoshis}} Sats (Approx) » for a sell order, whose taker buys, or « You will send {{satoshis}} Sats (Approx) » for a buy order, whose taker sells (`TakeButton.tsx:289-292`: the same figure, only the words change).
/// - On press, « You do not have a Garage Key » without a key, else the order is read: the robot that will take it reads it, then its price is compared with the Bull wallet's (#249). From the press to the trade's screen, [TakeStepsCard] stands in place of the button (#330, decided on 2026-12-01, on mock-ups): the steps (the order checked with the coordinator, the robot built, « Building your robot! » in the reference's words, the order read by the robot, the take sent), each ticked once done, a spinner on the one that runs, and, after 30 s, that it still waits, as the robot panel of the Garage does; the page scrolls by itself to show it. The order is read until the price's verdict is known (#319).
/// - Then, decided on 2026-11-28, on mock-ups (#319): with nothing to read ([TakeReady.somethingToRead]), the take is sent at once, after « Store your garage key » when the trade uses the external Garage Key (#318), and its trade opens at the bond's page: « Take Order » is then the only confirmation, nothing being paid before that page. With something to read, [TakeReadDialog] shows it over the page; its « Continue » goes on the same way, and its « Go back », a tap outside it or a system back abandons the read, as « Go back » or a tap outside « Store your garage key » does: nothing is sent, and « Take Order » can be pressed again.
/// - « The order changed. » says, while the order is read again because the confirmation found it changed, that it is read again; the new read then shows in the dialog, never confirmed by itself. When the take was sent, [onTaken] opens its trade.
/// - An order found gone is said so, and « Take Order » stays disabled.
/// - A take that did not happen says why under the button, as the reference shows the coordinator's message there, in words of the app.
/// - A password-protected order reached by its URL (#245, `TakeOrderCubit.unlisted` with `UnlistedOrder.hasPassword`; an order without a password reached so has no field): « Password » above the button, as the reference puts it above its take button (`components/OrderDetails/index.tsx:546-571`), typed hidden, with a short line above it that its description and location come with the take; its text stays in this field, locked from « Take Order » on, and the take hands the cubit its hash only ([OrderPassword]); « Take Order » pressed with the field empty starts nothing and says so under the button, where the reference would send the take and be refused (error 1045); a wrong password is said there with the coordinator's message (« Wrong password », `api/errors.py:52`), the field kept to be corrected.
///
/// Without [canTake] (the feature was set up without the vault's handle, so it holds no robot) a press shows « You do not have a Garage Key », as the reference does without a robot.
class TakeOrderSection extends StatefulWidget {
  final PublicOrder order;

  /// The taker fee the coordinator announces, 0 while it is not known, as the reference counts it (`info?.taker_fee ?? 0`).
  final double takerFee;

  /// The taker fee the page shows, `null` while it shows none: the take lists a fee read otherwise (review of #319, C3).
  final double? shownTakerFee;
  final bool canTake;
  final VoidCallback? onOpenGarage;
  final OnTaken onTaken;

  /// The page's clock, for the time left of a change of expiry.
  final DateTime Function() now;

  const TakeOrderSection({
    super.key,
    required this.order,
    required this.takerFee,
    this.shownTakerFee,
    required this.canTake,
    required this.onOpenGarage,
    required this.onTaken,
    required this.now,
  });

  @override
  State<TakeOrderSection> createState() => _TakeOrderSectionState();
}

class _TakeOrderSectionState extends State<TakeOrderSection>
    with AutomaticKeepAliveClientMixin {
  final _amount = TextEditingController();

  /// « Password » of a protected order (#245): its text lives here only.
  final _password = TextEditingController();

  /// Whether « Take Order » was pressed with « Password » empty: said under the button until the field changes.
  bool _passwordMissing = false;

  /// Whether « Take Order » is being pressed (the vault read): a second press meanwhile opens nothing more.
  bool _asking = false;

  /// « Take Order », whose place on the screen at its press the dialog before the take is given (security review of #319, C4).
  final _takeOrderKey = GlobalKey();

  /// The steps of the take, in place of « Take Order » while it runs (#330), whose place on the screen when the dialog opens it is given too.
  final _stepsKey = GlobalKey();

  /// Why the last take did not happen, under the button: brought into view once after the steps go on a failure, while the page still followed them (#330, functional review of PR 336, C1).
  final _problemKey = GlobalKey();

  /// The rows of the steps last shown, `null` while « Take Order » is: kept for an open trade found on this device, which sends no take ([TakeStepRows.of]).
  TakeStepRows? _shownRows;

  /// Where « Take Order » stood on the screen when it was last pressed, `null` when it was not laid out: the place a finger that taps again while the order is read taps, the page scrolling under it to show the steps (#330).
  Rect? _pressedAt;

  /// Where what [key] holds stands on the screen now, `null` when it is not laid out, or when its list gives it no place: a box kept alive out of the list's view and cache (#337), whose rectangle is not finite. A box out of the view but in the list's cache has a finite rectangle, off the screen.
  static Rect? _rectOf(GlobalKey key) =>
      switch (key.currentContext?.findRenderObject()) {
        final RenderBox box when box.attached && box.hasSize =>
          switch (box.localToGlobal(Offset.zero) & box.size) {
            final rect when rect.isFinite => rect,
            _ => null,
          },
        _ => null,
      };

  /// Whether the route of the section's page is active: not popped, nor on its way out after a system back or its arrow (#341). A read that ends while the page goes out is the page's no more: nothing opens over the page under it, no take is sent, no trade opened; the cubit, closed with the page, forgets the read and its robot (`TakeOrderCubit.close`).
  ///
  /// An active route, not a page seen: a route pushed over the page, the app in the background, or the frame between a change of tab and its effect leave the take going on as before (security review of PR 343, R1); no path of the app pushes a route over the order's page during a take.
  bool get _pageShown => mounted && (ModalRoute.of(context)?.isActive ?? true);

  /// The section lives as long as its page, whatever the page is scrolled to (#337): the order's page and the trade screen are lazy lists, which dispose of a child scrolled far out of view, and what listens to the take, where « Take Order » was pressed and the fields' text went with it. A [BlocListener] never replays a state it missed: a take sent while the page was at its top never opened its trade, a read that ended there opened no dialog, and a page scrolled there and back lost the place of the press.
  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _amount.dispose();
    _password.dispose();
    super.dispose();
  }

  /// Whether the order is protected by a password (#245).
  bool get _protected =>
      widget.canTake &&
      (context.read<TakeOrderCubit>().unlisted?.hasPassword ?? false);

  /// For a protected order, whether « Password » holds a password; otherwise says so under the button and starts nothing.
  bool _passwordGiven() {
    if (!_protected || _password.text.isNotEmpty) return true;
    setState(() => _passwordMissing = true);
    return false;
  }

  /// « You do not have a Garage Key » ([NoRobotDialog], a dialog's content since #121) in a dialog.
  Future<void> _showNoRobot() => BullDialog.show<void>(
    context: context,
    builder: (_) => NoRobotDialog(onOpenGarage: widget.onOpenGarage),
  );

  /// « Take Order »: without a Garage Key « You do not have a Garage Key », else the order is read, the robot that will take it reading it, then its price compared.
  ///
  /// The amount field is locked from the press, and the amount is read from it just before the preparation starts, which locks it for good: the amount prepared is the one shown (security review of #133). « Password » is locked from the press too: the password sent is the one typed then.
  Future<void> _press() async {
    if (_asking) return;
    // Where the finger is, in the screen's coordinates: it does not follow the page when the page scrolls to show the steps.
    _pressedAt = _rectOf(_takeOrderKey);
    setState(() => _asking = true);
    try {
      if (!widget.canTake) {
        await _showNoRobot();
        return;
      }
      if (!_passwordGiven()) return;
      final cubit = context.read<TakeOrderCubit>();
      if (!await cubit.hasGarageKey()) {
        if (!mounted) return;
        await _showNoRobot();
        return;
      }
      if (!mounted) return;
      final order = widget.order;
      final TakeAmount? amount;
      if (order.amount is RangeOrderAmount) {
        if (TakeAmountInput.read(_amount.text, order) case TakeAmountValid(
          amount: final valid,
        )) {
          amount = valid;
        } else {
          return;
        }
      } else {
        amount = null;
      }
      unawaited(
        cubit.take(amount: amount, shownTakerFee: widget.shownTakerFee),
      );
    } finally {
      if (mounted) setState(() => _asking = false);
    }
  }

  /// [ready], the read and the verdict of its price, as it comes (#319): with something to read, [TakeReadDialog], whose « Go back » abandons it; then, or at once with nothing to read, [_send].
  Future<void> _onRead(TakeReady ready) async {
    final prepared = ready.prepared;
    final cubit = context.read<TakeOrderCubit>();
    if (ready.somethingToRead) {
      final go = await TakeReadDialog.show(
        context,
        prepared: prepared,
        order: widget.order,
        takerFee: widget.takerFee,
        now: widget.now,
        takeOrderAt: _pressedAt,
        // The steps as they stand when the dialog opens, the frame shown being the read's last: « Take Order » itself, should they not be laid out.
        stepsAt: _rectOf(_stepsKey) ?? _rectOf(_takeOrderKey),
      );
      if (!_pageShown || !_stillReady(cubit, prepared)) return;
      if (!go) {
        cubit.back();
        return;
      }
    }
    await _send(cubit, prepared);
  }

  /// Why the last take did not happen brought into view: its end, if it is below the view, then its start, if it is above it; « Take Order » when no line is laid out.
  ///
  /// Not when the start of the line is in view and « Take Order », back, stands clear of where it was pressed (#338: brought in although its start was, it took « Take Order » above the view; measured at text ×3, 16 of 72 sizes). Where « Take Order » comes back under the place of the press (320 × 568, text ×3), the page is moved as before, so that a finger that taps again there never starts the take again unseen (security review of PR 343, C1).
  void _revealProblem() {
    if (!mounted) return;
    final shown = _problemKey.currentContext ?? _takeOrderKey.currentContext;
    if (shown == null) return;
    final pressed = _pressedAt;
    final back = _rectOf(_takeOrderKey);
    if (_startInView(shown) &&
        pressed != null &&
        back != null &&
        !back.overlaps(pressed)) {
      return;
    }
    unawaited(
      Scrollable.ensureVisible(
        shown,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      ),
    );
    unawaited(
      Scrollable.ensureVisible(
        shown,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      ),
    );
  }

  /// Whether the start of what [context] holds, its first line of text (the whole of it when it holds no text), stands whole in the view of the page that scrolls it.
  static bool _startInView(BuildContext context) {
    final box = context.findRenderObject();
    final page = Scrollable.maybeOf(context)?.context.findRenderObject();
    if (box is! RenderBox ||
        page is! RenderBox ||
        !box.attached ||
        !box.hasSize ||
        !page.attached ||
        !page.hasSize) {
      return false;
    }
    final top = box.localToGlobal(Offset.zero).dy;
    final view = page.localToGlobal(Offset.zero) & page.size;
    final line = _firstLineOf(box) ?? box.size.height;
    return top.isFinite &&
        top >= view.top - 0.5 &&
        top + line <= view.bottom + 0.5;
  }

  /// The height of the first line of the first text under [box], `null` when it holds none.
  static double? _firstLineOf(RenderObject box) {
    if (box is RenderParagraph) {
      return box.hasSize
          ? box.getFullHeightForCaret(const TextPosition(offset: 0))
          : null;
    }
    double? found;
    box.visitChildren((child) => found ??= _firstLineOf(child));
    return found;
  }

  /// Whether [prepared] is still the read ready to send.
  static bool _stillReady(TakeOrderCubit cubit, PreparedTake prepared) =>
      switch (cubit.state) {
        TakeReady(prepared: final now) => identical(now, prepared),
        _ => false,
      };

  /// The take of [prepared]: for a robot of the external Garage Key, « Store your garage key », whose « Done » sends it and whose « Go back », or a tap outside, abandons the read (#318); for a robot of a key of the wallet's words, at once. For a protected order, with the hash of the password the field holds (#245).
  Future<void> _send(TakeOrderCubit cubit, PreparedTake prepared) async {
    if (!_pageShown) return;
    // « Store your garage key » only when the robot of the take is of the external Garage Key, which nothing else backs up (#318, decided on 2026-11-28): with a key of the wallet's words, which comes back with the words, the take is sent at once.
    if (prepared.externalKey) {
      final done = await StoreTokenDialog.show(
        context,
        copy: GarageKeyBackupScope.of(context)?.ofTake(prepared),
      );
      if (!_pageShown || !_stillReady(cubit, prepared)) return;
      if (!done) {
        cubit.back();
        return;
      }
    }
    if (!_protected) {
      unawaited(cubit.confirm());
    } else if (OrderPassword.tryCreate(_password.text) case final password?) {
      unawaited(cubit.confirm(password: password));
    } else {
      // The field is locked from « Take Order » on: never reached, said should it be.
      cubit.back();
      setState(() => _passwordMissing = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final l10n = P2pLocalizations.of(context);
    final order = widget.order;
    final state = widget.canTake
        ? context.watch<TakeOrderCubit>().state
        : const TakeIdle();
    final isRange = order.amount is RangeOrderAmount;
    final input = isRange
        ? TakeAmountInput.read(_amount.text, order)
        : const TakeAmountEmpty();
    final ready = !isRange || input is TakeAmountValid;
    final cubit = widget.canTake ? context.read<TakeOrderCubit>() : null;
    final protected = cubit?.unlisted?.hasPassword ?? false;
    final wrongPassword = switch (state) {
      TakeIdle(problem: TakeWasNotMade(refusal: OrderWrongPassword())) => true,
      _ => false,
    };
    final idle = state is TakeIdle && !_asking;
    final above = <Widget>[
      if (protected)
        _PasswordField(
          controller: _password,
          enabled: idle,
          error: _passwordMissing || wrongPassword,
          onChanged: () {
            if (_passwordMissing) setState(() => _passwordMissing = false);
          },
        ),
    ];
    final coordinator = CoordinatorText.of(
      order.coordinator.longAlias,
      maxCodePoints: CoordinatorText.name,
    );
    // From the press to the trade's screen, the steps in place of the button, the read waiting for the user (the dialog, « Store your garage key ») included (#330).
    final rows = TakeStepRows.of(state, before: _shownRows);
    _shownRows = rows;
    final Widget button = rows != null
        ? TakeStepsCard(key: _stepsKey, rows: rows, coordinator: coordinator)
        : TradeButton(
            key: _takeOrderKey,
            label: l10n.p2pTakeOrder,
            onPressed:
                ready && state is TakeIdle && !state.orderGone && !_asking
                ? () => unawaited(_press())
                : null,
          );
    final under = <Widget>[
      if (protected && _passwordMissing)
        _Line(
          l10n.p2pTakePasswordMissing,
          color: context.bull.error,
          live: true,
        )
      else if (state case TakeIdle(:final problem?))
        _Line(
          key: _problemKey,
          problem.toText(context, coordinator: coordinator),
          color: context.bull.error,
          live: true,
        ),
    ];
    final content = isRange
        ? _RangeTake(
            leading: above,
            order: order,
            controller: _amount,
            input: input,
            takerFee: widget.takerFee,
            enabled: idle,
            onChanged: () => setState(() {}),
            button: ready
                ? button
                : Tooltip(
                    message: l10n.p2pTakeSpecifyAmountFirst,
                    // Opened by a tap, as the reference opens it on touch (`enterTouchDelay={0}`).
                    triggerMode: TooltipTriggerMode.tap,
                    child: button,
                  ),
            under: under,
          )
        : _Column(above: above, button: button, under: under);
    if (!widget.canTake) return content;
    return BlocListener<TakeOrderCubit, TakeOrderState>(
      // A read as it comes, from a preparation: never again for the same read, whose « Retry » gives another state of it.
      listenWhen: (previous, current) =>
          current is TakeSent ||
          (current is TakeReady && previous is! TakeReady) ||
          (current is TakeIdle &&
              current.problem != null &&
              previous is! TakeIdle),
      listener: (_, state) {
        // The page left, or on its way out: nothing of the take shown or sent from it (#341).
        if (!_pageShown) return;
        switch (state) {
          // A step failed: the steps go, « Take Order » and why come back. While the page still followed the steps, why is brought into view once, its start at the top should it be taller than the view (a large text on a small phone, where the page had scrolled far down the steps); never once the user scrolled the page.
          case TakeIdle() when TakeStepsCard.follows(_stepsKey):
            WidgetsBinding.instance.addPostFrameCallback(
              (_) => _revealProblem(),
            );
          case TakeSent(:final record, :final prepared):
            widget.onTaken(record, freshRobot: prepared?.freshRobot);
          case final TakeReady ready:
            unawaited(_onRead(ready));
          case _:
            break;
        }
      },
      child: content,
    );
  }
}

/// The amount field of a range order, its estimate under it, then the button.
class _RangeTake extends StatelessWidget {
  /// What comes above the amount: « Password » of a protected order (#245).
  final List<Widget> leading;
  final PublicOrder order;
  final TextEditingController controller;
  final TakeAmountInput input;
  final double takerFee;
  final bool enabled;
  final VoidCallback onChanged;
  final Widget button;
  final List<Widget> under;

  const _RangeTake({
    required this.leading,
    required this.order,
    required this.controller,
    required this.input,
    required this.takerFee,
    required this.enabled,
    required this.onChanged,
    required this.button,
    required this.under,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final l10n = P2pLocalizations.of(context);
    final formats = P2pFormats.of(context);
    final code = order.currency.isBitcoin
        ? l10n.p2pSatsUnit
        : order.currency.code;
    final error = switch (input) {
      TakeAmountTooLow() => l10n.p2pTakeTooLow,
      TakeAmountTooHigh() => l10n.p2pTakeTooHigh,
      _ => null,
    };
    final sats = switch (input) {
      TakeAmountValid(:final value) => TakerEstimate.takeSats(
        order,
        value,
        takerFee: takerFee,
      ),
      _ => null,
    };
    OutlineInputBorder border(Color color) => OutlineInputBorder(
      borderRadius: BorderRadius.circular(BullRadius.xxs),
      borderSide: BorderSide(color: color),
    );
    final edge = error == null ? colors.outline : colors.error;
    return _Column(
      above: [
        ...leading,
        // The label above the field rather than inside its border: a floating label is kept on one line, which three times the text size would cut on a phone of 320 points.
        // A screen reader hears it as the field's label.
        ExcludeSemantics(
          child: Text(
            l10n.p2pTakeAmountLabel(code),
            style: text.labelLarge?.copyWith(
              color: error == null ? colors.textMuted : colors.error,
            ),
          ),
        ),
        Tooltip(
          message: l10n.p2pTakeAmountHint,
          child: Semantics(
            container: true,
            label: l10n.p2pTakeAmountLabel(code),
            child: TextField(
              controller: controller,
              enabled: enabled,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              // An amount, not words: no suggestion, correction or learning by the keyboard.
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp(r'[0-9.,]')),
                LengthLimitingTextInputFormatter(20),
              ],
              textAlign: TextAlign.center,
              style: text.bodyLarge?.copyWith(color: colors.text),
              onChanged: (_) => onChanged(),
              decoration: InputDecoration(
                errorText: error,
                errorMaxLines: 3,
                filled: true,
                fillColor: colors.surface,
                enabledBorder: border(edge),
                focusedBorder: border(error == null ? colors.primary : edge),
                errorBorder: border(colors.error),
                focusedErrorBorder: border(colors.error),
              ),
            ),
          ),
        ),
      ],
      button: button,
      under: [
        if (sats != null && sats != 0)
          _Line(
            order.type == OrderType.buy
                ? l10n.p2pTakeYouWillSend(formats.sats(sats))
                : l10n.p2pTakeYouWillReceive(formats.sats(sats)),
            color: colors.textMuted,
          ),
        ...under,
      ],
    );
  }
}

/// « Password » of a protected order (#245): the reference's label (`t('Password')`, `components/OrderDetails/index.tsx:550`) above the field, as the amount's, a short line above it, the field typed hidden, and nothing learnt, suggested or corrected by the keyboard.
class _PasswordField extends StatelessWidget {
  final TextEditingController controller;
  final bool enabled;
  final bool error;
  final VoidCallback onChanged;

  const _PasswordField({
    required this.controller,
    required this.enabled,
    required this.error,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.bull;
    final text = Theme.of(context).textTheme;
    final l10n = P2pLocalizations.of(context);
    OutlineInputBorder border(Color color) => OutlineInputBorder(
      borderRadius: BorderRadius.circular(BullRadius.xxs),
      borderSide: BorderSide(color: color),
    );
    final edge = error ? colors.error : colors.outline;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          l10n.p2pTakeProtectedHidden,
          style: text.bodyMedium?.copyWith(color: colors.textMuted),
        ),
        const Gap(BullSpacing.sm),
        // A screen reader hears it as the field's label.
        ExcludeSemantics(
          child: Text(
            l10n.p2pMakePassword,
            style: text.labelLarge?.copyWith(
              color: error ? colors.error : colors.textMuted,
            ),
          ),
        ),
        const Gap(BullSpacing.xs),
        Semantics(
          container: true,
          label: l10n.p2pMakePassword,
          child: TextField(
            controller: controller,
            enabled: enabled,
            obscureText: true,
            keyboardType: TextInputType.visiblePassword,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            textAlign: TextAlign.center,
            style: text.bodyLarge?.copyWith(color: colors.text),
            onChanged: (_) => onChanged(),
            decoration: InputDecoration(
              filled: true,
              fillColor: colors.surface,
              enabledBorder: border(edge),
              disabledBorder: border(colors.outline),
              focusedBorder: border(error ? colors.error : colors.primary),
            ),
          ),
        ),
      ],
    );
  }
}

class _Column extends StatelessWidget {
  final List<Widget> above;
  final Widget button;
  final List<Widget> under;

  const _Column({
    this.above = const [],
    required this.button,
    this.under = const [],
  });

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (final widget in above) ...[widget, const Gap(BullSpacing.sm)],
      button,
      for (final widget in under) ...[const Gap(BullSpacing.xs), widget],
    ],
  );
}

/// A line under the button, which wraps at any text size; a [live] one, what the take gave, is read out when it appears, while the estimate under the amount is not read at each keystroke.
class _Line extends StatelessWidget {
  final String text;
  final Color? color;
  final bool live;

  const _Line(this.text, {super.key, this.color, this.live = false});

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    liveRegion: live,
    child: Text(
      text,
      textAlign: TextAlign.center,
      style: Theme.of(
        context,
      ).textTheme.bodyMedium?.copyWith(color: color ?? context.bull.textMuted),
    ),
  );
}
