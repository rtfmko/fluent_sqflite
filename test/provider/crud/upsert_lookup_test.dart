// A long upsert looks the keys up first (one query per chunk) and updates only the rows that exist: a new row used to
// cost an UPDATE that touched nothing and then its INSERT. Counted with FluentStatementCounter.
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/schema_models.dart';

class Doc extends FluentStorable with FluentSoftDeletable {
  Doc({this.id, this.code = '', this.body = ''});
  final int? id;
  final String code;
  final String body;
  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.text('code', isUnique: true), FluentDbColumn.text('body')];
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'code': code, 'body': body};
}

class DocProvider extends FluentProvider<Doc> {
  @override
  String get tableName => 'docs';
  @override
  Doc get modelSample => Doc();
  @override
  Doc fromJson(Map<String, dynamic> json) => Doc(id: json['id'] as int?, code: json['code'] as String, body: json['body'] as String);
}

class Item extends FluentStorable {
  Item({this.id, this.title = ''});
  final int? id;
  final String title;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class ItemProvider extends FluentProvider<Item> with FluentSyncable<Item> {
  @override
  String get tableName => 'items';
  @override
  Item get modelSample => Item();
  @override
  Item fromJson(Map<String, dynamic> json) => Item(id: json['id'] as int?, title: json['title'] as String);
}

void main() {
  setUpFluentTests();
  late FluentStatementCounter sql;
  late FluentTestDb db;
  late DocProvider docs;

  setUp(() async {
    sql = FluentStatementCounter.install();
    db = FluentTestDb(name: 'upsert_lookup', persistent: true);
    docs = DocProvider();
    await db.open([docs]);
  });
  tearDown(() async {
    sql.uninstall();
    await db.close();
  });

  Future<int> updatesAndInserts(Future<Object?> Function() call) async {
    await db.settle();
    sql.reset();
    await call();
    await db.settle();
    return sql.statements.where((s) => s.startsWith('batch:') && s.contains('"docs"')).length; // not the stats tracker's own write
  }

  List<Doc> range(int from, int to, String body) => [for (int i = from; i <= to; i++) Doc(id: i, code: 'c$i', body: body)];

  test('new rows cost one statement each, not an UPDATE and an INSERT', () async {
    expect(await updatesAndInserts(() => docs.saveAll(range(1, 100, 'a'))), 100);
    expect(await docs.count(), 100);
  });

  test('existing rows cost one UPDATE each', () async {
    await docs.saveAll(range(1, 100, 'a'));
    expect(await updatesAndInserts(() => docs.saveAll(range(1, 100, 'b'))), 100);
    expect((await docs.find(where: FluentFilter.eq('body', 'b'))).length, 100);
  });

  test('a mix: existing rows are updated, new ones inserted, each once', () async {
    await docs.saveAll(range(1, 60, 'a'));
    expect(await updatesAndInserts(() => docs.saveAll(range(41, 100, 'b'))), 60);
    expect(await docs.count(), 100);
    expect((await docs.find(where: FluentFilter.eq('body', 'a'))).length, 40);
    expect((await docs.find(where: FluentFilter.eq('body', 'b'))).length, 60);
  });

  test('the limit: 31 rows still update first, 32 look the keys up', () async {
    expect(await updatesAndInserts(() => docs.saveAll(range(1, 31, 'a'))), 62, reason: 'an UPDATE that misses, then the INSERT');
    expect(await updatesAndInserts(() => docs.saveAll(range(101, 132, 'a'))), 32);
  });

  test('a row in the trash is brought back by its key, not inserted twice', () async {
    await docs.saveAll(range(1, 40, 'a'));
    await docs.deleteById(7);
    await docs.saveAll(range(1, 40, 'b'));
    expect(await docs.count(), 40);
    expect((await docs.findById(7))?.body, 'b');
  });

  test('duplicate keys in one call: the last one wins, one row is written', () async {
    final List<Doc> rows = [...range(1, 40, 'a'), Doc(id: 5, code: 'c5', body: 'last')];
    await docs.saveAll(rows);
    expect(await docs.count(), 40);
    expect((await docs.findById(5))!.body, 'last');
  });

  test('a UNIQUE clash on another column still fails loudly and rolls the whole call back', () async {
    await docs.saveAll(range(1, 40, 'a'));
    final List<Doc> rows = [...range(41, 80, 'x'), Doc(id: 99, code: 'c3', body: 'clash')];
    await expectLater(docs.saveAll(rows), throwsA(isA<FluentException>()));
    expect(await docs.count(), 40);
  });

  test('more keys than one lookup chunk (1 500) are all found', () async {
    await docs.saveAll(range(1, 1500, 'a'));
    await docs.saveAll(range(1, 1500, 'b'));
    expect(await docs.count(), 1500);
    expect((await docs.find(where: FluentFilter.eq('body', 'b'), limit: 5000)).length, 1500);
  });

  test('a sync pull of new rows writes each row once (it was an UPDATE that missed, then the INSERT)', () async {
    final ItemProvider items = ItemProvider();
    await db.restart([docs, items]);
    await db.settle();
    sql.reset();
    await items.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (_) async => FluentPullResult(items: [for (int i = 1; i <= 200; i++) Item(id: i, title: 't$i')]));
    await db.settle();
    expect(sql.statements.where((s) => s.startsWith('batch:')).length, 200, reason: '${sql.statements.length} statements');
    expect(await items.count(), 200);
  });

  test('the key lookup of a composite key is one flat clause: no parentheses nested per key (old SQLite parsers overflow at ~100 levels)', () async {
    final FluentDbColumn a = FluentDbColumn.integer('a').copyWith(isPrimaryKey: true);
    final FluentDbColumn b = FluentDbColumn.integer('b').copyWith(isPrimaryKey: true);
    final DynamicProvider pairs = DynamicProvider.spec('flat_pairs', TableSpec(columns: () => [a, b, FluentDbColumn.text('label')], keys: () => [a, b]));
    await db.restart([docs, pairs]);
    await db.settle();
    sql.reset();
    await pairs.saveAll([for (int i = 0; i < 600; i++) pairs.row({'a': i, 'b': i, 'label': '$i'})]);
    await db.settle();
    final List<String> lookups = sql.statements.where((s) => s.startsWith('query: "flat_pairs" WHERE')).toList();
    expect(lookups, isNotEmpty, reason: 'a composite upsert of 600 rows looks the keys up');
    for (final String s in lookups) {
      int depth = 0;
      int deepest = 0;
      for (final int c in s.codeUnits) {
        if (c == 0x28) deepest = depth + 1 > deepest ? depth + 1 : deepest;
        if (c == 0x28) depth++;
        if (c == 0x29) depth--;
      }
      expect(deepest, lessThanOrEqualTo(4), reason: 'parentheses nest $deepest deep');
    }
    expect(await pairs.count(), 600);
    await pairs.saveAll([for (int i = 0; i < 600; i++) pairs.row({'a': i, 'b': i, 'label': 'again'})]);
    expect(await pairs.count(), 600);
    expect((await pairs.findById(FluentKey({'a': 599, 'b': 599})))!['label'], 'again');
  });
}
