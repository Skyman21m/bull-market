import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart' show parseString;
import 'package:analyzer/dart/ast/ast.dart';
import 'package:test/test.dart';

/// Only the avatars' adapter, `IsolateRobotAvatars` (`lib/src/data/isolate_robot_avatars.dart`), reaches `package:robohash` (#22, review of the pull request).
///
/// A drawing is a synchronous call into the crate that takes tens of milliseconds: the adapter makes it in an isolate of its own, and a call from anywhere else could freeze the UI isolate. The rule covers the `lib/` folders of the whole workspace (the app's, every feature's and every package's but `robohash`'s own), read from here as `wallet_shell_architecture_test.dart` reads the app's files: an import, an export, and each URI of a conditional one.
/// The sources are parsed without resolution, only those whose text names `robohash` at all.
void main() {
  // Tests run with the package directory as working directory.
  const workspace = '../..';
  final sources = <String, String>{
    for (final folder in _libFolders(workspace))
      for (final file in Directory(folder).listSync(recursive: true))
        if (file is File && file.path.endsWith('.dart'))
          file.path.substring(workspace.length + 1): file.readAsStringSync(),
  };

  test('the scan reads the lib/ folders of the workspace', () {
    expect(
      sources.keys,
      containsAll([
        'features/p2p/lib/src/data/isolate_robot_avatars.dart',
        'features/p2p/lib/src/ui/widgets/robot_avatar_images.dart',
        'lib/main.dart',
        'packages/robosats/lib/robosats.dart',
      ]),
    );
    expect(
      sources.keys.where((path) => path.startsWith('packages/robohash/')),
      isEmpty,
    );
  });

  test('only the avatars\' adapter reaches package:robohash', () {
    expect(_reaching(sources), {
      'features/p2p/lib/src/data/isolate_robot_avatars.dart',
    });
  });

  group('the rule bites:', () {
    for (final (label, source) in [
      ('an import', "import 'package:robohash/robohash.dart';"),
      ('an import of its src', "import 'package:robohash/src/native.dart';"),
      ('an export', "export 'package:robohash/robohash.dart';"),
      (
        'a conditional import',
        "import 'dart:core' if (dart.library.io) 'package:robohash/robohash.dart';",
      ),
    ]) {
      test(label, () {
        expect(_reaching({'zz_evasion.dart': source}), {'zz_evasion.dart'});
      });
    }

    test('but not a comment, a string or a lookalike package', () {
      expect(
        _reaching({
          'zz_comment.dart':
              "// import 'package:robohash/robohash.dart';\nconst a = 'package:robohash/robohash.dart';",
          'zz_lookalike.dart': "import 'package:robohash_other/robohash.dart';",
        }),
        isEmpty,
      );
    });
  });
}

/// The `lib/` folders of the workspace: the app's, and each feature's and package's, but `packages/robohash`'s own.
List<String> _libFolders(String workspace) => [
  '$workspace/lib',
  for (final parent in ['features', 'packages'])
    for (final member in Directory('$workspace/$parent').listSync())
      if (member is Directory &&
          member.path != '$workspace/packages/robohash' &&
          Directory('${member.path}/lib').existsSync())
        '${member.path}/lib',
];

/// The files of [sources] whose directives reach `package:robohash`.
Set<String> _reaching(Map<String, String> sources) => {
  for (final MapEntry(key: path, value: source) in sources.entries)
    if (source.contains('robohash') && _reachesRobohash(source)) path,
};

bool _reachesRobohash(String source) {
  final unit = parseString(content: source, throwIfDiagnostics: false).unit;
  for (final directive in unit.directives.whereType<NamespaceDirective>()) {
    final uris = [
      directive.uri.stringValue,
      for (final configuration in directive.configurations)
        configuration.uri.stringValue,
    ];
    if (uris.any((uri) => uri != null && uri.startsWith('package:robohash/'))) {
      return true;
    }
  }
  return false;
}
