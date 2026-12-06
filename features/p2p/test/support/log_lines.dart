/// What a line of the app's log says after its time, the rest of the line kept whole: `bull_logger` prints `<time>\t<level>\t<message>\t<error>\t<trace>`.
///
/// A figure looked for in a whole line can sit in the digits of its time (#371: `212` in `02:50:48.212072`). Only a time as `DateTime.toIso8601String` writes it, at the start of the line and followed by its tab, is left out: the level, the message, the error and the trace are still searched, and a line that does not start with a time is searched whole.
String afterLogTime(String line) {
  final time = _logTime.matchAsPrefix(line);
  return time == null ? line : line.substring(time.end);
}

/// `2026-12-06T02:50:48.212072` and its tab: the date, the time to the millisecond, then the microseconds when there are some, and a `Z` in UTC.
final RegExp _logTime = RegExp(
  r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}(?:\d{3})?Z?\t',
);
