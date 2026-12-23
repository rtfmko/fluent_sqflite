// Fixes from the audit of dev.3 / dev.4 (KNOWN_BUGS 24): the analyzer's counters and raw SQL shapes are kept in the
// order of last use (a busy counter survives pruning, new shapes are still looked at past the cap), and the start's
// fallbacks for database settings keep every other field of the config.
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late DynamicProvider users;
  int now = 0;

  setUp(() async {
    now = 0;
    FluentAnalyzer.clock = () => now;
    db = FluentTestDb();
    users = DynamicProvider('users', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('email')]);
    await db.open([users]);
    FluentAnalyzer().reset();
    FluentLog.forgetIssues();
  });

  tearDown(() async {
    FluentAnalyzer.clock = null;
    await db.close();
  });

  group('call-pattern counters', () {
    test('a counter in use survives pruning; the ones idle the longest go', () {
      final FluentTask read = FluentTask(action: FluentDbAction.find, table: 'users', dbName: users.dbName);
      String key(int epoch) => 'poll|${read.fingerprint}#$epoch';
      FluentAnalyzer().onDispatch(read, 0); // the busy one, counted first
      for (int e = 1; e < 2000; e++) {
        FluentAnalyzer().onDispatch(read, e);
      }
      now = FluentAnalyzer.pollingGapMs + 1;
      FluentAnalyzer().onDispatch(read, 0); // used again: now the most recent
      for (int e = 2000; e < 2010; e++) {
        FluentAnalyzer().onDispatch(read, e); // past the cap: the idle half is dropped
      }
      expect(FluentAnalyzer().keepsBurst(key(0)), isTrue, reason: 'used last, kept');
      expect(FluentAnalyzer().keepsBurst(key(1)), isFalse, reason: 'idle the longest, dropped');
      expect(FluentAnalyzer().keepsBurst(key(2009)), isTrue);
    });
  });

  group('raw SQL shapes (sqlValues)', () {
    test('past the cap a new shape is still looked at; the count stays at the cap', () async {
      for (int i = 0; i < FluentAnalyzer.maxSqlShapes + 20; i++) {
        await users.find(where: FluentFilter("\"email\" = 'a' AND \"id\" <> $i"));
      }
      expect(FluentAnalyzer().sqlShapeCount, FluentAnalyzer.maxSqlShapes);
      await users.find(where: const FluentFilter("\"email\" = 'first user' AND \"id\" > -1"));
      await users.find(where: const FluentFilter("\"email\" = 'second user' AND \"id\" > -1"));
      expect([for (final FluentIssue i in db.issues) if (i.kind == FluentIssueKind.sqlValues) i], hasLength(1));
    });

    test('a shape in use is kept while others come and go', () async {
      await users.find(where: const FluentFilter("\"email\" = 'one value' AND \"id\" > -2"));
      for (int i = 0; i < FluentAnalyzer.maxSqlShapes - 1; i++) {
        await users.find(where: FluentFilter("\"email\" = 'a' AND \"id\" <> $i"));
      }
      await users.find(where: const FluentFilter("\"email\" = 'one value' AND \"id\" > -2")); // used again (same values)
      for (int i = 0; i < 10; i++) {
        await users.find(where: FluentFilter("\"email\" = 'b' AND \"id\" = $i"));
      }
      await users.find(where: const FluentFilter("\"email\" = 'other value' AND \"id\" > -2"));
      expect([for (final FluentIssue i in db.issues) if (i.kind == FluentIssueKind.sqlValues) i], hasLength(1), reason: 'the first value was remembered');
    });
  });

  group('database settings the start corrects', () {
    test('withLimits replaces the two limits and keeps every other field', () {
      final FluentDbConfig c = FluentDbConfig(
        enableForeignKeys: false,
        journalMode: FluentJournalMode.delete,
        synchronous: FluentSynchronous.full,
        cacheSize: FluentCacheSize.megaBytes(4),
        tempStoreInMemory: false,
        busyTimeout: const Duration(seconds: 1),
        readConnections: 2,
        trashRetention: const Duration(days: 3),
        indexReferences: false,
        autoRelations: false,
        fullText: FluentFullText.fts4,
        diagnostics: FluentDiagnostics.none,
        batchKeys: FluentBatchKeys.fromModels,
        bigValueBytes: 7,
        fullFileCheck: false,
      );
      final FluentDbConfig d = c.withLimits(busyTimeout: const Duration(seconds: 5), readConnections: 4);
      expect((d.busyTimeout, d.readConnections), (const Duration(seconds: 5), 4));
      expect(
        (d.enableForeignKeys, d.journalMode, d.synchronous, d.cacheSize, d.tempStoreInMemory, d.trashRetention, d.indexReferences, d.autoRelations, d.fullText, d.diagnostics, d.batchKeys, d.bigValueBytes, d.fullFileCheck),
        (c.enableForeignKeys, c.journalMode, c.synchronous, c.cacheSize, c.tempStoreInMemory, c.trashRetention, c.indexReferences, c.autoRelations, c.fullText, c.diagnostics, c.batchKeys, c.bigValueBytes, c.fullFileCheck),
      );
    });

    test('readConnections out of range: one warning with both numbers, the global config is fixed', () async {
      await db.close();
      db = FluentTestDb();
      await db.open([users = DynamicProvider('users', () => [FluentDbColumn.integer('id')])], fluentConfig: const FluentConfig(readConnections: -9, fullFileCheck: false));
      final List<FluentIssue> fixed = [for (final FluentIssue i in db.issues) if (i.kind == FluentIssueKind.configFallback && i.subject == 'readConnections') i];
      expect(fixed.single.title, contains('is -9'));
      expect(fixed.single.title, contains('so 0 is used'));
      expect(FluentEngine().config.readConnections, 0);
      expect(FluentEngine().config.fullFileCheck, isFalse, reason: 'the other settings are kept');
    });
  });
}
