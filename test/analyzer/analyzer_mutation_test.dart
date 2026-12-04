// Analyzer detectors found missing by mutation testing: schema review, the EXPLAIN statement, plan reading, LIKE.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/query_counter.dart';
import '../helpers/schema_models.dart';

/// A synced model whose key is [keyKind]: auto (int auto-increment), text, or auto with a `serverKey`.
class SyncRow extends FluentStorable {
  SyncRow({this.id, this.sid = ''});

  final Object? id;
  final String sid;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'sid': sid};
}

class SyncRowProvider extends FluentProvider<SyncRow> with FluentSyncable<SyncRow> {
  SyncRowProvider(this.table, this.keyKind);

  final String table;
  final String keyKind;

  @override
  String get tableName => table;

  @override
  SyncRow get modelSample => _Sample(keyKind);

  @override
  SyncRow fromCacheJson(Map<String, dynamic> json) => SyncRow(id: json['id'], sid: (json['sid'] as String?) ?? '');
}

class _Sample extends SyncRow {
  _Sample(this.keyKind);

  final String keyKind;

  @override
  FluentDbColumn get primaryKey => keyKind == 'text' ? FluentDbColumn(name: 'id', type: FluentDbDataType.text, isPrimaryKey: true) : super.primaryKey;

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.text('sid')];

  @override
  FluentTableConfig get tableConfig => keyKind == 'server' ? const FluentTableConfig(serverKey: ['sid']) : const FluentTableConfig();
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late QueryCounter counter;
  late DynamicProvider users;
  final List<FluentLogRecord> records = [];

  Future<void> open({List<FluentIndex> indexes = const [], FluentDiagnostics? diagnostics}) async {
    counter = await QueryCounter.install();
    db = FluentTestDb(name: 'analyzermut_${DateTime.now().microsecondsSinceEpoch}');
    users = DynamicProvider.spec(
      'users',
      TableSpec(columns: () => [FluentDbColumn.integer('id'), FluentDbColumn.text('email', isUnique: true), FluentDbColumn.text('status'), FluentDbColumn.integer('age'), FluentDbColumn.text('bio')], indexes: indexes),
    );
    await db.open([users], fluentConfig: diagnostics == null ? const FluentConfig() : FluentConfig(diagnostics: diagnostics));
    records.clear();
    FluentLog.reset();
    FluentAnalyzer().reset();
    FluentTableStatsTracker().forget();
    FluentDb.setupLogging(console: false, onRecord: records.add, level: FluentLogLevel.debug);
  }

  tearDown(() async {
    counter.uninstall();
    FluentAnalyzer.releaseMode = false;
    FluentAnalyzer.clock = null;
    FluentLog.reset();
    FluentDb.setupLogging(enabled: false);
    await db.close();
  });

  Iterable<FluentIssue> hintsOf(FluentIssueKind kind) => FluentLog.shownHints.where((h) => h.kind == kind);

  FluentTask task(String? where, {List<Object?>? args, FluentDbAction action = FluentDbAction.find, String? orderBy, int? limit}) => FluentTask(
    table: 'users',
    dbName: users.dbName,
    action: action,
    helper: TableHelper(where: where, whereArgs: args ?? List<Object?>.filled('?'.allMatches(where ?? '').length, 'x'), shape: where, orderBy: orderBy, limit: limit),
  );

  List<String> explains() => [for (final String s in counter.statements) if (s.contains('EXPLAIN QUERY PLAN')) s];

  group('schema review', () {
    Future<void> review(List<FluentIndex> indexes) async {
      await open(indexes: indexes);
      FluentLog.forgetIssues();
      FluentAnalyzer().onSchema(users);
    }

    test('an index that starts another index is redundant and the hint names the one that serves it', () async {
      await review(const [FluentIndex(['status']), FluentIndex(['status', 'age'])]);
      final FluentIssue hint = hintsOf(FluentIssueKind.redundantIndex).single;
      expect(hint.key, 'redundantIndex:${users.dbName}:users:status');
      expect(hint.details, contains('status, age'), reason: 'it says which index serves the same queries');
      expect(hint.details, isNot(contains('primary key')));
    });

    test('unique, partial and full-text indexes are never reported, nor is an index another one does not start with', () async {
      await review([
        const FluentIndex(['status'], unique: true),
        const FluentIndex(['status', 'age']),
        const FluentIndex(['status'], where: "status = 'new'"),
        const FluentIndex(['age'], where: 'age > 10'),
        const FluentIndex(['bio']),
        const FluentIndex(['status', 'bio']),
        const FluentIndex(['bio'], where: 'bio IS NOT NULL'),
      ]);
      expect(hintsOf(FluentIssueKind.redundantIndex), isEmpty, reason: FluentLog.shownHints.map((h) => h.key).join(', '));
    });

    test('a full-text index on a column another index starts with is not redundant', () async {
      await review(const [FluentIndex.fullText(['bio']), FluentIndex(['bio', 'age'])]);
      expect(hintsOf(FluentIssueKind.redundantIndex).where((h) => h.subject == 'bio'), isEmpty);
    });
  });

  group('synced tables with local keys', () {
    Future<Iterable<FluentIssue>> hintFor(String keyKind) async {
      db = FluentTestDb(name: 'analyzersync_${DateTime.now().microsecondsSinceEpoch}');
      counter = await QueryCounter.install();
      final SyncRowProvider p = SyncRowProvider('sync_rows_$keyKind', keyKind);
      users = DynamicProvider('users', () => [FluentDbColumn.integer('id')]);
      await db.open([p, users]);
      FluentLog.forgetIssues();
      FluentAnalyzer().onSchema(p);
      return hintsOf(FluentIssueKind.syncKey).toList();
    }

    test('a key made on the device (text) is not', () async {
      expect(await hintFor('text'), isEmpty);
    });

    test('a table matched with the server by its own key is not', () async {
      expect(await hintFor('server'), isEmpty);
    });
  });

  group('the query plan statement', () {
    setUp(open);

    test('a count is explained as a count, with the filter, the order and the limit of the read', () async {
      await FluentAnalyzer().explain(task('"status" = ?', action: FluentDbAction.count), users, '~500 ms');
      expect(explains().single, contains('SELECT COUNT(*) FROM "users" WHERE "status" = ?'));

      counter.reset();
      await FluentAnalyzer().explain(task('"age" > ?', orderBy: 'age', limit: 7), users, '~500 ms');
      final String sql = explains().single;
      expect(sql, contains('SELECT * FROM "users" WHERE "age" > ?'));
      expect(sql, contains('ORDER BY age'));
      expect(sql, contains('LIMIT 7'));
    });

    test('a read that filters no known column is not explained and gets no hint', () async {
      await FluentAnalyzer().explain(task('"nothing_here" = ?'), users, '~500 ms');
      expect(explains(), isEmpty);
      expect(FluentLog.shownHints, isEmpty);
    });

    test('a read ordered by the key alone needs no index: SQLite does not sort', () async {
      await FluentAnalyzer().explain(task(null, orderBy: 'id'), users, '~500 ms');
      expect(explains(), hasLength(1));
      expect(hintsOf(FluentIssueKind.missingIndex), isEmpty);
    });
  });

  group('without a plan (release builds)', () {
    test('a filter on a unique column needs no index, any other filtered column does', () async {
      await open(diagnostics: const FluentDiagnostics(hintsInRelease: true));
      FluentAnalyzer.releaseMode = true;
      await FluentAnalyzer().explain(task('"email" = ?'), users, '~500 ms');
      expect(hintsOf(FluentIssueKind.missingIndex), isEmpty, reason: 'the unique column has an index of its own');
      await FluentAnalyzer().explain(task('"status" = ?'), users, '~500 ms');
      expect(hintsOf(FluentIssueKind.missingIndex).single.key, endsWith(':users:status'));
    });
  });

  group('LIKE with fewer arguments than placeholders', () {
    test('is judged without failing', () async {
      await open();
      final FluentTask t = task('"bio" LIKE ?', args: const []);
      for (int i = 0; i < 4; i++) {
        FluentTableStatsTracker().record(t, 90);
      }
      FluentAnalyzer().onFinish(t, users, 90, const []);
      expect(hintsOf(FluentIssueKind.like), isEmpty);
    });
  });
}
