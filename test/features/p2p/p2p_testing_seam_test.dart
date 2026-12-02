import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Every Dart file under [directory], or none when it does not exist.
Iterable<File> _dartFiles(Directory directory) => directory.existsSync()
    ? directory
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('.dart'))
    : const [];

/// The `import`, `export` and `part` directives of [file], each on one line once the formatter's line breaks are removed.
Iterable<String> _directives(File file) => RegExp(
  r'''^\s*(?:import|export|part)\s[^;]*;''',
  multiLine: true,
).allMatches(file.readAsStringSync()).map((match) => match[0] ?? '');

/// Whether [directive] names a file of `lib/src/testing/` of P2P: by its package path anywhere, or, in a library of P2P itself ([inP2p]), by a relative path through a `testing/` folder.
bool _namesP2pTestingFolder(String directive, {required bool inP2p}) =>
    directive.contains('package:p2p/src/testing/') ||
    (inP2p &&
        !directive.contains('package:') &&
        RegExp(r"""['"/]testing/""").hasMatch(directive));

void main() {
  // Tests of the app run with the repository root as working directory.
  final appLibraries = [
    ..._dartFiles(Directory('lib')),
    for (final feature in Directory(
      'features',
    ).listSync().whereType<Directory>())
      ..._dartFiles(Directory('${feature.path}/lib')),
    for (final package in Directory(
      'packages',
    ).listSync().whereType<Directory>())
      ..._dartFiles(Directory('${package.path}/lib')),
  ];

  test('the libraries of the app are found', () {
    expect(appLibraries.length, greaterThan(500));
    expect(
      appLibraries.map((file) => file.path),
      containsAll([
        'lib/locator.dart',
        'features/p2p/lib/p2p.dart',
        'features/p2p/lib/testing.dart',
      ]),
    );
  });

  test('no library of the app imports the test seam of P2P', () {
    // `package:p2p/testing.dart` hands out the real Tor transport and the robot types: it is for tests only.
    final offenders = [
      for (final file in appLibraries)
        if (file.path != 'features/p2p/lib/testing.dart')
          for (final directive in _directives(file))
            if (directive.contains('package:p2p/testing.dart') ||
                (file.path.startsWith('features/p2p/lib/') &&
                    RegExp(r'''['"/]testing\.dart['"]''').hasMatch(directive)))
              '${file.path}: ${directive.trim()}',
    ];

    expect(offenders, isEmpty);
  });

  test(
    'no library of the app imports what the test seam of P2P exports from its `src/testing/`',
    () {
      // The fakes and helpers of `lib/src/testing/` (#345: one writes links of the note of the words, then binds robots from them): only `lib/testing.dart` exports them, and only they import one another (security review of PR 350, R4).
      final offenders = [
        for (final file in appLibraries)
          if (file.path != 'features/p2p/lib/testing.dart' &&
              !file.path.startsWith('features/p2p/lib/src/testing/'))
            for (final directive in _directives(file))
              if (_namesP2pTestingFolder(
                directive,
                inP2p: file.path.startsWith('features/p2p/lib/'),
              ))
                '${file.path}: ${directive.trim()}',
      ];

      expect(offenders, isEmpty);
    },
  );

  test('the check sees an import of `src/testing/`, however it is written', () {
    for (final (directive, inP2p, named) in [
      (
        "import 'package:p2p/src/testing/words_note_testing.dart';",
        false,
        true,
      ),
      (
        "import '../testing/words_note_testing.dart' show recordWordsNoteLinksForTesting;",
        true,
        true,
      ),
      ('import "src/testing/scripted_coordinator.dart";', true, true),
      ("import 'testing/bolt11_test_invoice.dart';", true, true),
      ("import '../domain/words_note_sync.dart';", true, false),
      ("import 'package:secrets/src/testing/fake.dart';", false, false),
    ]) {
      expect(
        _namesP2pTestingFolder(directive, inP2p: inP2p),
        named,
        reason: directive,
      );
    }
  });

  test('the check sees an import of the seam, however it is written', () {
    final folder = Directory.systemTemp.createTempSync();
    addTearDown(() => folder.deleteSync(recursive: true));
    final probe = File('${folder.path}/a.dart')
      ..writeAsStringSync('''
import 'dart:io';
import 'package:p2p/testing.dart'
    show liveCoordinatorTransportForTesting;
export "../testing.dart";
''');

    expect(_directives(probe), hasLength(3));
    expect(
      _directives(probe).where((d) => d.contains('testing.dart')),
      hasLength(2),
    );
  });
}
