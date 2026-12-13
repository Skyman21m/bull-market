import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart' show parseString;
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:test/test.dart';

/// Every threshold of the text scale in the feature reads the rounded scale of `textScaleOf` (`lib/src/ui/widgets/text_scale.dart`): from Android 14 the system's scaler computes in float and gives its settings a hair under or over their value, 1.2999999523 at ×1.3, which a raw comparison misses (review of PR 436, C1; its follow-ups, D1). This test refuses, in the feature's code outside `text_scale.dart`, every raw read of the scale made to be compared:
/// - `scale(1)`, the scale itself read from a `TextScaler` (`MediaQuery.textScalerOf(context).scale(1)`), compared or not;
/// - `textScaleFactor` and `textScaleFactorOf`, the scale of the former API;
/// - a comparison (`<`, `<=`, `>`, `>=`, `==`, `!=`) of a `scale(…)` read, directly, through arithmetic (`scale(14) / 14 >= 1.5`, `scale(14) > 14`), or through a local variable given such a read (`final factor = scaler.scale(14) / 14;` then `factor >= 1.5`).
///
/// A size computed with the scale (`scale(fontSize)` given to a style, a painter or a scaler) is no comparison and stays allowed, unrounded. Two computations of sizes compare scaled values all the same, which the rule cannot tell from a threshold without resolving their meaning: they are allowed by name in [_allowed], each with its reason. Whoever adds a threshold uses `textScaleOf`; whoever adds a computation that the rule refuses allows it there.
///
/// The sources are parsed without resolution: comments and strings are not code. Generated files are not read. A read that goes through a field, a parameter or another function before it is compared is not seen.
void main() {
  // Tests run with the package directory as working directory.
  final sources = {
    for (final file in Directory('lib').listSync(recursive: true))
      if (file is File && _read(file.path)) file.path: file.readAsStringSync(),
  };

  test('the scan reads the feature\'s code', () {
    expect(
      sources.keys,
      containsAll([
        'lib/src/ui/widgets/text_scale.dart',
        'lib/src/ui/trade/chat_panel.dart',
        'lib/src/ui/trade/successful_panel.dart',
        'lib/src/ui/widgets/filter_sheet.dart',
        'lib/src/ui/widgets/detail_toggle.dart',
        'lib/src/ui/widgets/amount_row.dart',
        'lib/src/ui/trade/payout_breakdown_view.dart',
        ..._allowed.keys,
      ]),
    );
  });

  test(
    'no raw read of the text scale is compared outside `text_scale.dart`: every threshold reads `textScaleOf`',
    () {
      expect(_refused(sources), isEmpty);
    },
  );

  test('each computation allowed is read and still compares the scale', () {
    for (final MapEntry(key: path, value: names) in _allowed.entries) {
      final reads = _rawReads(sources[path] ?? '');
      for (final name in names.keys) {
        expect(
          reads.where((read) => read.within == name),
          isNotEmpty,
          reason: '$path, $name',
        );
      }
    }
  });

  group('the rule bites:', () {
    test('each raw read made to be compared is seen', () {
      final reads = _rawReads('''
bool a(BuildContext context) => MediaQuery.textScalerOf(context).scale(1) >= 1.5;
bool b(BuildContext context) => MediaQuery.textScalerOf(context).scale(1.0) > 1.3;
bool c(BuildContext context) => MediaQuery.textScalerOf(context).scale(14) / 14 >= 1.5;
bool d(BuildContext context) => MediaQuery.textScalerOf(context).scale(14) > 14;
bool e(BuildContext context) {
  final scaler = MediaQuery.textScalerOf(context);
  final factor = scaler.scale(14) / 14;
  final rounded = (factor * 10);
  return rounded >= 15;
}
double f(BuildContext context) => MediaQuery.textScaleFactorOf(context);
double g(MediaQueryData data) => data.textScaleFactor;
double h(BuildContext context) => MediaQuery.textScalerOf(context).scale(1);
''');
      expect(
        {for (final read in reads) read.within},
        {'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h'},
      );
    });

    test('a size computed with the scale, a comment or a string is not', () {
      expect(
        _rawReads('''
// MediaQuery.textScalerOf(context).scale(1) >= 1.5
/// [MediaQueryData.textScaleFactor] is no longer used.
final s = 'scale(1) >= 1.5 textScaleFactor';
bool a(BuildContext context) => textScaleOf(context) >= 1.5;
bool b(BuildContext context) => textScaleOf(context, size: 14) > 1;
TextStyle c(BuildContext context) =>
    TextStyle(fontSize: MediaQuery.textScalerOf(context).scale(14));
TextScaler d(TextScaler scaler) => TextScaler.linear(scaler.scale(12) / 12);
bool e(TextPainter painter, double width) => painter.width > width;
Widget f(Widget child) => Transform.scale(scale: 2, child: child);
'''),
        isEmpty,
      );
    });

    test(
      'a computation allowed by name is not refused, the same elsewhere is',
      () {
        const source = '''
bool a(TextScaler scaler) => scaler.scale(14) > 14;
bool b(TextScaler scaler) => scaler.scale(14) > 14;
''';
        expect(
          _refused(
            const {'lib/x.dart': source},
            allowed: const {
              'lib/x.dart': {'a': 'a computation'},
            },
          ),
          {
            'lib/x.dart': ['b, line 2: scaler.scale(14) > 14'],
          },
        );
      },
    );
  });
}

/// The computations of sizes the rule refuses all the same, by file and by the name of their function or method, each with its reason.
const _allowed = <String, Map<String, String>>{
  'lib/src/ui/widgets/word_fit_text.dart': {
    '_fitted':
        'the scale a text is drawn at, lowered so that its longest word fits: compared with its floor, the text\'s own size, and lowered step by step; a computation of a size, which rounding would change',
  },
  'lib/src/ui/widgets/big_button_height.dart': {
    '_labelLine':
        'the larger of two scaled sizes of a button\'s smallest label (`AutoSizeText`\'s factor, Android\'s own scale of 12 points): a comparison of two sizes, not a threshold',
  },
};

bool _read(String path) =>
    path.endsWith('.dart') &&
    !path.endsWith('.g.dart') &&
    !path.endsWith('.freezed.dart') &&
    !path.endsWith('.steps.dart') &&
    !path.contains('/generated/');

/// The one place that reads the scale raw, to round it.
const _rounding = 'lib/src/ui/widgets/text_scale.dart';

/// The raw reads of [sources] (by path) that the rule refuses, as `function, line N: code`, but those [allowed].
Map<String, List<String>> _refused(
  Map<String, String> sources, {
  Map<String, Map<String, String>> allowed = _allowed,
}) => {
  for (final MapEntry(key: path, value: source) in sources.entries)
    if (path != _rounding)
      if ([
            for (final read in _rawReads(source))
              if (!(allowed[path]?.containsKey(read.within) ?? false))
                '${read.within}, line ${read.line}: ${read.code}',
          ]
          case final refused when refused.isNotEmpty)
        path: refused,
};

/// A raw read of the scale in a source: the function or method it stands [within], its [line] and its [code].
typedef _RawRead = ({String within, int line, String code});

/// The raw reads of the text scale that [source]'s code makes to be compared.
List<_RawRead> _rawReads(String source) {
  // A cheap filter first: most files read no scale.
  if (!source.contains('scale(') && !source.contains('textScaleFactor')) {
    return const [];
  }
  final unit = parseString(content: source, throwIfDiagnostics: false).unit;
  final visitor = _Visitor();
  unit.accept(visitor);
  // The local variables given a read of the scale, function by function, until none is added (`final floor = scale < 1 ? scale : 1.0;`).
  final tainted = <AstNode, Set<String>>{};
  for (var added = true; added;) {
    added = false;
    for (final (within, name, initializer) in visitor.variables) {
      final names = tainted.putIfAbsent(within, () => {});
      if (!names.contains(name) && _readsScale(initializer, names)) {
        names.add(name);
        added = true;
      }
    }
  }
  final reads = <AstNode>[
    ...visitor.direct,
    for (final (within, comparison) in visitor.comparisons)
      if (_readsScale(comparison.leftOperand, tainted[within] ?? const {}) ||
          _readsScale(comparison.rightOperand, tainted[within] ?? const {}))
        comparison,
  ];
  return [
    for (final node in reads)
      (
        within: _nameOf(_within(node)),
        line: unit.lineInfo.getLocation(node.offset).lineNumber,
        code: node.toSource(),
      ),
  ];
}

/// Whether [expression] is a `scale(…)` read or one of [tainted], as it is, in parentheses, through arithmetic, a sign or either branch of a condition; a read given to a call (a painter's, a scaler's) is a computation, not this value.
bool _readsScale(Expression? expression, Set<String> tainted) =>
    switch (expression) {
      ParenthesizedExpression(:final expression) => _readsScale(
        expression,
        tainted,
      ),
      final MethodInvocation invocation => _isScaleRead(invocation),
      SimpleIdentifier(:final name) => tainted.contains(name),
      BinaryExpression(:final operator, :final leftOperand, :final rightOperand)
          when _arithmetic.contains(operator.lexeme) =>
        _readsScale(leftOperand, tainted) || _readsScale(rightOperand, tainted),
      PrefixExpression(:final operand) => _readsScale(operand, tainted),
      ConditionalExpression(:final thenExpression, :final elseExpression) =>
        _readsScale(thenExpression, tainted) ||
            _readsScale(elseExpression, tainted),
      _ => false,
    };

const _arithmetic = {'+', '-', '*', '/', '~/'};
const _comparisons = {'<', '<=', '>', '>=', '==', '!='};

/// Whether [invocation] is `….scale(x)` with one positional argument, as a `TextScaler`'s (not `Transform.scale(scale: …)`).
bool _isScaleRead(MethodInvocation invocation) =>
    invocation.methodName.name == 'scale' &&
    invocation.argumentList.arguments.length == 1 &&
    invocation.argumentList.arguments.single is! NamedExpression;

/// The function or method declared at the top of the unit or in a class that [node] stands in.
AstNode? _within(AstNode node) => node.thisOrAncestorMatching(
  (node) =>
      node is MethodDeclaration ||
      (node is FunctionDeclaration && node.parent is CompilationUnit) ||
      (node is TopLevelVariableDeclaration),
);

String _nameOf(AstNode? node) => switch (node) {
  MethodDeclaration(:final name) => name.lexeme,
  FunctionDeclaration(:final name) => name.lexeme,
  TopLevelVariableDeclaration(:final variables) =>
    variables.variables.first.name.lexeme,
  _ => '',
};

class _Visitor extends RecursiveAstVisitor<void> {
  /// The reads refused wherever they stand: `scale(1)`, `textScaleFactor`.
  final direct = <AstNode>[];

  /// The comparisons, with the function they stand in.
  final comparisons = <(AstNode, BinaryExpression)>[];

  /// The local variables given a value, with the function they stand in.
  final variables = <(AstNode, String, Expression?)>[];

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (_isScaleRead(node)) {
      final argument = node.argumentList.arguments.single;
      if ((argument is IntegerLiteral && argument.value == 1) ||
          (argument is DoubleLiteral && argument.value == 1)) {
        direct.add(node);
      }
    }
    super.visitMethodInvocation(node);
  }

  /// A documentation comment's references (`[MediaQueryData.textScaleFactor]`) are parsed as identifiers: no code.
  @override
  void visitComment(Comment node) {}

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    if (node.name == 'textScaleFactor' || node.name == 'textScaleFactorOf') {
      direct.add(node);
    }
    super.visitSimpleIdentifier(node);
  }

  @override
  void visitBinaryExpression(BinaryExpression node) {
    if (_comparisons.contains(node.operator.lexeme)) {
      if (_within(node) case final within?) comparisons.add((within, node));
    }
    super.visitBinaryExpression(node);
  }

  @override
  void visitVariableDeclaration(VariableDeclaration node) {
    if (_within(node) case final within?) {
      variables.add((within, node.name.lexeme, node.initializer));
    }
    super.visitVariableDeclaration(node);
  }
}
