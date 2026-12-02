import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:crypto/crypto.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:robosats/src/nostr/gift_wrap.dart';
import 'package:robosats/src/nostr/nip44.dart';
import 'package:robosats/src/nostr/nostr_event.dart';
import 'package:test/test.dart';

import 'support/deterministic_random.dart';

/// The note of the words (#81), pinned against the vectors of the design study (`test/fixtures/words-note-vectors.json`, design note `docs/design/garage-key-from-the-words.md` § 4): every value of the fixture is found again here, the notes byte for byte with their labelled randomness, and every check of the reader refuses by its own type.
void main() {
  final vectors =
      jsonDecode(
            File('test/fixtures/words-note-vectors.json').readAsStringSync(),
          )
          as Map<String, dynamic>;
  Map<String, dynamic> mapOf(Object? value) => value as Map<String, dynamic>;
  List<dynamic> listOf(Object? value) => value as List<dynamic>;
  final keyVectors = mapOf(vectors['keys']);
  final inputs = mapOf(vectors['inputs']);
  final notes = mapOf(vectors['notes']);

  String secretOf(String network, String name) =>
      mapOf(keyVectors[network])['${name}_secret'] as String;
  String publicOf(String network, String name) =>
      mapOf(keyVectors[network])['${name}_pub'] as String;
  WordsNoteKeys keysOf(String network) =>
      WordsNoteKeys.fromNoteKey(hex.decode(secretOf(network, 'N')));
  NostrKeyPair pairOf(String network, String name) =>
      NostrKeyPair.fromSecretKey(hex.decode(secretOf(network, name)));
  final keys = {'mainnet': keysOf('mainnet'), 'testnet': keysOf('testnet')};
  final mainnet = keys['mainnet'] ?? fail('no mainnet keys');
  final n = pairOf('mainnet', 'N');
  final w = pairOf('mainnet', 'W');
  final v = pairOf('mainnet', 'V');
  final testnetV = publicOf('testnet', 'V');

  // The dates of the vectors: the rumor at 2026-12-01 12:00:00 UTC, the seal seven hours and the wrap thirty hours before.
  const rumorAt = 1796126400;
  const sealAt = rumorAt - 25200;
  const wrapAt = rumorAt - 108000;
  final now = DateTime.fromMillisecondsSinceEpoch(rumorAt * 1000, isUtc: true);

  /// The labelled test generator of the study: SHA-256 of `etude-note-robot-coordinateur/<label>`.
  List<int> labelled(String label) =>
      sha256.convert(utf8.encode('etude-note-robot-coordinateur/$label')).bytes;
  List<int> fourBytes(int value) => [
    value >> 24 & 0xff,
    value >> 16 & 0xff,
    value >> 8 & 0xff,
    value & 0xff,
  ];

  /// The draws [NostrGiftWrap.wrapSignedBy] makes, in its order, so that the seal and the wrap are those of the study's note [tag]: the seal's nonce, its date (seven hours back), its aux, then the wrap's.
  ScriptedRandom drawsOf(String tag) => ScriptedRandom([
    ...labelled('$tag/seal-nonce'),
    ...fourBytes(rumorAt - sealAt),
    ...labelled('$tag/seal-aux'),
    ...labelled('$tag/wrap-nonce'),
    ...fourBytes(rumorAt - wrapAt),
    ...labelled('$tag/wrap-aux'),
  ]);

  /// The JSON of an event of the fixture (written with sorted keys) in the field order of nostr-tools.
  String rumorJson(Map<String, dynamic> event) => NostrEvent.stringify({
    for (final field in [
      'created_at',
      'content',
      'tags',
      'kind',
      'pubkey',
      'id',
    ])
      field: event[field],
  });
  String signedJson(Map<String, dynamic> event) => NostrEvent.stringify({
    for (final field in [
      'kind',
      'content',
      'created_at',
      'tags',
      'pubkey',
      'id',
      'sig',
    ])
      field: event[field],
  });

  WordsNoteCoordinator identityOf(
    String alias, {
    RobosatsNetwork network = RobosatsNetwork.mainnet,
  }) {
    final coordinator =
        Federation.robosats.byAlias(alias) ?? fail('no coordinator $alias');
    return WordsNoteCoordinator.ofIdentity(
      network: network,
      alias: coordinator.shortAlias,
      onion: coordinator.origins(network).onion ?? fail('no onion'),
      nodeKeys: coordinator.nodesPubkeys(network),
      nostrKey: coordinator.nostrHexPubkey,
    );
  }

  final fingerprint = inputs['external_key_fingerprint_example'] as String;
  final fingerprint2 = inputs['external_key_fingerprint_example_2'] as String;
  final external = 'x${fingerprint.substring(0, 16)}';
  final temple = identityOf('temple');
  final lake = identityOf('lake');
  final bazaar = identityOf('bazaar');
  final freeport = identityOf('freeport');

  /// The example note: key 2, `0/0 temple`, `0/1 lake`, `2/0 bazaar` open, and the external key's `3 freeport` open.
  final four = WordsNoteContent(
    index: 2,
    coordinators: [temple, lake, bazaar, freeport],
    links: [
      WordsNoteLink.internal(0, 0, temple),
      WordsNoteLink.internal(0, 1, lake),
      WordsNoteLink.internal(2, 0, bazaar, open: true),
      WordsNoteLink.external(fingerprint, 3, freeport, open: true),
    ],
  );
  final empty = WordsNoteContent(index: 0);
  final examples = {
    'mainnet_index2_four_links': ('mainnet', four),
    'testnet_index0_no_link': ('testnet', empty),
  };

  /// A reading as the fixture writes it.
  Map<String, Object?> readingJson(WordsNoteReading reading) => {
    'coordinators': {
      for (final MapEntry(key: handle, value: coordinator)
          in reading.coordinators.entries)
        handle: [coordinator.alias, coordinator.hash],
    },
    'index': reading.index,
    'links': [
      for (final link in reading.links)
        [link.key, link.robot, link.handle, link.open],
    ],
  };
  WordsNoteReading readOk(WordsNoteKeys keys, String event) =>
      switch (WordsNote.read(keys, event)) {
        Ok(:final value) => value,
        Err(:final failure) => fail('refused: ${failure.runtimeType}'),
      };
  WordsNoteRefusal refusalOf(WordsNoteKeys keys, String event) =>
      switch (WordsNote.read(keys, event)) {
        Err(:final failure) => failure,
        Ok() => fail('read'),
      };

  final baseVector = mapOf(notes['mainnet_index2_four_links_tier4096']);
  final baseWrap = signedJson(mapOf(baseVector['wrap']));
  final baseSeal = signedJson(mapOf(baseVector['seal']));

  /// A wrap of [sealText] signed by [signer] for [to], with [tags] (`['p', V]` by default), dated as the vectors' wraps.
  String wrapOf(
    String sealText, {
    NostrKeyPair? signer,
    String? to,
    List<List<String>>? tags,
    int kind = NostrGiftWrap.giftWrapKind,
    String label = 'crafted',
  }) {
    final by = signer ?? w;
    final recipient = to ?? v.publicKeyHex;
    return by
        .sign(
          kind: kind,
          content: Nip44.encrypt(
            sealText,
            by.conversationKeyWith(recipient),
            labelled('$label/wrap-nonce'),
          ),
          createdAt: wrapAt,
          tags:
              tags ??
              [
                ['p', v.publicKeyHex],
              ],
          aux: labelled('$label/wrap-aux'),
        )
        .toJson();
  }

  /// A seal of [rumorText] signed by [signer] (N by default) for [to] (V by default).
  String sealOf(
    String rumorText, {
    NostrKeyPair? signer,
    String? to,
    int kind = NostrGiftWrap.sealKind,
    List<List<String>> tags = const [],
    String label = 'crafted',
  }) {
    final by = signer ?? n;
    return by
        .sign(
          kind: kind,
          content: Nip44.encrypt(
            rumorText,
            by.conversationKeyWith(to ?? v.publicKeyHex),
            labelled('$label/seal-nonce'),
          ),
          createdAt: sealAt,
          tags: tags,
          aux: labelled('$label/seal-aux'),
        )
        .toJson();
  }

  /// A rumor of N with these [tags], and an empty content.
  String rumorWith(Object tags, {String? pubkey, int kind = WordsNote.kind}) =>
      NostrEvent.stringify({
        'created_at': rumorAt,
        'content': '',
        'tags': tags,
        'kind': kind,
        'pubkey': pubkey ?? n.publicKeyHex,
        'id': '0' * 64,
      });

  group('the keys', () {
    test('N, W and V of both networks, and W and V as HMACs of N', () {
      expect(WordsNoteKeys.wrapLabel, 'garage-key-index/wrap/v1');
      expect(WordsNoteKeys.recipientLabel, 'garage-key-index/recipient/v1');
      for (final network in ['mainnet', 'testnet']) {
        final noteKey = hex.decode(secretOf(network, 'N'));
        for (final (name, label) in [
          ('W', WordsNoteKeys.wrapLabel),
          ('V', WordsNoteKeys.recipientLabel),
        ]) {
          expect(
            hex.encode(Hmac(sha256, noteKey).convert(utf8.encode(label)).bytes),
            secretOf(network, name),
            reason: '$network $name',
          );
          expect(
            pairOf(network, name).publicKeyHex,
            publicOf(network, name),
            reason: '$network $name',
          );
        }
        final derived = keys[network] ?? fail('no keys');
        expect(derived.notePublicKeyHex, publicOf(network, 'N'));
        expect(derived.wrapPublicKeyHex, publicOf(network, 'W'));
        expect(derived.recipientPublicKeyHex, publicOf(network, 'V'));
      }
      // The design note's values for mainnet.
      expect(
        secretOf('mainnet', 'N'),
        '727734121e7914c7ed554b37e15e4f6bb0887c9a7a61f0b01756b066a3e958cd',
      );
      expect(
        mainnet.wrapPublicKeyHex,
        'c8bd598b436f90a9c629e43f6a872043f4fe63bf086477ead1cc49d23488b5f8',
      );
      expect(
        mainnet.recipientPublicKeyHex,
        '74e8e212c27766e9daaf574c993f707a9104998702f6a00eaec3a15e858fd32d',
      );
    });

    test('a note key that is not a secp256k1 secret is a hard failure', () {
      expect(
        () => WordsNoteKeys.fromNoteKey(List<int>.filled(32, 0)),
        throwsStateError,
      );
      expect(
        () => WordsNoteKeys.fromNoteKey(
          hex.decode(
            'fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141',
          ),
        ),
        throwsStateError,
      );
      expect(
        () => WordsNoteKeys.fromNoteKey(List<int>.filled(31, 1)),
        throwsArgumentError,
      );
    });

    test('the keys print nothing', () {
      expect(mainnet.toString(), 'WordsNoteKeys(•••)');
      final note = WordsNote.compose(
        mainnet,
        four,
        now: now,
        random: DeterministicRandom('print'),
      );
      expect(note.toString(), 'OutgoingWordsNote');
      for (final text in [
        mainnet.toString(),
        note.toString(),
        note.layout.toString(),
        four.toString(),
      ]) {
        for (final secret in ['N', 'W', 'V']) {
          expect(text, isNot(contains(secretOf('mainnet', secret))));
          expect(text, isNot(contains(publicOf('mainnet', secret))));
        }
      }
    });
  });

  group('the coordinators', () {
    for (final (network, name) in [
      (RobosatsNetwork.mainnet, 'coordinator_commitments'),
      (RobosatsNetwork.testnet, 'coordinator_commitments_testnet'),
    ]) {
      test('every identity of the embedded list, ${network.name}', () {
        final expected = mapOf(vectors[name]);
        expect(
          {
            for (final coordinator in Federation.robosats.on(network))
              coordinator.shortAlias,
          },
          expected.keys.toSet(),
          reason: 'the coordinators with an onion address',
        );
        for (final MapEntry(key: alias, value: entry) in expected.entries) {
          final vector = mapOf(entry);
          final identity = mapOf(vector['identity']);
          final coordinator =
              Federation.robosats.byAlias(alias) ?? fail('no $alias');
          // The list has not changed since the study: else the vectors no longer prove the serialization.
          expect(identity['network'], network.name);
          expect(identity['onion'], coordinator.origins(network).onion);
          expect(
            identity['node_keys'],
            [...coordinator.nodesPubkeys(network)]..sort(),
          );
          expect(identity['nostr'], coordinator.nostrHexPubkey);
          final ours = identityOf(alias, network: network);
          expect(ours.hash, vector['hash'], reason: alias);
          expect(ours.handle, vector['ref'], reason: alias);
          expect(ours.tag, ['c', vector['ref'], alias, vector['hash']]);
        }
      });
    }

    test('the serialization and its conventions', () {
      String sha(String text) =>
          hex.encode(sha256.convert(utf8.encode(text)).bytes);
      expect(WordsNoteCoordinator.label, 'garage-key-index/coordinator/v1');
      final coordinator =
          Federation.robosats.byAlias('temple') ?? fail('no temple');
      expect(
        temple.hash,
        sha(
          '["garage-key-index/coordinator/v1","mainnet","temple",'
          '"${coordinator.origins(RobosatsNetwork.mainnet).onion}",'
          '["${coordinator.nodesPubkeys(RobosatsNetwork.mainnet).single}"],'
          '"${coordinator.nostrHexPubkey}"]',
        ),
      );
      // The node keys sorted by code unit, an empty list staying `[]`.
      WordsNoteCoordinator of(List<String> nodeKeys) =>
          WordsNoteCoordinator.ofIdentity(
            network: RobosatsNetwork.testnet,
            alias: 'a',
            onion: 'http://b.onion',
            nodeKeys: nodeKeys,
            nostrKey: 'c',
          );
      expect(of(['03', '02']).hash, of(['02', '03']).hash);
      expect(
        of(['03', '02']).hash,
        sha(
          '["garage-key-index/coordinator/v1","testnet","a","http://b.onion",["02","03"],"c"]',
        ),
      );
      expect(
        of([]).hash,
        sha(
          '["garage-key-index/coordinator/v1","testnet","a","http://b.onion",[],"c"]',
        ),
      );
      expect(
        () => WordsNoteCoordinator(alias: 'te"mple', hash: temple.hash),
        throwsArgumentError,
      );
      expect(
        () => WordsNoteCoordinator(alias: 'temple', hash: temple.handle),
        throwsArgumentError,
      );
    });
  });

  group('the external key', () {
    test(
      'the x reference is 16 characters of the GarageKeyFingerprint, whose text is frozen',
      () {
        // Keys 0 and 1 of « legal winner … yellow », mainnet (`packages/secrets/test/garage_key_derivation_test.dart`), standing for external keys.
        for (final (garageKey, expected) in [
          (
            '90d5bdb59edac8192f1cdc132520247ea238f40a16132c6e8863b0f8556f131e',
            fingerprint,
          ),
          (
            'd9774e97d2a9dff59dcab72ca537d3e79fbe78dcd23c739ea1e9a88b682f0d85',
            fingerprint2,
          ),
        ]) {
          final key = switch (GarageKey.fromBytes(
            Uint8List.fromList(hex.decode(garageKey)),
          )) {
            Ok(:final value) => value,
            Err() => fail('not a key'),
          };
          final token = switch (key.deriveToken(0)) {
            Ok(:final value) => value,
            Err() => fail('robot 0 has no token'),
          };
          expect(
            Hmac(sha256, utf8.encode(token.reveal()))
                .convert(utf8.encode('troc/p2p/garage-key-fingerprint/v1'))
                .toString(),
            expected,
          );
        }
        expect(external, 'x1df8c2da915a1a13');
        expect(WordsNoteLink.external(fingerprint, 3, freeport).key, external);
        expect(
          () =>
              WordsNoteLink.external(fingerprint.substring(0, 16), 3, freeport),
          throwsArgumentError,
        );
      },
    );
  });

  group('the example notes', () {
    for (final MapEntry(key: tag, value: (network, content))
        in examples.entries) {
      test('$tag, its tags, tier, rumors, seals, wraps and reading', () {
        final noteKeys = keys[network] ?? fail('no keys');
        final layout = WordsNote.layout(content, createdAt: rumorAt);
        for (final padded in [false, true]) {
          final vector = mapOf(
            notes['${tag}_${padded ? 'tier4096' : 'unpadded'}'],
          );
          expect(layout.tags, vector['tags']);
          expect(layout.tier, vector['tier']);
          expect(layout.complete, isTrue);
          expect(WordsNote.shouldWrite(content), vector['should_write']);
          expect(WordsNote.tierOf(content, createdAt: rumorAt), vector['tier']);
          final rumor = WordsNote.rumorOf(
            noteKeys,
            layout,
            createdAt: rumorAt,
            padded: padded,
          );
          expect(rumor.toJson(), rumorJson(mapOf(vector['rumor'])));
          final wrap = WordsNote.wrapRumor(
            noteKeys,
            rumor,
            nowSeconds: rumorAt,
            random: drawsOf(tag),
          );
          expect(wrap.toJson(), signedJson(mapOf(vector['wrap'])));
          final sizes = mapOf(vector['sizes']);
          expect(utf8.encode(rumor.toJson()).length, sizes['rumor']);
          expect(utf8.encode(wrap.toJson()).length, sizes['wrap']);
          final recipient = pairOf(network, 'V');
          final seal = Nip44.decrypt(
            wrap.content,
            recipient.conversationKeyWith(publicOf(network, 'W')),
          );
          expect(seal, signedJson(mapOf(vector['seal'])));
          expect(utf8.encode(seal).length, sizes['seal']);
          expect(
            Nip44.decrypt(
              (jsonDecode(seal) as Map<String, dynamic>)['content'] as String,
              recipient.conversationKeyWith(publicOf(network, 'N')),
            ),
            rumor.toJson(),
          );
          expect(
            readingJson(readOk(noteKeys, wrap.toJson())),
            vector['read_back'],
          );
        }
      });

      test('$tag, composed at once', () {
        final noteKeys = keys[network] ?? fail('no keys');
        final note = WordsNote.compose(
          noteKeys,
          content,
          now: now.add(const Duration(milliseconds: 999)),
          random: drawsOf(tag),
        );
        final vector = mapOf(notes['${tag}_tier4096']);
        expect(note.wrap.toJson(), signedJson(mapOf(vector['wrap'])));
        expect(note.relayMessages, [
          '["EVENT",${signedJson(mapOf(vector['wrap']))}]',
        ]);
        expect(note.eventIds, [mapOf(vector['wrap'])['id']]);
        expect(note.layout.tier, 4096);
      });
    }

    test('the padding is spaces in the content, to the tier (R23)', () {
      final padding = mapOf(vectors['padding']);
      final layout = WordsNote.layout(four, createdAt: rumorAt);
      final rumor = WordsNote.rumorOf(mainnet, layout, createdAt: rumorAt);
      expect(layout.tier, padding['tier']);
      expect(layout.unpaddedLength, padding['unpadded_rumor']);
      expect(rumor.content.length, padding['content_length']);
      expect(padding['content_is_spaces_only'], isTrue);
      expect(rumor.content, ' ' * rumor.content.length);
      final unpadded = WordsNote.rumorOf(
        mainnet,
        layout,
        createdAt: rumorAt,
        padded: false,
      );
      expect(unpadded.tags, rumor.tags);
      expect(unpadded.content, '');
    });

    test('should_write: a link, or a key above 0', () {
      final expected = mapOf(vectors['should_write']);
      expect(
        WordsNote.shouldWrite(WordsNoteContent(index: 0)),
        expected['index0_no_link'],
      );
      expect(
        WordsNote.shouldWrite(WordsNoteContent(index: 1)),
        expected['index1_no_link'],
      );
      expect(
        WordsNote.shouldWrite(
          WordsNoteContent(
            index: 0,
            coordinators: [temple],
            links: [WordsNoteLink.internal(0, 0, temple)],
          ),
        ),
        expected['index0_one_link'],
      );
    });
  });

  group('the reader refuses', () {
    test('the eight refusals of the vectors, each by its own check', () {
      expect(listOf(vectors['negatives_refused']), [
        'content_changed',
        'sealed_by_W_not_N',
        'testnet_keys_read_mainnet_note',
        'wrap_p_naming_another_key',
        'wrap_pubkey_field_changed',
        'wrap_signature_damaged',
        'wrap_signed_by_another_key_around_the_true_seal',
        'wrap_with_a_second_p_tag',
      ]);
      String changed(String field, String Function(String) change) {
        final event = mapOf(jsonDecode(baseWrap));
        event[field] = change(event[field] as String);
        return signedJson(event);
      }

      final another = NostrKeyPair.fromSecretKey(labelled('another-signer'));
      final forgedKeys = WordsNoteKeys.fromNoteKey(
        hex.decode(secretOf('mainnet', 'W')),
      );
      final forgedRumor = WordsNote.rumorOf(
        forgedKeys,
        WordsNote.layout(
          WordsNoteContent(
            index: 9,
            coordinators: [temple],
            links: [WordsNoteLink.internal(0, 5, temple, open: true)],
          ),
          createdAt: rumorAt,
        ),
        createdAt: rumorAt,
      );
      final forged = NostrGiftWrap.wrapSignedBy(
        forgedRumor,
        w,
        v.publicKeyHex,
        signer: w,
        nowSeconds: rumorAt,
        random: drawsOf('forged-by-W'),
      ).toJson();
      for (final (name, read, refusal) in [
        (
          'wrap_pubkey_field_changed',
          () => refusalOf(
            mainnet,
            changed('pubkey', (_) => publicOf('testnet', 'W')),
          ),
          isA<WordsNoteNotAWrapOfW>(),
        ),
        (
          'wrap_signed_by_another_key_around_the_true_seal',
          () => refusalOf(
            mainnet,
            wrapOf(baseSeal, signer: another, label: 'another-signer'),
          ),
          isA<WordsNoteNotAWrapOfW>(),
        ),
        (
          'testnet_keys_read_mainnet_note',
          () => refusalOf(keys['testnet'] ?? fail('no keys'), baseWrap),
          isA<WordsNoteNotAWrapOfW>(),
        ),
        (
          'content_changed',
          () => refusalOf(
            mainnet,
            changed(
              'content',
              (content) =>
                  content.substring(0, content.length - 4) +
                  (content.endsWith('AAAA') ? 'BBBB' : 'AAAA'),
            ),
          ),
          isA<WordsNoteWrapSignature>(),
        ),
        (
          'wrap_signature_damaged',
          () => refusalOf(
            mainnet,
            changed(
              'sig',
              (sig) =>
                  sig.substring(0, sig.length - 2) +
                  (sig.endsWith('00') ? '11' : '00'),
            ),
          ),
          isA<WordsNoteWrapSignature>(),
        ),
        (
          'wrap_with_a_second_p_tag',
          () => refusalOf(
            mainnet,
            wrapOf(
              baseSeal,
              tags: [
                ['p', v.publicKeyHex],
                ['p', testnetV],
              ],
              label: 'second-p',
            ),
          ),
          isA<WordsNoteWrapRecipient>(),
        ),
        (
          'wrap_p_naming_another_key',
          () => refusalOf(
            mainnet,
            wrapOf(
              baseSeal,
              to: testnetV,
              tags: [
                ['p', testnetV],
              ],
              label: 'other-p',
            ),
          ),
          isA<WordsNoteWrapRecipient>(),
        ),
        (
          'sealed_by_W_not_N',
          () => refusalOf(mainnet, forged),
          isA<WordsNoteSealNotOfN>(),
        ),
      ]) {
        expect(read(), refusal, reason: name);
      }
    });

    test(
      'check 1: the size, before any decoding, 65,536 code units at most',
      () {
        final at =
            '$baseWrap${' ' * (WordsNote.maxEventLength - baseWrap.length)}';
        expect(at.length, WordsNote.maxEventLength);
        expect(readingJson(readOk(mainnet, at)), baseVector['read_back']);
        expect(refusalOf(mainnet, '$at '), isA<WordsNoteTooLong>());
        expect(
          refusalOf(mainnet, '[${'0,' * 40000}0]'),
          isA<WordsNoteTooLong>(),
        );
      },
    );

    test('check 2: a JSON object of kind 1059 by W', () {
      for (final event in [
        'not json',
        '[]',
        '"$baseWrap"',
        wrapOf(baseSeal, kind: 1060, label: 'kind'),
        wrapOf(baseSeal, kind: 4, label: 'kind'),
      ]) {
        expect(refusalOf(mainnet, event), isA<WordsNoteNotAWrapOfW>());
      }
    });

    test('check 3: the id and the signature by W', () {
      final event = mapOf(jsonDecode(baseWrap));
      for (final (field, value) in [
        ('id', '0' * 64),
        ('created_at', wrapAt + 1),
        ('created_at', '$wrapAt'),
        (
          'tags',
          [
            ['p', v.publicKeyHex, 7],
          ],
        ),
        ('sig', null),
      ]) {
        final changed = {...event, field: value};
        expect(
          refusalOf(mainnet, NostrEvent.stringify(changed)),
          isA<WordsNoteWrapSignature>(),
          reason: '$field $value',
        );
      }
    });

    test('check 4: one p tag, naming V, the others ignored', () {
      for (final tags in [
        <List<String>>[],
        [
          ['p'],
        ],
        [
          ['P', v.publicKeyHex],
        ],
        [
          ['p', v.publicKeyHex],
          ['p', v.publicKeyHex],
        ],
        [
          ['p', testnetV],
          ['nonce', '1'],
        ],
      ]) {
        expect(
          refusalOf(mainnet, wrapOf(baseSeal, tags: tags, label: 'tags')),
          isA<WordsNoteWrapRecipient>(),
          reason: '$tags',
        );
      }
      expect(
        readingJson(
          readOk(
            mainnet,
            wrapOf(
              baseSeal,
              tags: [
                [],
                ['e', '1'],
                ['p', v.publicKeyHex, 'wss://relay'],
              ],
              label: 'tags',
            ),
          ),
        ),
        baseVector['read_back'],
      );
    });

    test(
      'read: the vectors\' wrap with a nonce and an expiration besides its p',
      () {
        final foreign = mapOf(vectors['foreign_wrap_tags']);
        final wrap = wrapOf(
          baseSeal,
          tags: [
            ['p', v.publicKeyHex],
            ['nonce', '7', '16'],
            ['expiration', '1798718400'],
          ],
          label: 'nonce',
        );
        expect(wrap, signedJson(mapOf(foreign['wrap'])));
        expect(readingJson(readOk(mainnet, wrap)), foreign['read']);
        expect(foreign['read'], baseVector['read_back']);
      },
    );

    test('check 5: the content decrypts from W to V into an object', () {
      for (final event in [
        wrapOf(baseSeal, to: testnetV, label: 'to'),
        wrapOf('not json', label: 'text'),
        wrapOf('[1]', label: 'array'),
      ]) {
        expect(refusalOf(mainnet, event), isA<WordsNoteWrapUndecryptable>());
      }
    });

    test('check 6: the seal of N, without tags, then its signature', () {
      final rumor = rumorWith([
        ['d', 'garage-key-index'],
        ['index', '1'],
      ]);
      expect(readOk(mainnet, wrapOf(sealOf(rumor, label: 'seal'))).index, 1);
      for (final seal in [
        sealOf(rumor, kind: 14, label: 'seal'),
        sealOf(
          rumor,
          tags: [
            ['p', v.publicKeyHex],
          ],
          label: 'seal',
        ),
        sealOf(rumor, signer: w, label: 'seal'),
        sealOf(rumor, signer: v, label: 'seal'),
        '{"kind":13,"tags":{},"pubkey":"${n.publicKeyHex}"}',
      ]) {
        expect(
          refusalOf(mainnet, wrapOf(seal, label: 'seal')),
          isA<WordsNoteSealNotOfN>(),
        );
      }
      final good = mapOf(jsonDecode(sealOf(rumor, label: 'seal')));
      for (final (field, value) in [
        ('id', '0' * 64),
        ('sig', '${'0' * 127}1'),
        ('created_at', sealAt + 1),
        ('content', '${good['content']}'.replaceFirst('A', 'B')),
      ]) {
        expect(
          refusalOf(
            mainnet,
            wrapOf(
              NostrEvent.stringify({...good, field: value}),
              label: 'seal',
            ),
          ),
          isA<WordsNoteSealSignature>(),
          reason: field,
        );
      }
    });

    test('check 7: the rumor of N, of kind 30078, a note of the words', () {
      String note(String rumor, {String? to}) => wrapOf(
        sealOf(rumor, to: to, label: 'rumor'),
        label: 'rumor',
      );
      expect(
        refusalOf(mainnet, note(rumorWith([]), to: testnetV)),
        isA<WordsNoteRumorUndecryptable>(),
      );
      expect(
        refusalOf(mainnet, note('[]')),
        isA<WordsNoteRumorUndecryptable>(),
      );
      const d = ['d', 'garage-key-index'];
      for (final (reason, rumor) in [
        (
          'author',
          rumorWith([
            d,
            ['index', '1'],
          ], pubkey: w.publicKeyHex),
        ),
        (
          'kind',
          rumorWith([
            d,
            ['index', '1'],
          ], kind: 30079),
        ),
        (
          'a value not a string',
          rumorWith([
            d,
            ['index', 1],
          ]),
        ),
        ('a tag not a list', rumorWith([d, 'index'])),
        ('no tag', rumorWith([])),
        (
          'no d first',
          rumorWith([
            ['index', '1'],
            d,
          ]),
        ),
        (
          'another d',
          rumorWith([
            ['d', 'robosats-garage-account'],
            ['index', '1'],
          ]),
        ),
        (
          'a longer d',
          rumorWith([
            [...d, 'x'],
            ['index', '1'],
          ]),
        ),
        (
          'an empty tag first',
          rumorWith([
            [],
            d,
            ['index', '1'],
          ]),
        ),
        ('no index', rumorWith([d])),
        (
          'a leading zero',
          rumorWith([
            d,
            ['index', '01'],
          ]),
        ),
        (
          'a sign',
          rumorWith([
            d,
            ['index', '+1'],
          ]),
        ),
        (
          'above 2^31−1',
          rumorWith([
            d,
            ['index', '2147483648'],
          ]),
        ),
        (
          'eleven digits',
          rumorWith([
            d,
            ['index', '10000000000'],
          ]),
        ),
        (
          'a first index without value',
          rumorWith([
            d,
            ['index'],
            ['index', '1'],
          ]),
        ),
        (
          'a first index not canonical',
          rumorWith([
            d,
            ['index', 'x'],
            ['index', '1'],
          ]),
        ),
      ]) {
        expect(
          refusalOf(mainnet, note(rumor)),
          isA<WordsNoteRumorNotANote>(),
          reason: reason,
        );
      }
      expect(
        readOk(
          mainnet,
          note(
            rumorWith([
              d,
              ['index', '2147483647'],
            ]),
          ),
        ).index,
        2147483647,
      );
      expect(
        readOk(
          mainnet,
          note(
            rumorWith([
              d,
              [],
              ['index', '0'],
              ['index', '5'],
            ]),
          ),
        ).index,
        0,
      );
    });
  });

  group('tags that do not read are skipped alone', () {
    test(
      'the vectors\' odd tags: an empty tag, a bad alias, a hash off its handle, an unknown handle, an unknown tag',
      () {
        final skipped = mapOf(vectors['skipped_tags']);
        final layout = WordsNote.layout(
          WordsNoteContent(
            index: 1,
            coordinators: [temple],
            links: [WordsNoteLink.internal(0, 7, temple)],
          ),
          createdAt: rumorAt,
        );
        final tags = [
          ...layout.tags,
          ['r', '0', '8', '0123456789abcdef', 'open'],
          <String>[],
          ['c', '0123456789abcdef', 'te"mple', '0123456789abcdef${'0' * 48}'],
          ['c', 'fedcba9876543210', 'lake', lake.hash],
          ['a', '0', '7', '5', '6'],
        ];
        String rumorOf(String content) => NostrEvent.rumor(
          kind: WordsNote.kind,
          content: content,
          createdAt: rumorAt,
          tags: tags,
          pubkey: n.publicKeyHex,
        ).toJson();
        final rumor = rumorOf(' ' * (4096 - utf8.encode(rumorOf('')).length));
        final wrap = NostrGiftWrap.wrapSignedBy(
          NostrEvent.rumor(
            kind: WordsNote.kind,
            content:
                (jsonDecode(rumor) as Map<String, dynamic>)['content']
                    as String,
            createdAt: rumorAt,
            tags: tags,
            pubkey: n.publicKeyHex,
          ),
          n,
          v.publicKeyHex,
          signer: w,
          nowSeconds: rumorAt,
          random: drawsOf('odd-tags'),
        ).toJson();
        final reading = readOk(mainnet, wrap);
        expect(readingJson(reading), skipped['read']);
        expect([
          for (final (link, verdict) in reading.verdicts(
            (alias) => switch (alias) {
              'temple' => temple.hash,
              _ => null,
            },
          ))
            [
              link.key,
              link.robot,
              reading.coordinators[link.handle]?.alias,
              link.open,
              _verdictName(verdict),
            ],
        ], skipped['restorable']);
      },
    );

    test('links and identities that do not read, each alone', () {
      final d = ['d', 'garage-key-index'];
      final good = temple.tag;
      final reading = readOk(
        mainnet,
        wrapOf(
          sealOf(
            rumorWith([
              d,
              ['index', '3'],
              good,
              ['c', temple.handle, 'temple'],
              [
                'c',
                temple.handle.toUpperCase(),
                'temple',
                temple.hash.toUpperCase(),
              ],
              ['c', lake.handle, 'la ke', lake.hash],
              ['c', lake.handle, 'lake', lake.hash, 'x'],
              ['r', '0', '1', temple.handle],
              ['r', '0', '2', temple.handle, 'open'],
              ['r', '0', '3', temple.handle, 'closed'],
              ['r', '0', '4', temple.handle, 'open', 'x'],
              ['r', '00', '5', temple.handle],
              ['r', '0', '06', temple.handle],
              ['r', '0', '2147483648', temple.handle],
              ['r', 'x${'A' * 16}', '7', temple.handle],
              ['r', 'x123', '8', temple.handle],
              ['r', '0', '9', temple.handle.substring(1)],
              ['r', '0', '10'],
              ['r', 'x${'a' * 16}', '2147483647', temple.handle],
              ['r', '2147483647', '0', temple.handle, 'open'],
              ['r', '0', '1', temple.handle, 'open'],
            ]),
            label: 'alone',
          ),
          label: 'alone',
        ),
      );
      expect(reading.index, 3);
      expect(reading.coordinators, {temple.handle: temple});
      expect(
        [
          for (final link in reading.links)
            [link.key, link.robot, link.handle, link.open],
        ],
        [
          ['0', 1, temple.handle, true],
          ['0', 2, temple.handle, true],
          ['0', 3, temple.handle, false],
          ['2147483647', 0, temple.handle, true],
          ['x${'a' * 16}', 2147483647, temple.handle, false],
        ],
      );
    });

    test(
      'two identity tags of one handle: written by hash, read as nobody (R22)',
      () {
        final twin = mapOf(vectors['twin_handles']);
        final handle = temple.handle;
        final content = WordsNoteContent(
          index: 1,
          coordinators: [
            WordsNoteCoordinator(alias: 'temple', hash: '$handle${'f' * 48}'),
            WordsNoteCoordinator(alias: 'temple', hash: '$handle${'0' * 48}'),
          ],
          links: [WordsNoteLink(key: '0', robot: 3, handle: handle)],
        );
        final layout = WordsNote.layout(content, createdAt: rumorAt);
        expect([
          for (final tag in layout.tags)
            if (tag[0] == 'c') tag,
        ], twin['c_tags_written']);
        final rumor = WordsNote.rumorOf(mainnet, layout, createdAt: rumorAt);
        expect(rumor.id, twin['rumor_id']);
        final reading = readOk(
          mainnet,
          WordsNote.wrapRumor(
            mainnet,
            rumor,
            nowSeconds: rumorAt,
            random: drawsOf('twin-handles'),
          ).toJson(),
        );
        expect(readingJson(reading), twin['read']);
        expect([
          for (final (link, verdict) in reading.verdicts((_) => temple.hash))
            [
              link.key,
              link.robot,
              reading.coordinators[link.handle]?.alias,
              link.open,
              _verdictName(verdict),
            ],
        ], twin['restorable']);
      },
    );
  });

  group('what the embedded list decides (B1)', () {
    test(
      'the same list binds; lake moved is changed; bazaar gone is unknown',
      () {
        final restore = mapOf(vectors['restore']);
        final reading = readOk(mainnet, baseWrap);
        final movedLake = WordsNoteCoordinator.ofIdentity(
          network: RobosatsNetwork.mainnet,
          alias: 'lake',
          onion: 'http://${'q' * 56}.onion',
          nodeKeys:
              Federation.robosats
                  .byAlias('lake')
                  ?.nodesPubkeys(RobosatsNetwork.mainnet) ??
              fail('no lake'),
          nostrKey:
              Federation.robosats.byAlias('lake')?.nostrHexPubkey ??
              fail('no lake'),
        );
        String? listed(String alias) =>
            Federation.robosats.byAlias(alias) == null
            ? null
            : identityOf(alias).hash;
        for (final (name, hashInList) in [
          ('same_list', listed),
          (
            'lake_moved',
            (String alias) => alias == 'lake' ? movedLake.hash : listed(alias),
          ),
          (
            'bazaar_left',
            (String alias) => alias == 'bazaar' ? null : listed(alias),
          ),
        ]) {
          expect(
            [
              for (final (link, verdict) in reading.verdicts(hashInList))
                [
                  link.key,
                  link.robot,
                  reading.coordinators[link.handle]?.alias,
                  link.open,
                  _verdictName(verdict),
                ],
            ],
            restore[name],
            reason: name,
          );
        }
      },
    );

    test('a robot named with two handles is a conflict first', () {
      final reading = WordsNote.merge([
        readOk(
          mainnet,
          WordsNote.compose(
            mainnet,
            WordsNoteContent(
              index: 0,
              coordinators: [temple, lake],
              links: [
                WordsNoteLink.internal(0, 1, temple),
                WordsNoteLink.internal(0, 1, lake),
              ],
            ),
            now: now,
            random: DeterministicRandom('conflict'),
          ).wrap.toJson(),
        ),
      ]);
      expect(
        [
          for (final (_, verdict) in reading?.verdicts(listedHash) ?? [])
            verdict,
        ],
        [WordsNoteVerdict.conflict, WordsNoteVerdict.conflict],
      );
      expect(
        reading?.conflicts.single.handles,
        [lake.handle, temple.handle]..sort(),
      );
    });
  });

  group('the rules the format fixes, as written in § 4', () {
    final rules = mapOf(vectors['spec_rules']);
    final d = ['d', 'garage-key-index'];
    List<List<String>> tagsNamed(WordsNoteLayout layout, String name) => [
      for (final tag in layout.tags)
        if (tag[0] == name) tag,
    ];
    WordsNoteLayout layoutOf(WordsNoteContent content) =>
        WordsNote.layout(content, createdAt: rumorAt);
    String unpaddedId(WordsNoteLayout layout) => WordsNote.rumorOf(
      mainnet,
      layout,
      createdAt: rumorAt,
      padded: false,
    ).id;
    String noteWith(List<Object> tags, String label) =>
        wrapOf(sealOf(rumorWith(tags), label: label), label: label);
    List<Object?> verdictRows(WordsNoteReading reading) => [
      for (final (link, verdict) in reading.verdicts(listedHash))
        [
          link.key,
          link.robot,
          reading.coordinators[link.handle]?.alias,
          link.open,
          _verdictName(verdict),
        ],
    ];

    test(
      'two identities of one handle, other aliases: by hash, not by alias (R22)',
      () {
        final twins = mapOf(rules['twin_handles_different_aliases']);
        final handle = temple.handle;
        final layout = layoutOf(
          WordsNoteContent(
            index: 1,
            coordinators: [
              WordsNoteCoordinator(alias: 'zz', hash: '$handle${'0' * 48}'),
              WordsNoteCoordinator(alias: 'aa', hash: '$handle${'f' * 48}'),
            ],
            links: [WordsNoteLink(key: '0', robot: 3, handle: handle)],
          ),
        );
        expect(tagsNamed(layout, 'c'), twins['c_tags_written']);
        expect(
          WordsNote.rumorOf(mainnet, layout, createdAt: rumorAt).id,
          twins['rumor_id'],
        );
      },
    );

    test('the writer writes only the identities the links name', () {
      final named = mapOf(rules['writer_names_only_identities_linked']);
      final layout = layoutOf(
        WordsNoteContent(
          index: 1,
          coordinators: [temple, lake, bazaar],
          links: [WordsNoteLink.internal(0, 1, temple)],
        ),
      );
      expect(tagsNamed(layout, 'c'), named['c_tags_written']);
      expect(unpaddedId(layout), named['rumor_id']);
    });

    test(
      'a repeated link is written once, open when one of its copies is (C20)',
      () {
        final repeated = mapOf(rules['writer_repeated_link_once']);
        final content = WordsNoteContent(
          index: 1,
          coordinators: [temple],
          links: [
            WordsNoteLink.internal(0, 1, temple),
            WordsNoteLink.internal(0, 1, temple, open: true),
            WordsNoteLink.internal(0, 1, temple),
          ],
        );
        final layout = layoutOf(content);
        expect(tagsNamed(layout, 'r'), [
          ['r', '0', '1', temple.handle, 'open'],
        ]);
        expect(tagsNamed(layout, 'r'), repeated['r_tags_written']);
        expect(unpaddedId(layout), repeated['rumor_id']);
        // The composed note carries the one tag too.
        final rumor = Nip44.decrypt(
          (jsonDecode(
                    Nip44.decrypt(
                      WordsNote.compose(
                        mainnet,
                        content,
                        now: now,
                        random: DeterministicRandom('repeated'),
                      ).wrap.content,
                      v.conversationKeyWith(w.publicKeyHex),
                    ),
                  )
                  as Map<String, dynamic>)['content']
              as String,
          v.conversationKeyWith(n.publicKeyHex),
        );
        expect([
          for (final tag
              in (jsonDecode(rumor) as Map<String, dynamic>)['tags'] as List)
            if ((tag as List).first == 'r') tag,
        ], repeated['r_tags_written']);
      },
    );

    test(
      'a repeated link is read once, open when one of its copies is (C20)',
      () {
        final reading = readOk(
          mainnet,
          noteWith([
            d,
            ['index', '1'],
            temple.tag,
            ['r', '0', '1', temple.handle],
            ['r', '0', '1', temple.handle, 'open'],
            ['r', '0', '1', temple.handle],
          ], 'repeated'),
        );
        expect(readingJson(reading), rules['reader_repeated_link_once']);
      },
    );

    test('two links of one robot are written by handle', () {
      final layout = layoutOf(
        WordsNoteContent(
          index: 1,
          coordinators: [temple, lake],
          links: [
            WordsNoteLink.internal(0, 1, lake),
            WordsNoteLink.internal(0, 1, temple),
          ],
        ),
      );
      expect(tagsNamed(layout, 'r'), rules['two_handles_one_robot_written']);
    });

    test('a conflict comes before a handle without an identity tag', () {
      final reading = readOk(
        mainnet,
        noteWith([
          d,
          ['index', '1'],
          temple.tag,
          ['r', '0', '5', temple.handle],
          ['r', '0', '5', '0123456789abcdef'],
        ], 'conflict-first'),
      );
      expect(verdictRows(reading), rules['conflict_before_missing_identity']);
    });

    test(
      'a fifth value other than open reads as not in progress; other arities are skipped (C19)',
      () {
        final reading = readOk(
          mainnet,
          noteWith([
            d,
            ['index', '1'],
            temple.tag,
            [...lake.tag, 'x'],
            ['c', lake.handle, 'lake'],
            ['r', '0', '1', temple.handle, 'closed'],
            ['r', '0', '2', temple.handle, 'open'],
            ['r', '0', '3', temple.handle, 'open', 'x'],
            ['r', '0', '4'],
          ], 'arities'),
        );
        expect(readingJson(reading), rules['fifth_value_and_arities']);
      },
    );

    test(
      'a first index without a value, and a first tag not exactly d, are refused',
      () {
        final refused = {
          'first_index_without_value': [
            d,
            ['index'],
            ['index', '2'],
            temple.tag,
            ['r', '0', '1', temple.handle],
          ],
          'first_tag_d_with_a_third_value': [
            [...d, 'x'],
            ['index', '2'],
          ],
          'first_tag_d_of_another_value': [
            ['d', 'robosats-garage-account'],
            ['index', '2'],
          ],
          'first_tag_not_d': [
            ['index', '2'],
            d,
          ],
        };
        expect(rules['refused'], refused.keys.toList()..sort());
        for (final MapEntry(key: name, value: tags) in refused.entries) {
          expect(
            refusalOf(mainnet, noteWith(tags, name)),
            isA<WordsNoteRumorNotANote>(),
            reason: name,
          );
        }
      },
    );

    test('the inputs name only public test words', () {
      expect(inputs['external_key_fingerprint_source'], contains('key 0'));
      expect(inputs['external_key_fingerprint_source_2'], contains('key 1'));
      expect(inputs['coordinator_list'], contains('embedded federation list'));
    });
  });

  group('merging', () {
    test(
      'the vectors\' three notes: the largest index, the union, the conflict',
      () {
        final merge = mapOf(vectors['merge']);
        final readings = <WordsNoteReading>[];
        for (final (position, input) in listOf(merge['inputs']).indexed) {
          final note = mapOf(input);
          final coordinators = [
            for (final value in mapOf(note['coordinators']).values)
              WordsNoteCoordinator(
                alias: listOf(value)[0] as String,
                hash: listOf(value)[1] as String,
              ),
          ];
          final content = WordsNoteContent(
            index: note['index'] as int,
            coordinators: coordinators,
            links: [
              for (final link in listOf(note['links']))
                WordsNoteLink(
                  key: listOf(link)[0] as String,
                  robot: listOf(link)[1] as int,
                  handle: listOf(link)[2] as String,
                  open: listOf(link)[3] as bool,
                ),
            ],
          );
          final reading = readOk(
            mainnet,
            WordsNote.compose(
              mainnet,
              content,
              now: now,
              random: DeterministicRandom('merge/$position'),
            ).wrap.toJson(),
          );
          expect(readingJson(reading), note);
          readings.add(reading);
        }
        final result = mapOf(merge['result']);
        for (final order in [readings, readings.reversed.toList()]) {
          final merged = WordsNote.merge(order) ?? fail('nothing merged');
          expect(readingJson(merged), {
            'coordinators': result['coordinators'],
            'index': result['index'],
            'links': result['links'],
          });
          expect([
            for (final conflict in merged.conflicts)
              [conflict.key, conflict.robot, conflict.handles],
          ], result['conflicts']);
        }
        expect(WordsNote.merge([]), isNull);
      },
    );

    test('a handle two notes give two contents names nobody', () {
      WordsNoteReading noteOf(WordsNoteCoordinator coordinator, String label) =>
          readOk(
            mainnet,
            WordsNote.compose(
              mainnet,
              WordsNoteContent(
                index: 1,
                coordinators: [coordinator],
                links: [
                  WordsNoteLink(key: '0', robot: 1, handle: coordinator.handle),
                ],
              ),
              now: now,
              random: DeterministicRandom(label),
            ).wrap.toJson(),
          );
      final other = WordsNoteCoordinator(
        alias: 'temple',
        hash: '${temple.handle}${'0' * 48}',
      );
      final merged =
          WordsNote.merge([noteOf(temple, 'a'), noteOf(other, 'b')]) ??
          fail('nothing merged');
      expect(merged.coordinators, isEmpty);
      expect(merged.links, hasLength(1));
      expect(
        merged.verdicts(listedHash).single.$2,
        WordsNoteVerdict.noIdentity,
      );
    });

    test(
      'readAll: duplicates and refused events left out, 1,000 looked at',
      () {
        final other = WordsNote.compose(
          mainnet,
          WordsNoteContent(index: 7),
          now: now,
          random: DeterministicRandom('other'),
        ).wrap.toJson();
        final readings = WordsNote.readAll(mainnet, [
          baseWrap,
          'not json',
          baseWrap,
          other,
          '$baseWrap${' ' * WordsNote.maxEventLength}',
        ]);
        expect([for (final reading in readings) reading.index], [2, 7]);
        expect(
          WordsNote.readAll(mainnet, [
            ...List.generate(WordsNote.maxEvents - 1, (i) => '$i'),
            other,
          ]),
          hasLength(1),
        );
        expect(
          WordsNote.readAll(mainnet, [
            ...List.generate(WordsNote.maxEvents, (i) => '$i'),
            other,
          ]),
          isEmpty,
        );
      },
    );

    test(
      'readAll tells each refusal by its check when asked, a duplicate excepted, and reads the same',
      () {
        final refused = <WordsNoteRefusal>[];
        final damaged = (jsonDecode(baseWrap) as Map<String, Object?>)
          ..['sig'] = '0' * 128;
        final readings = WordsNote.readAll(mainnet, [
          baseWrap,
          'not json',
          baseWrap,
          jsonEncode(damaged),
          '$baseWrap${' ' * WordsNote.maxEventLength}',
        ], onRefusal: refused.add);
        expect([for (final reading in readings) reading.index], [2]);
        expect(refused.map((refusal) => refusal.runtimeType), [
          WordsNoteNotAWrapOfW,
          WordsNoteWrapSignature,
          WordsNoteTooLong,
        ]);
      },
    );
  });

  group('tiers and window', () {
    final everyAlias = [
      for (final coordinator in Federation.robosats.on(RobosatsNetwork.mainnet))
        coordinator.shortAlias,
    ]..sort();
    final six = [for (final alias in everyAlias) identityOf(alias)];
    final worst = [
      for (final (j, alias) in everyAlias.indexed)
        () {
          final coordinator =
              Federation.robosats.byAlias(alias) ?? fail('no $alias');
          return WordsNoteCoordinator.ofIdentity(
            network: RobosatsNetwork.mainnet,
            alias: '${'w' * 31}$j',
            onion: coordinator.origins(RobosatsNetwork.mainnet).onion ?? '',
            nodeKeys: coordinator.nodesPubkeys(RobosatsNetwork.mainnet),
            nostrKey: coordinator.nostrHexPubkey,
          );
        }(),
    ];
    final shapes = <String, WordsNoteContent Function(int, {int index})>{
      'usual_one_coordinator': (count, {index = WordsNote.maxIndex}) =>
          WordsNoteContent(
            index: index,
            coordinators: [temple],
            links: [
              for (var j = 0; j < count; j++)
                WordsNoteLink.internal(0, 100 + j, temple),
            ],
          ),
      'usual_six_coordinators': (count, {index = WordsNote.maxIndex}) =>
          WordsNoteContent(
            index: index,
            coordinators: six,
            links: [
              for (var j = 0; j < count; j++)
                WordsNoteLink.internal(0, 100 + j, six[j % 6]),
            ],
          ),
      'worst_closed': (count, {index = WordsNote.maxIndex}) => WordsNoteContent(
        index: index,
        coordinators: worst,
        links: [
          for (var j = 0; j < count; j++)
            WordsNoteLink.external(
              fingerprint,
              WordsNote.maxIndex - j,
              worst[j % 6],
            ),
        ],
      ),
      'worst_open': (count, {index = WordsNote.maxIndex}) => WordsNoteContent(
        index: index,
        coordinators: worst,
        links: [
          for (var j = 0; j < count; j++)
            WordsNoteLink.external(
              fingerprint,
              WordsNote.maxIndex - j,
              worst[j % 6],
              open: true,
            ),
        ],
      ),
    };

    test('the tiers, their sizes, their capacities and their cost', () {
      expect(WordsNote.tiers, [4096, 8192, 16384, 28672]);
      expect(inputs['tiers'], WordsNote.tiers);
      final rows = listOf(vectors['tiers']);
      expect(rows, hasLength(4));
      for (final (position, entry) in rows.indexed) {
        final row = mapOf(entry);
        final size = row['rumor'] as int;
        expect(size, WordsNote.tiers[position]);
        for (final MapEntry(key: name, value: shape) in shapes.entries) {
          bool fits(int count) =>
              (WordsNote.tierOf(shape(count), createdAt: rumorAt) ??
                  size + 1) <=
              size;
          var low = 0;
          var high = 1;
          while (fits(high)) {
            high *= 2;
          }
          while (high - low > 1) {
            final middle = (low + high) ~/ 2;
            if (fits(middle)) {
              low = middle;
            } else {
              high = middle;
            }
          }
          expect(low, row[name], reason: '$name at $size');
        }
        // The sizes of the seal and the wrap of a rumor of this tier.
        final content =
            shapes['usual_one_coordinator']?.call(
              row['usual_one_coordinator'] as int,
            ) ??
            fail('no shape');
        final layout = WordsNote.layout(content, createdAt: rumorAt);
        expect(layout.tier, size);
        final wrap = WordsNote.wrapRumor(
          mainnet,
          WordsNote.rumorOf(mainnet, layout, createdAt: rumorAt),
          nowSeconds: rumorAt,
          random: drawsOf('size'),
        ).toJson();
        final seal = Nip44.decrypt(
          (jsonDecode(wrap) as Map<String, dynamic>)['content'] as String,
          v.conversationKeyWith(w.publicKeyHex),
        );
        expect(utf8.encode(seal).length, row['seal']);
        expect(utf8.encode(wrap).length, row['wrap']);
        final cost = mapOf(row['read_bytes_six_relays']);
        for (final copies in [1, 3, 12, 90, 100]) {
          expect(cost['$copies'], copies * (row['wrap'] as int) * 6);
        }
      }
    });

    test('the sizes of notes not padded', () {
      for (final entry in listOf(vectors['unpadded_sizes'])) {
        final row = mapOf(entry);
        final count = row['links'] as int;
        for (final name in ['usual_one_coordinator', 'worst_closed']) {
          final content =
              shapes[name]?.call(count, index: 2) ?? fail('no shape');
          final layout = WordsNote.layout(content, createdAt: rumorAt);
          final rumor = WordsNote.rumorOf(
            mainnet,
            layout,
            createdAt: rumorAt,
            padded: false,
          );
          final wrap = WordsNote.wrapRumor(
            mainnet,
            rumor,
            nowSeconds: rumorAt,
            random: drawsOf('size'),
          ).toJson();
          final expected = mapOf(row[name]);
          // Only the identities the links name are written (design note § 4), so a shape of six identities and fewer links writes fewer `c` tags.
          expect(
            utf8.encode(rumor.toJson()).length,
            expected['rumor'],
            reason: '$name $count',
          );
          expect(
            utf8.encode(wrap).length,
            expected['wrap'],
            reason: '$name $count',
          );
        }
      }
    });

    test(
      'beyond the last tier: open links first, then the highest numbers',
      () {
        final window = mapOf(vectors['window']);
        final base =
            shapes['usual_six_coordinators']?.call(1500) ?? fail('no shape');
        final big = WordsNoteContent(
          index: base.index,
          coordinators: base.coordinators,
          links: [
            for (final link in base.links)
              WordsNoteLink(
                key: link.key,
                robot: link.robot,
                handle: link.handle,
                open: const {100, 101, 102}.contains(link.robot),
              ),
          ],
        );
        expect(big.links, hasLength(window['links_in']));
        expect(WordsNote.tierOf(big, createdAt: rumorAt), isNull);
        final layout = WordsNote.layout(big, createdAt: rumorAt);
        expect(layout.complete, isFalse);
        expect(layout.tier, 28672);
        expect(layout.links, hasLength(window['links_kept']));
        expect([
          for (final link in layout.links)
            if (link.open) link.robot,
        ], window['open_kept']);
        expect(
          [
            for (final link in layout.links)
              if (!link.open) link.robot,
          ].reduce((a, b) => a < b ? a : b),
          window['lowest_closed_kept'],
        );
        final note = WordsNote.compose(
          mainnet,
          big,
          now: now,
          random: drawsOf('window'),
        );
        expect(utf8.encode(note.wrap.toJson()).length, window['wrap']);
        expect(note.layout.links, layout.links);
      },
    );

    test(
      'two external keys, the highest x first, and the writer stops (C18)',
      () {
        final vector = mapOf(vectors['window_two_external_keys']);
        final external2 = 'x${fingerprint2.substring(0, 16)}';
        final high = external.compareTo(external2) > 0
            ? fingerprint
            : fingerprint2;
        final low = high == fingerprint ? fingerprint2 : fingerprint;
        expect(vector['external_keys_high_then_low'], [
          'x${high.substring(0, 16)}',
          'x${low.substring(0, 16)}',
        ]);
        final lakeData = Federation.robosats.byAlias('lake') ?? fail('no lake');
        final b = WordsNoteCoordinator.ofIdentity(
          network: RobosatsNetwork.mainnet,
          alias: '${'w' * 31}b',
          onion: lakeData.origins(RobosatsNetwork.mainnet).onion ?? '',
          nodeKeys: lakeData.nodesPubkeys(RobosatsNetwork.mainnet),
          nostrKey: lakeData.nostrHexPubkey,
        );
        final internalCount = vector['internal_links'] as int;
        final content = WordsNoteContent(
          index: 2,
          coordinators: [temple, b],
          links: [
            for (var j = 0; j < internalCount - 10; j++)
              WordsNoteLink.internal(1, 1000 + j, temple),
            for (var j = 0; j < 10; j++) WordsNoteLink.internal(0, j, temple),
            for (final j in [2, 1, 0]) WordsNoteLink.external(high, j, b),
            for (final j in [2, 1, 0]) WordsNoteLink.external(low, j, temple),
          ],
        );
        List<Object> json(WordsNoteLink link) => [
          link.key,
          link.robot,
          link.handle,
          link.open,
        ];
        final order = WordsNote.windowOrder(content.links);
        expect([
          for (final link in order.take(2)) json(link),
        ], vector['order_head']);
        expect([
          for (final link in order.skip(order.length - 6)) json(link),
        ], vector['order_tail']);
        final layout = WordsNote.layout(content, createdAt: rumorAt);
        expect(layout.links, hasLength(vector['stop_links_kept']));
        expect(layout.links.toSet(), order.take(layout.links.length).toSet());
        expect(json(order[layout.links.length - 1]), vector['stop_last_kept']);
        expect([
          for (final coordinator in layout.coordinators) coordinator.handle,
        ], vector['stop_coordinator_handles']);
        // Skipping the link that needs its own identity tag would have kept one more.
        expect(vector['skip_would_keep'], layout.links.length + 1);
        for (final extra in listOf(vector['skip_extra'])) {
          expect([
            for (final link in layout.links) json(link),
          ], isNot(contains(extra)));
        }
        final rumor = WordsNote.rumorOf(mainnet, layout, createdAt: rumorAt);
        expect(rumor.id, vector['rumor_id']);
        final wrap = WordsNote.wrapRumor(
          mainnet,
          rumor,
          nowSeconds: rumorAt,
          random: drawsOf('window-two-external'),
        );
        expect(wrap.id, vector['wrap_id']);
        expect(utf8.encode(wrap.toJson()).length, vector['wrap']);
      },
    );

    test('a link whose identity the content lacks is a bug of the caller', () {
      expect(
        () => WordsNote.layout(
          WordsNoteContent(
            index: 0,
            links: [WordsNoteLink.internal(0, 0, temple)],
          ),
          createdAt: rumorAt,
        ),
        throwsArgumentError,
      );
      for (final make in [
        () => WordsNoteContent(index: -1),
        () => WordsNoteContent(index: WordsNote.maxIndex + 1),
        () => WordsNoteLink.internal(-1, 0, temple),
        () => WordsNoteLink.internal(0, WordsNote.maxIndex + 1, temple),
        () => WordsNoteLink(key: '01', robot: 0, handle: temple.handle),
        () => WordsNoteLink(key: '0', robot: 0, handle: temple.hash),
      ]) {
        expect(make, throwsArgumentError);
      }
    });
  });
}

/// The full hash of the identity the embedded list gives [alias] on mainnet, or `null`.
String? listedHash(String alias) {
  final coordinator = Federation.robosats.byAlias(alias);
  final onion = coordinator?.origins(RobosatsNetwork.mainnet).onion;
  if (coordinator == null || onion == null) return null;
  return WordsNoteCoordinator.ofIdentity(
    network: RobosatsNetwork.mainnet,
    alias: alias,
    onion: onion,
    nodeKeys: coordinator.nodesPubkeys(RobosatsNetwork.mainnet),
    nostrKey: coordinator.nostrHexPubkey,
  ).hash;
}

/// The verdict as the study's script names it.
String _verdictName(WordsNoteVerdict verdict) => switch (verdict) {
  WordsNoteVerdict.bind => 'bind',
  WordsNoteVerdict.conflict => 'conflict',
  WordsNoteVerdict.noIdentity => 'no-coordinator-tag',
  WordsNoteVerdict.aliasNotInList => 'alias-not-in-list',
  WordsNoteVerdict.coordinatorChanged => 'coordinator-changed',
};
