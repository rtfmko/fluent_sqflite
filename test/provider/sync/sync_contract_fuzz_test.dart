// The optional parts of the server contract under random conditions: another device writes and deletes rows, this one edits,
// deletes and restores them, answers get lost, the server forgets its deletions ("start over"), versions meet conflicts, and
// the process is killed at random moments of a sync (`captureCrashStates`: a copy of the files before each write). After every
// kill a healthy server is synced with. Checked: nothing waits, the device equals the server, the file is intact, no conflict
// was answered for a change of this very device, and with `mergeFields` no field of either side is lost.
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show getDatabasesPath;

import '../../helpers/faults.dart';
import '../../helpers/fuzz.dart';
import '../../helpers/guarantees.dart';
import 'row_version_models.dart';

void main() {
  setUpFluentTests();

  late FaultyDatabaseFactory faults;
  late Directory scratch;

  setUp(() async {
    faults = await FaultyDatabaseFactory.install();
    scratch = await Directory.systemTemp.createTemp('fluent_contract_fuzz_');
  });

  tearDown(() async {
    faults.heal();
    await FluentDb.close();
    faults.uninstall();
    try {
      await scratch.delete(recursive: true);
    } on FileSystemException {
      // Windows may still hold a file for a moment
    }
  });

  Future<void> run(int seed) async {
    final FluentFuzz f = FluentFuzz(seed);
    final bool fields = f.chance(0.4); // the device writes titles, the others notes; nobody deletes
    final FluentConflictPolicy<Doc> policy = fields
        ? const FluentConflictPolicy.mergeFields()
        : f.pick([
            const FluentConflictPolicy.keepLocal(),
            const FluentConflictPolicy.keepServer(),
            const FluentConflictPolicy.mergeFields(),
            FluentConflictPolicy.merge((l, r) async => Doc(id: l.id, title: l.title, note: r.note)),
          ]);
    final DocServer server = DocServer(knows: fields || f.chance(0.8), returnsUpdated: f.chance(0.6)); // some know nothing about versions
    final int? batchSize = f.chance(0.5) ? f.intIn(1, 4) : null;
    final int? most = f.chance(0.3) ? f.intIn(1, 3) : null; // more changes in one call are too large (413)
    final int pageSize = f.intIn(1, 5);
    const int ids = 8;
    final List<String> log = ['fields $fields, versions ${server.knows}, updated ${server.returnsUpdated}, batch $batchSize, most $most, page $pageSize'];
    String context() => 'seed $seed\n${log.join('\n')}';

    Future<Docs> open(String name) async {
      final Docs docs = Docs();
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(name), providerList: [docs])]);
      return docs;
    }

    final String name = 'contract_fuzz_$seed';
    Docs docs = await open(name);
    int calls = 0;
    double broken = 0;
    server.before = (_) async => f.chance(broken) ? throw const SocketException('offline') : null;
    server.after = (_) async => f.chance(broken) ? throw const SocketException('answer lost') : null;

    void others() {
      final int id = f.intIn(1, ids);
      if (!fields && f.chance(0.3)) {
        if (server.rows.containsKey(id)) server.remove(id);
        log.add('  they delete $id');
      } else if (fields) {
        if (server.rows[id] case final DocRow row) server.write(id, row.title, note: 'n${calls++}');
        log.add('  they write $id: ${server.rows[id]}');
      } else {
        server.write(id, 's${calls++}', note: f.chance(0.5) ? 'n$calls' : null);
        log.add('  they write $id: ${server.rows[id]}');
      }
    }

    final Map<int, String> mine = {};
    Future<void> edit() async {
      final int id = f.intIn(1, ids);
      final int kind = fields ? 0 : f.weighted({0: 6, 1: 2, 2: 2, 3: 1});
      final Doc? now = await docs.findById(id);
      if (kind == 0) {
        final String title = 'd${calls++}';
        if (fields && now == null) return;
        log.add('  save $id $title');
        await docs.save(Doc(id: id, title: title, note: now?.note));
        mine[id] = title;
      } else if (kind == 1) {
        log.add('  delete $id');
        await docs.deleteById(id);
      } else if (kind == 2) {
        log.add('  delete $id forever');
        now == null ? await docs.trash.deleteForeverById(id) : await docs.deleteById(id).then((_) => docs.trash.deleteForeverById(id));
      } else {
        log.add('  restore $id');
        await docs.trash.restoreById(id);
      }
    }

    Future<FluentSyncResult<Doc>> sync(Docs on, {FluentSyncStrategy strategy = FluentSyncStrategy.full}) => on.syncWithServer(
      strategy: strategy,
      onPush: (b) async {
        if (f.chance(broken / 2)) others();
        if (most != null && b.length > most) return FluentPushResult.failed(FluentSyncException('too large', statusCode: 413));
        final FluentPushResult<Doc> r;
        try {
          r = await server.push(b);
        } on SocketException catch (e) {
          log.add('  push [${server.calls.last}] -> ${e.message}');
          rethrow;
        }
        log.add('  push [${server.calls.last}] -> conflicts ${r.conflicts} gone ${r.deletedConflicts}');
        if (broken > 0 && f.chance(0.2)) await edit();
        return r;
      },
      onPull: (q) async {
        if (broken > 0 && f.chance(0.2)) await edit();
        if (f.chance(broken)) throw const SocketException('offline');
        final FluentPullResult<Doc> r = await server.changes(size: pageSize)(q);
        log.add('  pull ${q.since?.millisecondsSinceEpoch}@${q.cursor} -> ${r.isStartOver ? 'start over' : '${r.items} -${r.deletedKeys}'}');
        if (f.chance(broken)) throw const SocketException('answer lost');
        return r;
      },
      conflicts: policy,
      batchSize: batchSize,
    );

    /// A healthy server: after a few syncs both sides are the same.
    Future<void> settle(Docs on, String where) async {
      broken = 0;
      FluentSyncResult<Doc>? last;
      for (int i = 0; i < 4; i++) {
        last = await sync(on);
      }
      expect(last!.isSuccess, isTrue, reason: '$where: ${last.error}\n${context()}');
      expect((await on.pendingSyncBatch()).length, 0, reason: '$where: nothing waits\n${context()}');
      expect({for (final Doc d in await on.find()) d.id: '$d'}, {for (final int id in server.rows.keys) id: '${server.docOf(id)}'}, reason: '$where: the device equals the server\n${context()}');
      expect(server.spurious, isEmpty, reason: '$where: a conflict with ourselves\n${context()}');
      expect((await on.db.rawQuery('SELECT COUNT(*) AS n FROM docs WHERE sync_mark = -1')).single['n'], 0, reason: context());
      await expectIntegrity(on.db, reason: where);
    }

    for (int id = 1; id <= ids; id++) {
      if (fields || f.chance(0.7)) server.write(id, 's$id', note: 'n');
    }
    expect((await sync(docs)).isSuccess, isTrue, reason: context());

    for (int step = 0; step < 12; step++) {
      broken = f.pick(const [0.0, 0.0, 0.2, 0.4]);
      for (int i = f.intIn(0, 3); i > 0; i--) {
        others();
      }
      for (int i = f.intIn(0, 3); i > 0; i--) {
        await edit();
      }
      if (f.chance(0.2)) {
        server.forget();
        log.add('  the server forgets');
      }
      final FluentSyncResult<Doc> r = await sync(docs, strategy: f.pick(FluentSyncStrategy.values));
      log.add('$step: $r');
      if (f.chance(0.1)) {
        await FluentDb.close();
        docs = await open(name);
        log.add('  restart');
      }
    }

    // One more sync, killed anywhere.
    others();
    await edit();
    await edit();
    if (f.chance(0.5)) server.forget();
    broken = 0;
    final List<void Function()> servers = [];
    final List<Map<String, String>> states = await captureCrashStates(faults, scratch.path, () => sync(docs), at: (c) {
      final bool hit = c.isWrite || c.isCommit;
      if (hit) servers.add(server.snapshot());
      return hit;
    });
    servers.add(server.snapshot());
    log.add('killed from here on');
    await settle(docs, 'the run itself');
    if (fields) expect({for (final MapEntry<int, String> e in mine.entries) e.key: server.rows[e.key]!.title}, mine, reason: 'no title of the device is lost\n${context()}');
    await FluentDb.close();
    final int logged = log.length;
    for (final int k in {for (int i = 0; i < 4; i++) f.intIn(0, states.length - 1), states.length - 1}) {
      log.removeRange(logged, log.length);
      servers[k]();
      final Map<int, String?> notes = {for (final MapEntry<int, DocRow> e in server.rows.entries) e.key: e.value.note};
      final String copy = '${name}_$k';
      final String main = states[k].values.firstWhere((p) => p.contains(name));
      for (final String suffix in const ['', '-wal', '-journal']) {
        final File file = File('$main$suffix');
        if (file.existsSync()) await file.copy('${await getDatabasesPath()}/$copy.db$suffix');
      }
      final Docs copied = await open(copy);
      await settle(copied, 'kill #$k of ${states.length}');
      if (fields) {
        expect({for (final MapEntry<int, String> e in mine.entries) e.key: server.rows[e.key]!.title}, mine, reason: 'kill #$k: no title of the device is lost\n${context()}');
        expect({for (final MapEntry<int, DocRow> e in server.rows.entries) e.key: e.value.note}, notes, reason: 'kill #$k: no note of the others is lost\n${context()}');
      }
      await FluentDb.close();
    }
  }

  for (final int seed in fuzzSeeds(base: 940000)) {
    test('versions, conflicts and "start over" at random, killed at random (seed $seed)', () => run(seed));
  }
}
