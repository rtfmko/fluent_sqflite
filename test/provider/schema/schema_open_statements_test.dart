// What the first open of a database (and a reopen) asks SQLite for: the version once, the full-text meta table once
// per schema transaction (it was one CREATE + one read per table), nothing repeated per table that one look can answer.
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/relation_models.dart';
import '../../helpers/schema_models.dart';

void main() {
  setUpFluentTests();
  late FluentStatementCounter sql;
  late FluentTestDb db;

  List<FluentProvider<FluentStorable>> providers() => [ArticleProvider(), PersonProvider(), ProfileProvider(), CommentProvider(), TagProvider()];
  /// The unfiltered reads of [table] (`query: <table>`, no WHERE).
  int whole(String table) => sql.statements.where((s) => s == 'query: $table').length;

  int count(String part) => sql.statements.where((s) => s.contains(part)).length;

  setUp(() {
    sql = FluentStatementCounter.install();
    db = FluentTestDb(name: 'schema_open_statements', persistent: true);
  });
  tearDown(() async {
    sql.uninstall();
    await db.close();
  });

  test('first open of five tables: one version read, one full-text meta CREATE and read, no per-table meta reads', () async {
    await db.open(providers());
    await db.settle();
    expect(count('sqlite_version()'), lessThanOrEqualTo(1), reason: 'asked once per sqflite factory: 0 when an earlier start of the process asked');
    expect(count('CREATE TABLE IF NOT EXISTS "__fluent_fts"'), 1);
    expect(count('__fluent_fts WHERE tbl = ?'), 0);
    expect(whole('__fluent_fts'), 1);
    expect(sql.count, lessThan(110), reason: '${sql.count} statements (it was 115)');
  });

  test('a reopen of an unchanged schema reads the version, the tables, the snapshots and the full-text meta once', () async {
    await db.open(providers());
    await db.settle();
    sql.reset();
    await db.restart(providers());
    await db.settle();
    expect(count('sqlite_version()'), 0, reason: 'the first start asked');
    expect(whole('__fluent_schema'), 1);
    expect(whole('__fluent_fts'), 1);
    expect(count('CREATE TABLE'), 0);
  });

  group('the row-flag probes at a start', () {
    int probeQueries() => sql.statements.where((s) => s.contains('EXISTS (SELECT 1 FROM')).length;

    test('a reopen asks once for all the expiry and trash flags (six probes, one query), and no single probe is left', () async {
      await db.open(providers());
      await db.settle();
      sql.reset();
      await db.restart(providers());
      await db.settle();
      expect(probeQueries(), 1);
      expect(count('IS NOT NULL LIMIT 1'), 0);
    });

    test('the flags are the ones the single probes give: expiry only where a row has one, trash only where a row is trashed', () async {
      final List<FluentProvider<FluentStorable>> first = providers();
      await db.open(first);
      final TagProvider tags = first.whereType<TagProvider>().single;
      final CommentProvider comments = first.whereType<CommentProvider>().single;
      await tags.save(Tag(id: 1, label: 'short'));
      await tags.db.rawUpdate('UPDATE tags SET expiry_date = ?', [db.clock.now.millisecondsSinceEpoch + 100000]);
      await comments.save(Comment(id: 1, text: 'x'));
      await comments.db.rawUpdate('UPDATE comments SET deleted_at = ?', [db.clock.now.millisecondsSinceEpoch]);
      await db.settle();
      for (final int perQuery in [1, 4, 50]) {
        final int saved = FluentProviderInternals.rowFlagProbesPerQuery;
        FluentProviderInternals.rowFlagProbesPerQuery = perQuery;
        addTearDown(() => FluentProviderInternals.rowFlagProbesPerQuery = saved);
        sql.reset();
        await FluentProviderInternals.detectRowFlagsOf(tags.db, first);
        final List<(bool, bool)> combined = [for (final FluentProvider p in first) (p.mayExpire, p.mayHaveTrash)];
        final int queries = probeQueries();
        final List<(bool, bool)> single = [];
        for (final FluentProvider p in first) {
          await p.detectRowFlags(tags.db);
          single.add((p.mayExpire, p.mayHaveTrash));
        }
        expect(combined, single, reason: 'at $perQuery probe(s) per query');
        expect(queries, (6 / perQuery).ceil(), reason: 'six probes at $perQuery per query');
        expect(first.whereType<TagProvider>().single.mayExpire, isTrue);
        expect(first.whereType<CommentProvider>().single.mayHaveTrash, isTrue);
        expect(first.whereType<PersonProvider>().single.mayExpire, isFalse);
        FluentProviderInternals.rowFlagProbesPerQuery = saved;
      }
    });

    test('a probe that fails keeps the check of its table only (the combined query falls back to the single probes)', () async {
      final List<FluentProvider<FluentStorable>> first = providers();
      await db.open(first);
      final TagProvider tags = first.whereType<TagProvider>().single;
      await FluentProviderInternals.detectRowFlagsOf(tags.db, const []); // nothing to probe: no query, no error
      sql.reset();
      await FluentProviderInternals.detectRowFlagsOf(tags.db, const []);
      expect(probeQueries(), 0);
      await tags.db.execute('DROP TABLE tags');
      await FluentProviderInternals.detectRowFlagsOf(tags.db, first);
      expect(tags.mayExpire, isTrue, reason: 'a failed probe keeps the check');
      expect(first.whereType<PersonProvider>().single.mayExpire, isFalse, reason: 'the other tables are probed on their own');
    });
  });

  group('the expiry clean-up at a start', () {
    test('a reopen of an unchanged database without expiring rows writes nothing: no BEGIN, SAVEPOINT, DELETE or COMMIT', () async {
      await db.open(providers());
      await db.settle();
      sql.reset();
      await db.restart(providers());
      await db.settle();
      final List<String> writes = [for (final String s in sql.statements) if (RegExp(r'^(execute: (BEGIN|COMMIT)|batch:|delete:|insert:|update:)').hasMatch(s)) s];
      expect(writes, isEmpty, reason: '$writes');
    });

    test('the probes run before the clean-up', () async {
      await db.open(providers());
      await db.settle();
      sql.reset();
      await db.restart(providers());
      await db.settle();
      final int lastProbe = sql.statements.lastIndexWhere((s) => s.contains('"expiry_date" IS NOT NULL'));
      final int firstWrite = sql.statements.indexWhere((s) => s.startsWith('execute: BEGIN'));
      expect(lastProbe, isNonNegative);
      expect(firstWrite == -1 || firstWrite > lastProbe, isTrue, reason: '${sql.statements}');
    });

    test('a table with an expired row is cleaned at the start, the others are not touched', () async {
      final List<FluentProvider<FluentStorable>> first = providers();
      await db.open(first);
      final TagProvider tags = first.whereType<TagProvider>().single;
      await tags.save(Tag(id: 1, label: 'short'));
      await tags.db.rawUpdate('UPDATE tags SET expiry_date = ?', [db.clock.now.millisecondsSinceEpoch - 1000]); // as an old time to live
      tags.markRawWrite();
      await db.settle();
      sql.reset();
      await db.restart(providers());
      await db.settle();
      expect(sql.statements.where((s) => s == 'batch: delete "tags"'), hasLength(1), reason: sql.statements.join(' | '));
      expect(sql.statements.where((s) => s == 'batch: delete "people"'), isEmpty);
      expect(await FluentDb.count<Tag>(), 0);
    });
  });

  group('the trash purge after a start', () {
    test('a soft-delete table whose probe found no trashed rows is not purged: no BEGIN, DELETE, COMMIT at every start', () async {
      await db.open(providers());
      await db.settle();
      sql.reset();
      await db.restart(providers());
      await db.settle();
      expect(sql.statements.where((s) => s.startsWith('delete: ')), isEmpty, reason: '${sql.statements}');
    });

    test('a table with a trashed row is purged at the start (and the purge keeps the row inside the retention)', () async {
      final List<FluentProvider<FluentStorable>> first = providers();
      await db.open(first);
      final CommentProvider comments = first.whereType<CommentProvider>().single;
      await comments.save(Comment(id: 1, text: 'gone'));
      await comments.deleteById(1);
      await db.settle();
      sql.reset();
      await db.restart(providers());
      await db.settle();
      expect(sql.statements.where((s) => s.startsWith('delete: "comments"')), hasLength(1), reason: '${sql.statements}');
      expect(await FluentDb.trash<Comment>().count(), 1, reason: 'inside the 7 days of retention');
    });

    test('an explicit purgeTrash() does not skip: rows trashed by another executor are purged', () async {
      final List<FluentProvider<FluentStorable>> all = providers();
      await db.open(all);
      await db.settle();
      sql.reset();
      await all.whereType<CommentProvider>().single.purgeTrash();
      await db.settle();
      expect(sql.statements.where((s) => s.startsWith('delete: "comments"')), hasLength(1), reason: '${sql.statements}');
    });
  });

  group('a start that needs a sync reads the schema tables once for the fast start and the foreign-key probe', () {
    DynamicProvider shaped(List<FluentDbColumn> Function() columns) => DynamicProvider('shaped', columns);

    test('a new column: sqlite_master text, snapshots and full-text meta are read once before the lock and once under it', () async {
      await db.open([shaped(() => [FluentDbColumn.text('name')])]);
      await db.settle();
      sql.reset();
      await db.restart([shaped(() => [FluentDbColumn.text('name'), FluentDbColumn.text('extra')])]);
      await db.settle();
      expect(count('SELECT name, sql FROM sqlite_master'), 2, reason: 'one shared read (fast start and foreign-key probe) + the re-check under the lock');
      expect(whole('__fluent_schema'), lessThanOrEqualTo(3), reason: 'shared read, lock re-check, the pass that reads the snapshots it migrates from');
      expect(whole('__fluent_fts'), 3, reason: 'shared read, lock re-check, the meta the schema pass keeps for its tables');
    });

    test('foreign keys switched on since the last start: the probe still sees only that difference and checks the references', () async {
      final DynamicProvider first = shaped(() => [FluentDbColumn.text('name')]);
      await db.open([first], config: const FluentDbConfig(enableForeignKeys: false));
      await first.saveAll([first.row({'name': 'a'})]);
      await db.settle();
      sql.reset();
      await db.restart([shaped(() => [FluentDbColumn.text('name')])]);
      await db.settle();
      expect(count('PRAGMA foreign_key_check'), 1, reason: 'a start that only switched the setting checks the references once');
      expect(count('SELECT name, sql FROM sqlite_master'), 2);
    });

    test('an unchanged schema is still one read of each (nothing is synced, no lock)', () async {
      await db.open([shaped(() => [FluentDbColumn.text('name')])]);
      await db.settle();
      sql.reset();
      await db.restart([shaped(() => [FluentDbColumn.text('name')])]);
      await db.settle();
      expect(count('SELECT name, sql FROM sqlite_master'), 1);
      expect(whole('__fluent_schema'), 1);
      expect(whole('__fluent_fts'), 1);
      expect(count('BEGIN'), lessThanOrEqualTo(1), reason: 'no schema transaction');
    });
  });
}
