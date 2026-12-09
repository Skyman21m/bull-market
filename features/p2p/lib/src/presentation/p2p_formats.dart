import 'package:flutter/widgets.dart';
import 'package:intl/intl.dart';
import 'package:robosats/robosats.dart';

import '../../generated/l10n/p2p_localizations.dart';
import '../domain/taker_estimate.dart';

/// How the P2P screens write numbers and durations: the rules of the official client, in the conventions of the user's language.
///
/// Amounts keep 4 significant digits and ranges are written `min-max`, as `amountToString` does in the official client; separators and percent signs follow the locale.
final class P2pFormats {
  final P2pLocalizations _l10n;
  final String _locale;

  P2pFormats(this._l10n) : _locale = _l10n.localeName;

  factory P2pFormats.of(BuildContext context) =>
      P2pFormats(P2pLocalizations.of(context));

  /// An amount in the currency of an order, rounded to 4 significant digits.
  String amount(FiatAmount amount) {
    final rounded = double.parse(amount.value.toStringAsPrecision(4));
    return (NumberFormat.decimalPattern(
      _locale,
    )..maximumFractionDigits = 8).format(rounded);
  }

  /// The amount of the payout prompt (« Before letting you send {{amountFiat}} {{currencyCode}} »), as the official client writes it (`TradeBox/Prompts/Payout.tsx:63-71`): at most 4 decimals, not significant digits, with the separators of the language; an amount in bitcoin in sats.
  String payoutAmount(double value, {required bool inBitcoin}) =>
      (NumberFormat.decimalPattern(_locale)..maximumFractionDigits = 4).format(
        inBitcoin ? value * 100000000 : value,
      );

  /// The amount of an order: `100` for a fixed amount, `50-300` for a range.
  String orderAmount(OrderAmount amount) => switch (amount) {
    FixedOrderAmount(:final amount) => this.amount(amount),
    RangeOrderAmount(:final min, :final max) =>
      '${this.amount(min)}-${this.amount(max)}',
  };

  /// A number typed in the create form (#181), exactly as it is read and sent: every decimal it has, up to the 8 an amount keeps, with the separators of the locale, never rounded to significant digits as the reference's summary rounds it (`amountToString`, 4 digits), so that the summary shows what the request sends.
  String typedNumber(double value) => (NumberFormat.decimalPattern(
    _locale,
  )..maximumFractionDigits = 8).format(value);

  /// A number of sats, with the thousands separator of the locale.
  String sats(int sats) => NumberFormat.decimalPattern(_locale).format(sats);

  /// A number of sats held as a `BigInt`, with the thousands separator of the locale: exact while it fits an `int`, the nearest double's digits beyond (a figure computed from a price, never one the wallet pays).
  ///
  /// A negative one is written with the minus sign (U+2212), as the owner's validated page writes « −320 » (#250): display only, never read back nor sent.
  String bigSats(BigInt sats) => _minus(
    sats.isValidInt
        ? this.sats(sats.toInt())
        : NumberFormat.decimalPattern(_locale).format(sats.toDouble()),
  );

  /// How far an amount is from the one expected (#180), from hundredths of a percent already rounded away from zero: with its sign and 2 decimals, such as `+10.01%` or `−2.50%`.
  String gap(BigInt hundredths) {
    final text = _percent(
      hundredths.toDouble() / 100,
      minDecimals: 2,
      maxDecimals: 2,
    );
    return hundredths > BigInt.zero ? '+$text' : _minus(text);
  }

  /// [text] with its hyphen-minus written as the minus sign (U+2212), as the owner's validated page writes « −0.03 % » (#250): for the display of a gap or of sats taken off, never for a figure read back.
  static String _minus(String text) => text.replaceFirst('-', '\u2212');

  /// The size of a gap (#250), from the same hundredths of a percent, without its sign, for a sentence that says « more » itself: `0.34%` for `+0.34%`.
  String gapSize(BigInt hundredths) => _percent(
    hundredths.abs().toDouble() / 100,
    minDecimals: 2,
    maxDecimals: 2,
  );

  /// [text] with its rate's unit (« USD/BTC ») kept on one line: a word joiner (U+2060, drawn as nothing) after its slash, after which the line breaker would otherwise break, leaving « USD/ » at the end of a line and « BTC » on the next on a phone of 320 points: from the usual text size in an order's details, at three times in the price alert's figures (follow-ups of #270). The words are the same; a screen reader says nothing of the joiner.
  static String rateUnitWhole(String text) =>
      text.replaceAll('/BTC', '/\u2060BTC');

  /// A price of a bitcoin, as the reference writes « Order current rate »: 5 significant digits (`toPrecision(5)`, `components/MakerForm/MakerForm.tsx:168`), then the language's number format, which keeps at most 3 decimals (`new Intl.NumberFormat(settings.language)`, `:515`, `:1349`): `71,657`, `110,000`, `33.457`.
  String orderRate(double price) =>
      (NumberFormat.decimalPattern(_locale)..maximumFractionDigits = 3).format(
        double.parse(price.toStringAsPrecision(5)),
      );

  /// A threshold given as a fraction, as a whole percentage such as `10%`.
  String threshold(double fraction) =>
      _percent(fraction * 100, minDecimals: 0, maxDecimals: 0);

  /// The amount of a swap order, given in BTC, as the sats the official client writes for it (`btcToSatsString`): `5,120,000`, or `min-max` for a range.
  String btcAmountInSats(OrderAmount amount) {
    // The package reads at most 1e10 BTC, so the sats fit in an int.
    String inSats(FiatAmount btc) => sats((btc.value * 100000000).round());
    return switch (amount) {
      FixedOrderAmount(:final amount) => inSats(amount),
      RangeOrderAmount(:final min, :final max) =>
        '${inSats(min)}-${inSats(max)}',
    };
  }

  /// The sats of an estimate: one number, or `min-max` for a range.
  String estimate(TakerEstimate estimate) => estimate.isRange
      ? '${sats(estimate.minSats)}-${sats(estimate.maxSats)}'
      : sats(estimate.maxSats);

  /// A price per bitcoin, rounded to the unit as the official client shows it.
  String price(double price) =>
      NumberFormat.decimalPattern(_locale).format(price.round());

  /// The premium of an order with its sign and percent sign, such as `+2.0%`: at least one decimal, at most 4 like the official client.
  String premium(Premium premium) {
    final text = _percent(premium.percent, minDecimals: 1, maxDecimals: 4);
    return premium.percent > 0 ? '+$text' : text;
  }

  /// The day of a moment of the device's clock, in the conventions of the locale, such as `11/20` (`20/11` in French): when a coordinator showed a trade with other terms (#231).
  String day(DateTime at) => DateFormat.Md(_locale).format(at.toLocal());

  /// The time of a moment of the device's clock, hours and minutes, such as `14:05`.
  String time(DateTime at) => DateFormat.Hm(_locale).format(at.toLocal());

  /// The premium as a bare number, for a sentence that writes the percent sign itself.
  String premiumNumber(Premium premium) =>
      (NumberFormat.decimalPattern(_locale)
            ..minimumFractionDigits = 1
            ..maximumFractionDigits = 4)
          .format(premium.percent);

  /// A plain number in the conventions of the locale, such as the default bond in a sentence that writes the percent sign itself.
  String number(double value) => (NumberFormat.decimalPattern(
    _locale,
  )..maximumFractionDigits = 2).format(value);

  /// The premium of an order when its price is unknown, as the official client writes it: no sign, at most 2 decimals, such as `2%`.
  String premiumOverMarket(Premium premium) =>
      _percent(premium.percent, minDecimals: 0, maxDecimals: 2);

  /// How far Tor has got in starting, a whole percentage such as `42%`.
  String torProgress(int percent) =>
      _percent(percent.toDouble(), minDecimals: 0, maxDecimals: 0);

  /// The bond of an order, such as `3%`.
  String bond(BondSize bond) =>
      _percent(bond.percent, minDecimals: 0, maxDecimals: 2);

  /// A fee given as a fraction, in percent with 3 decimals like the fee row of the official client: `0.00025` is `0.025%`.
  String fee(double fraction) =>
      _percent(fraction * 100, minDecimals: 3, maxDecimals: 3);

  /// The on-chain payout fee of a coordinator, with one decimal as the official client's fee row writes it (`toFixed(1)`).
  String swapFee(double percent) =>
      _percent(percent, minDecimals: 1, maxDecimals: 1);

  /// The on-chain payout fee of the coordinator dialog, with 3 significant digits as the official client writes it there (`toPrecision(3)`): `3.44%`, `0.500%`.
  String swapFeeRate(double percent) => _threeDigitsPercent(percent);

  /// The premium at the centre of the depth chart, a whole number such as `2%` or `-1%`: it is a median cut to a whole number, so decimals would claim a precision it does not have.
  String chartCenterPremium(double percent) =>
      _percent(percent, minDecimals: 0, maxDecimals: 0);

  /// A tick of the premium axis of the depth chart, such as `-2.5%`.
  String chartPremium(double percent) =>
      _percent(percent, minDecimals: 0, maxDecimals: 4);

  /// A tick of the price axis of the depth chart, in the short notation of the locale with every decimal it needs, as the official client writes `93.02K` or `1.2M`.
  String chartPrice(double price) => (NumberFormat.compact(
    locale: _locale,
  )..maximumFractionDigits = 6).format(price);

  /// A tick of the bitcoin axis of the depth chart, such as `0.05`.
  String chartBtc(double btc) => (NumberFormat.decimalPattern(
    _locale,
  )..maximumFractionDigits = 8).format(btc);

  String _threeDigitsPercent(double percent) {
    final precise = percent.toStringAsPrecision(3);
    final dot = precise.indexOf('.');
    final decimals = dot < 0 || precise.contains('e')
        ? 0
        : precise.length - dot - 1;
    return _percent(
      double.parse(precise),
      minDecimals: decimals,
      maxDecimals: decimals,
    );
  }

  /// A number of sats that need not be whole, such as the size limit of a young coordinator, which the official client prints with its decimals.
  String satsAmount(double sats) => (NumberFormat.decimalPattern(
    _locale,
  )..maximumFractionDigits = 8).format(sats);

  /// A number of the trade summary as the official client writes it with `pn` (`utils/prettyNumbers.ts`): every decimal the coordinator gave, no rounding, with the separators of the language where `pn` always writes « 1,234.5 ».
  String summaryNumber(double value) => (NumberFormat.decimalPattern(
    _locale,
  )..maximumFractionDigits = 8).format(value);

  /// The trade fee's percent of the trade summary, from the fraction the coordinator gives: `parseFloat((fraction * 100).toPrecision(3))` (`TradeBox/TradeSummary.tsx`), so `0.00175` is `0.175`.
  String summaryFeePercent(double fraction) =>
      summaryNumber(double.parse((fraction * 100).toStringAsPrecision(3)));

  /// The contract's price of the trade summary: `pn(rate.toPrecision(7))` (`TradeBox/TradeSummary.tsx`), 7 significant digits with their trailing zeros, `91234.50` for 91234.5.
  String summaryRate(double rate) {
    final precise = rate.toStringAsPrecision(7);
    if (precise.contains('e')) return summaryNumber(double.parse(precise));
    final dot = precise.indexOf('.');
    final decimals = dot < 0 ? 0 : precise.length - dot - 1;
    return (NumberFormat.decimalPattern(_locale)
          ..minimumFractionDigits = decimals
          ..maximumFractionDigits = decimals)
        .format(double.parse(precise));
  }

  /// A count, such as the number of public orders of a coordinator.
  String count(int count) => NumberFormat.decimalPattern(_locale).format(count);

  /// A volume in BTC with 8 decimals, as the official client writes the volumes of a coordinator (`toFixed(8)`).
  String btc(double btc) =>
      (NumberFormat.decimalPattern(_locale)
            ..minimumFractionDigits = 8
            ..maximumFractionDigits = 8)
          .format(btc);

  /// The non-KYC premium of the last 24 hours, which the coordinator rounds to 2 decimals: `0.95%`.
  String nonKycPremium(double percent) =>
      _percent(percent, minDecimals: 0, maxDecimals: 2);

  String _percent(
    double percent, {
    required int minDecimals,
    required int maxDecimals,
  }) =>
      (NumberFormat.percentPattern(_locale)
            ..minimumFractionDigits = minDecimals
            ..maximumFractionDigits = maxDecimals)
          .format(percent / 100);

  /// The time left on the expiry ring of the book: whole hours, or minutes under one hour, rounded as the official client does.
  String ringTime(Duration left) {
    final millis = left.inMilliseconds.abs();
    final hours = (millis / Duration.millisecondsPerHour).round();
    if (hours > 0) return _l10n.p2pDurationHours('$hours');
    final minutes = (millis / Duration.millisecondsPerMinute).round();
    return _l10n.p2pDurationMinutes('$minutes');
  }

  /// The deposit time of an order: `3h`, `1h 30m` or `45m`.
  String depositTime(Duration duration) {
    final hours = duration.inHours;
    final minutes = duration.inMinutes - hours * 60;
    if (hours > 0 && minutes > 0) {
      return _l10n.p2pDurationHoursMinutes('$hours', _twoDigits(minutes));
    }
    if (hours > 0) return _l10n.p2pDurationHours('$hours');
    return _l10n.p2pDurationMinutes(_twoDigits(minutes));
  }

  /// The live countdown of an order: `17h 04m 12s`.
  String countdown(Duration left) {
    final hours = left.inHours;
    final minutes = left.inMinutes - hours * 60;
    final seconds = left.inSeconds - left.inMinutes * 60;
    return _l10n.p2pCountdownHms(
      '$hours',
      _twoDigits(minutes),
      _twoDigits(seconds),
    );
  }

  static String _twoDigits(int value) => value.toString().padLeft(2, '0');
}
