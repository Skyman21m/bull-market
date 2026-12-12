import 'dart:io';
import 'dart:typed_data';

import 'package:analyzer/dart/analysis/utilities.dart' show parseString;
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p/src/data/garage_key_book_repository_impl.dart';
import 'package:p2p/src/data/garage_key_repository_impl.dart';
import 'package:p2p/src/data/p2p_database.dart';
import 'package:primitives/primitives.dart';
import 'package:robosats/robosats.dart';
import 'package:secrets/secrets.dart' show Secrets;
import 'package:secrets/testing.dart';

import 'support/garage_words.dart';
import 'support/key_output.dart';

/// Where a Garage Key could leave the app as text: a print, the project logger, `stdout` or `dart:developer`.
///
/// The files that handle a key may not reach any of them: their imports and the names they use are read from the syntax tree.
/// What runs is then captured, prints and the logger's own file, while keys are created, imported, read, used and deleted: nothing captured may hold a key.
void main() {
  // Tests run with the package directory as working directory.
  final libraries = Directory('lib')
      .listSync(recursive: true)
      .whereType<File>()
      .where((file) => file.path.endsWith('.dart'))
      .where((file) => !file.path.contains('/generated/'))
      .toList();

  // Every file whose name speaks of a Garage Key or a robot: the repository, its interface, the use cases, the cubits and the screens of the Garage; « Store your garage key », whose copy hands the external key to the clipboard (#318); and the reader of the key of the note of the words (#81).
  final keyFiles = [
    for (final file in libraries)
      if (RegExp('garage|robot').hasMatch(file.path.split('/').last) ||
          file.path.contains('/garage/') ||
          file.path.endsWith('/store_token_dialog.dart') ||
          // What closes the robot panel's dialogs with it, kept among them since it moved out of `ui/garage/` (#404).
          file.path.endsWith('/closes_with_panel.dart') ||
          // The one reader of the key of the note of the words (#81).
          file.path.endsWith('/words_note_key_reader.dart'))
        file.path,
  ];

  group('the files that handle a key', () {
    test('are found', () {
      expect(
        keyFiles,
        containsAll([
          'lib/src/data/garage_key_repository_impl.dart',
          'lib/src/domain/repositories/garage_key_repository.dart',
          'lib/src/domain/usecases/import_garage_key_usecase.dart',
          'lib/src/domain/usecases/derive_first_robot_usecase.dart',
          'lib/src/domain/usecases/read_robot_standing_usecase.dart',
          'lib/src/domain/usecases/acknowledge_garage_key_history_usecase.dart',
          // The robot requests: they hold a robot, its token included, and the key pair of a first contact.
          'lib/src/domain/robot_request_limiter.dart',
          'lib/src/domain/robot_on_coordinator_face.dart',
          'lib/src/domain/usecases/fetch_robot_usecase.dart',
          'lib/src/domain/usecases/put_robot_on_coordinator_usecase.dart',
          'lib/src/domain/usecases/read_robot_on_coordinator_usecase.dart',
          'lib/src/domain/usecases/release_robot_usecase.dart',
          // The robot panel of the Garage: its cubit holds the Garage Key and derives each robot, token included, when it calls a use case.
          'lib/src/domain/robot_host.dart',
          'lib/src/domain/usecases/list_robot_hosts_usecase.dart',
          'lib/src/presentation/robot_coordinator_cubit.dart',
          'lib/src/presentation/robot_coordinator_state.dart',
          'lib/src/ui/garage/robot_coordinator_panel.dart',
          'lib/src/ui/garage/select_host_sheet.dart',
          'lib/src/ui/garage/send_robot_dialog.dart',
          // The acknowledgement of a key of unknown history, which the panel records through its cubit (#29, step 6).
          'lib/src/ui/garage/robot_history_dialog.dart',
          // What closes the dialogs and the sheet of the panel with it (security review of step 6).
          'lib/src/ui/widgets/closes_with_panel.dart',
          // « Back it up! » of « Store your garage key » (#318): the key read after the re-authentication, and copied.
          'lib/src/domain/usecases/trade/trade_garage_key_usecase.dart',
          'lib/src/ui/widgets/garage_key_backup.dart',
          'lib/src/ui/widgets/store_token_dialog.dart',
          'lib/src/data/words_note_key_reader.dart',
        ]),
      );
    });

    test('import nothing that prints or logs', () {
      final offenders = <String>[];
      for (final path in keyFiles) {
        for (final uri in _imports(File(path).readAsStringSync())) {
          if (_outputLibraries.any(uri.startsWith)) offenders.add('$path $uri');
        }
      }

      expect(offenders, isEmpty);
    });

    test('name nothing that prints or logs', () {
      final offenders = <String>[];
      for (final path in keyFiles) {
        for (final name in _outputNames(File(path).readAsStringSync())) {
          offenders.add('$path $name');
        }
      }

      expect(offenders, isEmpty);
    });

    test('the repository imports exactly what it needs', () {
      expect(
        _imports(
          File(
            'lib/src/data/garage_key_repository_impl.dart',
          ).readAsStringSync(),
        ),
        unorderedEquals([
          'package:primitives/primitives.dart',
          'package:robosats/robosats.dart',
          'package:secrets/secrets.dart',
          // The port of the keys of the words, the fingerprint of the external key, the keyring, the book of their indexes and the slot of a robot (#81).
          '../../public/p2p_garage_key_port.dart',
          '../domain/garage_key_fingerprint.dart',
          '../domain/garage_keyring.dart',
          '../domain/network_garage_key.dart',
          '../domain/p2p_failure.dart',
          '../domain/repositories/garage_key_book_repository.dart',
          '../domain/repositories/garage_key_repository.dart',
          '../domain/robot_binding.dart',
        ]),
      );
    });

    test('the checks see each way out', () {
      const probe = '''
import 'dart:io';
import 'dart:developer' as dev;
import 'package:bull_logger/bull_logger.dart';
import "package:logging/logging.dart";
import 'package:flutter/foundation.dart' show debugPrint;
void f(String key) {
  print(key);
  debugPrint(key);
  stdout.writeln(key);
  stderr.write(key);
  dev.log(key);
  log.fine(key);
  Logger('x').info(key);
}
''';

      expect(
        _imports(probe).where((uri) => _outputLibraries.any(uri.startsWith)),
        hasLength(5),
      );
      expect(_outputNames(probe).toSet(), {
        'print',
        'debugPrint',
        'stdout',
        'stderr',
        'log',
        'Logger',
      });
    });
  });

  test(
    'nothing printed or logged while the keys of the words are derived, activated, read and used, or a key imported, holds a key',
    () async {
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      FakeSecureStoragePlatform().install();
      final database = P2pDatabase.forTesting(NativeDatabase.memory());
      addTearDown(database.close);
      final repository = GarageKeyRepositoryImpl(
        Secrets(scratchDirectory: () async => '.').garageKeys(),
        TestWordsPort(),
        GarageKeyBookRepositoryImpl(database, clock: DateTime.now),
      );
      // Fixed test bytes, 0x01 to 0x20: not a key anyone uses.
      final fixedKey = switch (GarageKey.fromBytes(
        Uint8List.fromList(List<int>.generate(32, (i) => i + 1)),
      )) {
        Ok(:final value) => value,
        Err(:final failure) => throw StateError('$failure'),
      };
      T ok<T>(Result<T, Failure> result) => switch (result) {
        Ok(:final value) => value,
        Err(:final failure) => fail('expected a value, got $failure'),
      };

      final seen = <GarageKey>[];
      final output = await captureKeyOutput(() async {
        for (final network in RobosatsNetwork.values) {
          ok(await repository.keyring(network));
          seen.add(ok(await repository.read(network)).key);
          ok(await repository.activateNext(network, after: 0));
          seen.add(ok(await repository.forNewTrade(network)).key);
          ok(await repository.derived(network, 0));
          ok(await repository.exists(network));
          ok(await repository.firstUsableRobot(network));
        }
        ok(await repository.import(RobosatsNetwork.mainnet, fixedKey));
      });

      expect(seen, hasLength(4));
      expectNoKeyIn(output, [...seen, fixedKey]);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );
}

/// The libraries through which text can leave the app: the console, the project logger and the platform's own logs.
const _outputLibraries = [
  'dart:io',
  'dart:developer',
  'package:bull_logger/',
  'package:logging/',
  'package:flutter/foundation.dart',
];

/// The library each import, export and part directive of [source] names, read from the syntax tree.
List<String> _imports(String source) => [
  for (final directive in parseString(content: source).unit.directives)
    if (directive case UriBasedDirective(:final uri)) uri.stringValue ?? '?',
];

/// The names of [source] that print or log: `print`, `debugPrint`, `stdout`, `stderr`, the project's `log` and a `Logger`.
List<String> _outputNames(String source) {
  final names = <String>[];
  parseString(content: source).unit.accept(_NameVisitor(names));
  return names;
}

final class _NameVisitor extends RecursiveAstVisitor<void> {
  final List<String> names;

  _NameVisitor(this.names);

  static const _watched = {
    'print',
    'debugPrint',
    'debugPrintThrottled',
    'stdout',
    'stderr',
    'log',
    'Logger',
  };

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    if (_watched.contains(node.name)) names.add(node.name);
    super.visitSimpleIdentifier(node);
  }

  @override
  void visitNamedType(NamedType node) {
    if (_watched.contains(node.name.lexeme)) names.add(node.name.lexeme);
    super.visitNamedType(node);
  }
}
