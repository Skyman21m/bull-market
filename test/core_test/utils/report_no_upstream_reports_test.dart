// This fork sends no error report to the upstream wallet's Sentry, in any
// build (#278, decided on 2026-12-10). The cut is the DSN: empty, it disables
// the SDK, which is what a debug build already does.

import 'dart:io';

import 'package:bb_mobile/core/utils/constants.dart';
import 'package:bb_mobile/core/utils/report.dart';
import 'package:bull_logger/bull_logger.dart' show ReportCategory;
import 'package:flutter_test/flutter_test.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() async {
    await Sentry.close();
    Report.consent = false;
  });

  test('the DSN of the fork is empty', () {
    expect(ApiServiceConstants.sentryDsn, isEmpty);
  });

  for (final consent in [true, false]) {
    test('the SDK set up as a release build does sends nothing, '
        '${consent ? 'with' : 'without'} a consent recorded', () async {
      final transport = _RecordingTransport();
      // What `Report._initSentry` gives a release build:
      // `kReleaseMode ? ApiServiceConstants.sentryDsn : ''`. The transport is
      // replaced, so that no request can leave whatever the DSN.
      await Sentry.init((options) {
        options.dsn = ApiServiceConstants.sentryDsn;
        options.transport = transport;
        options.beforeSend = (event, hint) => Report.consent ? event : null;
      });
      Report.consent = consent;

      // The routes of `log.severe` and `log.shout`.
      await Report.error(exception: StateError('boom'), stackTrace: _stack);
      await Report.shout(
        message: 'install',
        category: ReportCategory.migration,
      );
      await Report.shout(
        message: 'fault',
        exception: StateError('boom'),
        stackTrace: _stack,
      );
      // And the SDK called directly, as its automatic integrations would.
      await Sentry.captureException(StateError('boom'), stackTrace: _stack);
      await Sentry.captureMessage('message');
      await _settle();

      expect(Sentry.isEnabled, isFalse);
      expect(transport.sent, isEmpty);
    });
  }

  test('the report path takes its DSN from the constant only', () {
    final source = File('lib/core/utils/report.dart').readAsStringSync();

    expect(
      source,
      contains(
        "options.dsn = kReleaseMode ? ApiServiceConstants.sentryDsn : '';",
      ),
    );
    final assignments = RegExp(r'\bdsn\s*[:=]');
    final inits = RegExp(r'\b(SentryFlutter|Sentry)\.init\(');
    for (final file in _dartSources()) {
      final text = file.readAsStringSync();
      final path = file.path;
      if (path.endsWith('lib/core/utils/report.dart')) {
        expect(assignments.allMatches(text), hasLength(1), reason: path);
        expect(inits.allMatches(text), hasLength(1), reason: path);
      } else {
        expect(text, isNot(matches(assignments)), reason: path);
        expect(text, isNot(matches(inits)), reason: path);
      }
    }
  });

  test('no Sentry endpoint is left in the app, its packages or the '
      'native projects', () {
    final endpoints = RegExp(
      r'cc\.bullbitcoin\.com|ingest\.[a-z.]*sentry\.io|io\.sentry\.dsn|'
      r'SentryDsn|SENTRY_DSN',
    );
    final files = [
      ..._dartSources(),
      ..._files(Directory('android'), const ['.xml', '.gradle', '.kts', '.kt']),
      ..._files(Directory('ios'), const ['.plist', '.swift', '.m', '.h']),
    ];
    expect(files, isNotEmpty);
    for (final file in files) {
      expect(
        file.readAsStringSync(),
        isNot(matches(endpoints)),
        reason: file.path,
      );
    }
  });
}

final _stack = StackTrace.current;

/// `Report.error` captures in a microtask, and the SDK sends asynchronously.
Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Iterable<File> _dartSources() => [
  ..._files(Directory('lib'), const ['.dart']),
  for (final root in ['packages', 'features'])
    for (final member in Directory(root).listSync().whereType<Directory>())
      ..._files(Directory('${member.path}/lib'), const ['.dart']),
];

Iterable<File> _files(Directory root, List<String> extensions) sync* {
  if (!root.existsSync()) return;
  for (final entity in root.listSync(recursive: true, followLinks: false)) {
    if (entity is! File) continue;
    final segments = entity.uri.pathSegments;
    if (segments.contains('build') ||
        segments.contains('.dart_tool') ||
        segments.contains('Pods') ||
        segments.contains('.gradle')) {
      continue;
    }
    if (extensions.any(entity.path.endsWith)) yield entity;
  }
}

class _RecordingTransport implements Transport {
  final sent = <SentryEnvelope>[];

  @override
  Future<SentryId?> send(SentryEnvelope envelope) async {
    sent.add(envelope);
    return SentryId.newId();
  }
}
