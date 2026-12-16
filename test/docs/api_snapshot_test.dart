// The public API of the library against the checked-in snapshot (ROADMAP 0.2). After a wanted change regenerate it
// with (PowerShell):
//   $env:FLUENT_UPDATE_API=1; fvm flutter test test/docs/api_snapshot_test.dart; Remove-Item Env:FLUENT_UPDATE_API
@Timeout(Duration(minutes: 3))
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../helpers/api_surface.dart';

/// Every public entry file of the library and its snapshot.
const Map<String, String> _entries = {
  'lib/fluent_sqflite.dart': 'test/docs/api_snapshot.txt',
  'lib/accounts.dart': 'test/docs/api_snapshot_accounts.txt',
  'lib/diagnostics.dart': 'test/docs/api_snapshot_diagnostics.txt',
  'lib/schema.dart': 'test/docs/api_snapshot_schema.txt',
  'lib/sync.dart': 'test/docs/api_snapshot_sync.txt',
};

/// Public in signatures, but never named by apps: exported by no entry file.
const Set<String> _hidden = {'FluentValueKind', 'FluentUpdateOperation', 'FluentRedactedError'};

void main() {
  for (final MapEntry<String, String> entry in _entries.entries) {
    test('the public API of ${entry.key} matches ${entry.value}', () async {
      final String now = apiSurface(await loadLibrary(entry.key));
      final File file = File(entry.value);
      if (Platform.environment['FLUENT_UPDATE_API'] == '1') {
        file.writeAsStringSync(now);
        return;
      }
      expect(file.existsSync(), isTrue, reason: '${entry.value} is missing: run with FLUENT_UPDATE_API=1');
      final List<String> diff = apiDiff(file.readAsStringSync().replaceAll('\r\n', '\n'), now);
      expect(
        diff,
        isEmpty,
        reason: 'The public API changed. If that is wanted: update the snapshot (FLUENT_UPDATE_API=1 and run this test) '
            'and doc/ai/migrations.md (renames and removals).\n${diff.join('\n')}',
      );
    });
  }

  test('the entry files are every file of lib/, share no name and export no hidden one', () async {
    expect(
      Directory('lib').listSync().whereType<File>().where((f) => f.path.endsWith('.dart')).map((f) => f.path.replaceAll('\\', '/')).toSet(),
      _entries.keys.toSet(),
      reason: 'a new entry file needs a snapshot here',
    );
    final Map<String, String> from = {};
    for (final String path in _entries.keys) {
      for (final String name in exportedElements(await loadLibrary(path)).keys) {
        expect(_hidden, isNot(contains(name)), reason: '$path exports a hidden name');
        expect(from[name], isNull, reason: '$name is exported by ${from[name]} and $path');
        from[name] = path;
      }
    }
  });

  group('the snapshot notices', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('fluent_api_'));
    tearDown(() => dir.deleteSync(recursive: true));

    Future<String> surface(String source, {String name = 'a', String export = ''}) async {
      File('${dir.path}/$name.dart').writeAsStringSync(source);
      final File main = File('${dir.path}/${name}_public.dart')..writeAsStringSync("export '$name.dart' $export;\n");
      return apiSurface(await loadLibrary(main.path));
    }

    const String base = 'class Note { void save({int tries = 1}) {} int get id => 0; }\n';

    Future<List<String>> diff(String changed) async => apiDiff(await surface(base), await surface(changed, name: 'b'));

    test('nothing when nothing changed, also with another file name or order', () async {
      expect(await diff('class Note { int get id => 0; void save({int tries = 1}) {} }\n'), isEmpty);
    });

    test('an added member', () async {
      expect(await diff('class Note { void save({int tries = 1}) {} int get id => 0; void drop() {} }\n'), ['+ class Note:: void drop()']);
    });

    test('a removed member', () async {
      expect(await diff('class Note { void save({int tries = 1}) {} }\n'), ['- class Note:: int get id']);
    });

    test('a changed default, parameter and return type', () async {
      expect(await diff('class Note { void save({int tries = 2}) {} int get id => 0; }\n'), hasLength(2));
      expect(await diff('class Note { void save({int tries = 1, String? account}) {} int get id => 0; }\n'), hasLength(2));
      expect(await diff('class Note { void save({int tries = 1}) {} String get id => ""; }\n'), hasLength(2));
    });

    test('a new and a removed top-level name', () async {
      expect(await diff('${base}void sync() {}\n'), ['+ void sync()']);
      expect(apiDiff(await surface('${base}void sync() {}\n'), await surface(base, name: 'b')), ['- void sync()']);
    });

    test('hidden, private and @internal names are not part of it', () async {
      final String text = await surface('class Note { int _a = 0; void _b() {} }\nclass _C {}\nclass Hidden {}\n', export: 'hide Hidden');
      expect(text, contains('class Note'));
      expect(text, isNot(anyOf(contains('_a'), contains('_b'), contains('_C'), contains('Hidden'))));
    });
  });
}
