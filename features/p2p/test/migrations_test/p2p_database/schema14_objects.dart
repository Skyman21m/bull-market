import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';

import 'generated/schema_v13.dart' as v13;
import 'schema16_objects.dart';

/// The triggers the steps to schema 14 and 15 make again, whose texts up to schema 13 are restored: the terms of a take's, narrowed, and the trails' first, widened (schema 14, #354, #359); the trails' update trigger and the payments' insert trigger, a maker's contracts by the side (schema 15, #359, third pull request), whose texts of schema 14 are those of schema 13.
const _replaced = [
  'trade_terms_of_their_trade',
  'trade_trails_of_their_trade',
  'trade_trails_forward',
  'trade_payments_of_their_trade',
];

/// What a test of an older step removes from a file the app's own steps brought to the current schema, to make it a file of an older schema than 14 again: the objects of schema 16 ([schema16Removed]), the column that says a selection is the default of a first opening (#364), the terms of a take-over (#354, PR A; their column of schema 15 with them) and their five triggers, then the four triggers schemas 14 and 15 replaced, made again with [triggersOf13], their texts up to schema 13.
List<String> schema14Removed(List<String> triggersOf13) => [
  // Schema 16's objects first (#282, #285): no object of an older schema refers to them.
  ...schema16Removed,
  'ALTER TABLE selected_garage_keys DROP COLUMN by_default',
  'DROP TRIGGER found_terms_never_deleted',
  'DROP TRIGGER found_terms_set_once',
  'DROP TRIGGER found_terms_side_known',
  'DROP TRIGGER found_terms_of_their_trade',
  'DROP TRIGGER found_terms_inserted_once',
  'DROP TABLE found_terms',
  for (final name in _replaced) 'DROP TRIGGER $name',
  ...triggersOf13,
];

/// The texts of the four triggers schemas 14 and 15 replaced, from schema 8 to schema 13, as the generated schema 13 makes them, in the order the step makes them again.
Future<List<String>> triggersOf13() async {
  final thirteen = v13.DatabaseAtV13(NativeDatabase.memory());
  final texts = <String>[];
  for (final name in _replaced) {
    final row = await thirteen
        .customSelect(
          'SELECT sql FROM sqlite_master WHERE name = ?',
          variables: [Variable.withString(name)],
        )
        .getSingleOrNull();
    texts.add(
      row?.read<String>('sql') ?? (throw StateError('no $name in schema 13')),
    );
  }
  await thirteen.close();
  return texts;
}
