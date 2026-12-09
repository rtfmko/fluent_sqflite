// Fixes from the audit of the dev.3 / dev.4 engine (KNOWN_BUGS 4, 21, 22): a committed-only read never shares a run
// with a regular one, long list conditions build their fingerprint once, a call of a write group is logged once
// (by the engine once the group committed), and calls queued while a pause drains still run in order after the resume.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late DynamicProvider users;
  final List<FluentLogRecord> logs = [];

  setUp(() async {
    logs.clear();
    db = FluentTestDb(name: 'dev34_engine_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
    users = DynamicProvider('users', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('name')]);
    await db.open([users]);
    FluentDb.setupLogging(onRecord: logs.add, level: FluentLogLevel.debug, console: false, enabled: true);
  });

  tearDown(() async {
    FluentDb.setupLogging(onRecord: (_) {}, enabled: false);
    await db.close();
  });

  DynamicModel u(int id, String name) => users.row({'id': id, 'name': name});

  List<FluentLogRecord> warnings(String text) => [for (final FluentLogRecord r in logs) if (r.level.index >= FluentLogLevel.warning.index && r.message.contains(text)) r];

  group('read collapsing (4)', () {
    Future<Object?> count({required bool committedOnly}) => FluentDbInternals.executeTask<DynamicModel, Object?>(
      provider: users,
      task: FluentTask(action: FluentDbAction.count, table: 'users', dbName: users.dbName, committedOnly: committedOnly),
    );

    test('an identical regular read joins a read in flight; a committed-only one never does', () async {
      await users.saveAll([u(1, 'a'), u(2, 'b')]);
      final int before = FluentEngine().stats.collapsedReads;
      final List<Object?> same = await Future.wait([count(committedOnly: false), count(committedOnly: false)]);
      expect(same, [2, 2]);
      expect(FluentEngine().stats.collapsedReads - before, 1, reason: 'control: two regular reads share one run');
      final int mixed = FluentEngine().stats.collapsedReads;
      final List<Object?> both = await Future.wait([count(committedOnly: false), count(committedOnly: true), count(committedOnly: true)]);
      expect(both, [2, 2, 2]);
      expect(FluentEngine().stats.collapsedReads - mixed, 1, reason: 'the two committed-only reads share a run, the regular one runs apart');
    });
  });

  group('fingerprints of long lists (21)', () {
    test('built once per condition, equal for equal lists', () {
      final FluentKeyCondition ids = FluentKeyCondition([for (int i = 0; i < 5000; i++) i]);
      expect(identical(ids.fingerprint, ids.fingerprint), isTrue);
      expect(ids.fingerprint, FluentKeyCondition([for (int i = 0; i < 5000; i++) i]).fingerprint);
      expect(ids.fingerprint == FluentKeyCondition([for (int i = 1; i <= 5000; i++) i]).fingerprint, isFalse);
      final FluentListCondition list = FluentListCondition('name', [for (int i = 0; i < 5000; i++) 'n$i']);
      expect(identical(list.fingerprint, list.fingerprint), isTrue);
      expect(list.fingerprint == FluentListCondition('name', [for (int i = 0; i < 5000; i++) 'n$i'], negated: true).fingerprint, isFalse);
    });
  });

  group('write groups log a failed call once (22)', () {
    test('the group commits: the failing call is logged once, the other one is written', () async {
      await users.db.execute("CREATE TRIGGER refuse BEFORE UPDATE ON users WHEN NEW.name = 'bad' BEGIN SELECT RAISE(ABORT, 'refused'); END");
      await users.save(u(1, 'a'));
      final Future<Object?> save = users.save(u(2, 'b'));
      final Future<int> update = users.updateWhere(FluentFilter.eq('id', 1), {'name': 'bad'});
      await save;
      await expectLater(update, throwsA(isA<FluentException>()));
      expect(warnings('Update on "users" failed'), hasLength(1), reason: logs.map((r) => r.message).join('\n'));
      expect(await users.count(), 2);
    });
  });

  group('calls queued while a pause drains (21)', () {
    test('2 000 reads queued during the drain all run after the resume, in order with the writes', () async {
      await users.saveAll([for (int i = 1; i <= 10; i++) u(i, 'n')]);
      final Completer<void> release = Completer<void>();
      final Completer<void> started = Completer<void>();
      final Future<void> tx = FluentDb.transaction(() async {
        started.complete();
        await release.future;
        await users.save(u(11, 'in tx'));
      });
      await started.future;
      final Future<void> pause = FluentEngine().pauseQueue(dbName: users.dbName);
      final List<Future<int>> reads = [for (int i = 0; i < 2000; i++) users.count()];
      final Future<Object?> write = users.save(u(12, 'after'));
      final Future<int> last = users.count();
      release.complete();
      await tx;
      await pause.timeout(const Duration(seconds: 10));
      FluentEngine().resumeQueue(dbName: users.dbName);
      final List<int> counts = await Future.wait(reads).timeout(const Duration(seconds: 10));
      expect(counts.toSet(), {11}, reason: 'queued after the transaction, before the write');
      await write;
      expect(await last, 12);
    });
  });
}
