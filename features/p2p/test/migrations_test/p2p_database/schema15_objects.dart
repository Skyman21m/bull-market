import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';

import 'generated/schema_v14.dart' as v14;
import 'schema16_objects.dart';

/// The triggers the step to schema 15 makes again (#359, third pull request), whose texts of schema 14 a test restores, in the order a file of schema 14 has them on each table: the sides of a take-over's terms (the taker only), then the two after it on that table, unchanged; the trails' update trigger and first insert; the payments' insert.
const _replaced = [
  'found_terms_side_known',
  'found_terms_of_their_trade',
  'found_terms_inserted_once',
  'trade_trails_forward',
  'trade_trails_of_their_trade',
  'trade_payments_of_their_trade',
];

/// The column of schema 15, a maker's range's smallest amount, removed by [schema15Removed].
const schema15Column = 'ALTER TABLE found_terms DROP COLUMN min_amount';

/// What a test of the step to schema 15 removes from a file the app's own steps brought to schema 15, to make it a file of schema 14 again: the objects of schema 16 ([schema16Removed]), the column of a maker's range ([schema15Column]), then the triggers schema 15 replaced, made again with [triggersOf14], their texts of schema 14.
///
/// The terms of a take-over then have their triggers in the order of a file of schema 14; on the trails and the payments, the triggers made again come after the others, which changes no answer of theirs to a write the tests make (each refuses by `ABORT`, but the oldest of each table, an `IGNORE`, still fired last).
List<String> schema15Removed(List<String> triggersOf14) => [
  // Schema 16's objects first (#282, #285): no object of schema 15 refers to them.
  ...schema16Removed,
  schema15Column,
  for (final name in _replaced) 'DROP TRIGGER $name',
  ...triggersOf14,
];

/// The texts of the triggers schema 15 replaced, as the generated schema 14 makes them, in the order [schema15Removed] makes them again.
Future<List<String>> triggersOf14() async {
  final fourteen = v14.DatabaseAtV14(NativeDatabase.memory());
  final texts = <String>[];
  for (final name in _replaced) {
    final row = await fourteen
        .customSelect(
          'SELECT sql FROM sqlite_master WHERE name = ?',
          variables: [Variable.withString(name)],
        )
        .getSingleOrNull();
    texts.add(
      row?.read<String>('sql') ?? (throw StateError('no $name in schema 14')),
    );
  }
  await fourteen.close();
  return texts;
}
