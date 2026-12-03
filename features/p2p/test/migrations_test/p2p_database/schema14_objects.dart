import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';

import 'generated/schema_v13.dart' as v13;

/// The four triggers the step to schema 14 makes again (#354, #359), in its order: the terms of a take's, narrowed, the trails' first, widened, and (#359, third pull request) the trails' update and the payments' insert, of the side rather than the origin.
const _replaced = [
  'trade_terms_of_their_trade',
  'trade_trails_of_their_trade',
  'trade_trails_forward',
  'trade_payments_of_their_trade',
];

/// What a test of an older step removes from a file the app's own steps brought to schema 14 (#354, PR A), to make it a file of an older schema again: the terms of a take-over and their five triggers, then the four triggers schema 14 replaced, made again with [triggersOf13], their texts up to schema 13.
List<String> schema14Removed(List<String> triggersOf13) => [
  'DROP TRIGGER found_terms_never_deleted',
  'DROP TRIGGER found_terms_set_once',
  'DROP TRIGGER found_terms_side_known',
  'DROP TRIGGER found_terms_of_their_trade',
  'DROP TRIGGER found_terms_inserted_once',
  'DROP TABLE found_terms',
  for (final name in _replaced) 'DROP TRIGGER $name',
  ...triggersOf13,
];

/// The texts of the four triggers schema 14 replaced, from schema 8 to schema 13, as the generated schema 13 makes them, in the order the step makes them again.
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
