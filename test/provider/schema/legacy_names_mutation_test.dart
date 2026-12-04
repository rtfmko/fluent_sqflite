// Adopting a 1.x database (names derived by the 1.x rule): the bookkeeping follows the renamed table and the indexes of
// the old name are replaced by the current ones, the app's own indexes stay.
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/sqlite_api.dart';

class Ticket2 extends FluentStorable {
  Ticket2({this.id, this.code = '', this.title = ''});

  final int? id;
  final String code;
  final String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'code': code, 'title': title};

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.primary(), FluentDbColumn.text('code', indexed: true), FluentDbColumn.text('title')];
}

class Ticket2Provider extends FluentProvider<Ticket2> {
  @override
  Ticket2 get modelSample => Ticket2();

  @override
  Ticket2 fromCacheJson(Map<String, dynamic> json) => Ticket2(id: json['id'] as int?, code: json['code'] as String, title: json['title'] as String);
}

/// Another provider of the same model that claims the 1.x table name "ticket_2" as its current one.
class ClaimingProvider extends Ticket2Provider {
  @override
  String get tableName => 'ticket_2';
}

Future<Set<String>> _names(DatabaseExecutor db, String type) async => {for (final r in await db.rawQuery('SELECT name FROM sqlite_master WHERE type = ?', [type])) r['name']! as String};

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  setUp(() => db = FluentTestDb(name: 'legacy_mut', persistent: true));
  tearDown(() async {
    FluentLog.reset();
    FluentDb.setupLogging(enabled: false);
    await db.close();
  });

  test('the first start after 1.x renames the table with its snapshot and history, replaces its column indexes, keeps the app indexes', () async {
    late Ticket2Provider old;
    await FluentUtils.withLegacyNames(() async {
      old = Ticket2Provider();
      await db.open([old]);
    });
    expect(old.tableName, 'ticket2', reason: 'the provider asks for the current name');
    expect(await _names(old.db, 'table'), contains('ticket_2'));
    await old.db.insert('ticket_2', {'code': 'a', 'title': 'first'});
    await old.db.insert('ticket_2', {'code': 'b', 'title': 'second'});
    await old.db.execute('CREATE INDEX idx_ticket_2_mine ON ticket_2 (title, code)');
    expect(await _names(old.db, 'index'), containsAll(['idx_ticket_2_code', 'idx_ticket_2_mine']));
    final int revision = (await old.db.query('__fluent_schema', where: 'table_name = ?', whereArgs: ['ticket_2'])).single['revision']! as int;

    final Ticket2Provider now = Ticket2Provider();
    await db.restart([now]);
    final Set<String> tables = await _names(now.db, 'table');
    expect(tables, contains('ticket2'));
    expect(tables, isNot(contains('ticket_2')));
    expect([for (final r in await now.db.query('ticket2', orderBy: 'id')) r['title']], ['first', 'second']);

    final List<Map<String, Object?>> snapshots = await now.db.query('__fluent_schema');
    expect(snapshots.map((r) => r['table_name']), ['ticket2'], reason: 'the snapshot follows the table: the old name has none left');
    expect(snapshots.single['revision'], greaterThanOrEqualTo(revision), reason: 'the snapshot continues, it does not start again');

    final Set<String> indexes = await _names(now.db, 'index');
    expect(indexes, contains('idx_ticket2_code'), reason: 'the library index under the current name');
    expect(indexes, isNot(contains('idx_ticket_2_code')), reason: 'the 1.x index of the old name is dropped, not kept twice');
    expect(indexes, contains('idx_ticket_2_mine'), reason: 'an index the app made, with another definition, stays');
    expect([for (final i in db.issues) if (i.kind == FluentIssueKind.legacyNameAdopted) i.subject], ['ticket_2']);
  });

  test('bookkeeping rows of other tables stay; those of the renamed table follow it; an app index that is shorter than the old prefix is left alone', () async {
    late Ticket2Provider old;
    await FluentUtils.withLegacyNames(() async {
      old = Ticket2Provider();
      await db.open([old]);
    });
    await old.db.execute('CREATE INDEX by_title ON ticket_2 (title)');
    for (final String table in ['__fluent_tombstones', '__fluent_sync_state', '__fluent_outbox']) {
      await old.db.execute('CREATE TABLE IF NOT EXISTS "$table" (tbl TEXT, note TEXT)');
      await old.db.insert(table, {'tbl': 'ticket_2', 'note': 'mine'});
      await old.db.insert(table, {'tbl': 'elsewhere', 'note': 'other'});
    }

    final Ticket2Provider now = Ticket2Provider();
    await db.restart([now]);
    for (final String table in ['__fluent_tombstones', '__fluent_sync_state', '__fluent_outbox']) {
      expect([for (final r in await now.db.query(table, orderBy: 'note')) '${r['tbl']}:${r['note']}'], ['ticket2:mine', 'elsewhere:other'], reason: table);
    }
    expect(await _names(now.db, 'index'), contains('by_title'));
  });

  test('a 1.x table name that another provider uses as its current name is not renamed away from it', () async {
    late Ticket2Provider old;
    await FluentUtils.withLegacyNames(() async {
      old = Ticket2Provider();
      await db.open([old]);
    });
    await old.db.insert('ticket_2', {'code': 'a', 'title': 'first'});

    final Ticket2Provider now = Ticket2Provider();
    final ClaimingProvider claimer = ClaimingProvider();
    await db.restart([now, claimer]);
    final Set<String> tables = await _names(now.db, 'table');
    expect(tables, containsAll(['ticket2', 'ticket_2']));
    expect(await now.db.query('ticket_2'), hasLength(1), reason: 'the table keeps its rows for the provider that names it');
    expect(await now.db.query('ticket2'), isEmpty);
    expect(db.issues.where((i) => i.kind == FluentIssueKind.legacyNameAdopted), isEmpty);
  });

  test('when the current table exists too, the 1.x table is not renamed: its rows and snapshot stay, a fallback issue explains', () async {
    late Ticket2Provider old;
    await FluentUtils.withLegacyNames(() async {
      old = Ticket2Provider();
      await db.open([old]);
    });
    await old.db.insert('ticket_2', {'code': 'a', 'title': 'first'});
    await old.db.execute('CREATE TABLE "ticket2" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "code" TEXT, "title" TEXT, "_fs_metadata" TEXT, "expiry_date" INTEGER)');

    final Ticket2Provider now = Ticket2Provider();
    await db.restart([now]);
    expect(await now.db.query('ticket_2'), hasLength(1));
    expect(await now.db.query('ticket2'), isEmpty);
    expect((await now.db.query('__fluent_schema')).map((r) => r['table_name']), contains('ticket_2'), reason: 'the snapshot of the table that was not renamed stays with it');
    expect(db.issues.where((i) => i.kind == FluentIssueKind.schemaFallback).map((i) => i.title), [contains('"ticket_2" (the 1.x name of "ticket2") was not renamed')]);
    expect(db.issues.where((i) => i.kind == FluentIssueKind.legacyNameAdopted), isEmpty);
  });
}
