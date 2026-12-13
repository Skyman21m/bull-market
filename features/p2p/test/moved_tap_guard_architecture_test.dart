import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart' show parseString;
import 'package:analyzer/dart/ast/token.dart';
import 'package:test/test.dart';

/// The hidden condition of `MovedTapGuard` (review of PR 436, C3): a finger is known to the guard only while its up is handled, so that a recognizer above a guarded button that holds the tap back in the gesture arena (a double tap, a selection area, a hold of the arena) would have the button's tap given some 300 ms later, the finger forgotten, and let it through during the delay.
///
/// No guarded button may stand under one. The guarded buttons are the feature's, built on its pages, which stand in the app's shell and use the app's packages: every such name in the code of the app (`lib`), of its packages (`packages/*/lib`) and of the feature (`features/*/lib`) fails this test, wherever it stands, an over-approximation of « an ancestor of a guarded button » that a text scan can be sure of. Whoever adds one checks that no guarded button is under it, and allows that file in [_allowed] with the reason; the list is empty today.
///
/// The sources are tokenized without resolution: comments and strings are not code. Generated files (`*.g.dart`, `*.freezed.dart`, `*.steps.dart`, `generated/`) build no widget and are not read. A recognizer of the app's own that holds the arena under another name is not seen. The widgets of external packages (those of pub, Flutter's own) are not read either: one of them that holds the arena, placed above a guarded button, would not be seen; whoever places such a widget above a guarded button checks it. Flutter's `TextSelectionGestureDetector`, whose tap-and-drag recognizers are named here, was checked: it does not hold the tap (the button's tap comes within the up), so it is not refused (`moved_tap_guard_test.dart`, follow-ups of the review of PR 436, D2).
void main() {
  // Tests run with the package directory as working directory.
  const root = '../..';
  final folders = [
    '$root/lib',
    for (final parent in const ['packages', 'features'])
      for (final member in Directory('$root/$parent').listSync())
        if (member is Directory && Directory('${member.path}/lib').existsSync())
          '${member.path}/lib',
  ];
  final sources = {
    for (final folder in folders)
      for (final file in Directory(folder).listSync(recursive: true))
        if (file is File && _read(file.path))
          file.path.substring(root.length + 1): file.readAsStringSync(),
  };

  test('the scan reads the app, its packages and the feature', () {
    expect(
      sources.keys,
      containsAll([
        'lib/router.dart',
        'packages/bull_ui/lib/bull_ui.dart',
        'features/p2p/lib/src/ui/widgets/moved_tap_guard.dart',
        'features/p2p/lib/src/ui/widgets/trade_button.dart',
      ]),
    );
  });

  test(
    'no recognizer that holds a tap back in the arena stands in the code of the app, its packages or the feature',
    () {
      expect(_refused(sources), isEmpty);
    },
  );

  test('each file allowed is read and still names one of them', () {
    for (final path in _allowed.keys) {
      expect(sources, contains(path), reason: path);
      expect(_heldNames(sources[path] ?? ''), isNotEmpty, reason: path);
    }
  });

  group('the rule bites:', () {
    test('each name in code is seen', () {
      expect(
        _heldNames('''
Widget a(Widget c) => GestureDetector(onDoubleTap: () {}, child: c);
Widget b(Widget c) => InkWell(onDoubleTapDown: (_) {}, onDoubleTapCancel: () {}, child: c);
Widget d(Widget c) => SelectionArea(child: c);
Widget e(Widget c) => SelectableRegion(child: c);
final f = DoubleTapGestureRecognizer();
final g = SerialTapGestureRecognizer();
final h = TapAndPanGestureRecognizer();
final i = TapAndHorizontalDragGestureRecognizer();
class J extends BaseTapAndDragGestureRecognizer {}
void k(int p) => GestureBinding.instance.gestureArena.hold(p);
'''),
        _held,
      );
    });

    test('a file allowed is not refused, the others are', () {
      const doubleTap =
          'Widget a(Widget c) => GestureDetector(onDoubleTap: () {}, child: c);';
      expect(
        _refused(
          const {'lib/a.dart': doubleTap, 'lib/b.dart': doubleTap},
          allowed: const {'lib/a.dart': 'no guarded button under it'},
        ),
        {
          'lib/b.dart': {'onDoubleTap'},
        },
      );
    });

    test('a comment or a string is not', () {
      expect(
        _heldNames('''
// GestureDetector(onDoubleTap: () {})
/// A [SelectionArea] around it.
final s = 'onDoubleTap DoubleTapGestureRecognizer gestureArena';
Widget a(Widget c) => GestureDetector(onTap: () {}, child: c);
'''),
        isEmpty,
      );
    });
  });
}

/// The files allowed to name one of [_held], by their path from the repository's root, each with the reason no guarded button stands under it: empty today.
const _allowed = <String, String>{};

/// The names of the recognizers, the widgets and the parameters that keep the gesture arena open after a tap's up, and of the arena itself.
const _held = {
  'onDoubleTap',
  'onDoubleTapDown',
  'onDoubleTapCancel',
  'DoubleTapGestureRecognizer',
  'SerialTapGestureRecognizer',
  'BaseTapAndDragGestureRecognizer',
  'TapAndPanGestureRecognizer',
  'TapAndHorizontalDragGestureRecognizer',
  'SelectionArea',
  'SelectableRegion',
  'gestureArena',
};

bool _read(String path) =>
    path.endsWith('.dart') &&
    !path.endsWith('.g.dart') &&
    !path.endsWith('.freezed.dart') &&
    !path.endsWith('.steps.dart') &&
    !path.contains('/generated/');

/// The files of [sources] (by path) whose code names one of [_held], with those names, but those [allowed].
Map<String, Set<String>> _refused(
  Map<String, String> sources, {
  Map<String, String> allowed = _allowed,
}) => {
  for (final MapEntry(key: path, value: source) in sources.entries)
    if (!allowed.containsKey(path))
      if (_heldNames(source) case final names when names.isNotEmpty)
        path: names,
};

/// The names of [_held] that [source]'s code names, outside its comments and strings.
Set<String> _heldNames(String source) {
  // A cheap filter first: most files name none of them, even in a comment.
  if (!_held.any(source.contains)) return const {};
  final unit = parseString(content: source, throwIfDiagnostics: false).unit;
  final names = <String>{};
  for (
    Token? token = unit.beginToken;
    token != null && !token.isEof;
    token = token.next
  ) {
    if (token.isIdentifier && _held.contains(token.lexeme)) {
      names.add(token.lexeme);
    }
  }
  return names;
}
