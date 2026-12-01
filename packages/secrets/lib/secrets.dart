/// Stored mnemonics and raw seeds behind a custody boundary.
///
/// [Secrets] manages creation, import, lookup, listing, deletion, RecoverBull restoration and scoped database keys. It returns [Secret] handles containing only metadata; [SecretEntry] also represents unreadable entries when listing. It also keeps RoboSats Garage Keys of the P2P feature, drawn at random or pasted, which are never part of a wallet backup, and derives a Garage Key from a secret's words, which is never stored and which the P2P feature uses since #81.
///
/// Operations use the grouped API: `secret.derive`, `secret.sign`, `secret.backup`, `secret.verify`, `secret.silentPayments` and `secret.widgets`. Implementations are internal; no public operation returns the stored words or seed. BIP85 children, the swap master key, the derived Garage Key and the key of the P2P feature's note of the words are the documented derived-material outputs. ⚠️ `secret.silentPayments.account` hands the stored words to bwk, which holds them while the account lives; the app never sees them.
///
/// Bitcoin operations honour the mnemonic's passphrase. Liquid uses words alone. RecoverBull encrypts words only and returns its vault and key separately; restoring a passphrase-protected wallet requires that passphrase separately.
///
/// Result-returning methods expose typed [SecretFailure] values. See the README for a complete example and automatically maintained call trees, and `doc/design.md` for the custody contract.
library;

export 'src/public/extensions.dart'
    show
        SecretBackup,
        SecretBip85,
        SecretDerivation,
        SecretDescriptors,
        SecretExtension,
        SecretSigning,
        SecretSilentPayments,
        SecretVerification;
export 'src/public/secret.dart' show Secret, SecretEntry, UnreadableSecret;
export 'src/public/secrets.dart'
    show DatabaseKeys, GarageKeys, Recoverbull, RestoredVault, Secrets;
export 'src/public/types.dart';
export 'src/public/widgets.dart';
