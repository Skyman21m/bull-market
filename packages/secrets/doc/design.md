# secrets — design notes

What the package promises, how it is built and how to audit it. The [README](../README.md) is the short version: lifecycle, per-secret operations and generated public call trees.

## The contract

**The lifecycle and secret handles carry no key material.** `Secrets` creates, imports, fetches, lists and deletes stored secrets. `Secret` holds a fingerprint, a metadata snapshot and access to operations on that entry. Each operation reads its material when needed; a handle is not a cached seed and does not guarantee future storage access.

The grouped interface is the only public spelling: `secret.derive.xpub`, `secret.derive.descriptors.bitcoin`, `secret.sign.psbt`, `secret.backup.recoverbull`, `secret.verify.mnemonic` and `secret.widgets.mnemonicView`. Extension types forward directly to internal implementation methods on `Secret`. Those flat methods remain together for audit, but their `@internal` annotations exclude them from the consumer API. The forwarding invariant prevents the groups from implementing additional behavior or handling material themselves.

`import` returns a `Secret` on success and a dedicated duplicate failure for an existing entry. An import never silently overwrites a stored secret. `contains(words:, passphrase:)` combines candidate validation and a preliminary existence check; `exists(id)` checks a known fingerprint. Neither replaces the import's own duplicate decision. `idOf` is not public.

`list` returns `List<SecretEntry>`. The sealed family has two alternatives: `Secret` for a usable entry and `UnreadableSecret` carrying the failure and a fingerprint when recoverable. This preserves individual unreadable entries without making a usable handle's properties nullable. A global read failure returns an `Err`, not an empty list.

`verify.mnemonic(words)` compares stored words alone and requires a mnemonic entry. `verify.seed(hex)` compares the full seed bytes, derived with the stored passphrase for mnemonic entries and read directly for seed-only entries. A mismatch is `Ok(false)`; inability to perform the comparison is a failure. No stored material leaves either method.

The identifier is `primitives.Fingerprint`: eight lowercase hex characters validated at construction. Networks, script types, xpub formats, `Result` and `Failure` come from `primitives` too. Applications import that canonical vocabulary rather than a duplicate set of types.

## Generated public API map

The README's simplified `Secrets` and `Secret` call trees are generated from `lib/secrets.dart` by `tool/api_docs.dart`. It resolves the canonical export namespace, exported extensions and extension types with the installed analyzer. Public instance members are included; private or `@internal` members, constructors, static members and Object protocol methods are omitted. Future Result returns are reduced to their success type with a shared legend. Required and optional arguments and explicit defaults come from the resolved elements.

Synchronous getters and factories returning exported capability objects are expanded. Extension types are capability candidates; ordinary classes must have callable members, no public constructor and no external superclass other than Object. Data objects, asynchronous results and framework widgets remain leaves. Traversal stops at a repeated type. This is a navigation map, not a replacement for dartdoc: parameter types, constructor setup and behavior are explained in the surrounding documentation.

Run `make secrets-api-docs` after changing the public API and include the README update in the same change. `make secrets-api-docs-check` is nonmutating and fails on drift in both `make checks` and CI. No operation names are duplicated in generator configuration; only the two root types are configured. Synthetic resolved-source tests cover exports, nested groups, defaults, internal-member exclusion and stale-document detection. Behavioral prose remains authored and reviewed separately.

## Passphrase

Account xpub derivation, Bitcoin signing, BIP85 and the swap key honour a BIP39 passphrase. Liquid descriptors and signatures derive from the words alone and ignore it. A RecoverBull vault contains the words only; its encryption key derives from the original secret, including its passphrase. Two secrets with the same words and different passphrases therefore share a Liquid descriptor but have different Bitcoin fingerprints.

These methods return their values directly. There is no passphrase wrapper: the behavior is part of each operation's contract. Two operations refuse instead, with `PassphraseUnsupportedFailure`: `silentPayments.account`, because bwk derives from the words alone (`SpAccount.createFromMnemonic`, `mnemonic.to_seed("")`) and the account would be the passphrase-less sibling's; and `derive.garageKey`, because the words alone must give that key back (§ The derived Garage Key). `secrets.recoverbull.restore(vault:, key:, passphrase:)` accepts the passphrase separately; the vault cannot verify whether the supplied passphrase is correct. Without one, it restores the passphrase-less wallet.

**Default wallets never have a passphrase.** The app generates or imports their words without one. A restored `Secret` handle is also rejected by `CreateDefaultWalletsUsecase` if it carries a passphrase, before any wallet is created. Liquid, RecoverBull recovery, BIP85, swaps, Silent Payments, the derived Garage Key and the physical backup check rely on this invariant. Passphrase-protected Bitcoin wallets are imported non-default wallets.

The bound lwk API accepts `network` and `mnemonic`, with no passphrase parameter. Its `lwk_signer` 0.18.0 implementation uses `mnemonic.to_seed("")` (verified 2026-09-14). Changing that behavior would move existing Liquid wallets; it is not a migration omission. Device vectors compare the descriptors produced from identical words with and without a passphrase.

## Networks

`primitives.Network` is sealed over `BitcoinNetwork` and `LiquidNetwork`. Account xpub derivation accepts either, preserving Bitcoin's coin types 0/1 and Liquid's 1776/1. The account index defaults to zero across xpub derivation, Bitcoin descriptors and Bitcoin signing. Bitcoin descriptors return receive/change descriptors and require a script type; Liquid returns a confidential descriptor. Those APIs and `sign.psbt`/`sign.pset` remain chain-specific. The app's older flat enum maps to the shared types at its wallet boundary.

## Recovery

`secret.backup.recoverbull(metadata:)` returns `({EncryptedVault vault, VaultKey key})`. The vault exposes its encoded document through `json`; its derivation path is read from that document, never supplied as a second source of truth. It never contains the key. Both values redact their default string representation; their record does too. Keep the recovery key apart from the vault.

`secrets.recoverbull.restore(vault:, key:)` decrypts and stores the words internally, returning a `Secret` and the caller's metadata. Unlike direct import, restoration is idempotent when the same secret is already present; it returns the existing handle without overwriting the entry. `secrets.recoverbull.fingerprint(vault:, key:)` instead computes the passphrase-less fingerprint without any keystore read or write. Inspection does not trust a fingerprint from metadata and never imports a temporary secret. RecoverBull presentation keeps a verification status, not a decrypted vault.

## Database keys

`Secrets.databaseKeys(module:)` returns a handle restricted to one module. It offers `getOrCreate(name:)`, `get(name:)` and `reset(name:)`. Inject that handle instead of the full lifecycle service:

```dart
final keys = secrets.databaseKeys(module: 'swaps');
final key = await keys.getOrCreate(name: 'main');
```

Keys are thirty-two random bytes in the existing namespace. `getOrCreate` generates only on a clean miss, atomically within the isolate. `get` never creates a key: a settled miss is `SecretNotFoundFailure`. A present but empty, malformed, displaced or wrongly sized value is `DatabaseKeyCorruptFailure`, and is never overwritten. `reset` deletes the key; the module owner must discard its database as well. Recovery never resets a key automatically.

The public vocabulary does not change persisted key names. Give the key to SQLCipher in raw mode using `DatabaseKey.pragma`; using the hex as a passphrase needlessly runs PBKDF2.

## Garage Keys

`Secrets.garageKeys()` returns the handle of the P2P feature on its RoboSats Garage Keys: `create(slot:)`, `import(slot:, bytes:)`, `read(slot:)` and `delete(slot:)`, one key per `GarageKeySlot`. The shell asks for it and passes it to that feature alone, as it would a `DatabaseKeys` handle. A Garage Key is the master secret of the user's RoboSats robots: whoever holds it can act as any of them, which reaches the escrow and the bond of a trade in progress, though not the wallet.

A stored Garage Key is **not a wallet secret and never touches one**. Thirty-two random bytes drawn by the package (`Random.secure`), never derived from a seed, so that its robots cannot be linked to the wallet and a leaked seed does not reveal them (since #81 the P2P feature's own Garage Key is the derived one, § The derived Garage Key, which a leaked seed does reveal, with every robot of it: a stored key is the feature's external key: a key drawn at random before #81, kept with its robots and its trades, or a key pasted from elsewhere, one per slot, never derived and never mixed with the keys of the words); stored in the module-key namespace, in the versioned envelope of database keys, under `com.bullbitcoin.secrets/garage/p2p/mainnet` or `…/testnet`, with the kind `garage`; read by `GarageKeyRepository`, which imports nothing from `crypto/` and reads no `seed_` entry. It is not part of a RecoverBull vault: `backup.recoverbull` seals the words of one secret and the caller's metadata, nothing else, and a restore writes one `seed_` entry. The twelve words do not bring it back either. The user keeps a copy of the key separately, as RoboSats asks, and restores it with `import`. Deleting a wallet does not touch it, and deleting it does not touch the wallet.

**A stored Garage Key is never replaced.** Replacing one loses every robot derived from it, so `create` and `import` write only into an empty slot, through the one write-if-absent operation of the datasource (`storeModuleKeyIfAbsent`): under the lock, the slot is read with the full `settled` budget, and any entry found — a key, an empty value, a value that does not parse, a key of another kind — is `GarageKeyAlreadyExistsFailure`, with nothing written. Only a settled clean miss writes, and the new key's bytes are drawn there, under the lock, so two calls give one key and the second is refused. That budget holds the lock for ~4.5 s of pauses plus the time of the five reads themselves, longer when the platform's reads are slow, on every create or import that finds the slot empty: the first for a slot, and again after each `delete` of it. The other composed writes keep `underLock` (§ Absence), and wait behind it. A read that keeps failing, or a locked keystore, writes nothing either.

`read` never creates: a settled miss is `SecretNotFoundFailure`, and an entry that is present but unusable is `GarageKeyCorruptFailure`, left exactly as it is. `delete` removes the entry whatever it holds, which is the remedy for a corrupt key once the user has a copy to import. The feature offers to create or import a key only after `read` returned `SecretNotFoundFailure`: after a read failure or a locked keystore, the key may well be there.

`GarageKeyMaterial` holds its own copy of the 32 bytes and hands them out only through `bytes`, an unmodifiable view: no hex, no equality, a `toString` that prints `GarageKeyMaterial(•••)`, and a constructor the package alone may call. `import` copies the caller's bytes before anything awaits and refuses another length with an `ArgumentError`. The slot names on disk belong to the repository, not to the enum, so renaming an enum value moves no stored key.

## The derived Garage Key

`secret.derive.garageKey(network:, index:)` (`Secret.garageKey`, computed by `Deriver.garage`) derives a Garage Key from the secret's words, for a P2P Garage that the words alone restore (#81). It is not a stored key and the `GarageKeys` handle never sees it: computed on each call, held by nobody in the package, logged nowhere. Its value is a `GarageKeyMaterial`, so it prints as `GarageKeyMaterial(•••)` and leaves only through `bytes`, which the custody gate already fences.

The key is the first 32 bytes of the 64 bytes of BIP85 entropy at

```
m / 83696968' / 82796679' / 0' / {network}' / {index}'
```

- `83696968'`, BIP85's own branch, where no wallet key lives.
- `82796679'`, the application number: « ROBO » in ASCII decimal (82 79 66 79). It names what is derived, a RoboSats Garage Key, not the app.
- `0'`, the purpose: a Garage Key in this layout. A later layout takes another purpose; `1'` is the key of the note of the words (§ The key of the note of the words).
- `{network}'`, `0'` for `GarageKeySlot.mainnet` and `1'` for `testnet`, the BIP44 coin types. A robot's token does not depend on the network, so without this step robot *i* of the testnet key would be the mainnet credential.
- `{index}'`, `0'` for the first key and the next index for each new key, up to 0x7fffffff, a required argument checked before any keystore read.

The truncation is BIP85's HEX one, as for the RecoverBull backup key; the RoboSats client accepts any 32 bytes as a Garage Key. **The application number `82796679'` and its purpose `0'` are reserved for this key, and the path, the purpose, the network numbers and the truncation are frozen once a version that derives a key has shipped**: another value gives other keys, so other robots, and the user's robots would be lost to the app.

The path is built in the deriver from the enum and the integer, never from a caller's string, and checked before `bip85_entropy` is called: `m` and exactly five steps, each hardened and in canonical decimal below 2^31, BIP85's branch, this application, this purpose and a network of `0'` or `1'`. `bip85_entropy` accepts an unhardened step without a word, and its entropy is then an HMAC over a non-hardened child; a path that fails the check is an `ArgumentError`, a bug that leaves the boundary as an error and never as a key. `test/garage_key_derivation_test.dart` pins the keys through the real library: indexes 0, 1 and 2 of both networks for two test phrases and for the specification's master key, the largest index, the two first indexes whose BIP32 key at the last step starts with a zero byte (131 on mainnet, 1566 on testnet), the cross-check of index 474480, the unhardened path the library would derive, and no collision with the BIP85 children, the RecoverBull keys and the swap child of the same words.

Why BIP85 rather than a path of its own: a hardened path of our own would protect about as well, but BIP85 adds an HMAC that keeps the value one-way from the key tree even if a step were unhardened by mistake, keeps it from being a spending key, sits in a branch reserved for derived entropy, and is a reviewed standard the package already implements. The application number is our own, not one listed in the BIP: another wallet reproduces the keys from the vectors with a BIP85 tool that takes a free application number and path.

A secret with a passphrase is refused with `PassphraseUnsupportedFailure`: default wallets have none, and a Garage that the words alone do not restore is not this feature. A seed-only secret is refused with `MnemonicRequiredFailure` for the same reason. Whoever holds the words holds every derived Garage Key, so every robot of every key: that is the counterpart of not having to save the key. A leaked Garage Key reveals neither the words nor any other child: each key is an HMAC-SHA512 output computed over the private key of a hardened BIP32 child, and the keys of other indexes, other networks and other applications sit on other hardened branches.

One production class calls it (#81): `DerivedGarageKeyAdapter` of `lib/features/p2p_garage_key/derived_garage_key_adapter.dart`, on the default Bitcoin wallet's secret of the network's environment, which the shell builds under the same flag as the `GarageKeys` handle and hands to the P2P feature alone. The custody gate allows `SecretDerivation.garageKey` there, in the method `garageKey` of that class, in the one shape `<secret>.derive.garageKey(network:, index:)`, exactly once; refuses there any other member of the package (`secret.derive.bip85` first of all, whose `hex` gives 32 bytes of the same shape from another path); and refuses `Secret.garageKey`, `SecretDerivation.garageKey` elsewhere, and dynamic access to a member named `garageKey`, everywhere.

## The key of the note of the words

`secret.derive.wordsNoteKey(network:)` (`Secret.wordsNoteKey`, computed by `Deriver.garage.noteKey`) derives N, the key of the P2P feature's own Nostr note, which says the last internal Garage Key and, for every robot, the coordinator it is bound to (#81, design note `docs/design/garage-key-from-the-words.md` § 4). It is the first 32 bytes of the 64 bytes of BIP85 entropy at

```
m / 83696968' / 82796679' / 1' / {network}'
```

the same application as the Garage Keys, the purpose `1'`, the network `0'` or `1'` as above, and no index: one key per wallet and network, independent of every Garage Key (another hardened branch). It is a secp256k1 secret: when the 32 bytes are zero or not below the order of the curve (a chance below 2^-127) the deriver throws a `StateError`, a hard failure that leaves the boundary as an error, never another key. The path is checked as the Garage Key's (`m` and exactly four steps, each hardened and canonical, this branch, this application, the purpose `1'`, a network of `0'` or `1'`), and the path, the purpose and the truncation are frozen with the note's format. A passphrase is refused with `PassphraseUnsupportedFailure` and a seed-only secret with `MnemonicRequiredFailure`, for the reason of the Garage Key.

The note's two other keys, W (which signs the wrap) and V (which receives it), are HMAC-SHA256 of N over two fixed labels, computed in `packages/robosats` (`WordsNoteKeys`), where N also signs the seal and encrypts to V: the package hands out N and nothing else. Its value is a `WordsNoteKeyMaterial`, which prints as `WordsNoteKeyMaterial(•••)` and leaves only through `bytes`. Whoever holds N reads and writes the note: it learns where every robot of the wallet trades and can make a device bind a robot to another coordinator, but controls no robot and not the wallet. `test/words_note_key_derivation_test.dart` pins N of both networks for « abandon ×11 about » through the real library.

The custody gate allows `SecretDerivation.wordsNoteKey` in one place, the method `wordsNoteKey` of `DerivedGarageKeyAdapter`, in the one shape `<secret>.derive.wordsNoteKey(network:)`, at most once (no call yet: nothing reads or writes the note; the pull request that wires it makes it exactly one); refuses `Secret.wordsNoteKey` and `SecretDerivation.wordsNoteKey` elsewhere, `WordsNoteKeyMaterial.bytes` in every production file, and dynamic access to a member named `wordsNoteKey`.

## The exits

The README's operation table is the full inventory — every output, whether it can spend, and what it reveals. Five derivation operations return key material, and none returns the stored mnemonic. Backup keys, database keys and stored Garage Keys are separate outputs in the same inventory; a stored Garage Key is random material the package keeps, not something derived from a secret (§ Garage Keys):

| | |
|---|---|
| `secret.derive.bip85.hex(…)` | BIP85 child entropy the caller asked this feature to create |
| `secret.derive.bip85.mnemonic(…)` | the same child as words |
| `secret.derive.swapKey(network:)` | the swap-scoped credential boltz takes on every call |
| `secret.derive.garageKey(network:, index:)` | a RoboSats Garage Key derived from the words (§ The derived Garage Key) |
| `secret.derive.wordsNoteKey(network:)` | the key of the P2P feature's note of the words (§ The key of the note of the words) |

⚠️ **One library receives the stored words: bwk.** `secret.silentPayments.account(…)` opens the Silent Payments account inside the package, so the words never reach the app — but bwk-dart builds an account from a mnemonic only, and the account it returns holds the keys until it is disposed. It is a capability, not an exit to the host. A key-based bwk constructor (bwk-bitcoin/bwk#114) would let the package pass derived keys instead.

**The stored mnemonic has no exit.** `Secret.revealMnemonic` is `@internal`:
the only callers are this package's own sealed widgets, `MnemonicView`
and `MnemonicChallenge`, and a feature that reaches for it gets an
`invalid_use_of_internal_member` error. The widgets are built through
`secret.widgets`; their constructors are `@internal` too. Showing a user their words is a
display concern, and a display that hands them back has nothing left to
seal — so the host receives each word **as a widget** whose text has no
accessor (`wordBuilder(context, number, Widget word)`, `MnemonicTile.word`),
and arranges widgets. A `Map<int, Widget>` in the callback rebuilds
nothing, and neither does walking the element tree: `PaintedWord` paints
its text through a private render object, so no `Text` or `RichText` of
the mnemonic or the passphrase is ever in the tree, and the render object
keeps the string in library-private fields. What leaves the widgets is
pixels. The host's capture protection blocks a screenshot; it cannot stop
code inside the app reading a rendered image back
(`RenderRepaintBoundary.toImage`), which only review can rule out. Layout
does not leak the words: every painted cell takes the size of the widest
BIP39 word, or of the widest printable ASCII character for a passphrase, in
the style, so what a host can measure (`RenderBox.size`, intrinsic sizes)
follows the word count and the passphrase length, never their content. The
package's own tests read the painted text
through `debugPaintedTextOf`, `@internal` and reachable only from `src/`.
To *compare* words, `verify.mnemonic` answers without exposing anything.

Do not grep for the four — `test/invariants_test.dart` pins the set, so
adding a fifth turns the suite red and names it.

`derive.descriptors.liquid` is not on it, but it is not public either:
lwk's confidential descriptor embeds the SLIP-77 master blinding key, so
whoever holds it sees every amount and asset of that Liquid wallet — a
view key, with no spend authority. The package treats the same string as
secret when lwk writes it to disk (§ The package owns the keystore);
hosts should store and log it as private data.

`backup.recoverbull` is not on this list, but note that its result pairs
ciphertext with the key that opens it: hold both and you hold the
mnemonic. Store them apart.

There is no retained signer. payjoin-ffi's `ProcessPsbt` is a synchronous
`String callback(String psbt)` called from Rust during `finalizeProposal`,
which the asynchronous `sign.psbt` cannot serve directly — so the payjoin
receiver signs in two steps: it asks the proposal for `psbtToSign()`, the
deterministic PSBT the callback will be handed, signs it with
`sign.psbt`, and gives `finalizeProposal` a callback that returns that
result and refuses any other PSBT. Every signature is one call, and no
bdk wallet outlives it.

## BIP85 takes no network

`derive.bip85.*` and the vault's backup key take no network, because
there is no such thing as testnet BIP85: the entropy is an HMAC over a
derived private key, and version bytes never enter it. The package
always derives from the mainnet encoding, which is also the only one
`bip85_entropy` accepts. The app used to pass the wallet's
network-encoded xprv, so BIP85 and vault creation failed on every
non-mainnet wallet. The derived Garage Key does take a network, but as a
step of its own path from the same mainnet-encoded root, not as an
encoding.

## Modules

One file per module fronts the others. Open it to know what the module
exposes; everything else in the directory is implementation.

```
lib/secrets.dart          the package: the surface, explicit `show` lists — what a caller can name
lib/src/
  public/                 what you call          Secrets, Secret, the grouped operations, the export lists (types.dart, widgets.dart) — forwards Results, catches nothing
  crypto/crypto.dart      what it computes       derivers/, signers/, backups/, generator, silent_payments
    derivers/derivers.dart one deriver per library  fingerprint, bitcoin, liquid, bip85, boltz, and garage (BIP85 too) — a static namespace
    signers/signers.dart  one signer per chain   bitcoin_signer, liquid_signer, and pset_sighash (the Liquid sighash guard)
    backups/backups.dart  one backup per format  recoverbull — a static namespace
  data/data.dart          where it is kept       the keystore, the three repositories, the one try/catch (boundary.dart)
  domain/domain.dart      what it speaks in      value types, failures
  widgets/widgets.dart    what the user sees     MnemonicView, MnemonicChallenge, SecretWidgets (`secret.widgets`); PaintedWord, PaintedPassphrase and PaintedMnemonic stay unexported
  testing/testing.dart    the test seam          the in-memory keystore, behind lib/testing.dart — test code only
```

`lib/testing.dart` is the package's second public library. It is outside
`src/`, so `implementation_imports` does not cover it; an invariant test
does — nothing under this package's `lib/` may import it, and consumers must import it from
`test/` alone.

Each entry point is a barrel with an explicit `show` list — it defines
the module's surface rather than letting it leak — and may hold what the
module shares (`signers.dart` holds the one rule every signer follows).
Two rules make this real, and both are tests:

- **Cross-module imports go through the entry point.** `public/` may import
  `crypto/crypto.dart`; if it reaches for `crypto/signers/bitcoin_signer.dart`
  the suite fails. Inside a module, files import each other freely.
- **Foreign dependencies are confined to the module that owns them.**
  bdk, lwk, boltz, bwk and recoverbull live under `crypto/`; the keystore and
  its federated platform packages under `data/` and `testing/`; Flutter
  under `widgets/`, `data/` and `testing/` (the plugin's
  `PlatformException`); `domain/` imports nothing foreign — it is the one
  directory that needs no device to be verified; `public/` orchestrates
  and computes nothing.

**Derivers are static.** `Deriver.bitcoin.xpub(…)`, `Deriver.bip85.hex(…)`,
`Deriver.boltz.swapKey(…)`: each is a pure function of material, pinned
by `test/derivation_vectors_test.dart`, with nothing to inject and
nothing to mock — so `Secret` calls them as a namespace. Same for
`Signer.bitcoin` / `Signer.liquid` and `Backup.recoverbull`: **nothing
under `crypto/` has a field.** The one host resource any of it needs,
lwk's scratch directory, is a parameter of the `signPset` call, not of
a signer — so `Secret` carries only what genuinely holds state: the
repository (the serialised keystore queue) and that closure.

**Adding a signer** (Ark is the expected next one): a `<chain>_signer.dart`
under `crypto/signers/`, exported from `signers.dart`; it takes
`Mnemonic` and turns it into a sentence with `mnemonicSentence`
and nothing else; a `static const` on `Signer`; the operation on `Secret`
beside the others. If the library needs a host resource, it is a
parameter of the operation, never a field — that is what keeps the
namespace `const`. There is deliberately no common
interface — Bitcoin needs a script type and Liquid does not — and nothing calls a signer
polymorphically. What scales is the directory, the shared rule and the
import invariant.

Boltz is not a signer here and will not become one. The swap key is a
delegated credential by design — a separate mnemonic that `swaps` stores
and signs with on its own — and signing a swap is a protocol (claim,
refund, MuSig2 with the server), not a signature. The right treatment of
a legitimate exit is the one it has: named, logged, pinned by the
invariant test.

## How to audit this package

The boundary has structural checks in `test/invariants_test.dart` and `test/internal_seal_test.dart`, which uses the resolved element model:

| property | what the test checks |
|---|---|
| every failure is built in the data layer | no `SecretFailure` is constructed outside `src/data/boundary.dart`, `src/data/secret_repository.dart`, `src/data/database_key_repository.dart` and `src/data/garage_key_repository.dart`; `public/` catches nothing |
| a Garage Key never reaches a seed | `src/data/garage_key_repository.dart` imports nothing from `crypto/` and names no seed operation; `GarageKeyMaterial` and `WordsNoteKeyMaterial` expose `bytes` alone, `GarageKeys` its four operations |
| the grouped API adds nothing | `src/public/extensions.dart` contains no `await`, no collaborator, no statement body |
| material leaves at six named methods | the set of `Secret` methods returning material is exactly `{revealMnemonic, bip85Hex, bip85Mnemonic, swapKey, garageKey, wordsNoteKey}` — and `revealMnemonic` is `@internal` |
| the public surface is a literal list | the export graph is walked and compared name for name |
| modules are fronted by their entry point | every cross-module import targets `<module>/<module>.dart` |
| foreign dependencies stay in their module | bdk/lwk/boltz/bwk/recoverbull only under `crypto/`, the keystore only under `data/` and `testing/`, Flutter only under `widgets/`, `data/` and `testing/`, nothing foreign under `domain/` |
| the testing library never reaches production code | nothing under this package's `lib/` imports `package:secrets/testing.dart` or `src/testing/` |
| nothing unexported is constructible from outside | every public constructor of an unexported class under `lib/src/` is `@internal` — a dot shorthand (`.new()`) builds a type from context alone, without naming or importing it |
| no exported signature hands out an unexported type | no exported, non-`@internal` member mentions one in its parameters or return type |

The on-disk format never moving is pinned byte for byte by
`test/secret_model_golden_test.dart`, and the Garage Key envelope by `test/garage_key_envelope_golden_test.dart`. The CI-only `make custody-ci-check` refuses any `// ignore:` of
`invalid_use_of_internal_member` in the workspace — `cannot-ignore` does not
hold that diagnostic on Dart 3.12.2 — and any import of `flutter_secure_storage`
or `package:secrets/src/` outside the package, the app's own secure store
excepted. The `PR custody review` workflow comments on a pull request that
adds one, asking the contributor why.

Local `make custody-check`, included in `make checks`, requires only Dart. It resolves production Dart symbols to reject known private-key derivation and vault-opening operations outside `secrets`. Its named exceptions cover pre-import scanning, swap-scoped credentials and the public-only xpub decoding adapter. Public-key operations, mnemonic validation and formatting of an exported BIP85 child remain valid. The gate also rejects imports or exports of `secrets/testing.dart` and references to its test-support declarations throughout application and workspace production code, including aliases and re-exports. It refuses the reading of a Garage Key — `GarageKeyMaterial.bytes`, and `GarageKey.revealBytes` and `revealBech32` of `package:robosats` — everywhere but one class of each of two named files of the P2P feature, the repository and the display widget, which does not exist yet, and `Secrets.garageKeys` everywhere but the class `AppLocator` of `lib/locator.dart`, the composition root; it refuses the derived Garage Key, `Secret.garageKey` and `SecretDerivation.garageKey`, everywhere but the one call of the shell's adapter of the P2P feature (#81, § The derived Garage Key); object patterns are checked like any other access. Unresolved production code fails the gate. This is an operation policy, not complete data-flow analysis or proof that arbitrary strings cannot carry secrets. Pre-import scanning still belongs to a future sync extraction; RecoverBull restoration and inspection are migrated. Since #47 it also scans generated files, allows `Secrets.garageKeys` in one place and shape of the foreground composition, refuses a re-export of this package's declarations, and their use by the workspace's other packages outside three files of the P2P feature and its test seam, and fixes the public surface of the Garage Key readers in a table; it is a fence on named symbols, signatures and places, not a data-flow proof, and `tool/README.md` says what it does not see.

So an audit is: run the suite, then read four files —
`src/public/secret.dart` for what the package does, `src/data/boundary.dart`
for what it may report, `lib/secrets.dart` for what it exposes, and
`lib/testing.dart` for the one seam that bypasses the keystore, and where
it may be used.

**What the suite can and cannot reach.** bdk ships as a native asset and
loads under `flutter test`, so `generate`, the Bitcoin descriptors,
and `signPsbt` run for real in the unit suite — and every
xpub the package derives is checked against bdk deriving the same path
independently (`test/derivation_mappings_test.dart`). lwk and boltz are
flutter_rust_bridge plugins with no host library: `liquidDescriptor`,
`signPset` and `swapKey` are reached only by `integration_test/` on a
device, and only their pre-FFI refusals are unit-tested — the Liquid
sighash guard among them, which reads the PSET in pure Dart. The swap key
is pinned from both sides: the host suite checks that the package's BIP85
child 26589 is boltz's published swap mnemonic
(`test/swap_key_vector_test.dart`), and the device test checks that
`swapKey` returns exactly that child.

The repository is the boundary (AGENTS.md, rule 11): every repository
method returns a `Result`, and `Secret` never holds material — it hands the
repository a closure, which runs on material that exists only for that
call (`use`, `useMnemonic`). Two failures tell a caller *which side* went
wrong: `FetchSecretFailure` is the keystore, `UseSecretFailure` is
the engine — a PSBT that does not parse never reads as an unreadable seed.
An `Error` raised under the boundary is a bug and keeps propagating —
but re-thrown with its type only, never a message this package did not
write. A value that does not derive to the key it is filed under is a
`FingerprintMismatchFailure`, and the entry is left exactly as it is. The app can ask the user to re-import the correct backup; the package never silently re-files the stored material.

## Where checks live

A reader should be able to predict where a validation is, so:

1. **Anything arriving from a source we do not control is parsed where it
   arrives** — `fromJson`, and nowhere else. The keystore is such a
   source: on Linux and Windows any process of the same user can rewrite
   an entry, and an older build may have written another shape.
2. **Value types built from raw input at many call sites validate in
   their constructor** — `Fingerprint`, `DatabaseKey`. They are small
   parse boundaries of their own.
3. **Invariants belong to the type, not to a code path.**
   `MnemonicSecretModel` and `BytesSecretModel` have private constructors
   and validating factories, so a word count BIP39 does not define is
   refused however the model was built — not only on the way in from
   JSON. This matters because the listing path never builds an entity:
   `describeAll` projects the model straight to `SecretInfo`, so an entry
   with no words would otherwise appear as a wallet.
4. **Aggregates assembled internally from already-checked parts do not
   re-check** — and their constructors stay unreachable from outside.

## Rules for contributors

**The repository is concrete, by derogation** (AGENTS.md rule #6,
2026-09-15). No `abstract interface class` in `domain/`, and no injected
keystore: the package builds its own `flutter_secure_storage` and hands
one to nobody. An interface would put a substitutable seam exactly where
the security property says there must not be one — reaching the seeds
should mean constructing the plugin yourself and hardcoding the prefix,
which is visible in review. The test seam is one layer lower, at
`FlutterSecureStoragePlatform.instance`, replaced by
`package:secrets/testing.dart`; that is why the suite exercises the real
key composition, JSON encoding and `PlatformException` translation.
`Secrets` and `Secret` are `final` for the same reason — a consumer's
test substitutes the platform, it does not mock the façade. Recorded in
`ARCHITECTURE.md`, § Monorepo; specific to this package.

**Never import `package:secrets/src/...`.** The `src/` tree is private
and crossing it defeats the package. The app's root `analysis_options.yaml`
makes `implementation_imports` an **error**, and `invalid_use_of_internal_member`
— the seal on `Secret.revealMnemonic` and on every constructor the
package does not export — an error too. Workspace members
that ship their own options file inherit both at `info`/`warning` from
`package:lints`; none of them imports this package, and CI's
`--fatal-infos --fatal-warnings` catches the day one does.

**`SecretMaterial` is never serialisable.** It has no `toJson`, no mapper, no
codegen mixin — so encoding key material by accident is a compile error
rather than a leak. Persistence goes through `SecretModel` alone.

**`SecretModel`'s JSON shape is frozen.** Those bytes are already on
users' devices under `seed_<fingerprint>`. Any drift orphans wallets with
no migration path short of asking the user for their backup.
`test/secret_model_golden_test.dart` pins the exact strings — if it goes
red, the on-disk format moved. The domain names `Seed` and `SecretKind.seed` still serialize as `runtimeType: "bytes"` with the historical `bytes` field.

**Absence is only ever concluded from a full read.** `flutter_secure_storage`
has been observed reporting an entry as empty or absent instead of
raising. A false "present" is a benign read error; a false "absent" tells
the user their wallet is gone. That is why there is no existence check to
trust, and why every read that decides something goes through one primitive,
`_settle`: a null or a `""` is re-read, a `""` anywhere is sticky (the key
exists), a read that keeps throwing is a read failure, and a locked keystore
passes through at once. It has two budgets, because a re-read only costs when
the answer is "absent":

| budget | where | reads | worst case | why |
|---|---|---|---|---|
| `settled` | `fetch`, `DatabaseKeys.get`, `GarageKeys.read`; under the lock, the empty-slot check of `GarageKeys.create` and `import` | 5, 300 ms doubling | ~4.5 s | outside the lock, absence is exceptional, so only a genuine miss pays; under the lock, an overwrite would lose every robot of a Garage Key, so the lock is held that long, plus the reads, by every create or import into an empty slot, again after each delete (§ Garage Keys) |
| `underLock` | `import`/`generate`/`recoverbull.restore`, the first `DatabaseKeys.getOrCreate` | 2, 300 ms apart | 300 ms | inside a composed write, where absence is the normal outcome of a first store; the full budget would add ~4.5 s to every new secret and hold every other composed operation behind it |

Two reads stay outside it on purpose. `exists` is one read: a false "no"
lets a duplicate import reach `storeSecret`, which settles on its own. `list`
is one `readAll`, with no retry. Every rescue logs `RETRY_RESCUE` with its
attempt number and budget: if rescues never come after the second read, one
budget of two is enough everywhere.
The converse holds too: a value that is present but unreadable is a
`FetchSecretFailure`, never a `SecretNotFoundFailure` — callers treat
not-found as "the seed is gone", and a corrupt entry is not that. The
same goes for a read that throws on its last attempt, for a `""` seen on
any attempt, and for stored words that no longer pass bip39: read
failures, not absences. Only a clean `null` on the read that was allowed
to settle, with no `""` before it, concludes absence. The write side
agrees: an entry that reads back empty is **occupied**, and `storeSecret` refuses to write over it exactly as they refuse a value
that does not parse — the seed twin of the module-key rule, pinned by
`test/fss9_cohort_test.dart` and `test/ownership_test.dart`.

## The cohort whose secrets are not there

Android installs from 6.5.2 kept their secrets in Jetpack Security's
EncryptedSharedPreferences, read through the `flutter_secure_storage` 9
plugin. **That plugin is gone and there is no fallback** (decision of
2026-09-15): one storage generation, chosen in
`lib/core/storage/storage_locator.dart`, no probing, no
`seed_store_type` flag. Those entries are simply not readable any more.

So the guarantee is not that they can be read. It is that the app can
tell this apart from everything else and says the right thing:

| what the device looks like | what the package reports | what the app does |
|---|---|---|
| nothing under `seed_` | `list()` → `Ok([])`, `fetch` → `SecretNotFoundFailure` after the full retry budget | `AppStartupMissingDefaultSecretFailure` at startup → the user re-enters the recovery phrase, checked against the missing fingerprint before it is stored |
| an fss9 value still under `seed_<fp>` | `list()` includes an `UnreadableSecret`; `fetch` → `FetchSecretFailure` | the generic failure — **never** a restore offer, because the bytes may still be recoverable |
| unmigrated EncryptedSharedPreferences data in the plugin's file | the pinned plugin (10.3.3, `migrateOnAlgorithmChange: false`) refuses to initialise on every call: `list()` and `fetch` → `FetchSecretFailure`, `import` and `DatabaseKeys.getOrCreate` → `StoreSecretFailure`, nothing written | the generic failure, as above |
| the keystore is locked | `KeystoreLockedFailure` | `KeychainLockedException` → wait for unlock and retry, no screen |

`test/fss9_cohort_test.dart` pins the first three — the fake keystore cannot model the plugin refusing to initialise, which is established from the plugin's source — including that nothing is
ever written over an unreadable entry: a backup is the cohort's way back,
and an overwrite would remove the only thing that could still be read.

Pre-v5 (0.x, "BULL") installs are not migrated either (decision of
2026-09-23): the storage generation that could read their entries is the
same one, and the app's rescue screen for that cohort was removed with it.
Their way back is the same — a backup.

## The package owns the keystore

`FlutterSecureStorageDatasource` holds the only `FlutterSecureStorage`
instance in the package, and no constructor accepts one from outside. No
exported type can read it, so reaching the seeds means constructing the
plugin yourself and hardcoding the `seed_` prefix — visible in review,
rather than an ordinary-looking call on an object you were given. In a
single process this is not a hard guarantee; it removes the
legitimate-looking path, which is the part that matters.

Its Android options — `resetOnError: false`, `migrateOnAlgorithmChange:
false`, never delete, never migrate — hold only while every
`FlutterSecureStorage` client in the engine passes the same ones: the
pinned plugin keeps one native store per preferences name and freezes the
options of whichever client initialises it first. Today there is one other
client, the app's `lib/core/storage/storage_locator.dart`, and it passes
the same options. A new client with the defaults would re-enable
delete-on-error for the seeds.

That one type also owns the whole keyspace — `seed_<fingerprint>` for
secrets, `com.bullbitcoin.secrets/<kind>/<package>/<name>` for the keys
held on other modules' behalf — so both namespaces are read side by side
in one file. They differ because the first is frozen and predates the
convention; do not harmonise them.

**One lock, for the composed sequences.** A `static` lock guards the
package's read-modify-writes — `storeSecret`, `trashSecret`,
`fetchOrCreateModuleKey`, `deleteModuleKey`, `storeModuleKeyIfAbsent` — and nothing else.
Unserialised, two first asks for the same module key each read a miss,
each generate, and the second write wins: the first caller holds a key
that opens nothing, and a database nobody can read again. Only holding
the whole sequence prevents that.

Single calls are not locked. The plugin serialises them itself on every
platform — Android posts each call to one `HandlerThread`, Darwin uses a
serial `DispatchQueue`, Linux runs on the platform thread, Windows takes
a mutex — verified against `flutter_secure_storage` 10.3.3 and unchanged
in 11.1.1. That is an implementation property, not a contract; if it
changed, wrapping the four primitives is one line each.

This lock does **not** close
[#592](https://github.com/juliansteenbakker/flutter_secure_storage/issues/592),
and must not be described as doing so. An earlier version of this package
claimed exactly that, and the claim was wrong twice over: the queue it
described was per *datasource instance*, and `Secrets` builds two — one
under `SecretRepository`, one under `DatabaseKeyRepository` — so even "hold one
`Secrets` per process" did not buy the property. A guard whose stated
reason is wrong is worse than no guard: it gets believed.

The lock is not reentrant, so the rule in the file is absolute: the
primitives never take it, and a composed operation takes it once and
calls only primitives. A new composed operation takes the lock too.

It is also **per isolate** — a `static` is. The app's WorkManager isolate
builds a second `Secrets` through its own composition root, so the
guarantee holds only while no background task mutates the keystore. True
today, and `test/core_test/background_tasks/background_tasks_keystore_test.dart`
in the app keeps it true.

Tests substitute the store below the package, at
`FlutterSecureStoragePlatform.instance`. That keeps the package's real
key composition, JSON encoding and `PlatformException` translation inside
the test — but the platform instance is process-wide, so two stores
cannot be live at once.

The host supplies one thing, and it is not a handle on anything:

```dart
final secrets = Secrets(
  scratchDirectory: () async => (await getTemporaryDirectory()).path,
);
```

A directory lwk may use as a scratch cache while signing, since
`Wallet.init` has no in-memory persister — and it writes a wallet cache
there that carries the confidential descriptor, hence the SLIP-77 blinding
key. So: the OS **temporary** directory, which the OS purges and iOS
excludes from backups on its own, never the documents directory. Each
signature gets a fresh `lwk_sign_*` directory, deleted in a `finally`;
before creating one, and once when `Secrets` is constructed, the package
sweeps `lwk_sign_*` siblings older than ten minutes — long enough that a
signature still in flight (they take seconds) is never touched, short
enough that a leftover from a process that died does not outlive the next
launch. One entry's failure costs that entry, and an mtime in the future
is a clock that moved, not a directory that is old. Bitcoin signing writes
nothing — bdk builds its wallet on `Persister.newInMemory()` and throws it
away. The parameter is a temporary wart: it disappears the day lwk-dart
binds its signer directly, which is why it is a bare closure and not a
type.

No signer touches the app's wallet databases: signing needs the keys and
the descriptors, not the transaction history. The bdk wallet is built
from the BIP39 words with the same `SignOptions` the app's own datasource
used before the migration — a refactor must not change how signatures
are produced.

**Neither chain lets a PSBT or PSET choose what the signature commits
to.** bdk refuses any input whose sighash is not `ALL`
(`allowAllSighashes: false`). lwk_signer 0.18.0 signs with whatever
sighash the PSET names, so `signPset` reads every input's
`PSBT_IN_SIGHASH_TYPE` first, in pure Dart (`crypto/signers/pset_sighash.dart`),
and refuses anything but absent or `SIGHASH_ALL`, and anything it cannot
read. PSETs lwk builds for the app leave the field absent. Beyond the
sighash, the package applies no policy on outputs, fees or inputs: it
signs the inputs its keys own, and deciding what is acceptable to sign is
the caller's.
