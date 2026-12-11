/// The triggers of the first invoices of each contract (schema 16, #285), in the order the step makes them.
const schema16Triggers = [
  'trade_payout_firsts_never_deleted',
  'trade_payout_firsts_forward',
  'trade_payout_firsts_of_their_trade',
  'trade_payout_firsts_inserted_once',
];

/// What a test of an older step removes from a file the app's own steps brought to the current schema, to make it a file of schema 15 again (and, with what the older steps' helpers remove after it, of an older schema): the four triggers of the first invoices, their table, then the column of the price the create form showed (#282). Schema 16 replaces no object of schema 15, so nothing is made again.
const schema16Removed = [
  for (final name in schema16Triggers) 'DROP TRIGGER $name',
  'DROP TABLE trade_payout_firsts',
  'ALTER TABLE maker_terms DROP COLUMN shown_price',
];
