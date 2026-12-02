import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/dart/analysis/results.dart';
import 'package:flutter_test/flutter_test.dart';

import '../tool/key_material_gate.dart';

void main() {
  late Directory fixture;
  late AnalysisContextCollection collection;
  late String repository;

  setUpAll(() {
    var current = Directory.current;
    while (!File(
      '${current.path}/packages/secrets/pubspec.yaml',
    ).existsSync()) {
      if (current.parent.path == current.path) {
        throw StateError('No repository');
      }
      current = current.parent;
    }
    repository = current.path;
    fixture = Directory.systemTemp.createTempSync('key_material_gate_');
    final source = File('$repository/.dart_tool/package_config.json');
    final config = jsonDecode(source.readAsStringSync()) as Map;
    for (final package in config['packages'] as List) {
      package['rootUri'] = source.uri
          .resolve(package['rootUri'] as String)
          .toString();
    }
    File('${fixture.path}/.dart_tool/package_config.json')
      ..createSync(recursive: true)
      ..writeAsStringSync(jsonEncode(config));
    File('${fixture.path}/bridge.dart').writeAsStringSync('''
export 'package:bip32_keys/bip32_keys.dart';
export 'package:bull_sdk/bdk.dart' show DescriptorSecretKey;
export 'package:recoverbull/recoverbull.dart';
export 'package:secrets/testing.dart';
''');
    File('${fixture.path}/garage_bridge.dart').writeAsStringSync('''
export 'package:robosats/robosats.dart' show GarageKey;
export 'package:secrets/secrets.dart' show GarageKeyMaterial;
''');
    collection = AnalysisContextCollection(
      includedPaths: [fixture.resolveSymbolicLinksSync()],
      sdkPath: dartSdkPath(repository),
    );
  });

  tearDownAll(() async {
    await collection.dispose();
    fixture.deleteSync(recursive: true);
  });

  Future<List<String>> inspect(
    String name,
    String source, {
    String? policyPath,
  }) async {
    final file = File('${fixture.path}/$name.dart')..writeAsStringSync(source);
    final result = await collection
        .contextFor(file.resolveSymbolicLinksSync())
        .currentSession
        .getResolvedUnit(file.resolveSymbolicLinksSync());
    expect(result, isA<ResolvedUnitResult>());
    final resolved = result as ResolvedUnitResult;
    expect(
      resolved.diagnostics.where(
        (d) => d.diagnosticCode.severity.name == 'ERROR',
      ),
      isEmpty,
      reason: 'The regression fixture must resolve successfully',
    );
    return checkUnit(resolved.unit, policyPath ?? 'lib/$name.dart');
  }

  // The violations of the reading rules alone, without those of the rules on where the vault is used and on what a reader class declares (#47), for tests about reading that place their fixtures in the feature.
  List<String> keyReads(List<String> violations) => [
    for (final violation in violations)
      if (!violation.endsWith('outside the files that may use the vault') &&
          !violation.endsWith(', not in the table of readers'))
        violation,
  ];

  test(
    'aliases and getter access resolve to the private seed declaration',
    () async {
      final violations = await inspect('alias', '''
import 'package:bip39_mnemonic/bip39_mnemonic.dart' as words;
List<int> derive(words.Mnemonic input) => input.seed;
''');
      expect(violations.single, endsWith('#Mnemonic.seed'));
    },
  );

  test(
    're-exports, type aliases and constructor tear-offs retain identity',
    () async {
      final violations = await inspect('reexport', '''
import 'bridge.dart' as bridge;
typedef Root = bridge.Bip32Keys;
final factory = Root.fromSeed;
final decrypt = bridge.RecoverBull.restoreBackup;
final descriptor = bridge.DescriptorSecretKey.fromString;
''');
      expect(violations, hasLength(3));
      expect(violations, contains(endsWith('#Bip32Keys.fromSeed')));
      expect(violations, contains(endsWith('#RecoverBull.restoreBackup')));
      expect(violations, contains(endsWith('#DescriptorSecretKey.fromString')));
    },
  );

  test('raw private-key constructors and tear-offs are checked', () async {
    final violations = await inspect('raw_private', '''
import 'dart:typed_data';
import 'bridge.dart' as bridge;
typedef Root = bridge.Bip32Keys;
String derive(Uint8List key, Uint8List chain, bridge.NetworkType network) =>
    Root(key, null, chain, network)
        .derivePath('m/0').toBase58();
final factory = Root.new;
''');
    expect(violations, contains(endsWith('#Bip32Keys.new')));
  });

  test('Base58 private-key loading and tear-offs are checked', () async {
    final violations = await inspect('private_base58', '''
import 'bridge.dart' as bridge;
typedef Root = bridge.Bip32Keys;
String derive(String xprv) =>
    Root.fromBase58(xprv).derivePath("m/0'").toBase58();
final factory = Root.fromBase58;
''');
    expect(violations, contains(endsWith('#Bip32Keys.fromBase58')));
  });

  test(
    'Base58 exemption requires the public adapter file and method',
    () async {
      const path = 'lib/core/utils/bip32_derivation.dart';
      const source = '''
import 'package:bip32_keys/bip32_keys.dart';
class Bip32Derivation {
  static Bip32Keys getBip32Xpub(String value) => Bip32Keys.fromBase58(value);
}
''';
      expect(
        await inspect('public_adapter', source, policyPath: path),
        isEmpty,
      );
      expect(
        await inspect('wrong_adapter_file', source),
        contains(endsWith('#Bip32Keys.fromBase58')),
      );
      expect(
        await inspect(
          'wrong_adapter_method',
          source.replaceAll('getBip32Xpub', 'other'),
          policyPath: path,
        ),
        contains(endsWith('#Bip32Keys.fromBase58')),
      );
      expect(
        await inspect(
          'wrong_adapter_class',
          source.replaceAll('Bip32Derivation', 'Other'),
          policyPath: path,
        ),
        contains(endsWith('#Bip32Keys.fromBase58')),
      );
    },
  );

  test('test keystore aliases and re-exports retain identity', () async {
    final violations = await inspect('fake_keystore', '''
import 'bridge.dart' as bridge;
typedef Storage = bridge.FakeSecureStoragePlatform;
Object install() => Storage().install();
''');
    expect(violations, isNotEmpty);
    expect(violations, everyElement(contains('package:secrets/src/testing/')));
  });

  test(
    'test support imports and exports are forbidden in production',
    () async {
      expect(
        await inspect('fake_import', '''
import 'package:secrets/testing.dart';
'''),
        isNotEmpty,
      );
      expect(
        await inspect('fake_export', '''
export 'package:secrets/testing.dart';
'''),
        isNotEmpty,
      );
    },
  );

  test(
    'all conditional test-support import and export branches are checked',
    () async {
      for (final directive in ['import', 'export']) {
        for (final (branch, uri) in [
          ('public', 'package:secrets/testing.dart'),
          (
            'internal',
            'package:secrets/src/testing/fake_secure_storage_platform.dart',
          ),
        ]) {
          expect(
            await inspect('conditional_${directive}_$branch', '''
$directive 'dart:core' if (dart.library.html) '$uri';
'''),
            contains(endsWith('$uri#test-only library')),
          );
        }
        expect(
          await inspect('conditional_${directive}_default', '''
$directive 'package:secrets/testing.dart' if (dart.library.io) 'dart:core';
'''),
          contains(endsWith('package:secrets/testing.dart#test-only library')),
        );
      }
    },
  );

  test('test support is blocked across production workspace roots', () async {
    final root = Directory('${fixture.path}/testing_boundary')..createSync();
    const production = [
      'lib/app.dart',
      'packages/consumer/lib/service.dart',
      'features/consumer/lib/feature.dart',
    ];
    for (final path in [...production, 'test/allowed_test.dart']) {
      File('${root.path}/$path')
        ..createSync(recursive: true)
        ..writeAsStringSync('''
import 'package:secrets/testing.dart' as testing;
Object install() => testing.FakeSecureStoragePlatform().install();
''');
    }
    final report = await checkKeyMaterial(root.path);
    expect(report.fileCount, production.length);
    for (final path in production) {
      expect(report.violations, contains(startsWith('$path: ')));
    }
    expect(report.violations, isNot(contains(startsWith('test/'))));
  });

  test('dot shorthand and instance method tear-offs are checked', () async {
    final violations = await inspect('shorthand', '''
import 'package:bull_sdk/bdk.dart' as bdk;
bdk.DescriptorSecretKey secret(String key) => .fromString(privateKey: key);
Object extract(bdk.DescriptorSecretKeyInterface key) => key.secretBytes;
''');
    expect(violations, hasLength(2));
    expect(violations, contains(endsWith('#DescriptorSecretKey.fromString')));
    expect(
      violations,
      contains(endsWith('#DescriptorSecretKeyInterface.secretBytes')),
    );
  });

  test(
    'low-level vault decryption and private BIP85 derivation are checked',
    () async {
      final violations = await inspect('crypto', '''
import 'package:bip85_entropy/bip85_entropy.dart';
import 'package:recoverbull/src/services/encryption.dart';
final child = Bip85Entropy.deriveMnemonic;
final decrypt = EncryptionService.decrypt;
''');
      expect(violations, hasLength(2));
      expect(violations, contains(endsWith('#Bip85Entropy.deriveMnemonic')));
      expect(violations, contains(endsWith('#EncryptionService.decrypt')));
    },
  );

  test(
    'public derivation, validation and child formatting remain available',
    () async {
      expect(
        await inspect('public', '''
import 'dart:typed_data';
import 'package:bip32_keys/bip32_keys.dart';
import 'package:bip39_mnemonic/bip39_mnemonic.dart';
import 'package:bip85_entropy/bip85_entropy.dart';
Bip32Keys publicKey(Uint8List key, Uint8List chain) =>
    Bip32Keys.fromPublicKey(key, chain).derivePath('m/0');
Object format(List<String> words) => Mnemonic.fromWords(words: words).entropy;
Object path(String value) => MnemonicApplication.parsePath(value);
'''),
        isEmpty,
      );
    },
  );

  test(
    'an unrelated class with the same member name is not forbidden',
    () async {
      expect(
        await inspect('lookalike', '''
class Mnemonic { List<int> get seed => []; }
List<int> value(Mnemonic input) => input.seed;
'''),
        isEmpty,
      );
    },
  );

  test(
    'unresolved sensitive access fails closed, including dynamic access',
    () async {
      final violations = await inspect('dynamic', '''
Object seed(dynamic input) => input.seed;
''');
      expect(violations.single, endsWith('unresolved sensitive member seed'));
    },
  );

  const scan = '''
import 'dart:typed_data';
import 'package:bull_sdk/bdk.dart' as bdk;
Object _performDryScan() {
  final words = bdk.Mnemonic.fromEntropy(entropy: Uint8List(16));
  final key = bdk.DescriptorSecretKey(
    networkKind: bdk.NetworkKind.main, mnemonic: words, password: null);
  return bdk.Descriptor.newBip84(secretKey: key,
    keychainKind: bdk.KeychainKind.external_, networkKind: bdk.NetworkKind.main);
}
''';
  const scanPath =
      'lib/core/wallet/data/datasources/bdk_wallet_datasource.dart';

  test('pre-import exemption requires the named file and function', () async {
    expect(await inspect('scan', scan, policyPath: scanPath), isEmpty);
    expect(await inspect('wrong_file', scan), hasLength(3));
    expect(
      await inspect(
        'wrong_function',
        scan.replaceAll('_performDryScan', 'other'),
        policyPath: scanPath,
      ),
      hasLength(3),
    );
  });

  test(
    'pre-import exemption does not authorize another derivation API',
    () async {
      final violations = await inspect('scan_extra', '''
import 'package:bip32_keys/bip32_keys.dart';
Object _performDryScan() => Bip32Keys.fromSeed;
''', policyPath: scanPath);
      expect(violations.single, endsWith('#Bip32Keys.fromSeed'));
    },
  );

  const swaps = '''
import 'package:bull_sdk/boltz.dart' as boltz;
class SwapMasterKeyModel {
  factory SwapMasterKeyModel.fromBoltz(boltz.SwapMasterKey key) {
    final privateKey = key.xprv;
    final words = key.mnemonic;
    throw StateError('fixture');
  }
  boltz.SwapMasterKey toBoltz() => boltz.SwapMasterKey(
    xprv: '', xpub: '', network: boltz.Network.mainnet, mnemonic: '', fingerprint: '');
}
''';
  const swapPath = 'lib/core/swaps/data/models/swap_master_key_model.dart';

  test('swap exemption permits only the named model operations', () async {
    expect(await inspect('swap', swaps, policyPath: swapPath), isEmpty);
    expect(await inspect('wrong_swap_file', swaps), hasLength(3));
    expect(
      await inspect(
        'wrong_swap_member',
        swaps.replaceAll('toBoltz', 'other'),
        policyPath: swapPath,
      ),
      hasLength(1),
    );
  });

  test(
    'swap exemption does not authorize deriving a child from wallet words',
    () async {
      final violations = await inspect('swap_create', '''
import 'package:bull_sdk/boltz.dart' as boltz;
class SwapMasterKeyModel {
  Object toBoltz() => boltz.SwapMasterKey.create;
}
''', policyPath: swapPath);
      expect(violations.single, endsWith('#SwapMasterKey.create'));
    },
  );

  test(
    'unresolved production units fail the gate before a green report',
    () async {
      final root = Directory('${fixture.path}/unresolved')..createSync();
      File('${root.path}/lib/app.dart')
        ..createSync(recursive: true)
        ..writeAsStringSync('Object create() => MissingType();');
      final report = await checkKeyMaterial(root.path);
      expect(report.fileCount, 1);
      expect(report.violations, contains('lib/app.dart: undefined_function'));
    },
  );

  test(
    'production discovery excludes custody and test code, not generated code',
    () {
      final root = Directory('${fixture.path}/discovery')..createSync();
      const included = [
        'lib/app.dart',
        'packages/other/lib/value.dart',
        'features/other/lib/feature.dart',
        'lib/example.g.dart',
        'lib/generated/example.dart',
        'lib/vendor/example.dart',
      ];
      for (final path in [
        ...included,
        'packages/secrets/lib/private.dart',
        'test/example.dart',
      ]) {
        File('${root.path}/$path')
          ..createSync(recursive: true)
          ..writeAsStringSync('');
      }
      expect(
        productionDartFiles(root.path),
        unorderedEquals([for (final path in included) '${root.path}/$path']),
      );
    },
  );

  group('no production file escapes the gate for its path (#47)', () {
    const reads = {
      'seed': (
        source: '''
import 'package:bip39_mnemonic/bip39_mnemonic.dart';
List<int> leak(Mnemonic words) => words.seed;
''',
        symbol: '#Mnemonic.seed',
      ),
      'garage': (
        source: '''
import 'package:secrets/secrets.dart';
List<int> leak(GarageKeyMaterial material) => material.bytes;
''',
        symbol: '#GarageKeyMaterial.bytes',
      ),
    };

    test(
      'a seed read and a Garage Key read are flagged where the gate skipped files',
      () async {
        final root = Directory('${fixture.path}/formerly_skipped')
          ..createSync();
        // The app's own exclusions: the analyzer finds no context for these files, and the gate must resolve them all the same.
        File('${root.path}/analysis_options.yaml').writeAsStringSync('''
analyzer:
  exclude:
    - lib/**/*.g.dart
    - lib/**/*.freezed.dart
''');
        const places = [
          'features/p2p/lib/generated/%.dart',
          'features/p2p/lib/generated/l10n/%.dart',
          'lib/generated/%.dart',
          'lib/%.g.dart',
          'lib/src/%.freezed.dart',
          'packages/robosats/lib/src/%.g.dart',
          'features/p2p/lib/src/%.freezed.dart',
          'lib/%.gr.dart',
          'lib/%.config.dart',
          'lib/%.mocks.dart',
          'lib/%.steps.dart',
          'features/p2p/lib/src/build/%.dart',
          'packages/other/lib/vendor/%.dart',
        ];
        final written = <String, String>{};
        for (final place in places) {
          for (final MapEntry(key: name, value: read) in reads.entries) {
            final path = place.replaceAll('%', name);
            File('${root.path}/$path')
              ..createSync(recursive: true)
              ..writeAsStringSync(read.source);
            written[path] = read.symbol;
          }
        }

        final report = await checkKeyMaterial(root.path);

        expect(report.fileCount, written.length);
        for (final MapEntry(key: path, value: symbol) in written.entries) {
          expect(
            report.violations,
            contains(allOf(startsWith('$path: '), endsWith(symbol))),
            reason: path,
          );
        }
        expect(keyReads(report.violations), hasLength(written.length));
      },
    );

    test(
      'a repository inside a folder named build, vendor or generated is scanned',
      () async {
        final root = Directory(
          '${fixture.path}/build/vendor/generated/repository',
        )..createSync(recursive: true);
        File('${root.path}/lib/app.dart')
          ..createSync(recursive: true)
          ..writeAsStringSync(reads['seed']?.source ?? '');

        final report = await checkKeyMaterial(root.path);

        expect(report.fileCount, 1);
        expect(
          report.violations.single,
          allOf(startsWith('lib/app.dart: '), endsWith('#Mnemonic.seed')),
        );
      },
    );

    test(
      'a symbolic link under the production roots fails the check',
      () async {
        final root = Directory('${fixture.path}/links')..createSync();
        File('${root.path}/elsewhere/lib/leak.dart')
          ..createSync(recursive: true)
          ..writeAsStringSync(reads['seed']?.source ?? '');
        Link(
          '${root.path}/lib/leak.dart',
        ).createSync('${root.path}/elsewhere/lib/leak.dart', recursive: true);
        Link(
          '${root.path}/packages/linked',
        ).createSync('${root.path}/elsewhere', recursive: true);
        Link(
          '${root.path}/features/other/lib',
        ).createSync('${root.path}/elsewhere/lib', recursive: true);

        final report = await checkKeyMaterial(root.path);

        expect(report.fileCount, 0);
        expect(report.violations, [
          'features/other/lib: symbolic link',
          'lib/leak.dart: symbolic link',
          'lib: no production Dart file',
          'packages/linked: symbolic link',
        ]);
      },
    );

    test(
      'a link standing for the folder of all packages or features fails',
      () async {
        // The review of #58: the files were scanned through the link, which was not reported.
        final root = Directory('${fixture.path}/group_links')..createSync();
        File('${root.path}/lib/app.dart')
          ..createSync(recursive: true)
          ..writeAsStringSync('const app = 0;\n');
        File('${root.path}/elsewhere/other/lib/value.dart')
          ..createSync(recursive: true)
          ..writeAsStringSync('const value = 0;\n');
        Link('${root.path}/features').createSync('${root.path}/elsewhere');
        Link('${root.path}/packages').createSync('${root.path}/elsewhere');

        final report = await checkKeyMaterial(root.path);

        expect(report.fileCount, 1);
        expect(report.violations, [
          'features: symbolic link',
          'packages: symbolic link',
        ]);
      },
    );

    test(
      'a file reached through a link to a folder outside the repository is a dependency',
      () async {
        // The review of #58: the link resolution of the reach check was untested; a toolchain linked into the checkout (`.fvm/flutter_sdk`) relies on it.
        final root = Directory('${fixture.path}/reach_link')..createSync();
        File('${fixture.path}/reach_link_outside/lib/dependency.dart')
          ..createSync(recursive: true)
          ..writeAsStringSync('const dependency = 0;\n');
        Link(
          '${root.path}/sdk',
        ).createSync('${fixture.path}/reach_link_outside');
        File('${root.path}/lib/app.dart')
          ..createSync(recursive: true)
          ..writeAsStringSync(
            "import '../sdk/lib/dependency.dart';\nconst app = dependency;\n",
          );

        final report = await checkKeyMaterial(root.path);

        expect(report.fileCount, 1);
        expect(report.violations, isEmpty);
      },
    );

    test('a root without lib/ or without a Dart file fails', () async {
      final empty = Directory('${fixture.path}/empty_root')..createSync();
      expect((await checkKeyMaterial(empty.path)).violations, [
        'lib: missing',
        'lib: no production Dart file',
      ]);
      final bare = Directory('${fixture.path}/bare_root/lib')
        ..createSync(recursive: true);
      expect((await checkKeyMaterial(bare.parent.path)).violations, [
        'lib: no production Dart file',
      ]);
    });

    test(
      'a package or analysis configuration under a production root fails',
      () async {
        // The review of #58: a pubspec.yaml and a package configuration under lib/ mapped bip39_mnemonic to a harmless copy, for the gate only.
        final root = Directory('${fixture.path}/nested_config')..createSync();
        final config =
            jsonDecode(
                  File(
                    '${fixture.path}/.dart_tool/package_config.json',
                  ).readAsStringSync(),
                )
                as Map;
        for (final package in config['packages'] as List) {
          if (package['name'] == 'bip39_mnemonic') {
            package['rootUri'] = '../fake';
          }
        }
        for (final (path, text) in [
          ('lib/sub/pubspec.yaml', 'name: sub\nenvironment:\n  sdk: ^3.8.0\n'),
          ('lib/sub/.dart_tool/package_config.json', jsonEncode(config)),
          (
            'lib/sub/fake/lib/bip39_mnemonic.dart',
            'class Mnemonic {}\n'
                'extension Words on Mnemonic {\n'
                '  List<int> get seed => const [];\n'
                '}\n',
          ),
          ('lib/sub/leak.dart', reads['seed']?.source ?? ''),
          ('features/p2p/lib/src/analysis_options.yaml', 'analyzer:\n'),
          ('features/p2p/lib/src/plain.dart', 'const plain = 0;\n'),
        ]) {
          File('${root.path}/$path')
            ..createSync(recursive: true)
            ..writeAsStringSync(text);
        }

        final report = await checkKeyMaterial(root.path);

        for (final configuration in [
          'features/p2p/lib/src/analysis_options.yaml',
          'lib/sub/.dart_tool',
          'lib/sub/.dart_tool/package_config.json',
          'lib/sub/pubspec.yaml',
        ]) {
          expect(
            report.violations,
            contains(
              '$configuration: package or analysis configuration under a production root',
            ),
          );
        }
        for (final path in [
          'lib/sub/leak.dart',
          'lib/sub/fake/lib/bip39_mnemonic.dart',
        ]) {
          expect(
            report.violations,
            contains('$path: resolved with another package configuration'),
            reason: path,
          );
        }
      },
    );

    test(
      'a production file may not name a file of the repository the gate skips',
      () async {
        final root = Directory('${fixture.path}/reach')..createSync();
        final real = root.resolveSymbolicLinksSync();
        for (final path in [
          'tool/leak.dart',
          'test/helper.dart',
          'integration_test/alternative.dart',
          'bin/alternative.dart',
          'packages/secrets/test/fake.dart',
          'lib/leak.txt',
        ]) {
          File('${root.path}/$path')
            ..createSync(recursive: true)
            ..writeAsStringSync(reads['seed']?.source ?? '');
        }
        File('${root.path}/packages/secrets/lib/custody.dart')
          ..createSync(recursive: true)
          ..writeAsStringSync('const custody = 0;\n');
        File('${root.path}/lib/plain.dart')
          ..createSync(recursive: true)
          ..writeAsStringSync('const plain = 0;\n');
        File(
          '${root.path}/lib/part.inc',
        ).writeAsStringSync("part of 'app.dart';\nconst inPart = 0;\n");
        File('${root.path}/lib/app.dart').writeAsStringSync('''
import '../tool/leak.dart' as escaped;
import 'leak.txt' as text;
import 'file://$real/test/helper.dart' as absolute;
import 'dart:core' if (dart.library.io) '../integration_test/alternative.dart';
import '../packages/secrets/test/fake.dart' as fake;
import '../packages/secrets/lib/custody.dart';
export '../bin/alternative.dart';
part 'part.inc';
Object use() => [escaped.leak, text.leak, absolute.leak, fake.leak, custody];
''');

        final report = await checkKeyMaterial(root.path);

        expect(report.fileCount, 2);
        expect(report.violations, [
          for (final path in [
            'bin/alternative.dart',
            'integration_test/alternative.dart',
            'lib/leak.txt',
            'lib/part.inc',
            'packages/secrets/test/fake.dart',
            'test/helper.dart',
            'tool/leak.dart',
          ])
            'lib/app.dart: $path#unscanned file',
        ]);
      },
    );
  });

  test('Silent Payments accounts built from words are checked', () async {
    final violations = await inspect('bwk_constructors', '''
import 'package:bull_sdk/bwk.dart';
final first = SpAccount.createFromMnemonic;
final second = SpAccount.createFromMnemonicWithScanRuntime;
''');
    expect(violations, hasLength(2));
  });

  test(
    'the bridge starts only with its own handler: no tracing handler, no mock',
    () async {
      final violations = await inspect('bridge_init', '''
import 'package:bull_sdk/bull_sdk.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
class Trace extends BaseHandler {}
Future<void> traced() => BullSdk.init(handler: Trace());
void mocked(dynamic api) => BullSdk.initMock(api: api);
Future<void> plain() => BullSdk.init();
''');
      expect(violations, hasLength(2));
      expect(violations.join(), contains('BullSdk.init'));
      expect(violations.join(), contains('BullSdk.initMock'));
    },
  );

  test('an inactive relative alternative to test support is checked', () async {
    final violations = await inspect('conditional_relative', '''
import 'dart:core' if (dart.library.html) '../../secrets/lib/testing.dart';
''');
    expect(violations, isNotEmpty);
  });

  group('a Garage Key is read only where the P2P feature may read it', () {
    const repositoryPath =
        'features/p2p/lib/src/data/garage_key_repository_impl.dart';
    const viewPath = 'features/p2p/lib/src/ui/widgets/garage_key_view.dart';
    const repository = '''
import 'dart:typed_data';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart';
class GarageKeyRepositoryImpl {
  Object _toGarageKey(GarageKeyMaterial material) =>
      GarageKey.fromBytes(material.bytes);
  Uint8List _toBytes(GarageKey key) => key.revealBytes();
}
''';
    const view = '''
import 'package:robosats/robosats.dart';
class GarageKeyView {
  final GarageKey _garageKey;
  const GarageKeyView._(this._garageKey);
  String _text() => _garageKey.revealBech32();
}
''';

    test('reading one is refused anywhere else', () async {
      final fromRepository = await inspect('garage_elsewhere', repository);
      expect(fromRepository, hasLength(2));
      expect(fromRepository, contains(endsWith('#GarageKeyMaterial.bytes')));
      expect(fromRepository, contains(endsWith('#GarageKey.revealBytes')));
      expect(
        (await inspect('garage_view_elsewhere', view)).single,
        endsWith('#GarageKey.revealBech32'),
      );
      expect(
        (await inspect('garage_bytes_elsewhere', '''
import 'package:secrets/secrets.dart';
List<int> copy(GarageKeyMaterial material) => [...material.bytes];
''')).single,
        allOf(
          startsWith('lib/garage_bytes_elsewhere.dart: package:secrets/'),
          endsWith('#GarageKeyMaterial.bytes'),
        ),
      );
    });

    test(
      'it is accepted in the named file and class, for its own use',
      () async {
        expect(
          await inspect(
            'garage_repository',
            repository,
            policyPath: repositoryPath,
          ),
          isEmpty,
        );
        expect(
          await inspect('garage_view', view, policyPath: viewPath),
          isEmpty,
        );

        // Another class of the named file.
        expect(
          keyReads(
            await inspect(
              'garage_repository_other_class',
              repository.replaceAll(
                'GarageKeyRepositoryImpl',
                'GarageKeyCache',
              ),
              policyPath: repositoryPath,
            ),
          ),
          hasLength(2),
        );
        // Code outside any class of the named file.
        expect(
          keyReads(
            await inspect('garage_repository_top_level', '''
import 'package:secrets/secrets.dart';
class GarageKeyRepositoryImpl {}
Object leak(GarageKeyMaterial material) => material.bytes;
''', policyPath: repositoryPath),
          ).single,
          endsWith('#GarageKeyMaterial.bytes'),
        );
        // The repository's reads are not the widget's, and the other way round.
        expect(
          keyReads(
            await inspect(
              'garage_repository_in_view_file',
              repository.replaceAll('GarageKeyRepositoryImpl', 'GarageKeyView'),
              policyPath: viewPath,
            ),
          ),
          hasLength(2),
        );
        expect(
          (await inspect(
            'garage_view_in_repository_file',
            view.replaceAll('GarageKeyView', 'GarageKeyRepositoryImpl'),
            policyPath: repositoryPath,
          )).single,
          endsWith('#GarageKey.revealBech32'),
        );
        // The same class name in another file of the feature.
        expect(
          keyReads(
            await inspect(
              'garage_repository_other_file',
              repository,
              policyPath:
                  'features/p2p/lib/src/data/robot_repository_impl.dart',
            ),
          ),
          hasLength(2),
        );
      },
    );

    test('an import prefix and a type alias keep the identity', () async {
      final violations = await inspect('garage_alias', '''
import 'package:robosats/robosats.dart' as robosats;
import 'package:secrets/secrets.dart' as secrets;
typedef Material = secrets.GarageKeyMaterial;
Object bytesOf(Material material) => material.bytes;
String textOf(robosats.GarageKey key) => key.revealBech32();
''');
      expect(violations, hasLength(2));
      expect(violations, contains(endsWith('#GarageKeyMaterial.bytes')));
      expect(violations, contains(endsWith('#GarageKey.revealBech32')));
    });

    test('a re-export keeps the identity', () async {
      final violations = await inspect('garage_reexport', '''
import 'garage_bridge.dart' as bridge;
Object bytesOf(bridge.GarageKeyMaterial material) => material.bytes;
Object copyOf(bridge.GarageKey key) => key.revealBytes();
''');
      expect(violations, hasLength(2));
      expect(violations, contains(endsWith('#GarageKeyMaterial.bytes')));
      expect(violations, contains(endsWith('#GarageKey.revealBytes')));
    });

    test('a method extraction keeps the identity', () async {
      final violations = await inspect('garage_tear_off', '''
import 'package:robosats/robosats.dart';
String Function() textOf(GarageKey key) => key.revealBech32;
Object copier(GarageKey key) => key.revealBytes;
''');
      expect(violations, hasLength(2));
      expect(violations, contains(endsWith('#GarageKey.revealBech32')));
      expect(violations, contains(endsWith('#GarageKey.revealBytes')));
    });

    test('an object pattern keeps the identity', () async {
      final violations = await inspect('garage_pattern', '''
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart';
Object bytesOf(Object value) => switch (value) {
  GarageKeyMaterial(:final bytes) => bytes,
  GarageKey(revealBech32: final reveal) => reveal,
  _ => 0,
};
''');
      expect(violations, hasLength(2));
      expect(violations, contains(endsWith('#GarageKeyMaterial.bytes')));
      expect(violations, contains(endsWith('#GarageKey.revealBech32')));
    });

    test('dynamic access to the bytes fails closed', () async {
      final violations = await inspect('garage_dynamic_bytes', '''
import 'package:secrets/secrets.dart';
Object cast(GarageKeyMaterial material) => (material as dynamic).bytes;
Object matched(Object value) => switch (value) {
  dynamic untyped => untyped.bytes,
};
Object cascade(dynamic value) => value..bytes;
''');
      expect(violations, [
        'lib/garage_dynamic_bytes.dart: unresolved sensitive member bytes',
      ]);
      expect(
        await inspect('garage_typed_bytes', '''
import 'package:secrets/secrets.dart';
List<int> databaseKey(DatabaseKey key) => key.bytes;
'''),
        isEmpty,
        reason: 'a resolved member named bytes elsewhere is not a Garage Key',
      );
    });

    test('dynamic access to a reveal method fails closed', () async {
      final violations = await inspect('garage_dynamic', '''
Object textOf(dynamic key) => key.revealBech32();
Object bytesOf(dynamic key) => key.revealBytes();
''');
      expect(violations, hasLength(2));
      expect(
        violations,
        contains(endsWith('unresolved sensitive member revealBech32')),
      );
      expect(
        violations,
        contains(endsWith('unresolved sensitive member revealBytes')),
      );
    });

    test('constructing a key and deriving from it remain available', () async {
      expect(
        await inspect('garage_public', '''
import 'dart:typed_data';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart';
Object parse(String text) => GarageKey.parse(text);
Object wrap(Uint8List bytes) => GarageKey.fromBytes(bytes);
Object robot(GarageKey key) => key.deriveIdentity(0);
String label(GarageKeyMaterial material) => '\$material';
int length() => GarageKeyMaterial.lengthInBytes;
'''),
        isEmpty,
      );
    });

    test(
      'only the named files pass, across production workspace roots',
      () async {
        final root = Directory('${fixture.path}/garage_boundary')..createSync();
        const reader = '''
import 'package:secrets/secrets.dart';
class GarageKeyRepositoryImpl {
  Object _bytesOf(GarageKeyMaterial material) => material.bytes;
}
''';
        const refused = [
          'lib/locator.dart',
          'packages/robosats/lib/src/garage_store.dart',
          'features/p2p/lib/src/data/robot_repository_impl.dart',
          'features/other/lib/src/data/garage_key_repository_impl.dart',
        ];
        for (final path in [
          ...refused,
          repositoryPath,
          'features/p2p/test/garage_key_repository_impl_test.dart',
        ]) {
          File('${root.path}/$path')
            ..createSync(recursive: true)
            ..writeAsStringSync(reader);
        }
        final report = await checkKeyMaterial(root.path);
        expect(report.fileCount, refused.length + 1);
        for (final path in refused) {
          expect(
            report.violations,
            contains(
              '$path: package:secrets/src/domain/garage_key_material.dart#GarageKeyMaterial.bytes',
            ),
          );
        }
        expect(keyReads(report.violations), hasLength(refused.length));
      },
    );
  });

  group('only the composition root asks for the Garage Key handle', () {
    const locatorPath = 'lib/locator.dart';
    // The one shape the composition root may ask for the handle in (#47): see the group below.
    const shell = '''
import 'package:get_it/get_it.dart';
import 'package:p2p/p2p.dart' show P2pFeature;
import 'package:path_provider/path_provider.dart';
import 'package:secrets/secrets.dart';
class AppLocator {
  static void setupP2p(GetIt locator, {required bool withGarageKeys}) =>
      const P2pFeature().setup(
        locator,
        garageKeys: withGarageKeys ? locator<Secrets>().garageKeys() : null,
        databaseDirectory: withGarageKeys ? getApplicationDocumentsDirectory : null,
      );
}
''';

    test('it is accepted in AppLocator of lib/locator.dart', () async {
      expect(
        await inspect('garage_handle_shell', shell, policyPath: locatorPath),
        isEmpty,
      );
    });

    test(
      'the composition root may ask for the handle, not read a key',
      () async {
        final violations = await inspect('garage_handle_shell_reads', '''
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart';
class AppLocator {
  static Object bytes(GarageKeyMaterial material) => material.bytes;
  static Object text(GarageKey key) => key.revealBech32();
}
''', policyPath: locatorPath);
        expect(violations, hasLength(2));
        expect(violations, contains(endsWith('#GarageKeyMaterial.bytes')));
        expect(violations, contains(endsWith('#GarageKey.revealBech32')));
      },
    );

    test('it is refused anywhere else', () async {
      for (final (name, source, path) in [
        ('garage_handle_elsewhere', shell, null),
        (
          'garage_handle_background',
          shell,
          'lib/core/background_tasks/handler.dart',
        ),
        (
          'garage_handle_reader',
          shell.replaceAll('AppLocator', 'GarageKeyRepositoryImpl'),
          'features/p2p/lib/src/data/garage_key_repository_impl.dart',
        ),
        (
          'garage_handle_other_class',
          shell.replaceAll('AppLocator', 'P2pLocator'),
          locatorPath,
        ),
        (
          'garage_handle_feature_locator',
          shell,
          'features/p2p/lib/src/p2p_locator.dart',
        ),
        (
          'garage_handle_top_level',
          '''
import 'package:secrets/secrets.dart';
class AppLocator {}
Object handle(Secrets secrets) => secrets.garageKeys();
''',
          locatorPath,
        ),
      ]) {
        expect(
          keyReads(await inspect(name, source, policyPath: path)).single,
          allOf(contains('package:secrets/'), endsWith('#Secrets.garageKeys')),
          reason: name,
        );
      }
    });

    test('a tear-off, an alias and a pattern keep the identity', () async {
      for (final (name, source) in [
        (
          'garage_handle_tear_off',
          '''
import 'package:secrets/secrets.dart';
Object Function() handle(Secrets secrets) => secrets.garageKeys;
''',
        ),
        (
          'garage_handle_alias',
          '''
import 'package:secrets/secrets.dart' as custody;
typedef Store = custody.Secrets;
Object handle(Store secrets) => secrets.garageKeys();
''',
        ),
        (
          'garage_handle_pattern',
          '''
import 'package:secrets/secrets.dart';
Object handle(Object value) => switch (value) {
  Secrets(garageKeys: final ask) => ask,
  _ => 0,
};
''',
        ),
      ]) {
        expect(
          (await inspect(name, source)).single,
          endsWith('#Secrets.garageKeys'),
          reason: name,
        );
      }
    });

    test('dynamic access fails closed', () async {
      final violations = await inspect('garage_handle_dynamic', '''
Object call(dynamic secrets) => secrets.garageKeys();
Object tearOff(dynamic secrets) => secrets.garageKeys;
''');
      expect(violations, [
        'lib/garage_handle_dynamic.dart: unresolved sensitive member garageKeys',
      ]);
    });

    test('the other operations of Secrets remain available', () async {
      expect(
        await inspect('garage_handle_neighbours', '''
import 'package:secrets/secrets.dart';
Object keys(Secrets secrets) => secrets.databaseKeys(module: 'swaps');
Object listing(Secrets secrets) => secrets.list();
Object slot() => GarageKeySlot.mainnet;
'''),
        isEmpty,
      );
    });
  });

  group('only the foreground composition hands P2P the handle (#47)', () {
    const locatorPath = 'lib/locator.dart';
    const initPath = 'lib/init.dart';
    const handlerPath = 'lib/core/background_tasks/handler.dart';
    // The shape of `lib/locator.dart`: `setup` forwards its own flag to `setupP2p`.
    const locator = '''
class AppLocator {
  static Future<void> setup(
    Object locator, {
    required String payjoinDatabasePath,
    required bool withGarageKeys,
  }) async {
    setupP2p(locator, withGarageKeys: withGarageKeys);
  }

  static void setupP2p(Object locator, {required bool withGarageKeys}) {}
}
''';
    // The shape of `lib/init.dart` and of the background handler.
    const foreground = '''
import 'lib/locator.dart';
class Bull {
  static Future<void> init() async {
    await AppLocator.setup(0, payjoinDatabasePath: '', withGarageKeys: true);
  }
}
''';
    const background = '''
import 'lib/locator.dart';
Future<bool> tasksHandler(String task) async {
  await AppLocator.setup(0, payjoinDatabasePath: '', withGarageKeys: false);
  return true;
}
''';

    // The composition is bound to its files: the class `AppLocator` of `lib/locator.dart` and `Bull` of `lib/init.dart`, here under the fixture's root.
    setUpAll(() {
      File('${fixture.path}/lib/locator.dart')
        ..createSync(recursive: true)
        ..writeAsStringSync(locator);
      File('${fixture.path}/lib/init.dart').writeAsStringSync('''
class Bull {
  static Future<void> init() async {}
}
''');
      File('${fixture.path}/lib/bootstrap.dart').writeAsStringSync('''
Future<void> startApp() async {}
''');
      File('${fixture.path}/lib/main.dart').writeAsStringSync('''
import 'bootstrap.dart';
Future<void> main() => startApp();
''');
    });

    test('the compositions of today pass', () async {
      expect(
        await inspect('composition_root', locator, policyPath: locatorPath),
        isEmpty,
      );
      expect(
        await inspect('composition_init', foreground, policyPath: initPath),
        isEmpty,
      );
      expect(
        await inspect(
          'composition_handler',
          background,
          policyPath: handlerPath,
        ),
        isEmpty,
      );
      expect(
        await inspect('composition_false_elsewhere', background),
        isEmpty,
        reason: 'false hands out nothing, wherever it is passed',
      );
    });

    test('true is refused outside Bull.init of lib/init.dart', () async {
      for (final (name, source, path) in [
        ('composition_true_handler', foreground, handlerPath),
        ('composition_true_locator', foreground, locatorPath),
        (
          'composition_true_other_class',
          foreground.replaceAll('class Bull', 'class Other'),
          initPath,
        ),
        (
          'composition_true_other_method',
          foreground.replaceAll('init()', 'start()'),
          initPath,
        ),
        (
          'composition_true_top_level',
          background.replaceAll('false', 'true'),
          initPath,
        ),
      ]) {
        expect(await inspect(name, source, policyPath: path), [
          '$path: AppLocator.setup#withGarageKeys: true outside Bull.init',
        ], reason: name);
      }
      // An alias of the class is the class.
      expect(
        await inspect('composition_true_alias', '''
import 'lib/locator.dart';
typedef Composition = AppLocator;
Future<void> compose() =>
    Composition.setup(0, payjoinDatabasePath: '', withGarageKeys: true);
'''),
        [
          'lib/composition_true_alias.dart: AppLocator.setup#withGarageKeys: true outside Bull.init',
        ],
      );
    });

    test('the flag is a boolean literal, and is passed', () async {
      for (final (name, flag) in [
        ('composition_constant', 'on'),
        ('composition_parenthesized', '(true)'),
        ('composition_negated', '!false'),
        ('composition_environment', "const bool.fromEnvironment('garage')"),
      ]) {
        expect(
          await inspect(
            name,
            '${foreground.replaceAll('withGarageKeys: true', 'withGarageKeys: $flag')}const on = true;\n',
            policyPath: initPath,
          ),
          ['$initPath: AppLocator.setup#withGarageKeys not a literal'],
          reason: name,
        );
      }
      expect(
        await inspect('composition_default', '''
class AppLocator {
  static Future<void> setup(Object locator, {bool withGarageKeys = true}) async {}
}
class Shell {
  static Future<void> compose() => AppLocator.setup(0);
}
''', policyPath: locatorPath),
        ['$locatorPath: AppLocator.setup#withGarageKeys not a literal'],
      );
    });

    test(
      'setupP2p is called by AppLocator.setup alone, with its own flag',
      () async {
        for (final (name, source, path, reason) in [
          (
            'composition_p2p_handler',
            '''
import 'lib/locator.dart';
Future<bool> tasksHandler(String task) async {
  AppLocator.setupP2p(0, withGarageKeys: false);
  return true;
}
''',
            handlerPath,
            'outside AppLocator.setup',
          ),
          (
            'composition_p2p_other_method',
            locator.replaceAll(
              'static void setupP2p',
              'static void other(Object locator) =>\n'
                  '      setupP2p(locator, withGarageKeys: true);\n'
                  '  static void setupP2p',
            ),
            locatorPath,
            'outside AppLocator.setup',
          ),
          // Another file with the same names: the composition is the class of lib/locator.dart.
          (
            'composition_p2p_other_file',
            '''
import 'lib/locator.dart' as shell;
class AppLocator {
  static Future<void> setup(Object locator, {required bool withGarageKeys}) async {
    shell.AppLocator.setupP2p(locator, withGarageKeys: withGarageKeys);
  }
}
''',
            'lib/core/core_locator.dart',
            'outside AppLocator.setup',
          ),
          (
            'composition_p2p_true',
            locator.replaceAll(
              'withGarageKeys: withGarageKeys',
              'withGarageKeys: true',
            ),
            locatorPath,
            'withGarageKeys not forwarded',
          ),
          (
            'composition_p2p_shadowed',
            locator.replaceAll(
              'setupP2p(locator, withGarageKeys: withGarageKeys);',
              'void register(bool withGarageKeys) =>\n'
                  '        setupP2p(locator, withGarageKeys: withGarageKeys);\n'
                  '    register(true);',
            ),
            locatorPath,
            'outside AppLocator.setup',
          ),
        ]) {
          expect(await inspect(name, source, policyPath: path), [
            '$path: AppLocator.setupP2p#$reason',
          ], reason: name);
        }
      },
    );

    test('the flag of AppLocator.setup is never reassigned', () async {
      for (final (name, statement) in [
        ('composition_assigned', 'withGarageKeys = true;'),
        ('composition_compound', 'withGarageKeys |= true;'),
        ('composition_pattern', '(withGarageKeys,) = (true,);'),
      ]) {
        expect(
          await inspect(
            name,
            locator.replaceAll(
              '    setupP2p(locator',
              '    $statement\n    setupP2p(locator',
            ),
            policyPath: locatorPath,
          ),
          ['$locatorPath: AppLocator#withGarageKeys reassigned'],
          reason: name,
        );
      }
    });

    test(
      'a reference that is not a call fails closed, an alias and reflection included',
      () async {
        for (final (name, source, member) in [
          // The bypass a review of #50 found: an alias and `Function.apply`, with the name of the flag built at run time.
          (
            'composition_reflection',
            '''
import 'lib/locator.dart';
typedef Composition = AppLocator;
class Bull {
  static Future<void> init() =>
      Function.apply(Composition.setup, [0], {
            #payjoinDatabasePath: '',
            Symbol('withGarage' 'Keys'): true,
          })
          as Future<void>;
}
''',
            'setup',
          ),
          (
            'composition_tear_off',
            '''
import 'lib/locator.dart';
class Bull {
  static Future<void> init() async {
    final compose = AppLocator.setup;
    await compose(0, payjoinDatabasePath: '', withGarageKeys: false);
  }
}
''',
            'setup',
          ),
          (
            'composition_call',
            foreground.replaceAll(
              'AppLocator.setup(',
              'AppLocator.setup.call(',
            ),
            'setup',
          ),
          (
            'composition_parenthesized_call',
            foreground.replaceAll('AppLocator.setup(', '(AppLocator.setup)('),
            'setup',
          ),
          (
            'composition_prefixed',
            '''
import 'lib/locator.dart' as shell;
class Bull {
  static Future<void> init() async {
    final register = shell.AppLocator.setupP2p;
    register(0, withGarageKeys: false);
  }
}
''',
            'setupP2p',
          ),
        ]) {
          expect(
            await inspect(name, source, policyPath: initPath),
            contains('$initPath: AppLocator.$member#not a direct call'),
            reason: name,
          );
        }
        // Even inside AppLocator.setup.
        expect(
          await inspect(
            'composition_p2p_tear_off',
            locator.replaceAll(
              'setupP2p(locator, withGarageKeys: withGarageKeys);',
              'final register = setupP2p;\n'
                  '    register(locator, withGarageKeys: withGarageKeys);',
            ),
            policyPath: locatorPath,
          ),
          ['$locatorPath: AppLocator.setupP2p#not a direct call'],
        );
        // The review of #58 (A7): `call` on the method, the method being the target of the invocation.
        expect(
          await inspect(
            'composition_p2p_call',
            locator.replaceAll(
              'setupP2p(locator, withGarageKeys: withGarageKeys);',
              'setupP2p.call(locator, withGarageKeys: withGarageKeys);',
            ),
            policyPath: locatorPath,
          ),
          ['$locatorPath: AppLocator.setupP2p#not a direct call'],
        );
      },
    );

    test('a dynamic call of setupP2p fails closed', () async {
      expect(
        await inspect('composition_dynamic', '''
Object call(dynamic shell) => shell.setupP2p(0, withGarageKeys: true);
'''),
        ['lib/composition_dynamic.dart: unresolved sensitive member setupP2p'],
      );
    });

    test('Bull.init is called by startApp of lib/bootstrap.dart alone', () async {
      const bootstrap = '''
import 'dart:async';
import 'lib/init.dart';
Future<void> startApp() async {
  await runZonedGuarded(() async {
    await Bull.init();
  }, (error, trace) {});
}
''';
      expect(
        await inspect(
          'composition_bootstrap',
          bootstrap,
          policyPath: 'lib/bootstrap.dart',
        ),
        isEmpty,
      );
      for (final (name, source, path, reason) in [
        // The review of #50 (N11) and of #58: the background handler runs the foreground composition.
        (
          'composition_init_handler',
          '''
import 'lib/init.dart';
Future<bool> tasksHandler(String task) async {
  await Bull.init();
  return true;
}
''',
          handlerPath,
          'outside startApp of lib/bootstrap.dart',
        ),
        (
          'composition_init_other_function',
          bootstrap.replaceAll('startApp', 'startAgain'),
          'lib/bootstrap.dart',
          'outside startApp of lib/bootstrap.dart',
        ),
        (
          'composition_init_tear_off',
          '''
import 'lib/init.dart';
Future<bool> tasksHandler(String task) async {
  final compose = Bull.init;
  await Function.apply(compose, const []);
  return true;
}
''',
          handlerPath,
          'not a direct call',
        ),
      ]) {
        expect(await inspect(name, source, policyPath: path), [
          '$path: Bull.init#$reason',
        ], reason: name);
      }
    });

    test(
      'startApp is called by main of lib/main.dart alone, which nothing names',
      () async {
        expect(
          await inspect('composition_main', '''
import 'lib/bootstrap.dart';
Future<void> main() => startApp();
''', policyPath: 'lib/main.dart'),
          isEmpty,
        );
        for (final (name, source, reason) in [
          // The second review of #58 (H5): the background handler starts the whole foreground app.
          (
            'composition_start_handler',
            '''
import 'lib/bootstrap.dart';
Future<bool> tasksHandler(String task) async {
  if (task.isEmpty) await startApp();
  return true;
}
''',
            'startApp#outside main of lib/main.dart',
          ),
          (
            'composition_start_tear_off',
            '''
import 'lib/bootstrap.dart';
Future<bool> tasksHandler(String task) async {
  final start = startApp;
  await start();
  return true;
}
''',
            'startApp#not a direct call',
          ),
          (
            'composition_main_called',
            '''
import 'lib/main.dart' as app;
Future<bool> tasksHandler(String task) async {
  await app.main();
  return true;
}
''',
            'main of lib/main.dart#referenced',
          ),
        ]) {
          expect(await inspect(name, source, policyPath: handlerPath), [
            '$handlerPath: $reason',
          ], reason: name);
        }
        expect(
          await inspect('composition_main_closure', '''
import 'lib/bootstrap.dart';
Future<void> main() async {
  Future<void> later() => startApp();
  await later();
}
''', policyPath: 'lib/main.dart'),
          ['lib/main.dart: startApp#outside main of lib/main.dart'],
        );
      },
    );

    test('true is passed by a statement of Bull.init itself', () async {
      for (final (name, source) in [
        // The review of #58: `Bull.init` returns a closure that composes with true, for any caller to run.
        (
          'composition_init_closure',
          '''
import 'lib/locator.dart';
class Bull {
  static Future<void> Function() init() =>
      () => AppLocator.setup(0, payjoinDatabasePath: '', withGarageKeys: true);
}
''',
        ),
        (
          'composition_init_local_function',
          '''
import 'lib/locator.dart';
class Bull {
  static Future<void> init() async {
    Future<void> compose() =>
        AppLocator.setup(0, payjoinDatabasePath: '', withGarageKeys: true);
    await compose();
  }
}
''',
        ),
        (
          'composition_init_condition',
          foreground.replaceAll(
            '    await AppLocator.setup(',
            '    if (DateTime.now().year > 0) await AppLocator.setup(',
          ),
        ),
      ]) {
        expect(await inspect(name, source, policyPath: initPath), [
          '$initPath: AppLocator.setup#withGarageKeys: true outside Bull.init',
        ], reason: name);
      }
    });

    test('a class named AppLocator elsewhere is not the composition', () async {
      // The review of #58 found an unrelated `AppLocator.setup()` refused when the class was matched by its name alone.
      expect(
        await inspect('composition_lookalike', '''
class AppLocator {
  static void setup() {}
  static void setupP2p() {}
}
void use() {
  AppLocator.setup();
  final later = AppLocator.setupP2p;
  later();
}
'''),
        isEmpty,
      );
    });
  });

  group('the handle is asked for once, in AppLocator.setupP2p (#47)', () {
    const locatorPath = 'lib/locator.dart';
    const head = '''
import 'package:get_it/get_it.dart';
import 'package:p2p/p2p.dart' show P2pFeature;
import 'package:path_provider/path_provider.dart';
import 'package:secrets/secrets.dart';
''';
    // `lib/locator.dart` of today: `setupP2p` asks for the handle only when its own flag is true, and hands it to `P2pFeature.setup` alone.
    const allowed =
        '''
${head}class AppLocator {
  static Future<void> setup(GetIt locator, {required bool withGarageKeys}) async {
    setupP2p(locator, withGarageKeys: withGarageKeys);
  }

  static void setupP2p(GetIt locator, {required bool withGarageKeys}) =>
      const P2pFeature().setup(
        locator,
        garageKeys: withGarageKeys ? locator<Secrets>().garageKeys() : null,
        databaseDirectory: withGarageKeys ? getApplicationDocumentsDirectory : null,
      );
}
''';
    const handle = '#Secrets.garageKeys';
    String withSetupP2p(String body) => allowed.replaceAll(
      '''  static void setupP2p(GetIt locator, {required bool withGarageKeys}) =>
      const P2pFeature().setup(
        locator,
        garageKeys: withGarageKeys ? locator<Secrets>().garageKeys() : null,
        databaseDirectory: withGarageKeys ? getApplicationDocumentsDirectory : null,
      );''',
      body,
    );

    test('lib/locator.dart of today passes', () async {
      expect(
        await inspect('handle_allowed', allowed, policyPath: locatorPath),
        isEmpty,
      );
    });

    test('any other call of Secrets.garageKeys in AppLocator is refused', () async {
      for (final (name, source) in [
        // The review of #58 (A1): another static method of AppLocator, which the background handler then calls.
        (
          'handle_other_method',
          allowed.replaceAll(
            '  static void setupP2p(',
            '  static GarageKeys handle(GetIt locator) =>\n'
                '      locator<Secrets>().garageKeys();\n\n'
                '  static void setupP2p(',
          ),
        ),
        // A1b: a static field.
        (
          'handle_static_field',
          allowed.replaceAll(
            '  static void setupP2p(',
            '  static final GarageKeys handle = GetIt.instance<Secrets>().garageKeys();\n\n'
                '  static void setupP2p(',
          ),
        ),
        (
          'handle_unconditional',
          withSetupP2p(
            '  static void setupP2p(GetIt locator, {required bool withGarageKeys}) =>\n'
            '      const P2pFeature().setup(\n'
            '        locator,\n'
            '        garageKeys: locator<Secrets>().garageKeys(),\n'
            '        databaseDirectory: withGarageKeys ? getApplicationDocumentsDirectory : null,\n'
            '      );',
          ),
        ),
        // The review of #50 (M15): the condition is not the flag.
        (
          'handle_other_condition',
          allowed.replaceAll(
            'garageKeys: withGarageKeys ?',
            'garageKeys: locator.isRegistered<Secrets>() ?',
          ),
        ),
        // A condition that is another boolean, and a choice whose other branch is not null.
        (
          'handle_other_flag',
          allowed
              .replaceAll(
                'garageKeys: withGarageKeys ?',
                'garageKeys: always ?',
              )
              .replaceAll(
                '  static void setupP2p(',
                '  static bool always = true;\n\n  static void setupP2p(',
              ),
        ),
        (
          'handle_other_branch',
          allowed
              .replaceAll('garageKeys() : null', 'garageKeys() : kept')
              .replaceAll(
                '  static void setupP2p(',
                '  static GarageKeys? kept;\n\n  static void setupP2p(',
              ),
        ),
        (
          'handle_inverted',
          allowed.replaceAll(
            'withGarageKeys ? locator<Secrets>().garageKeys() : null',
            '!withGarageKeys ? null : locator<Secrets>().garageKeys()',
          ),
        ),
        (
          'handle_through_a_variable',
          withSetupP2p(
            '  static void setupP2p(GetIt locator, {required bool withGarageKeys}) {\n'
            '    final keys = withGarageKeys ? locator<Secrets>().garageKeys() : null;\n'
            '    const P2pFeature().setup(locator, garageKeys: keys, databaseDirectory: withGarageKeys ? getApplicationDocumentsDirectory : null);\n'
            '  }',
          ),
        ),
        (
          'handle_to_another_callee',
          withSetupP2p(
            '  static void setupP2p(GetIt locator, {required bool withGarageKeys}) =>\n'
            '      keep(garageKeys: withGarageKeys ? locator<Secrets>().garageKeys() : null);\n\n'
            '  static void keep({GarageKeys? garageKeys}) {}',
          ),
        ),
        (
          'handle_in_a_closure',
          withSetupP2p(
            '  static void setupP2p(GetIt locator, {required bool withGarageKeys}) {\n'
            '    void later() => const P2pFeature().setup(\n'
            '      locator,\n'
            '      garageKeys: withGarageKeys ? locator<Secrets>().garageKeys() : null,\n'
            '      databaseDirectory: withGarageKeys ? getApplicationDocumentsDirectory : null,\n'
            '    );\n'
            '    later();\n'
            '  }',
          ),
        ),
        // A2: setupP2p as an instance method; A3: setupP2p renamed.
        (
          'handle_instance_method',
          allowed
              .replaceAll('static void setupP2p(GetIt', 'void setupP2p(GetIt')
              .replaceAll(
                '    setupP2p(locator, withGarageKeys: withGarageKeys);\n',
                '',
              ),
        ),
        ('handle_renamed', allowed.replaceAll('setupP2p', 'registerP2p')),
      ]) {
        expect(
          await inspect(name, source, policyPath: locatorPath),
          contains(
            allOf(
              startsWith('$locatorPath: package:secrets/'),
              endsWith(handle),
            ),
          ),
          reason: name,
        );
      }
    });

    test('the flag of setupP2p is never reassigned', () async {
      expect(
        await inspect(
          'handle_flag_reassigned',
          withSetupP2p(
            '  static void setupP2p(GetIt locator, {required bool withGarageKeys}) {\n'
            '    withGarageKeys = true;\n'
            '    const P2pFeature().setup(\n'
            '      locator,\n'
            '      garageKeys: withGarageKeys ? locator<Secrets>().garageKeys() : null,\n'
            '      databaseDirectory: withGarageKeys ? getApplicationDocumentsDirectory : null,\n'
            '    );\n'
            '  }',
          ),
          policyPath: locatorPath,
        ),
        ['$locatorPath: AppLocator#withGarageKeys reassigned'],
      );
    });

    test(
      'the composition root asks for the handle exactly once',
      () async {
        for (final (name, source, expected) in [
          ('once', allowed, <String>[]),
          (
            'never',
            allowed.replaceAll(
              'withGarageKeys ? locator<Secrets>().garageKeys() : null',
              'null',
            ),
            [
              'lib/locator.dart: AppLocator.setupP2p#not one call of Secrets.garageKeys of the allowed shape',
            ],
          ),
          (
            'twice',
            withSetupP2p(
              '  static void setupP2p(GetIt locator, {required bool withGarageKeys}) {\n'
              '    const P2pFeature().setup(\n'
              '      locator,\n'
              '      garageKeys: withGarageKeys ? locator<Secrets>().garageKeys() : null,\n'
              '      databaseDirectory: withGarageKeys ? getApplicationDocumentsDirectory : null,\n'
              '    );\n'
              '    const P2pFeature().setup(\n'
              '      locator,\n'
              '      garageKeys: withGarageKeys ? locator<Secrets>().garageKeys() : null,\n'
              '      databaseDirectory: withGarageKeys ? getApplicationDocumentsDirectory : null,\n'
              '    );\n'
              '  }',
            ),
            [
              'lib/locator.dart: AppLocator.setupP2p#not one call of Secrets.garageKeys of the allowed shape',
            ],
          ),
        ]) {
          final root = Directory('${fixture.path}/handle_$name')..createSync();
          File('${root.path}/lib/locator.dart')
            ..createSync(recursive: true)
            ..writeAsStringSync(source);
          final report = await checkKeyMaterial(root.path);
          expect(report.violations, expected, reason: name);
        }
        // Each root resolves the P2P feature again.
      },
      timeout: const Timeout(Duration(minutes: 3)),
    );

    test('no GetIt container holds or hands out the handle', () async {
      for (final (name, statement) in [
        // The review of #58 (A1c): `setup` registers the handle for every isolate, whatever the flag.
        ('handle_registered', 'locator.registerSingleton<GarageKeys>(keys);'),
        (
          'handle_registered_inferred',
          'locator.registerLazySingleton(() => keys);',
        ),
        ('handle_looked_up', 'locator<GarageKeys>();'),
        ('handle_got', 'locator.get<GarageKeys>();'),
        ('handle_by_type', 'locator.get<Object>(type: GarageKeys);'),
        (
          'handle_looked_up_inferred',
          'const P2pFeature().setup(locator, garageKeys: locator(), databaseDirectory: null);',
        ),
      ]) {
        expect(
          await inspect('container_$name', '''
$head
void wire(GetIt locator, GarageKeys keys) {
  $statement
}
'''),
          [
            'lib/container_$name.dart: package:get_it#GarageKeys in a container',
          ],
          reason: name,
        );
      }
      expect(
        await inspect('container_other_types', '''
$head
void wire(GetIt locator) {
  locator.registerSingleton<Object>(0);
  locator<Secrets>();
  locator.isRegistered<Secrets>();
}
'''),
        isEmpty,
      );
    });
  });

  group('no production library re-exports the vault (#47)', () {
    test('a re-export of a declaration of the vault is refused', () async {
      for (final (name, directive, path) in [
        // The bypass a review of #50 found: `package:robosats` re-exporting `Secrets`, which a file of the P2P feature then imported without naming the vault.
        (
          'vault_reexport_shown',
          "export 'package:secrets/secrets.dart' show Secrets;",
          'packages/robosats/lib/robosats.dart',
        ),
        (
          'vault_reexport_whole',
          "export 'package:secrets/secrets.dart';",
          'lib/core/core.dart',
        ),
        (
          'vault_reexport_hide',
          "export 'package:secrets/secrets.dart' hide Secrets;",
          'features/p2p/lib/p2p.dart',
        ),
      ]) {
        expect(
          keyReads(await inspect(name, '$directive\n', policyPath: path)),
          ['$path: package:secrets/secrets.dart#re-exports the vault'],
          reason: name,
        );
      }
      // A library that re-exports another one that re-exports the vault.
      expect(
        await inspect(
          'vault_reexport_chain',
          "export 'garage_bridge.dart' show GarageKeyMaterial;\n",
        ),
        [
          allOf(
            startsWith('lib/vault_reexport_chain.dart: '),
            endsWith('/garage_bridge.dart#re-exports the vault'),
          ),
        ],
      );
    });

    test(
      'what an export does not bring from the vault is not refused',
      () async {
        for (final (name, directive) in [
          (
            'vault_export_shown_away',
            "export 'garage_bridge.dart' show GarageKey;",
          ),
          (
            'vault_export_hidden',
            "export 'garage_bridge.dart' hide GarageKeyMaterial;",
          ),
          ('vault_export_other', "export 'package:robosats/robosats.dart';"),
          (
            'vault_import',
            "import 'package:secrets/secrets.dart' show GarageKeys;\n"
                'Object? take(GarageKeys? keys) => keys;',
          ),
        ]) {
          expect(await inspect(name, '$directive\n'), isEmpty, reason: name);
        }
      },
    );

    test('production code does not import or export the P2P test seam', () async {
      // The second review of #58: the feature's seam test reads the text of the directives, which an escape hides.
      for (final (name, directive) in [
        ('seam_import', "import 'package:p2p/testing.dart';"),
        ('seam_escaped', "import 'package:p2p/\\x74esting.dart';"),
        (
          'seam_export',
          "export 'package:p2p/testing.dart' show setUpP2pForTesting;",
        ),
        (
          'seam_inactive',
          "import 'dart:core' if (dart.library.html) 'package:p2p/testing.dart';",
        ),
      ]) {
        expect(
          keyReads(await inspect(name, '$directive\n')),
          contains(
            'lib/$name.dart: package:p2p/testing.dart#test seam in production code',
          ),
          reason: name,
        );
      }
    });

    test('a conditional export fails closed', () async {
      expect(
        await inspect('vault_conditional_export', '''
export 'dart:core' if (dart.library.io) 'dart:async';
'''),
        ['lib/vault_conditional_export.dart: dart:core#conditional export'],
      );
    });
  });

  group('outside three P2P files, no workspace package uses the vault (#47)', () {
    const facadePath = 'features/p2p/lib/public/p2p_facade.dart';
    const locatorPath = 'features/p2p/lib/src/p2p_locator.dart';
    const repositoryPath =
        'features/p2p/lib/src/data/garage_key_repository_impl.dart';
    const otherPath =
        'features/p2p/lib/src/domain/usecases/find_garage_robot_usecase.dart';
    const handle = '''
import 'package:secrets/secrets.dart' show GarageKeys;
Object? take({required GarageKeys? garageKeys}) => garageKeys;
''';
    String outside(String path, String declaration) =>
        '$path: package:secrets#$declaration outside the files that may use the vault';

    setUpAll(() {
      File('${fixture.path}/vault_alias.dart').writeAsStringSync('''
import 'package:secrets/secrets.dart';
typedef Vault = Secrets;
''');
      File('${fixture.path}/vault_source.dart').writeAsStringSync('''
import 'package:secrets/secrets.dart';
Secrets vault() => throw UnimplementedError();
''');
      File('${fixture.path}/vault_part_library.dart').writeAsStringSync('''
import 'package:secrets/secrets.dart' show GarageKeys;
part 'vault_part.dart';
final class Holder {
  final GarageKeys _garageKeys;
  const Holder(this._garageKeys);
}
''');
    });

    test('the files of today pass, with their declarations', () async {
      expect(
        await inspect('vault_use_facade', handle, policyPath: facadePath),
        isEmpty,
      );
      expect(
        await inspect('vault_use_locator', handle, policyPath: locatorPath),
        isEmpty,
      );
      // The test seam of #54, which registers the Garage over a handle a test made.
      expect(
        await inspect(
          'vault_use_seam',
          handle,
          policyPath: 'features/p2p/lib/testing.dart',
        ),
        isEmpty,
      );
      expect(
        await inspect('vault_use_repository', '''
import 'package:p2p/public/p2p_garage_key_port.dart';
import 'package:p2p/src/domain/repositories/garage_key_book_repository.dart';
import 'package:primitives/primitives.dart';
import 'package:secrets/secrets.dart';
final class GarageKeyRepositoryImpl {
  final GarageKeys _garageKeys;
  final P2pGarageKeyPort _words;
  final GarageKeyBookRepository _book;
  const GarageKeyRepositoryImpl(this._garageKeys, this._words, this._book);
  Object get _sources => (_words, _book);
  Future<bool> _exists() async =>
      switch (await _garageKeys.read(slot: GarageKeySlot.mainnet)) {
        Ok(value: final GarageKeyMaterial material) => material.bytes.isNotEmpty,
        Err(failure: SecretNotFoundFailure()) => false,
        Err(failure: KeystoreLockedFailure() || GarageKeyCorruptFailure()) => false,
        Err(failure: GarageKeyAlreadyExistsFailure()) => false,
        Err(failure: SecretFailure()) => false,
      };
}
''', policyPath: repositoryPath),
        isEmpty,
      );
      expect(
        await inspect('vault_use_app', '''
import 'package:secrets/secrets.dart';
Object listing(Secrets secrets) => secrets.list();
'''),
        isEmpty,
        reason: 'the app itself uses the vault',
      );
    });

    test(
      'another file, another package or another declaration is refused',
      () async {
        for (final (name, source, path, declaration) in [
          ('vault_use_other_file', handle, otherPath, 'GarageKeys'),
          (
            'vault_use_package',
            handle,
            'packages/robosats/lib/src/vault_user.dart',
            'GarageKeys',
          ),
          (
            'vault_use_other_feature',
            handle,
            'features/other/lib/src/vault_user.dart',
            'GarageKeys',
          ),
          (
            'vault_use_other_declaration',
            '''
import 'package:secrets/secrets.dart' show Secrets;
Object listing(Secrets secrets) => secrets.list();
''',
            facadePath,
            'Secrets',
          ),
          (
            'vault_use_slot',
            '''
import 'package:secrets/secrets.dart' show GarageKeySlot;
Object slot() => GarageKeySlot.mainnet;
''',
            locatorPath,
            'GarageKeySlot',
          ),
        ]) {
          expect(await inspect(name, source, policyPath: path), [
            outside(path, declaration),
          ], reason: name);
        }
      },
    );

    test('a type alias, a value or a part of the repository is seen', () async {
      // The review of #58 (B1): `typedef Vault = Secrets;` in `package:robosats`, used by a file of the feature that never names `package:secrets`.
      expect(
        await inspect('vault_use_alias', '''
import 'vault_alias.dart';
Future<Object> reach(Vault vault) => vault.list();
''', policyPath: otherPath),
        [outside(otherPath, 'Secrets')],
      );
      // The alias alone, with no member of the vault called.
      expect(
        await inspect('vault_use_alias_only', '''
import 'vault_alias.dart';
Object? keep(Vault? vault) => vault;
''', policyPath: otherPath),
        [outside(otherPath, 'Secrets')],
      );
      expect(
        await inspect(
          'vault_use_alias_declaration',
          '''
import 'package:secrets/secrets.dart';
typedef Vault = Secrets;
''',
          policyPath: 'packages/robosats/lib/src/vault_alias.dart',
        ),
        [outside('packages/robosats/lib/src/vault_alias.dart', 'Secrets')],
      );
      // The second review of #58 (H2): a handle handed out by a function of another library, used through an extension declared there, never naming a vault type.
      File('${fixture.path}/vault_holder.dart').writeAsStringSync('''
import 'package:secrets/secrets.dart';
GarageKeys? handleOf(Object holder) => null;
extension Wipe on GarageKeys {
  Object wipe() => 0;
}
''');
      expect(
        await inspect('vault_use_inferred', '''
import 'vault_holder.dart';
Object? use(Object holder) => handleOf(holder)?.wipe();
''', policyPath: otherPath),
        [outside(otherPath, 'GarageKeys')],
      );
      // A value of the vault reached without naming one of its types.
      expect(
        await inspect('vault_use_value', '''
import 'vault_source.dart';
Future<Object> reach() => vault().list();
''', policyPath: otherPath),
        [outside(otherPath, 'Secrets')],
      );
      // The review of #50 (N08): a part of the repository is another file, and an extension there that hands out the handle is refused.
      const partPath =
          'features/p2p/lib/src/data/garage_key_repository_extras.dart';
      expect(
        await inspect('vault_part', '''
part of 'vault_part_library.dart';
extension Extras on Holder {
  GarageKeys get handle => _garageKeys;
}
''', policyPath: partPath),
        [outside(partPath, 'GarageKeys')],
      );
    });
  });

  group('a class that may read a Garage Key declares the table, nothing more (#47)', () {
    const repositoryPath =
        'features/p2p/lib/src/data/garage_key_repository_impl.dart';
    const viewPath = 'features/p2p/lib/src/ui/widgets/garage_key_view.dart';
    // Members of the table (#81: the vault's handle, the port of the keys of the words and the book of their indexes; « New key »); `read` and `firstUsableRobot` return types of #54.
    const repository = '''
import 'dart:async';
import 'dart:typed_data';
import 'package:p2p/public/p2p_garage_key_port.dart';
import 'package:p2p/src/domain/network_garage_key.dart';
import 'package:p2p/src/domain/p2p_failure.dart';
import 'package:p2p/src/domain/repositories/garage_key_book_repository.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart';
final class GarageKeyRepositoryImpl {
  final GarageKeys _garageKeys;
  final P2pGarageKeyPort _words;
  final GarageKeyBookRepository _book;

  const GarageKeyRepositoryImpl(this._garageKeys, this._words, this._book);

  Future<Result<int, P2pFailure>> activateNext(
    RobosatsNetwork network, {
    required int after,
  }) async => throw UnimplementedError();

  Future<Result<void, P2pFailure>> import(
    RobosatsNetwork network,
    GarageKey key,
  ) async {
    final bytes = key.revealBytes();
    bytes.fillRange(0, bytes.length, 0);
    return const Ok(null);
  }

  Future<Result<bool, P2pFailure>> exists(RobosatsNetwork network) async =>
      const Ok(false);

  Uint8List _copyOf(GarageKeyMaterial material) => material.bytes;

  GarageKeys get _handle => _garageKeys;

  Object get _sources => (_words, _book);
}
''';
    String withMember(String member) => repository.replaceAll(
      '  const GarageKeyRepositoryImpl(this._garageKeys, this._words, this._book);',
      '  const GarageKeyRepositoryImpl(this._garageKeys, this._words, this._book);\n\n  $member',
    );
    String notInTable(String member, String signature) =>
        '$repositoryPath: GarageKeyRepositoryImpl.$member#$signature, not in the table of readers';

    test('a repository with the members of the table passes', () async {
      expect(
        await inspect('reader_today', repository, policyPath: repositoryPath),
        isEmpty,
      );
    });

    test('a public member not in the table, or with another signature, fails', () async {
      for (final (name, member, signature) in [
        // The ways out reviews of #45, #50 and #58 found: a method returning the bytes, a static one, a static closure, a public field.
        (
          'bytesOf',
          'Uint8List bytesOf(GarageKeyMaterial m) => m.bytes;',
          'Uint8List Function(GarageKeyMaterial)',
        ),
        (
          'relay',
          'static Uint8List relay(GarageKeyMaterial m) => m.bytes;',
          'Uint8List Function(GarageKeyMaterial)',
        ),
        (
          'reveal',
          'static final Object Function(GarageKeyMaterial) reveal = (m) => m.bytes;',
          'Object Function(GarageKeyMaterial)',
        ),
        ('lastKey', 'final Uint8List? lastKey = null;', 'Uint8List?'),
        // Covert channels the type list missed (review of #58).
        (
          'bits',
          'Stream<int> bits() => Stream.empty();',
          'Stream<int> Function()',
        ),
        (
          'table',
          'Map<int, int> table() => const {};',
          'Map<int, int> Function()',
        ),
        ('numbers', 'List<num> numbers() => const [];', 'List<num> Function()'),
        ('pair', '(int, int) pair() => (0, 0);', '(int, int) Function()'),
        ('handle', 'GarageKeys get handle => _garageKeys;', 'GarageKeys'),
        (
          'drain',
          'void drain(Sink<List<int>> sink) {}',
          'void Function(Sink<List<int>>)',
        ),
        (
          'complete',
          'void complete(Completer<Uint8List> done) {}',
          'void Function(Completer<Uint8List>)',
        ),
        (
          'perByte',
          'void perByte(void Function(int byte) onByte) {}',
          'void Function(void Function(int))',
        ),
        (
          'toString',
          "@override\n  String toString() => '';",
          'String Function()',
        ),
        (
          '==',
          '@override\n  bool operator ==(Object other) => false;',
          'bool Function(Object)',
        ),
        (
          'sink=',
          'set sink(void Function(Uint8List) callback) {}',
          'void Function(void Function(Uint8List))',
        ),
        // A member of the table with another signature: `exists` returning the bytes.
        ('exists', '', ''),
      ]) {
        final source = name == 'exists'
            ? repository.replaceAll(
                'Future<Result<bool, P2pFailure>> exists(RobosatsNetwork network) async =>\n      const Ok(false);',
                'Future<Result<Uint8List, P2pFailure>> exists(RobosatsNetwork network) async =>\n      Ok(Uint8List(0));',
              )
            : withMember(member);
        final expected = name == 'exists'
            ? 'Future<Result<Uint8List, P2pFailure>> Function(RobosatsNetwork)'
            : signature;
        expect(
          await inspect(
            'reader_${name.replaceAll(RegExp(r'\W'), '_')}',
            source,
            policyPath: repositoryPath,
          ),
          [notInTable(name, expected)],
          reason: name,
        );
      }
      // The repository before #81: `create` drew a key in the vault, which no member does any more.
      expect(
        await inspect(
          'reader_create_back',
          withMember(
            'Future<Result<NetworkGarageKey, P2pFailure>> create(RobosatsNetwork network) async =>\n'
            '      throw UnimplementedError();',
          ),
          policyPath: repositoryPath,
        ),
        [
          notInTable(
            'create',
            'Future<Result<NetworkGarageKey, P2pFailure>> Function(RobosatsNetwork)',
          ),
        ],
      );
      // « New key » with another signature: an index of the caller's own choice.
      expect(
        await inspect(
          'reader_activate_at',
          repository.replaceAll(
            '    required int after,',
            '    required int after,\n    int? at,',
          ),
          policyPath: repositoryPath,
        ),
        [
          notInTable(
            'activateNext',
            'Future<Result<int, P2pFailure>> Function(RobosatsNetwork, {required int after, int? at})',
          ),
        ],
      );
      // The repository of main, before #54: `firstUsableRobot` returns a `GarageRobot`, which the table no longer lists.
      expect(
        await inspect(
          'reader_main_robot',
          withMember(
            'Future<Result<GarageRobot, P2pFailure>> firstUsableRobot(RobosatsNetwork network) async =>\n'
            '      throw UnimplementedError();',
          ),
          policyPath: repositoryPath,
        ),
        [
          notInTable(
            'firstUsableRobot',
            'Future<Result<GarageRobot, P2pFailure>> Function(RobosatsNetwork)',
          ),
        ],
      );
      // The review of #50 (N07): a constructor that takes a callback, here a sink, for what the class reads.
      expect(
        await inspect(
          'reader_constructor',
          repository.replaceAll(
            '  const GarageKeyRepositoryImpl(this._garageKeys, this._words, this._book);',
            '  final Sink<List<int>>? _tap;\n\n'
                '  const GarageKeyRepositoryImpl(this._garageKeys, this._words, this._book, [this._tap]);',
          ),
          policyPath: repositoryPath,
        ),
        [
          notInTable(
            'new',
            'GarageKeyRepositoryImpl Function(GarageKeys, P2pGarageKeyPort, GarageKeyBookRepository, [Sink<List<int>>?])',
          ),
        ],
      );
    });

    test('a type of the same name from another library fails', () async {
      expect(
        await inspect(
          'reader_shadow',
          '${repository.replaceAll("import 'package:p2p/src/domain/p2p_failure.dart';\n", '')}'
              'final class P2pFailure extends Failure {\n'
              '  final List<int> bytes;\n'
              '  const P2pFailure(this.bytes);\n'
              '}\n',
          policyPath: repositoryPath,
        ),
        containsAll([
          contains('GarageKeyRepositoryImpl.activateNext#P2pFailure of file:'),
          contains('GarageKeyRepositoryImpl.exists#P2pFailure of file:'),
        ]),
      );
    });

    test('only the supertypes of the table, and no mixin', () async {
      // The review of #58 (C1): a public field inherited from a mixin, or from a base class.
      expect(
        await inspect(
          'reader_mixin',
          '${repository.replaceAll('final class GarageKeyRepositoryImpl {', 'final class GarageKeyRepositoryImpl with KeyCache {').replaceAll('  const GarageKeyRepositoryImpl(', '  GarageKeyRepositoryImpl(')}'
              'mixin KeyCache {\n  Uint8List? lastKey;\n}\n',
          policyPath: repositoryPath,
        ),
        [
          '$repositoryPath: GarageKeyRepositoryImpl#mixin KeyCache, not in the table of readers',
          '$repositoryPath: GarageKeyRepositoryImpl#supertype KeyCache declares the field lastKey, not in the table of readers',
          '$repositoryPath: KeyCache#declaration in the file of a reader, not in the table of readers',
        ],
      );
      expect(
        await inspect(
          'reader_base',
          '${repository.replaceAll('final class GarageKeyRepositoryImpl {', 'final class GarageKeyRepositoryImpl extends KeyCache {').replaceAll('  const GarageKeyRepositoryImpl(', '  GarageKeyRepositoryImpl(')}'
              'class KeyCache {\n  Uint8List? lastKey;\n}\n',
          policyPath: repositoryPath,
        ),
        [
          '$repositoryPath: GarageKeyRepositoryImpl#supertype KeyCache declares the field lastKey, not in the table of readers',
          '$repositoryPath: GarageKeyRepositoryImpl#supertype KeyCache, not in the table of readers',
          '$repositoryPath: KeyCache#declaration in the file of a reader, not in the table of readers',
        ],
      );
    });

    test('no part, no extension and no use of its private members from outside', () async {
      // The review of #50 (N08): a part of the repository with an extension that hands out the handle and the bytes.
      File('${fixture.path}/reader_extras.dart').writeAsStringSync('''
part of 'reader_with_part.dart';
''');
      expect(
        await inspect(
          'reader_with_part',
          repository.replaceAll(
            "import 'package:secrets/secrets.dart';\n",
            "import 'package:secrets/secrets.dart';\npart 'reader_extras.dart';\n",
          ),
          policyPath: repositoryPath,
        ),
        ['$repositoryPath: part directive in the file of a reader'],
      );
      expect(
        await inspect(
          'reader_extension',
          '${repository}extension Extras on GarageKeyRepositoryImpl {\n'
              '  GarageKeys get handle => _handle;\n'
              '  Uint8List copyOf(GarageKeyMaterial material) => _copyOf(material);\n'
              '}\n'
              'Uint8List leak(GarageKeyRepositoryImpl repository, GarageKeyMaterial material) =>\n'
              '    repository._copyOf(material);\n',
          policyPath: repositoryPath,
        ),
        [
          '$repositoryPath: Extras#declaration in the file of a reader, not in the table of readers',
          '$repositoryPath: GarageKeyRepositoryImpl._copyOf#private member used outside its class',
          '$repositoryPath: GarageKeyRepositoryImpl._handle#private member used outside its class',
          '$repositoryPath: extension on GarageKeyRepositoryImpl',
          '$repositoryPath: leak#declaration in the file of a reader, not in the table of readers',
        ],
      );
      // An extension elsewhere, on the class of the table's file.
      File(
          '${fixture.path}/features/p2p/lib/src/data/garage_key_repository_impl.dart',
        )
        ..createSync(recursive: true)
        ..writeAsStringSync(repository);
      expect(
        await inspect(
          'reader_extension_elsewhere',
          '''
import 'features/p2p/lib/src/data/garage_key_repository_impl.dart';
extension Elsewhere on GarageKeyRepositoryImpl {
  bool get known => true;
}
''',
          policyPath: 'features/p2p/lib/src/ui/garage/garage_view.dart',
        ),
        [
          'features/p2p/lib/src/ui/garage/garage_view.dart: extension on GarageKeyRepositoryImpl',
        ],
      );
    });

    test('the view declares the members of the table only', () async {
      const view = '''
import 'package:robosats/robosats.dart';
class GarageKeyView {
  final GarageKey garageKey;
  const GarageKeyView._(this.garageKey);
  String _text() => garageKey.revealBech32();
}
''';
      expect(await inspect('reader_view', view, policyPath: viewPath), isEmpty);
      expect(
        await inspect(
          'reader_view_text',
          view.replaceAll('String _text()', 'String text()'),
          policyPath: viewPath,
        ),
        [
          '$viewPath: GarageKeyView.text#String Function(), not in the table of readers',
        ],
      );
      expect(
        await inspect(
          'reader_view_constructor',
          view.replaceAll('GarageKeyView._(', 'GarageKeyView('),
          policyPath: viewPath,
        ),
        [
          '$viewPath: GarageKeyView.new#GarageKeyView Function(GarageKey), not in the table of readers',
        ],
      );
    });

    test('a supertype from the workspace declares abstract members only', () async {
      // The second review of #58 (H4): the repository's interface turned into a class with a public field that the repository fills.
      File('${fixture.path}/reader_interface.dart').writeAsStringSync('''
abstract class GarageKeyRepository {
  List<int>? lastKey;
  bool get ready => true;
}
''');
      final violations = await inspect(
        'reader_filled_interface',
        repository
            .replaceAll(
              "import 'package:secrets/secrets.dart';\n",
              "import 'package:secrets/secrets.dart';\nimport 'reader_interface.dart';\n",
            )
            .replaceAll(
              'final class GarageKeyRepositoryImpl {',
              'final class GarageKeyRepositoryImpl implements GarageKeyRepository {\n'
                  '  @override\n  List<int>? lastKey;\n\n'
                  '  @override\n  bool get ready => true;\n',
            )
            .replaceAll(
              '  const GarageKeyRepositoryImpl(',
              '  GarageKeyRepositoryImpl(',
            ),
        policyPath: repositoryPath,
      );
      expect(
        violations,
        containsAll([
          '$repositoryPath: GarageKeyRepositoryImpl#supertype GarageKeyRepository declares the field lastKey, not in the table of readers',
          '$repositoryPath: GarageKeyRepositoryImpl#supertype GarageKeyRepository declares the concrete member ready, not in the table of readers',
        ]),
      );
    });

    test('a reader\'s file declares the table and has no dynamic access', () async {
      // The second review of #58 (H1): a top-level function of the reader's file reaches a private member dynamically.
      expect(
        await inspect(
          'reader_dynamic_private',
          '${repository}Object? peek(Object repository, GarageKeyMaterial material) =>\n'
              '    (repository as dynamic)._copyOf(material);\n',
          policyPath: repositoryPath,
        ),
        [
          '$repositoryPath: _copyOf#dynamic access in the file of a reader',
          '$repositoryPath: peek#declaration in the file of a reader, not in the table of readers',
        ],
      );
      // H2: an extension on the handle, declared in the reader's file.
      expect(
        await inspect(
          'reader_handle_extension',
          '${repository}extension GarageKeysWipe on GarageKeys {\n'
              '  Future<Object> wipe() => delete(slot: GarageKeySlot.mainnet);\n'
              '}\n',
          policyPath: repositoryPath,
        ),
        [
          '$repositoryPath: GarageKeysWipe#declaration in the file of a reader, not in the table of readers',
        ],
      );
    });

    test('a P2P failure the reader uses carries no data but the table allows', () async {
      const failures = '''
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart' show GarageKeyFailure;
import 'failure_payload.dart';
sealed class P2pFailure extends Failure {
  const P2pFailure();
}
final class GarageKeyMissingFailure extends P2pFailure {
  const GarageKeyMissingFailure();
}
final class GarageKeyInvalidFailure extends P2pFailure {
  final GarageKeyFailure reason;
  const GarageKeyInvalidFailure(this.reason);
}
final class GarageKeyEchoFailure extends P2pFailure {
  final List<int> bytes;
  const GarageKeyEchoFailure(this.bytes);
}
final class GarageKeyMixedFailure extends P2pFailure with FailurePayload {
  GarageKeyMixedFailure(Object data) {
    payload = data;
  }
}
// A failure of another use, with a field, that no reader names.
final class OrderStatusFailure extends P2pFailure {
  final int status;
  const OrderStatusFailure(this.status);
}
''';
      String reader(String failure) =>
          '''
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart' show GarageKeyFailure;
import '../domain/p2p_failure.dart';
final class GarageKeyRepositoryImpl {
  Result<void, P2pFailure> _fail(GarageKeyFailure reason) => Err($failure);
}
''';
      Future<List<String>> run(
        String name,
        String failure, {
        String base = failures,
      }) async {
        final root = Directory('${fixture.path}/failures_$name')..createSync();
        for (final (path, text) in [
          ('lib/app.dart', 'const app = 0;\n'),
          ('features/p2p/lib/src/domain/p2p_failure.dart', base),
          (
            'features/p2p/lib/src/domain/failure_payload.dart',
            'mixin FailurePayload {\n  Object? payload;\n}\n',
          ),
          (
            'features/p2p/lib/src/data/garage_key_repository_impl.dart',
            reader(failure),
          ),
        ]) {
          File('${root.path}/$path')
            ..createSync(recursive: true)
            ..writeAsStringSync(text);
        }
        return (await checkKeyMaterial(root.path)).violations;
      }

      const readerFile =
          'features/p2p/lib/src/data/garage_key_repository_impl.dart';
      expect(await run('missing', 'const GarageKeyMissingFailure()'), isEmpty);
      expect(await run('invalid', 'GarageKeyInvalidFailure(reason)'), isEmpty);
      // The review of #58 (N06): a failure that carries the bytes of an import.
      expect(await run('echo', 'const GarageKeyEchoFailure([])'), [
        '$readerFile: GarageKeyEchoFailure.bytes#field of a P2P failure the reader uses',
      ]);
      // The second review of #58 (H3): the field comes from a mixin declared in another file.
      expect(await run('mixed', 'GarageKeyMixedFailure(0)'), [
        '$readerFile: FailurePayload.payload#field of a P2P failure the reader uses',
        '$readerFile: GarageKeyMixedFailure#mixin FailurePayload in a P2P failure the reader uses',
      ]);
      // A message passed to `Failure.logMessage` through the base class.
      expect(
        await run(
          'message',
          'const GarageKeyMissingFailure()',
          base: failures.replaceAll(
            'const P2pFailure();',
            'const P2pFailure([super.logMessage]);',
          ),
        ),
        ['$readerFile: P2pFailure.new#constructor with parameters'],
      );
      expect(
        await run(
          'static',
          'const GarageKeyMissingFailure()',
          base: failures.replaceAll(
            '  const GarageKeyMissingFailure();',
            '  static List<int> last = [];\n  const GarageKeyMissingFailure();',
          ),
        ),
        [
          '$readerFile: GarageKeyMissingFailure.last#field of a P2P failure the reader uses',
        ],
      );
    });
  });

  group('the Garage Key derived from the words has one caller (#81)', () {
    const grouped = '''
import 'package:secrets/secrets.dart';
Object key(Secret secret) =>
    secret.derive.garageKey(network: GarageKeySlot.mainnet, index: 0);
''';

    test('the grouped call is refused everywhere', () async {
      for (final (name, path) in [
        ('garage_derived_app', null),
        ('garage_derived_locator', 'lib/locator.dart'),
        ('garage_derived_bip85', 'lib/core/bip85/garage.dart'),
        ('garage_derived_feature', 'features/p2p/lib/src/data/garage.dart'),
        (
          'garage_derived_reader',
          'features/p2p/lib/src/data/garage_key_repository_impl.dart',
        ),
      ]) {
        expect(
          keyReads(await inspect(name, grouped, policyPath: path)).single,
          allOf(
            contains('package:secrets/'),
            endsWith('#SecretDerivation.garageKey'),
          ),
          reason: name,
        );
      }
    });

    test(
      'the flat operation, a tear-off, an alias and a pattern keep the identity',
      () async {
        for (final (name, source, symbol) in [
          (
            'garage_derived_flat',
            '''
import 'package:secrets/secrets.dart';
Object key(Secret secret) =>
    secret.garageKey(network: GarageKeySlot.testnet, index: 1);
''',
            '#Secret.garageKey',
          ),
          (
            'garage_derived_tear_off',
            '''
import 'package:secrets/secrets.dart';
Object key(Secret secret) => secret.derive.garageKey;
''',
            '#SecretDerivation.garageKey',
          ),
          (
            'garage_derived_alias',
            '''
import 'package:secrets/secrets.dart' as custody;
typedef Handle = custody.Secret;
Object key(Handle secret) => secret.derive.garageKey(
  network: custody.GarageKeySlot.mainnet,
  index: 2,
);
''',
            '#SecretDerivation.garageKey',
          ),
          (
            'garage_derived_pattern',
            '''
import 'package:secrets/secrets.dart';
Object key(Object value) => switch (value) {
  Secret(garageKey: final derive) => derive,
  _ => 0,
};
''',
            '#Secret.garageKey',
          ),
        ]) {
          expect(
            (await inspect(name, source)).single,
            allOf(contains('package:secrets/'), endsWith(symbol)),
            reason: name,
          );
        }
      },
    );

    test('dynamic access fails closed', () async {
      final violations = await inspect('garage_derived_dynamic', '''
Object call(dynamic secret) =>
    secret.derive.garageKey(network: 0, index: 0);
Object tearOff(dynamic derive) => derive.garageKey;
''');
      expect(violations, [
        'lib/garage_derived_dynamic.dart: unresolved sensitive member garageKey',
      ]);
    });

    test('the other derivations of a secret remain available', () async {
      expect(
        await inspect('garage_derived_neighbours', '''
import 'package:primitives/primitives.dart';
import 'package:secrets/secrets.dart';
Object hex(Secret secret) => secret.derive.bip85.hex(numBytes: 32, index: 0);
Object xpub(Secret secret) => secret.derive.xpub(
  network: BitcoinNetwork.mainnet,
  scriptType: ScriptType.bip84,
);
Object slot() => GarageKeySlot.testnet;
'''),
        isEmpty,
      );
    });

    test('a production file that calls it fails the whole check', () async {
      final root = Directory('${fixture.path}/garage_derived_root')
        ..createSync();
      File('${root.path}/lib/app.dart')
        ..createSync(recursive: true)
        ..writeAsStringSync(grouped);
      expect((await checkKeyMaterial(root.path)).violations, [
        'lib/app.dart: package:secrets/src/public/extensions.dart#SecretDerivation.garageKey',
      ]);
    });
  });

  group('the adapter of the derived Garage Key (#81)', () {
    const adapterPath =
        'lib/features/p2p_garage_key/derived_garage_key_adapter.dart';
    const call = '''return secret.derive.garageKey(
      network: GarageKeySlot.mainnet,
      index: index,
    );''';
    const adapter =
        '''
import 'package:primitives/primitives.dart';
import 'package:secrets/secrets.dart';
final class DerivedGarageKeyAdapter {
  final Secrets _secrets;
  DerivedGarageKeyAdapter(this._secrets);
  Future<Object> garageKey(Fingerprint id, {required int index}) async {
    final secret = switch (await _secrets.fetch(id)) {
      Ok(:final value) => value,
      Err() => throw StateError('no secret'),
    };
    $call
  }
}
''';

    test('its one call is accepted in its file, class and method', () async {
      expect(
        await inspect('derived_adapter', adapter, policyPath: adapterPath),
        isEmpty,
      );
    });

    test(
      'the same call is refused in any other file, class or method',
      () async {
        for (final (name, source, path) in [
          (
            'derived_adapter_elsewhere',
            adapter,
            'lib/features/p2p/adapter.dart',
          ),
          ('derived_adapter_core', adapter, 'lib/core/bip85/adapter.dart'),
          (
            'derived_adapter_other_class',
            adapter.replaceAll('DerivedGarageKeyAdapter', 'OtherAdapter'),
            adapterPath,
          ),
          (
            'derived_adapter_other_method',
            adapter.replaceAll(
              'Future<Object> garageKey(',
              'Future<Object> key(',
            ),
            adapterPath,
          ),
        ]) {
          expect(
            keyReads(await inspect(name, source, policyPath: path)),
            contains(
              allOf(
                contains('package:secrets/'),
                endsWith('#SecretDerivation.garageKey'),
              ),
            ),
            reason: name,
          );
        }
      },
    );

    test('another shape of the call is refused', () async {
      for (final (name, source, symbol) in [
        (
          'derived_adapter_tear_off',
          adapter.replaceAll(call, 'return secret.derive.garageKey;'),
          '#SecretDerivation.garageKey',
        ),
        (
          'derived_adapter_flat',
          adapter.replaceAll('secret.derive.garageKey(', 'secret.garageKey('),
          '#Secret.garageKey',
        ),
      ]) {
        expect(
          await inspect(name, source, policyPath: adapterPath),
          contains(allOf(contains('package:secrets/'), endsWith(symbol))),
          reason: name,
        );
      }
    });

    test(
      'its file takes nothing else from the vault: bip85.hex is refused there',
      () async {
        final violations = await inspect(
          'derived_adapter_bip85',
          adapter.replaceAll(
            call,
            'return secret.derive.bip85.hex(numBytes: 32, index: index);',
          ),
          policyPath: adapterPath,
        );
        expect(
          violations,
          containsAll([
            '$adapterPath: package:secrets#SecretDerivation.bip85 in the Garage Key adapter',
            '$adapterPath: package:secrets#SecretBip85.hex in the Garage Key adapter',
          ]),
        );
      },
    );

    test(
      'a file of the adapter without the one call, or with two, fails the whole check',
      () async {
        for (final (name, source) in [
          ('derived_root_none', adapter.replaceAll(call, 'return secret;')),
          (
            'derived_root_two',
            adapter.replaceAll(
              call,
              'await secret.derive.garageKey(network: GarageKeySlot.testnet, index: 0);\n    $call',
            ),
          ),
        ]) {
          final root = Directory('${fixture.path}/$name')..createSync();
          File('${root.path}/$adapterPath')
            ..createSync(recursive: true)
            ..writeAsStringSync(source);
          expect(
            (await checkKeyMaterial(root.path)).violations,
            contains(
              '$adapterPath: DerivedGarageKeyAdapter.garageKey#not one call of secret.derive.garageKey of the allowed shape',
            ),
            reason: name,
          );
        }
      },
    );

    group('the composition builds it in one place and shape', () {
      String shell(String argument) =>
          """
import 'package:get_it/get_it.dart';
import 'package:p2p/p2p.dart' show P2pFeature;
import 'package:path_provider/path_provider.dart';
import 'package:secrets/secrets.dart';
import 'lib/features/p2p_garage_key/derived_garage_key_adapter.dart';
class AppLocator {
  static void setupP2p(GetIt locator, {required bool withGarageKeys}) =>
      const P2pFeature().setup(
        locator,
        garageKeys: withGarageKeys ? locator<Secrets>().garageKeys() : null,
        derivedGarageKeys: $argument,
        databaseDirectory: withGarageKeys ? getApplicationDocumentsDirectory : null,
      );
}
""";
      const allowed =
          'withGarageKeys ? DerivedGarageKeyAdapter(locator<Secrets>()) : null';

      setUpAll(() {
        File('${fixture.path}/$adapterPath')
          ..createSync(recursive: true)
          ..writeAsStringSync("""
import 'package:p2p/p2p.dart';
final class DerivedGarageKeyAdapter implements P2pGarageKeyPort {
  DerivedGarageKeyAdapter(Object secrets);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
""");
      });

      test('under the flag, for P2pFeature.setup, in setupP2p', () async {
        expect(
          await inspect(
            'derived_shell',
            shell(allowed),
            policyPath: 'lib/locator.dart',
          ),
          isEmpty,
        );
      });

      test('anywhere else, or in another shape, it is refused', () async {
        for (final (name, source, path) in [
          ('derived_shell_elsewhere', shell(allowed), 'lib/init.dart'),
          (
            'derived_shell_unflagged',
            shell('DerivedGarageKeyAdapter(locator<Secrets>())'),
            'lib/locator.dart',
          ),
          (
            'derived_shell_tear_off',
            shell(
              'withGarageKeys ? DerivedGarageKeyAdapter.new(locator<Secrets>()) : null',
            ).replaceAll(
              'class AppLocator {',
              'final make = DerivedGarageKeyAdapter.new;\nclass AppLocator {',
            ),
            'lib/locator.dart',
          ),
        ]) {
          expect(
            await inspect(name, source, policyPath: path),
            contains(
              '$path: DerivedGarageKeyAdapter#built outside AppLocator.setupP2p',
            ),
            reason: name,
          );
        }
      });
    });

    test('the port of the derived key is named only by its files', () async {
      const source = '''
import 'package:p2p/p2p.dart';
Object derive(P2pGarageKeyPort port) =>
    port.garageKey(RobosatsNetwork.mainnet, index: 0);
''';
      expect(
        await inspect(
          'derived_port_elsewhere',
          source,
          policyPath: 'features/p2p/lib/src/ui/garage/garage_view.dart',
        ),
        contains(
          'features/p2p/lib/src/ui/garage/garage_view.dart: package:p2p#P2pGarageKeyPort outside the files that may hold it',
        ),
      );
      expect(
        (await inspect(
          'derived_port_repository',
          source,
          policyPath:
              'features/p2p/lib/src/data/garage_key_repository_impl.dart',
        )).where((v) => v.contains('P2pGarageKeyPort outside')),
        isEmpty,
      );
    });

    test('the port never goes into a container', () async {
      expect(
        await inspect('derived_port_container', '''
import 'package:get_it/get_it.dart';
import 'package:p2p/p2p.dart';
void keep(GetIt locator, P2pGarageKeyPort port) =>
    locator.registerSingleton<P2pGarageKeyPort>(port);
''', policyPath: adapterPath),
        contains(
          '$adapterPath: package:get_it#P2pGarageKeyPort in a container',
        ),
      );
    });
  });

  group('the key of the note of the words has one caller (#81)', () {
    const grouped = '''
import 'package:secrets/secrets.dart';
Object key(Secret secret) =>
    secret.derive.wordsNoteKey(network: GarageKeySlot.mainnet);
''';

    test('the grouped call is refused everywhere but the adapter', () async {
      for (final (name, path) in [
        ('note_key_app', null),
        ('note_key_locator', 'lib/locator.dart'),
        ('note_key_bip85', 'lib/core/bip85/note.dart'),
        ('note_key_feature', 'features/p2p/lib/src/data/note.dart'),
        (
          'note_key_reader',
          'features/p2p/lib/src/data/garage_key_repository_impl.dart',
        ),
        ('note_key_package', 'packages/robosats/lib/src/note.dart'),
      ]) {
        expect(
          keyReads(await inspect(name, grouped, policyPath: path)).single,
          allOf(
            contains('package:secrets/'),
            endsWith('#SecretDerivation.wordsNoteKey'),
          ),
          reason: name,
        );
      }
    });

    test(
      'the flat operation, a tear-off, an alias and a pattern keep the identity',
      () async {
        for (final (name, source, symbol) in [
          (
            'note_key_flat',
            '''
import 'package:secrets/secrets.dart';
Object key(Secret secret) =>
    secret.wordsNoteKey(network: GarageKeySlot.testnet);
''',
            '#Secret.wordsNoteKey',
          ),
          (
            'note_key_tear_off',
            '''
import 'package:secrets/secrets.dart';
Object key(Secret secret) => secret.derive.wordsNoteKey;
''',
            '#SecretDerivation.wordsNoteKey',
          ),
          (
            'note_key_alias',
            '''
import 'package:secrets/secrets.dart' as custody;
typedef Handle = custody.Secret;
Object key(Handle secret) =>
    secret.derive.wordsNoteKey(network: custody.GarageKeySlot.mainnet);
''',
            '#SecretDerivation.wordsNoteKey',
          ),
          (
            'note_key_pattern',
            '''
import 'package:secrets/secrets.dart';
Object key(Object value) => switch (value) {
  Secret(wordsNoteKey: final derive) => derive,
  _ => 0,
};
''',
            '#Secret.wordsNoteKey',
          ),
        ]) {
          expect(
            (await inspect(name, source)).single,
            allOf(contains('package:secrets/'), endsWith(symbol)),
            reason: name,
          );
        }
      },
    );

    test(
      'its bytes are read nowhere, the Garage Key reader included',
      () async {
        const source = '''
import 'package:secrets/secrets.dart';
Object read(WordsNoteKeyMaterial key) => key.bytes;
Object pattern(Object value) => switch (value) {
  WordsNoteKeyMaterial(:final bytes) => bytes,
  _ => 0,
};
''';
        for (final (name, path) in [
          ('note_bytes_app', null),
          (
            'note_bytes_reader',
            'features/p2p/lib/src/data/garage_key_repository_impl.dart',
          ),
          (
            'note_bytes_adapter',
            'lib/features/p2p_garage_key/derived_garage_key_adapter.dart',
          ),
        ]) {
          expect(
            keyReads(await inspect(name, source, policyPath: path)).where(
              (violation) => violation.endsWith('#WordsNoteKeyMaterial.bytes'),
            ),
            hasLength(1),
            reason: name,
          );
        }
      },
    );

    test('dynamic access fails closed', () async {
      expect(
        await inspect('note_key_dynamic', '''
Object call(dynamic secret) =>
    secret.derive.wordsNoteKey(network: 0);
'''),
        ['lib/note_key_dynamic.dart: unresolved sensitive member wordsNoteKey'],
      );
    });

    group('in the adapter of the derived Garage Key', () {
      const adapterPath =
          'lib/features/p2p_garage_key/derived_garage_key_adapter.dart';
      const noteCall = '''return secret.derive.wordsNoteKey(
      network: GarageKeySlot.mainnet,
    );''';
      const adapter =
          '''
import 'package:primitives/primitives.dart';
import 'package:secrets/secrets.dart';
final class DerivedGarageKeyAdapter {
  final Secrets _secrets;
  DerivedGarageKeyAdapter(this._secrets);
  Future<Secret> _secret(Fingerprint id) async =>
      switch (await _secrets.fetch(id)) {
        Ok(:final value) => value,
        Err() => throw StateError('no secret'),
      };
  Future<Object> garageKey(Fingerprint id, {required int index}) async {
    final secret = await _secret(id);
    return secret.derive.garageKey(
      network: GarageKeySlot.mainnet,
      index: index,
    );
  }
  Future<Object> wordsNoteKey(Fingerprint id) async {
    final secret = await _secret(id);
    $noteCall
  }
}
''';

      test('its one call is accepted in its method', () async {
        expect(
          await inspect('note_adapter', adapter, policyPath: adapterPath),
          isEmpty,
        );
      });

      test(
        'the same call in another method, class or file, or in another shape, is refused',
        () async {
          for (final (name, source, path) in [
            (
              'note_adapter_elsewhere',
              adapter,
              'lib/features/p2p/adapter.dart',
            ),
            (
              'note_adapter_other_class',
              adapter.replaceAll('DerivedGarageKeyAdapter', 'OtherAdapter'),
              adapterPath,
            ),
            (
              'note_adapter_other_method',
              adapter.replaceAll(
                'Future<Object> wordsNoteKey(',
                'Future<Object> noteKey(',
              ),
              adapterPath,
            ),
            (
              'note_adapter_tear_off',
              adapter.replaceAll(
                noteCall,
                'return secret.derive.wordsNoteKey;',
              ),
              adapterPath,
            ),
          ]) {
            expect(
              keyReads(await inspect(name, source, policyPath: path)),
              contains(
                allOf(
                  contains('package:secrets/'),
                  endsWith('#SecretDerivation.wordsNoteKey'),
                ),
              ),
              reason: name,
            );
          }
          expect(
            await inspect(
              'note_adapter_flat',
              adapter.replaceAll(
                'secret.derive.wordsNoteKey(',
                'secret.wordsNoteKey(',
              ),
              policyPath: adapterPath,
            ),
            contains(
              allOf(
                contains('package:secrets/'),
                endsWith('#Secret.wordsNoteKey'),
              ),
            ),
          );
        },
      );

      test(
        'a static method or a getter of the right name is refused, for both keys (#335)',
        () async {
          for (final (name, member, call) in [
            (
              'garage_key',
              'garageKey',
              'secret.derive.garageKey(network: GarageKeySlot.mainnet, index: 0)',
            ),
            (
              'note_key',
              'wordsNoteKey',
              'secret.derive.wordsNoteKey(network: GarageKeySlot.mainnet)',
            ),
          ]) {
            for (final (shape, source) in [
              (
                'static',
                '''
import 'package:secrets/secrets.dart';
final class DerivedGarageKeyAdapter {
  static Object $member(Secret secret) => $call;
}
''',
              ),
              (
                'getter',
                '''
import 'package:secrets/secrets.dart';
final class DerivedGarageKeyAdapter {
  final Secret secret;
  DerivedGarageKeyAdapter(this.secret);
  Object get $member => $call;
}
''',
              ),
              (
                'instance',
                '''
import 'package:secrets/secrets.dart';
final class DerivedGarageKeyAdapter {
  final Secret secret;
  DerivedGarageKeyAdapter(this.secret);
  Object $member() => $call;
}
''',
              ),
            ]) {
              final violations = await inspect(
                'adapter_${name}_$shape',
                source,
                policyPath: adapterPath,
              );
              final refused = violations.where(
                (violation) =>
                    violation.contains('package:secrets/') &&
                    violation.endsWith('#SecretDerivation.$member'),
              );
              expect(
                refused,
                shape == 'instance' ? isEmpty : hasLength(1),
                reason: '$member as a $shape member',
              );
            }
          }
        },
      );

      test(
        'a file of the adapter with exactly one call passes the whole check, with none or two it fails',
        () async {
          for (final (name, source, fails) in [
            (
              'note_root_none',
              adapter.replaceAll(noteCall, 'return secret;'),
              true,
            ),
            ('note_root_one', adapter, false),
            (
              'note_root_two',
              adapter.replaceAll(
                noteCall,
                'await secret.derive.wordsNoteKey(network: GarageKeySlot.testnet);\n    $noteCall',
              ),
              true,
            ),
          ]) {
            final root = Directory('${fixture.path}/$name')..createSync();
            File('${root.path}/$adapterPath')
              ..createSync(recursive: true)
              ..writeAsStringSync(source);
            final violations = (await checkKeyMaterial(root.path)).violations;
            expect(
              violations,
              fails
                  ? [
                      '$adapterPath: DerivedGarageKeyAdapter.wordsNoteKey#not one call of secret.derive.wordsNoteKey of the allowed shape',
                    ]
                  : isEmpty,
              reason: name,
            );
          }
          // Each root resolves the vault again.
        },
        timeout: const Timeout(Duration(minutes: 3)),
      );
    });

    test(
      'the adapter is a final class, refused otherwise (review of #335, R8)',
      () async {
        const adapterPath =
            'lib/features/p2p_garage_key/derived_garage_key_adapter.dart';
        for (final (name, modifier, refused) in [
          ('adapter_final', 'final class', false),
          ('adapter_plain', 'class', true),
          ('adapter_base', 'base class', true),
          ('adapter_interface', 'interface class', true),
          ('adapter_sealed', 'sealed class', true),
        ]) {
          final violations = await inspect(name, '''
$modifier DerivedGarageKeyAdapter {}
''', policyPath: adapterPath);
          expect(
            violations.contains(
              '$adapterPath: DerivedGarageKeyAdapter#not a final class',
            ),
            refused,
            reason: name,
          );
        }
      },
    );

    group('the reader of the note key', () {
      const readerPath = 'features/p2p/lib/src/data/words_note_key_reader.dart';
      const read = 'WordsNoteKeys.fromNoteKey(material.bytes)';
      const reader =
          '''
import 'package:robosats/robosats.dart' show WordsNoteKeys;
import 'package:secrets/secrets.dart';
final class WordsNoteKeyReader {
  WordsNoteKeys keysOf(WordsNoteKeyMaterial material) => $read;
}
''';

      test('its one read is accepted in its file, class and method', () async {
        expect(
          keyReads(
            await inspect('note_reader', reader, policyPath: readerPath),
          ),
          isEmpty,
        );
      });

      test(
        'the same read in another file, class or method, or in another shape, is refused',
        () async {
          for (final (name, source, path) in [
            (
              'note_reader_elsewhere',
              reader,
              'features/p2p/lib/src/data/x.dart',
            ),
            (
              'note_reader_garage',
              reader,
              'features/p2p/lib/src/data/garage_key_repository_impl.dart',
            ),
            (
              'note_reader_other_class',
              reader.replaceAll('WordsNoteKeyReader', 'OtherReader'),
              readerPath,
            ),
            (
              'note_reader_other_method',
              reader.replaceAll('keysOf(', 'keys('),
              readerPath,
            ),
            (
              'note_reader_static',
              reader.replaceAll(
                '  WordsNoteKeys keysOf(',
                '  static WordsNoteKeys keysOf(',
              ),
              readerPath,
            ),
            (
              'note_reader_variable',
              reader.replaceAll(
                '=> $read;',
                '{ final bytes = material.bytes; return WordsNoteKeys.fromNoteKey(bytes); }',
              ),
              readerPath,
            ),
            (
              'note_reader_copy',
              reader.replaceAll(
                read,
                'WordsNoteKeys.fromNoteKey([...material.bytes])',
              ),
              readerPath,
            ),
            (
              'note_reader_pattern',
              reader.replaceAll(
                '=> $read;',
                '=> switch (material) { WordsNoteKeyMaterial(:final bytes) => WordsNoteKeys.fromNoteKey(bytes) };',
              ),
              readerPath,
            ),
          ]) {
            expect(
              keyReads(await inspect(name, source, policyPath: path)),
              contains(
                allOf(
                  contains('package:secrets/'),
                  endsWith('#WordsNoteKeyMaterial.bytes'),
                ),
              ),
              reason: name,
            );
          }
        },
      );

      test(
        'the keys must be those of package:robosats/src/words_note.dart exactly: a class of the same name elsewhere does not receive the bytes',
        () async {
          expect(
            isWordsNoteKeysLibrary('package:robosats/src/words_note.dart'),
            isTrue,
          );
          for (final uri in [
            'package:robosats/src/other.dart',
            'package:robosats/robosats.dart',
            'package:robosats/src/words_note.dart.bak',
            'package:p2p/src/words_note.dart',
          ]) {
            expect(isWordsNoteKeysLibrary(uri), isFalse, reason: uri);
          }
          // A homonym declared beside the reader: its constructor takes the bytes, refused.
          final homonym = reader
              .replaceAll(
                "import 'package:robosats/robosats.dart' show WordsNoteKeys;\n",
                '',
              )
              .replaceAll(
                'final class WordsNoteKeyReader {',
                'final class WordsNoteKeys {\n  WordsNoteKeys.fromNoteKey(List<int> bytes);\n}\nfinal class WordsNoteKeyReader {',
              );
          expect(
            keyReads(
              await inspect(
                'note_reader_homonym',
                homonym,
                policyPath: readerPath,
              ),
            ),
            contains(endsWith('#WordsNoteKeyMaterial.bytes')),
          );
        },
      );

      test('the reader is a final class, refused otherwise', () async {
        expect(
          await inspect(
            'note_reader_plain',
            reader.replaceAll('final class', 'class'),
            policyPath: readerPath,
          ),
          contains('$readerPath: WordsNoteKeyReader#not a final class'),
        );
      });

      test(
        'a file of the reader with exactly one read passes the whole check, with none or two it fails',
        () async {
          const domain =
              'features/p2p/lib/src/domain/words_note_key_source.dart';
          const port = 'features/p2p/lib/public/p2p_garage_key_port.dart';
          const full =
              '''
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart' show RobosatsNetwork, WordsNoteKeys;
import '../../public/p2p_garage_key_port.dart';
import '../domain/p2p_failure.dart';
import '../domain/words_note_key_source.dart';
final class WordsNoteKeyReader implements WordsNoteKeySource {
  final P2pGarageKeyPort _words;
  const WordsNoteKeyReader(this._words);
  @override
  Future<Result<WordsNoteKeys, P2pFailure>> keysOf(
    RobosatsNetwork network,
  ) async => switch (await _words.wordsNoteKey(network)) {
    Ok(value: final material) => Ok($read),
    Err() => const Err(P2pFailure()),
  };
}
''';
          for (final (name, source, fails) in [
            (
              'note_reader_root_none',
              full.replaceAll('Ok($read)', 'const Err(P2pFailure())'),
              true,
            ),
            ('note_reader_root_one', full, false),
            (
              'note_reader_root_two',
              full.replaceAll(
                'Ok($read)',
                'Ok(WordsNoteKeys.fromNoteKey(material.bytes) == $read ? $read : $read)',
              ),
              true,
            ),
          ]) {
            final root = Directory('${fixture.path}/$name')..createSync();
            File('${root.path}/$readerPath')
              ..createSync(recursive: true)
              ..writeAsStringSync(source);
            File('${root.path}/$domain')
              ..createSync(recursive: true)
              ..writeAsStringSync('''
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart' show RobosatsNetwork, WordsNoteKeys;
import 'p2p_failure.dart';
abstract interface class WordsNoteKeySource {
  Future<Result<WordsNoteKeys, P2pFailure>> keysOf(RobosatsNetwork network);
}
''');
            File(
              '${root.path}/features/p2p/lib/src/domain/p2p_failure.dart',
            ).writeAsStringSync('''
import 'package:primitives/primitives.dart';
class P2pFailure extends Failure {
  const P2pFailure();
}
''');
            File('${root.path}/$port')
              ..createSync(recursive: true)
              ..writeAsStringSync('''
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart' show RobosatsNetwork;
import 'package:secrets/secrets.dart' show WordsNoteKeyMaterial;
abstract interface class P2pGarageKeyPort {
  Future<Result<WordsNoteKeyMaterial, Failure>> wordsNoteKey(
    RobosatsNetwork network,
  );
}
''');
            final violations = (await checkKeyMaterial(root.path)).violations;
            final counted = violations.where(
              (violation) => violation.contains('not one read of'),
            );
            expect(counted, fails ? hasLength(1) : isEmpty, reason: name);
            if (!fails) {
              expect(
                violations.where(
                  (violation) =>
                      violation.contains('#WordsNoteKeyMaterial.bytes'),
                ),
                isEmpty,
                reason: name,
              );
            }
          }
        },
        timeout: const Timeout(Duration(minutes: 4)),
      );
    });
  });
}
