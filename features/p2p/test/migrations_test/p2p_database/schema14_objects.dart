import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';

import 'generated/schema_v13.dart' as v13;

/// What a test of an older step removes from a file the app's own steps brought to schema 14 (#354, PR A), to make it a file of an older schema again: the terms of a take-over and their five triggers, then the trails' first trigger, made again with [trailsTriggerOf13], its text up to schema 13.
List<String> schema14Removed(String trailsTriggerOf13) => [
  'DROP TRIGGER found_terms_never_deleted',
  'DROP TRIGGER found_terms_set_once',
  'DROP TRIGGER found_terms_side_known',
  'DROP TRIGGER found_terms_of_their_trade',
  'DROP TRIGGER found_terms_inserted_once',
  'DROP TABLE found_terms',
  'DROP TRIGGER trade_trails_of_their_trade',
  trailsTriggerOf13,
];

/// The text of the trails' first trigger from schema 8 to schema 13, as the generated schema 13 makes it.
Future<String> trailsTriggerOf13() async {
  final thirteen = v13.DatabaseAtV13(NativeDatabase.memory());
  final row = await thirteen
      .customSelect(
        'SELECT sql FROM sqlite_master WHERE name = ?',
        variables: [Variable.withString('trade_trails_of_their_trade')],
      )
      .getSingleOrNull();
  await thirteen.close();
  return row?.read<String>('sql') ??
      (throw StateError('no trails\' trigger in schema 13'));
}
