// Maintenance (orphan clean-up, start-up clean-up, trash purge) behaviour found missing by mutation testing.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/faults.dart';
import '../helpers/relation_models.dart';

void main() {
  setUpFluentTests();

  int counter = 0;
  String name(String base) => 'mm_${base}_${counter++}';
  final FluentTestClock clock = FluentTestClock();

  setUp(() async {
    await FluentTestDb.closeCurrent();
    await FluentDb.close();
    FluentDbInternals.reset();
    FluentLog.forgetIssues();
  });

  tearDown(() async {
    clock.reset();
    await FluentDb.close();
    FluentDbInternals.reset();
    FluentLog.reset();
  });

  Future<void> orphan(PersonProvider people) async {
    final List<String> fk = [for (final Map<String, Object?> r in await people.db.rawQuery("PRAGMA foreign_key_list('people')")) r['from']! as String];
    await people.db.execute('INSERT INTO people (name, ${fk.first.quotedIdentifier}) VALUES (?, ?)', ['orphan', 12345]);
  }

  group('cleanOrphans', () {
    for (final bool inTransaction in [false, true]) {
      test('only the tables it changed publish an event${inTransaction ? ' (inside a transaction, after it)' : ''}', () async {
        final FluentTestDb db = FluentTestDb(name: name('orphans'), persistent: true);
        final PersonProvider people = PersonProvider();
        await db.open([people, ProfileProvider(), TagProvider()], config: const FluentDbConfig(enableForeignKeys: false));
        await orphan(people);
        final List<FluentChangeEvent<dynamic>> events = [];
        final StreamSubscription<FluentChangeEvent<dynamic>> sub = FluentEngine().changeStream.listen(events.add);
        if (inTransaction) {
          await FluentDb.transaction(() async {
            await FluentDb.cleanOrphans();
            expect(events, isEmpty, reason: 'nothing is announced before the commit');
          });
        } else {
          await FluentDb.cleanOrphans();
        }
        await db.settle();
        await sub.cancel();
        expect(events.where((e) => e.table == 'people' && e.kind == FluentChangeKind.update), isNotEmpty);
        expect(events.where((e) => e.table != 'people'), isEmpty, reason: 'tables nothing was deleted from stay quiet');
        expect(await people.db.rawQuery('SELECT * FROM people WHERE name = ? AND manager_id IS NOT NULL', ['orphan']), isEmpty, reason: 'the dangling reference was cleared');
        await db.close();
      });
    }

    test('inside a transaction it joins the transaction instead of being skipped', () async {
      final FluentTestDb db = FluentTestDb(name: name('orphans_tx'), persistent: true);
      final PersonProvider people = PersonProvider();
      await db.open([people, ProfileProvider()], config: const FluentDbConfig(enableForeignKeys: false));
      await orphan(people);
      await FluentDb.transaction(() => FluentDb.cleanOrphans());
      await db.settle();
      expect(db.issues.where((i) => i.kind == FluentIssueKind.ignoredCall), isEmpty);
      expect(await people.db.rawQuery('SELECT * FROM people WHERE name = ? AND manager_id IS NOT NULL', ['orphan']), isEmpty, reason: 'the dangling reference was cleared');
      await db.close();
    });
  });

  group('start-up maintenance', () {
    test('a clean-up that fails as a whole is reported as maintenanceFailed and the database still opens', () async {
      final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
      final FluentTestDb db = FluentTestDb(name: name('startup'), persistent: true);
      try {
        final PersonProvider people = PersonProvider();
        // The third commit of a new database is the one of the maintenance transaction (the owner mark and the schema sync
        // come first; the file's version is stamped without a transaction since dev.8, see _stampVersion).
        faults.failNth(2, where: (c) => c.isCommit);
        await db.open([people, ProfileProvider()], config: const FluentDbConfig(enableForeignKeys: false));
        expect(faults.injected, hasLength(1));
        expect(db.issues.where((i) => i.kind == FluentIssueKind.maintenanceFailed), hasLength(1));
        expect(FluentDb.isOpen(), isTrue);
        faults.heal();
        await people.save(Person(name: 'works'));
        expect(await people.count(), 1);
      } finally {
        faults.heal();
        await db.close();
        faults.uninstall();
      }
    });
  });

  group('trash purge', () {
    test('it purges every writable database, also next to a read-only one, and leaves the read-only file alone', () async {
      final String roName = name('ro');
      final String rwName = name('rw');
      final String memName = name('mem');
      // Seed the files: one trashed comment each, deleted at "now".
      final CommentProvider seedRo = CommentProvider();
      final CommentProvider seedRw = CommentProvider();
      await FluentDb.init([
        FluentGroup(dbKey: FluentDbKey(roName), providerList: [seedRo]),
        FluentGroup(dbKey: FluentDbKey(rwName), providerList: [seedRw]),
      ], config: const FluentConfig(trashRetention: Duration(days: 1), trashPurgeInterval: Duration(hours: 6), optimizeInterval: null));
      for (final CommentProvider p in [seedRo, seedRw]) {
        final FluentSaveResult saved = await p.save(Comment(text: 'x'));
        expect(saved, isNotNull);
        await p.deleteById((await p.withTrash.find()).single.id);
      }
      await FluentDb.close();
      FluentDbInternals.reset();

      clock.advance(const Duration(days: 3));
      final List<FluentLogRecord> records = [];
      FluentLog.configure(enabled: true, level: FluentLogLevel.warning, onRecord: records.add, console: false);
      final CommentProvider ro = CommentProvider();
      final CommentProvider rw = CommentProvider();
      final CommentProvider mem = CommentProvider();
      await FluentDb.init([
        FluentGroup(dbKey: FluentDbKey(roName), providerList: [ro], readOnly: true),
        FluentGroup(dbKey: FluentDbKey(rwName), providerList: [rw]),
        // An in-memory "read-only" group is opened writable (a warning is reported): it is purged like any other.
        FluentGroup(dbKey: FluentDbKey(memName), providerList: [mem], inMemory: true, readOnly: true),
      ], config: const FluentConfig(trashRetention: Duration(days: 1), trashPurgeInterval: Duration(hours: 6), optimizeInterval: null));
      await mem.save(Comment(text: 'memory'));
      await mem.deleteById((await mem.find()).single.id);
      records.clear();
      clock.advance(const Duration(days: 3));
      for (int i = 0; i < 50 && (await rw.withTrash.count() != 0 || await mem.withTrash.count() != 0); i++) {
        await pumpEventQueue();
        await FluentEngine().whenIdle(const Duration(seconds: 5));
      }
      expect(await rw.withTrash.count(), 0, reason: 'a writable database is purged although another one is read-only');
      expect(await mem.withTrash.count(), 0, reason: 'an in-memory database is purged although it was declared read-only');
      expect(await ro.withTrash.count(), 1, reason: 'the prebuilt file is not the library\'s data');
      expect(records.where((r) => r.level.index >= FluentLogLevel.warning.index), isEmpty, reason: 'no write was tried on the read-only file: ${records.map((r) => r.message)}');
    });
  });
}
