import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart' show RobosatsNetwork, WordsNoteKeys;

import 'p2p_failure.dart';

/// Where the keys of the note of the words come from (#81, design note `docs/design/garage-key-from-the-words.md` § 4, « Its keys »): N from the words of the default wallet, then W and V from N.
///
/// The one implementation, `WordsNoteKeyReader`, is the one place of the app where the bytes of N become keys, as the custody gate checks; tests give their own.
abstract interface class WordsNoteKeySource {
  /// The keys of the note of [network], derived again at each call, never kept by the source; or why the words cannot give them (no default wallet, a passphrase, a secret without words, a keystore locked or unreadable), in which case the note is simply absent.
  ///
  /// The caller holds them for one pass of the synchronisation only, a reading or a write, never in a field, a state or a log line.
  Future<Result<WordsNoteKeys, P2pFailure>> keysOf(RobosatsNetwork network);
}
