// A text with an embedded NUL survives where the platform's sqflite cuts it (iOS): it is stored escaped and
// tells so itself, so every read path gives it back, also those that see the bare value (keys, references, groups).
@Timeout(Duration(seconds: 20))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common/sqflite_logger.dart';

import '../../helpers/schema_models.dart';

/// A row with a text key that is synced: deletions send the key, saves write it back into the model.
class _Doc extends FluentStorable {
  _Doc({required this.id, this.text = ''});

  final String id;
  final String text;

  @override
  FluentDbColumn get primaryKey => FluentDbColumn(name: 'id', type: FluentDbDataType.text, isPrimaryKey: true);

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'text': text};
}

class _Docs extends FluentProvider<_Doc> with FluentSyncable<_Doc> {
  @override
  String get tableName => 'nul_docs';

  @override
  _Doc get modelSample => _Doc(id: '');

  @override
  _Doc fromJson(Map<String, dynamic> json) => _Doc(id: json['id'] as String, text: json['text'] as String);
}

/// An owner with a text key and its children: the children store that key as their reference.
class _Owner extends FluentStorable with FluentRelations {
  _Owner({required this.id, this.parts});

  final String id;
  final List<_Part>? parts;

  @override
  FluentDbColumn get primaryKey => FluentDbColumn(name: 'id', type: FluentDbDataType.text, isPrimaryKey: true);

  @override
  Map<String, dynamic> buildJson() => {'id': id};

  @override
  List<FluentRelation> get relations => [FluentRelation.many<_Owner, _Part>('parts', (o) => o.parts)];
}

class _Part extends FluentStorable {
  _Part({this.id, required this.name});

  final int? id;
  final String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class _Owners extends FluentProvider<_Owner> {
  @override
  String get tableName => 'nul_owners';

  @override
  _Owner get modelSample => _Owner(id: '');

  @override
  _Owner fromJson(Map<String, dynamic> json) => _Owner(id: json['id'] as String, parts: (json['parts'] as List?)?.cast<_Part>());
}

class _Parts extends FluentProvider<_Part> {
  @override
  String get tableName => 'nul_parts';

  @override
  _Part get modelSample => _Part(name: '');

  @override
  _Part fromJson(Map<String, dynamic> json) => _Part(id: json['id'] as int?, name: json['name'] as String);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late DynamicProvider notes;

  setUp(() {
    FluentSqlSanitizer.nulCuts = null;
  });
  tearDown(() async {
    FluentSqlSanitizer.nulCuts = null;
    await db.close();
  });

  Future<void> open(String name) async {
    db = FluentTestDb(name: name);
    notes = DynamicProvider('${name}_notes', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('body')]);
    await db.open([notes]);
  }

  Future<Object?> stored(int id) async => (await notes.db.rawQuery('SELECT body FROM "${notes.tableName}" WHERE id = ?', [id])).single['body'];

  test('the default follows the platform (desktop: the text is stored as it is)', () async {
    await open('nul_default');
    await notes.save(notes.row({'id': 1, 'body': 'a\u0000b'}));
    expect(await stored(1), Platform.isIOS ? 'a\uE0000b\uE000\uE001' : 'a\u0000b');
    expect((await notes.findById(1))?.values['body'], 'a\u0000b');
    expect(FluentSqlSanitizer.nulCutsText, Platform.isIOS);
  });

  test('where the platform cuts at a NUL: the text is stored escaped and reads back whole, without a warning', () async {
    await open('nul_cut');
    FluentSqlSanitizer.nulCuts = true;
    // NUL first / last / only, several, and next to the escape character itself.
    const List<String> texts = ['a\u0000b', '\u0000abc', 'c\u0000', '\u0000', '\u0000\u0000', '\uE0000\u0000', 'x\uE000\u0000e\uE000e'];
    for (int i = 0; i < texts.length; i++) {
      await notes.save(notes.row({'id': i, 'body': texts[i]}));
    }
    for (int i = 0; i < texts.length; i++) {
      expect(await stored(i), isNot(contains('\u0000')), reason: 'nothing left to cut');
      expect((await notes.findById(i))?.values['body'], texts[i]);
      expect((await notes.find(where: FluentFilter.eq('body', texts[i]))).map((m) => m['id']), [i], reason: 'a filter is escaped like the value');
    }
    expect((await notes.find(where: FluentFilter.inList('body', const ['a\u0000b', 'c\u0000']))), hasLength(2));
    expect(await notes.pluck<String>('body', orderBy: 'id'), texts);
    expect([for (final Map<String, Object?> m in await notes.findMaps(orderBy: 'id')) m['body']], texts);
    expect(db.issues.where((i) => i.kind == FluentIssueKind.precisionLost), isEmpty);
  });

  test('a factory wrapped by the app: with FluentConfig.escapeNul the text is whole on iOS and macOS', () async {
    final DatabaseFactory own = databaseFactory;
    addTearDown(() {
      databaseFactory = own;
      FluentDb.configure(const FluentConfig());
    });
    // ignore: experimental_member_use (sqflite's own logging factory, what an app would use)
    databaseFactory = SqfliteDatabaseFactoryLogger(own, options: SqfliteLoggerOptions(log: (_) {}));
    await open('nul_wrapped');
    expect(FluentSqlSanitizer.nulCutsText, isFalse, reason: 'the library cannot see what is behind the wrapper');
    FluentDb.configure(const FluentConfig(escapeNul: true));
    await notes.save(notes.row({'id': 1, 'body': 'a\u0000b'}));
    expect(await stored(1), Platform.isIOS || Platform.isMacOS ? 'a\uE0000b\uE000\uE001' : 'a\u0000b');
    expect((await notes.findById(1))?.values['body'], 'a\u0000b');
    expect(await notes.find(where: FluentFilter.eq('body', 'a\u0000b')), hasLength(1));
  });

  test('texts without a NUL are stored unchanged and carry no metadata, the escape character included', () async {
    await open('nul_clean');
    FluentSqlSanitizer.nulCuts = true;
    const List<String?> texts = ['plain', '', null, 'a\uE0000b', '\uE000', '\uE001', '\uE000\uE001', 'a\uE000\uE001', 'a\uE000e'];
    for (int i = 0; i < texts.length; i++) {
      await notes.save(notes.row({'id': i, 'body': texts[i]}));
      expect(await stored(i), texts[i]);
      expect((await notes.findById(i))?.values['body'], texts[i]);
    }
    expect(await notes.db.rawQuery('SELECT _fs_metadata AS m FROM "${notes.tableName}" WHERE _fs_metadata IS NOT NULL'), isEmpty);
  });

  test('updates replace the escaped text', () async {
    await open('nul_update');
    FluentSqlSanitizer.nulCuts = true;
    await notes.save(notes.row({'id': 1, 'body': 'plain'}));
    await notes.updateById(1, {'body': 'a\u0000b'});
    expect((await notes.findById(1))?.values['body'], 'a\u0000b');
    await notes.updateWhere(FluentFilter.eq('id', 1), {'body': 'a\uE0000b'});
    expect((await notes.findById(1))?.values['body'], 'a\uE0000b', reason: 'a text without a NUL is never unescaped');
  });

  test('a text key with a NUL is found, updated and deleted by its whole value', () async {
    db = FluentTestDb(name: 'nul_key');
    notes = DynamicProvider('nul_key_notes', () => [FluentDbColumn.text('body')], key: () => FluentDbColumn(name: 'id', type: FluentDbDataType.text, isPrimaryKey: true));
    await db.open([notes]);
    FluentSqlSanitizer.nulCuts = true;
    await notes.save(notes.row({'id': 'k\u00001', 'body': 'one'}));
    await notes.save(notes.row({'id': 'k\u00002', 'body': 'two'}));
    await notes.save(notes.row({'id': 'k\u00001', 'body': 'again'}));
    expect(await notes.count(), 2);
    expect((await notes.findById('k\u00001'))?.values, containsPair('body', 'again'));
    expect((await notes.findById('k\u00001'))?.values['id'], 'k\u00001');
    await notes.deleteById('k\u00001');
    expect((await notes.find()).map((m) => m['id']), ['k\u00002']);
  });

  test('a key with a NUL stays itself in the model, in later saves and in pushed deletions', () async {
    db = FluentTestDb(name: 'nul_sync_key');
    final _Docs docs = _Docs();
    await db.open([docs]);
    FluentSqlSanitizer.nulCuts = true;
    const String key = 'k\u00001';
    final _Doc doc = _Doc(id: key, text: 'x\u0000y');
    await docs.save(doc);
    expect(doc.primaryKeyValue, key);
    await docs.save(doc);
    await docs.save(doc);
    expect((await docs.find()).map((d) => d.id), [key]);
    expect((await docs.findById(key))?.text, 'x\u0000y');

    final List<Object> pushed = [];
    final List<Object> deleted = [];
    Future<void> push() => docs.syncWithServer(
      strategy: FluentSyncStrategy.push,
      onPush: (batch) async {
        pushed.addAll(batch.changed.map((d) => d.id));
        deleted.addAll(batch.deletedKeys);
        return const FluentPushResult.accepted();
      },
    );
    await push();
    await docs.deleteById(key);
    await push();
    expect(pushed, [key]);
    expect(deleted, [key], reason: 'the server knows the key without the escape');

    await docs.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (_) async => FluentPullResult(items: [_Doc(id: key, text: 'from the server')]));
    await docs.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (_) async => const FluentPullResult(deletedKeys: [key]));
    expect(await docs.count(), 0);
  });

  test('a reference to a key with a NUL loads the children and reads back whole', () async {
    db = FluentTestDb(name: 'nul_reference');
    final _Owners owners = _Owners();
    final _Parts parts = _Parts();
    await db.open([owners, parts]);
    FluentSqlSanitizer.nulCuts = true;
    const String key = 'o\u00001';
    await owners.save(_Owner(id: key, parts: [_Part(name: 'a'), _Part(name: 'b')]));
    final _Owner owner = (await owners.findById(key))!;
    expect(owner.parts?.map((p) => p.name), ['a', 'b']);
    await owners.save(owner);
    expect(await parts.count(), 2);
    final Map<String, Object?> row = (await parts.findMaps()).first;
    expect(row.values, contains(key), reason: 'the reference column holds the key of the owner');
  });

  test('groups, several extremes, a renamed column and a default value read back whole', () async {
    db = FluentTestDb(name: 'nul_bare', persistent: true);
    DynamicProvider p = DynamicProvider('nul_bare', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('body'), FluentDbColumn.text('other')]);
    await db.open([p]);
    FluentSqlSanitizer.nulCuts = true;
    await p.saveAll([p.row({'id': 1, 'body': 'a\u0000b', 'other': 'y\u0000'}), p.row({'id': 2, 'body': 'a\u0000b', 'other': 'z'})]);
    expect(await p.aggregate(groupBy: ['body'], values: {'n': const FluentAggregate.count()}), [{'body': 'a\u0000b', 'n': 2}]);
    expect(await p.aggregate(values: {'a': const FluentAggregate.min('body'), 'b': const FluentAggregate.max('other')}), [{'a': 'a\u0000b', 'b': 'z'}]);

    p = DynamicProvider('nul_bare', () => [
      FluentDbColumn.integer('id'),
      FluentDbColumn(name: 'text', oldName: 'body', type: FluentDbDataType.text),
      FluentDbColumn.text('other'),
      FluentDbColumn(name: 'filled', type: FluentDbDataType.text, defaultValue: 'd\u0000e'),
    ]);
    await db.restart([p]);
    final Map<String, Object?> row = (await p.findMaps(orderBy: 'id')).first;
    expect(row['text'], 'a\u0000b');
    expect(row['filled'], 'd\u0000e');
  });
}
