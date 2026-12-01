# secrets

User secret material — BIP39 mnemonics and raw seeds — behind a custody boundary. `Secrets` manages creation, storage and recovery. A `Secret` is a handle for operations on one stored secret; neither object holds mnemonic words or a seed. The package also keeps the RoboSats Garage Keys of the P2P feature, random keys stored apart from the seeds and never part of a wallet backup, and derives a Garage Key from a secret's words, a BIP85 child that is never stored.

## Public API

<!-- secrets-api:start -->

Generated from `lib/secrets.dart`; update with `make secrets-api-docs`.

Each asynchronous `Future<Result<T, SecretFailure>>` is shown as `T`. Other returns are unchanged. `name:` denotes a required named argument; brackets denote optional arguments and show explicit defaults. Constructors, static members, Object methods and internal members are omitted. Synchronous capability groups are expanded; data and widget values remain leaves.

```text
Secrets
|-- generate([wordCount: MnemonicWordCount.words12]) -> Secret
|-- import(words:, [passphrase:], [acceptOnly:]) -> Secret
|-- fetch(id) -> Secret
|-- list() -> List<SecretEntry>
|-- trash(id) -> void
|-- exists(id) -> bool
|-- contains(words:, [passphrase:]) -> bool
|-- recoverbull
|   |-- restore(vault:, key:, [passphrase:]) -> RestoredVault
|   `-- fingerprint(vault:, key:) -> Fingerprint
|-- databaseKeys(module:)
|   |-- getOrCreate(name:) -> DatabaseKey
|   |-- get(name:) -> DatabaseKey
|   `-- reset(name:) -> void
`-- garageKeys()
    |-- create(slot:) -> GarageKeyMaterial
    |-- import(slot:, bytes:) -> GarageKeyMaterial
    |-- read(slot:) -> GarageKeyMaterial
    `-- delete(slot:) -> void
```

```text
Secret
|-- info -> SecretInfo
|-- id -> Fingerprint
|-- derive
|   |-- descriptors
|   |   |-- bitcoin(network:, scriptType:, [accountIndex: 0]) -> Descriptors
|   |   `-- liquid(network:) -> String
|   |-- bip85
|   |   |-- hex(numBytes:, index:) -> String
|   |   `-- mnemonic(wordCount:, index:, [language: Language.english]) -> List<String>
|   |-- xpub(network:, scriptType:, [accountIndex: 0]) -> String
|   |-- swapKey(network:) -> SwapMasterKey
|   |-- garageKey(network:, index:) -> GarageKeyMaterial
|   `-- wordsNoteKey(network:) -> WordsNoteKeyMaterial
|-- sign
|   |-- psbt(psbt, network:, scriptType:, [accountIndex: 0]) -> String
|   `-- pset(pset, network:) -> String
|-- backup
|   `-- recoverbull([metadata: const {}]) -> ({VaultKey key, EncryptedVault vault})
|-- verify
|   |-- mnemonic(words) -> bool
|   `-- seed(hex) -> bool
|-- silentPayments
|   `-- account(name:, network:, blindbitUrl:, electrumUrl:, dataDir:, dustLimit:, fetchConcurrencyFactor:, matchConcurrencyFactor:, [headerCheckpoint:]) -> SpAccount
`-- widgets
    |-- mnemonicView([key:], failureBuilder:, [style:], [passphraseLabel:], [passphraseLabelStyle:], [placeholder: const SizedBox.shrink()], [wordBuilder:], [layoutBuilder:]) -> MnemonicView
    `-- mnemonicChallenge([key:], tileBuilder:, layoutBuilder:, onSolved:, onMistake:, failureBuilder:, [onProgress:], [style:], [placeholder: const SizedBox.shrink()]) -> MnemonicChallenge
```

<!-- secrets-api:end -->

These trees describe the implemented API, not a future specification. The generator follows the exports of `lib/secrets.dart`, including exported extensions and extension types, so a renamed operation or changed default appears without a second method list to maintain. `make secrets-api-docs-check` detects stale trees in `make checks` and CI. Behavioral documentation below remains maintained by the author of the change.

## Getting started

This minimal Flutter entry point creates a secret and derives its testnet account xpub. It uses the real platform keystore and requires the package's native dependencies to be built. Supply an app-owned temporary directory for Liquid signing in the app composition root; the example uses the platform temporary directory. Displaying secret words additionally requires the host's authentication and screen-capture protection.

<!-- secrets-example:start -->
```dart
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:primitives/primitives.dart';
import 'package:secrets/secrets.dart';

Future<Result<String, SecretFailure>> createAccount(Secrets secrets) async {
  switch (await secrets.generate(wordCount: MnemonicWordCount.words12)) {
    case Ok(:final value):
      return value.derive.xpub(
        network: BitcoinNetwork.testnet,
        scriptType: ScriptType.bip84,
      );
    case Err(:final failure):
      return Err(failure);
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final secrets = Secrets(scratchDirectory: () async => Directory.systemTemp.path);
  final result = await createAccount(secrets);
  runApp(Directionality(
    textDirection: TextDirection.ltr,
    child: Text(switch (result) {
      Ok() => 'Account created',
      Err() => 'Could not create the account',
    }),
  ));
}
```
<!-- secrets-example:end -->

Keep `secret.id`, a `primitives.Fingerprint`, to fetch a new handle later. Import callers supply words once and must release their own copies afterwards; the package does not return those words. `Secret.info` is a metadata snapshot, not a guarantee that a later operation can still read the keystore. Operations re-read their material when needed.

## Lifecycle and listing

`generate` and `import` return a `Secret`. Importing an existing secret returns a dedicated duplicate failure; it never overwrites the existing entry. `contains(words:, passphrase:)` and `exists(id)` are preliminary checks, not proof that a later import or read will succeed. `trash(id)` deletes the secret; checking whether a wallet still needs it belongs to the application.

`list()` returns `List<SecretEntry>`. The sealed family contains usable `Secret` handles and `UnreadableSecret` entries carrying their failure and, when recoverable, their fingerprint. A failure to read the store as a whole remains an `Err`; it must not be interpreted as an empty store or a lost seed. On Android, the platform's `readAll` may fail because of an entry in any namespace. Fetching an individual secret avoids that global read.

## Outputs and custody

| Operation | Output | Sensitivity |
|---|---|---|
| `derive.xpub` | account xpub | reveals addresses |
| `derive.descriptors.bitcoin` | receive/change public descriptors | reveals addresses |
| `derive.descriptors.liquid` | confidential descriptor with its SLIP-77 blinding key | reveals amounts and assets, without spend authority |
| `sign.psbt`, `sign.pset` | signed serialized transaction data | authority for the signed transaction |
| `verify.mnemonic`, `verify.seed` | match or mismatch | no stored material returned |
| `info`, `id` | fingerprint and shape | no key material |
| `derive.bip85.hex`, `derive.bip85.mnemonic` | child entropy or words | spending authority over what the child controls |
| `derive.swapKey` | `SwapMasterKey`, an independent swap credential | spending authority over swaps |
| `derive.garageKey` | `GarageKeyMaterial`, the 32 bytes of a RoboSats Garage Key derived from the words | controls every RoboSats robot derived from it, so the escrow and bond of its trades; no authority over the wallet; one production caller, the shell's `DerivedGarageKeyAdapter` |
| `derive.wordsNoteKey` | `WordsNoteKeyMaterial`, the 32 bytes of the key of the P2P feature's note of the words | reads and writes that note: where every robot of the wallet trades, and which coordinator a restored robot is bound to; no robot and no authority over the wallet; no production caller yet |
| `backup.recoverbull` | encrypted vault and its separate key | together recover the words; store them apart |
| `silentPayments.account` | a live bwk Silent Payments account that scans and signs | ⚠️ bwk receives the stored words and holds them while the account lives; the app gets the account only |
| `databaseKeys(module:).getOrCreate` | module database key | opens the encrypted database |
| `garageKeys().read`, `garageKeys().create`, `garageKeys().import` | `GarageKeyMaterial`, the 32 bytes of a RoboSats Garage Key | controls every RoboSats robot derived from it, so the escrow and bond of its trades; no authority over the wallet |
| `widgets.mnemonicView`, `widgets.mnemonicChallenge` | sealed widgets and events | words rendered on the protected screen |

The stored words, passphrase, seed and master xprv have no public getter. The grouped interface is the only public spelling. Flat implementation methods and widget constructors are internal; applications cannot call them without an analyzer diagnostic. The five derivation operations returning key material are BIP85 hex, BIP85 mnemonic, the swap master key, the derived Garage Key and the key of the note of the words. `silentPayments.account` returns no material to the app, but it is the one operation that hands the stored words to a library: bwk-dart opens an account from a mnemonic only. Backup keys, database keys and Garage Keys are listed separately above.

## Derivation, signing and verification

Account xpub derivation accepts the shared `Network`, either `BitcoinNetwork` or `LiquidNetwork`. Descriptors and signatures remain chain-specific. `accountIndex` defaults to zero and selects the same Bitcoin account for xpub derivation, descriptors and signing. Mnemonic generation and BIP85 mnemonic derivation both use `MnemonicWordCount` through `wordCount`. BIP85 is independent of the network; the application allocates child indices.

Account xpub derivation, Bitcoin signing, BIP85 and swap credentials honor the stored passphrase. Liquid descriptors and signatures derive from words alone and ignore it. A Liquid-network xpub therefore does not necessarily describe the keys in the Liquid descriptor, especially with a passphrase or a different script type. BIP85 can export other languages; stored mnemonic import currently validates English words. Silent Payments cannot honour a passphrase — bwk derives from the words alone — so `silentPayments.account` refuses a secret that has one with `PassphraseUnsupportedFailure`. `derive.garageKey` refuses one too, with the same failure, because the words alone must give that key back.

Signing takes and returns base64 PSBT/PSET strings. Both chains refuse inputs asking for anything other than `SIGHASH_ALL`. A successful Bitcoin signing call may return a partially signed PSBT, as required by payjoin; success does not imply finalization or readiness to broadcast. The caller supplies required key-origin information and decides whether outputs, fees and inputs are acceptable.

`verify.mnemonic(words)` compares words only. `verify.seed(hex)` compares seed bytes, including the stored passphrase in the derivation for a mnemonic secret. A seed-only secret supports seed verification; mnemonic verification returns `MnemonicRequiredFailure`. A match is `Ok(true)`; a different seed or malformed candidate hex is `Ok(false)`; inability to read or check stored material is an `Err`.

Historical seed-only entries support xpub, Bitcoin descriptor and BIP85 derivation. Operations requiring mnemonic words — the current signers, Liquid descriptors, swap credentials, vault backup and word widgets — return `MnemonicRequiredFailure` for those entries. This is an adapter capability, not a claim that raw seeds cannot sign cryptographically.

## Recovery and module keys

`secret.backup.recoverbull(metadata:)` returns `({EncryptedVault vault, VaultKey key})`. `EncryptedVault.json` is the encoded document, not a filesystem path. It contains no key. `secrets.recoverbull.restore(vault:, key:, passphrase:)` decrypts and imports the words internally, returning `RestoredVault`: a `Secret` and the caller's metadata. Restoring a vault whose secret already exists returns the existing handle; direct `import` remains strict about duplicates. The vault contains no passphrase; supply one separately when restoring a passphrase-protected Bitcoin wallet. The app's default wallets never have a passphrase.

`secrets.recoverbull.fingerprint(vault:, key:)` derives the fingerprint of the decrypted words without a passphrase and without accessing the keystore. It never trusts a fingerprint in metadata and never imports a temporary secret. The result can differ from the original secret's fingerprint when that secret had a passphrase. The vault encryption key is derived from the original secret, including its passphrase, even though the encrypted payload contains words alone.

`secrets.databaseKeys(module:)` scopes `getOrCreate(name:)`, `get(name:)` and `reset(name:)` to one module. Inject that handle instead of all of `Secrets`. Creation is serialized within the isolate and occurs only on a clean miss; corrupt entries are never replaced automatically. `get` never creates, and `reset` deletes without regeneration. The module owner must also discard the database encrypted by a reset key.

`secrets.garageKeys()` is the P2P feature's handle on its RoboSats Garage Keys, one per `GarageKeySlot` (`mainnet`, `testnet`); the shell passes it to that feature alone. A stored Garage Key is 32 random bytes drawn by the package, never derived from a seed, never stored with one and never part of a RecoverBull vault: the user keeps a copy of it separately. `create(slot:)` draws a key and `import(slot:, bytes:)` stores one the user restores, both only into an empty slot: any entry already there, readable or not, returns `GarageKeyAlreadyExistsFailure` and nothing is written, since a replaced key loses every robot derived from it. The empty slot is settled with the full read budget, under the lock, so two calls give one key. `read(slot:)` never creates: absence is `SecretNotFoundFailure` after the full budget, and an unusable entry is `GarageKeyCorruptFailure`, kept as it is. `delete(slot:)` removes the entry whatever it holds, the only way out of a corrupt key. Offer to create or import only after `read` returned `SecretNotFoundFailure`, never after a read failure or a locked keystore. `GarageKeyMaterial` prints as `GarageKeyMaterial(•••)` and hands its bytes out only through `bytes`, an unmodifiable view that the custody gate lets the P2P feature read in named files only.

Rules for the P2P feature, which owns the screens:

- Ask for the handle in the foreground composition only. `lib/locator.dart` also composes the WorkManager isolate, whose lock does not serialise with the foreground's.
- Never call `create` or `import` on your own, at startup or in the background; only on a user action. An empty slot holds the package's lock for ~4.5 s plus the reads, and every wallet write (generate, import, restore, trash, database keys) waits behind it.
- An entry the keystore cannot decrypt reads as `FetchSecretFailure`, and `create` or `import` over it fail with `StoreSecretFailure` without writing. If that persists, the only way out is `delete`: offer it, with the warning that the key and its robots are lost unless the user has a copy.
- On Android the plugin writes with `SharedPreferences.Editor.apply()` (flutter_secure_storage 10.3.3), which reaches the disk asynchronously, so a key can be lost if the app dies right after `create`. Show the new key for backup in the same flow, right after `create`.

`secret.derive.garageKey(network:, index:)` derives a Garage Key from the secret's words instead: the first 32 bytes of the BIP85 entropy at `m/83696968'/82796679'/0'/{network}'/{index}'`, the network `0'` for `GarageKeySlot.mainnet` and `1'` for `testnet`, the index `0'` for the first key and the next one for each new key, up to 0x7fffffff. It is computed on each call and stored nowhere, so the words give it back after a reinstall or on another device. The path is built inside the package from the enum and the integer and checked before `bip85_entropy` is called, which would otherwise accept an unhardened step without a word. A secret with a passphrase is refused with `PassphraseUnsupportedFailure` and a seed-only secret with `MnemonicRequiredFailure`; an index out of range is an `ArgumentError` before any keystore read; nothing is logged. The application number `82796679'` (« ROBO » in ASCII decimal) and its purpose `0'` are reserved for this key, and the path, the purpose and the truncation to 32 bytes are frozen once a version that derives a key has shipped: another path gives other keys, so other robots. Whoever holds the words holds these keys too. One production method calls it, `garageKey` of the shell's `DerivedGarageKeyAdapter`: the custody gate refuses `Secret.garageKey` and `SecretDerivation.garageKey` everywhere else.

`secret.derive.wordsNoteKey(network:)` derives the key of the P2P feature's note of the words, N (#81): the first 32 bytes of the BIP85 entropy at `m/83696968'/82796679'/1'/{network}'`, the purpose `1'` of the same application, one key per network, a secp256k1 secret (a `StateError`, never another key, in the case below 2^-127 where the bytes are not one). It is refused as `derive.garageKey` is, for a passphrase or a seed-only secret, computed on each call, stored nowhere and logged nowhere. The note's two other keys are HMACs of it, computed in `packages/robosats`. The path, the purpose and the truncation are frozen with the note's format. The custody gate allows it in one method of the shell's adapter only, and refuses `WordsNoteKeyMaterial.bytes` in every production file until the note is wired.

## Sealed widgets and failures

The host styles the sealed word widgets with `wordBuilder` or `tileBuilder` and arranges them with `layoutBuilder`. `failureBuilder(context, failure, retry)` renders an error and can offer a new read after the keystore unlocks. The challenge reports `onSolved`, `onMistake` and `onProgress`; completing the selection is distinct from successful verification. A keystore failure is never reported as a wrong answer. The host supplies localized messages and owns authentication and capture protection around the screen.

Every asynchronous operation returns `Result<T, SecretFailure>`. Handle failure values at the caller's boundary; do not display diagnostic strings directly. A locked keystore is distinct from a missing secret. Programmer misuse such as a malformed database-key segment remains an `ArgumentError`. Strict value constructors validate their input separately from the asynchronous operation.

`Secrets` and `Secret` cannot be mocked by implementing their classes. Tests install the in-memory keystore from `package:secrets/testing.dart` below the real API. Use it only from test code. The package invariant suite rejects testing imports in its own production sources; the CI import gate and local Dart `make custody-check` reject testing imports, exports and resolved test-support symbols in application and workspace production code.

## Boundary checks and remaining migration

`make custody-ci-check` checks keystore access and the internal seal in CI. Local `make custody-check` resolves production Dart symbols to reject private-key derivation and vault decryption outside this package, the reading of a Garage Key (`GarageKeyMaterial.bytes`, `GarageKey.revealBytes`, `GarageKey.revealBech32`) outside two named files of the P2P feature, and `Secrets.garageKeys` outside the composition root, `AppLocator` in `lib/locator.dart`, the derived Garage Key (`secret.derive.garageKey`) outside one method of the shell's adapter, and the key of the note of the words: `secret.derive.wordsNoteKey` outside one method of the shell's adapter, and `WordsNoteKeyMaterial.bytes` in every production file. Node-based custody and PR governance checks run only in CI; local `make checks` requires Dart/Flutter only. Pre-import scanning, swap-scoped credentials and the public-only xpub decoding adapter have explicit named exceptions. BIP85 child formatting and public-key operations remain allowed. This detects forbidden library operations; it is not a complete information-flow proof.

RecoverBull creation, restoration and backup inspection use the package. Decrypted vaults and their mnemonic no longer reach app presentation state. Pre-import scanning remains in the wallet code until the sync extraction; it is outside the stored-secret lifecycle. The app still receives the documented BIP85 children, swap credential, recovery key and database keys, and the P2P feature its Garage Keys.

## Read next

[doc/design.md](doc/design.md): contracts, passphrase behavior, storage ownership, module layout, custody checks and contributor rules.
