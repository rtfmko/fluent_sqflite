// FluentTableConfig.serverVersion and FluentPushResult.accepted(conflicts:): a push says which version a change was made from,
// the server refuses to overwrite a newer one, the conflict policy decides and what is left is sent again. All of it optional.
@Timeout(Duration(seconds: 60))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/query_counter.dart';
import 'row_version_models.dart';
import 'sync_todo_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late Docs docs;
  late DocServer server;

  setUp(() async {
    db = FluentTestDb(persistent: true);
    docs = Docs();
    server = DocServer()
      ..write(1, 'a')
      ..write(2, 'b')
      ..write(3, 'c');
    await db.open([docs, TodoProvider()]);
  });
  tearDown(() => db.close());

  Future<FluentSyncResult<Doc>> sync({
    FluentSyncStrategy strategy = FluentSyncStrategy.push,
    FluentConflictPolicy<Doc> conflicts = const FluentConflictPolicy.keepLocal(),
    FluentRemoteDeleteBehavior remoteDeletes = FluentRemoteDeleteBehavior.auto,
    int? batchSize,
  }) => docs.syncWithServer(strategy: strategy, onPush: server.push, onPull: server.pull, conflicts: conflicts, remoteDeletes: remoteDeletes, batchSize: batchSize);

  Future<FluentSyncResult<Doc>> pull({FluentConflictPolicy<Doc> conflicts = const FluentConflictPolicy.keepLocal()}) => sync(strategy: FluentSyncStrategy.pull, conflicts: conflicts);

  Future<List<String>> rows() async => [for (final Doc d in await docs.find(orderBy: 'id')) '$d'];
  Future<String> row(int id) async => '${await docs.withTrash.findById(id)}';
  Future<int> waiting() async => (await docs.pendingSyncBatch()).length;
  Future<void> edit(int id, {String? title, String? note}) async {
    final Doc now = (await docs.findById(id))!;
    await docs.save(Doc(id: id, title: title ?? now.title, note: note ?? now.note, rev: now.rev));
  }

  void ok(FluentSyncResult<Doc> r) => expect(r.isSuccess, isTrue, reason: '${r.error}');

  group('the version', () {
    test('comes with the server rows; a save never changes it; a push carries it and brings the next one', () async {
      ok(await pull());
      await docs.save(Doc(id: 1, title: 'mine')); // a model without it
      await docs.save(Doc(id: 2, title: 'other', rev: 99));
      await docs.save(Doc(id: 9, title: 'new'));
      expect(await rows(), ['1:mine/null@1', '2:other/null@1', '3:c/null@1', '9:new/null@null']);
      ok(await sync());
      expect(server.calls, ['1:mine@1 2:other@1 9:new@null']);
      expect(server.conflictsAnswered, 0);
      expect(await rows(), ['1:mine/null@2', '2:other/null@2', '3:c/null@1', '9:new/null@1']);
      expect(await waiting(), 0);
    });

    test('patch, updateWhere, the trash and restore keep it; an explicit update may set it', () async {
      ok(await pull());
      await docs.updateWhere(FluentFilter.eq('id', 1), {'title': 'x'});
      await docs.deleteById(2);
      expect(await row(2), '2:b/null@1');
      await docs.trash.restoreById(2);
      await docs.updateWhere(FluentFilter.eq('id', 3), {'rev': 7});
      expect(await rows(), ['1:x/null@1', '2:b/null@1', '3:c/null@7']);
    });

    test('a deletion carries the version of the row, in and past the trash', () async {
      ok(await pull());
      await docs.deleteById(1);
      await docs.trash.deleteForeverById(2);
      ok(await sync());
      expect(server.calls, ['~1@1 -2@1']);
      expect(server.rows.keys, [3]);
      expect(await waiting(), 0);
    });

    test('deleted for good and created again before a push: still a change of the version that was there', () async {
      ok(await pull());
      await docs.trash.deleteForeverById(1);
      await docs.save(Doc(id: 1, title: 'again'));
      expect(await row(1), '1:again/null@1');
      ok(await sync());
      expect(server.calls, ['1:again@1']);
      expect(server.conflictsAnswered, 0);
    });

    for (final (String what, FluentStorable Function() model, String column) in <(String, FluentStorable Function(), String)>[
      ('an unknown column', () => _Cfg('nope'), 'nope'),
      ('the key', () => _Cfg('id'), 'id'),
      ('a column that cannot be empty', () => _Cfg('must'), 'must'),
      ('bytes', () => _Cfg('bytes'), 'bytes'),
    ]) {
      test('$what as the version: an issue, and the table syncs without', () async {
        final _Cfgs p = _Cfgs(model() as _Cfg);
        await FluentDb.close();
        await FluentDb.init([FluentGroup(dbKey: FluentDbKey('${db.name}_cfg'), providerList: [p])]);
        expect(p.hasServerVersion, isFalse);
        await p.save(_Cfg(column, id: 1));
        final FluentSyncResult<_Cfg> r = await p.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (_) async => const FluentPushResult.accepted());
        expect((r.isSuccess, r.pushed), (true, 1));
        expect(db.issues.where((i) => i.kind == FluentIssueKind.serverVersionIgnored), hasLength(1));
      });
    }
  });

  group('a conflict', () {
    /// Another device and this one changed row 1.
    Future<void> both() async {
      ok(await pull());
      server.write(1, 'theirs', note: 'n');
      await edit(1, title: 'mine');
    }

    test('keepLocal: the change is sent again, based on the new version', () async {
      await both();
      final FluentSyncResult<Doc> r = await sync();
      ok(r);
      expect((r.pushed, r.conflicts, r.pulled), (1, 1, 0));
      expect(server.calls, ['1:mine@1', '1:mine@2']);
      expect(await row(1), '1:mine/null@3');
      expect(await waiting(), 0);
    });

    test('keepServer: its row is stored, the change is gone', () async {
      await both();
      final FluentSyncResult<Doc> r = await sync(conflicts: const FluentConflictPolicy.keepServer());
      ok(r);
      expect((r.pushed, r.conflicts, r.pulled), (0, 1, 1));
      expect(server.calls, hasLength(1));
      expect(await row(1), '1:theirs/n@2');
      expect(await waiting(), 0);
    });

    test('mergeFields: both keep what they changed', () async {
      ok(await pull(conflicts: const FluentConflictPolicy.mergeFields()));
      server.write(1, 'a', note: 'their note');
      await edit(1, title: 'my title');
      ok(await sync(conflicts: const FluentConflictPolicy.mergeFields()));
      expect(server.calls, ['1:my title@1', '1:my title@2']);
      expect(await row(1), '1:my title/their note@3');
      expect('${server.docOf(1)}', '1:my title/their note@3');
    });

    test('mergeFields with nothing left of the change: the row counts as sent', () async {
      ok(await pull(conflicts: const FluentConflictPolicy.mergeFields()));
      server.write(1, 'same');
      await edit(1, title: 'same');
      ok(await sync(conflicts: const FluentConflictPolicy.mergeFields()));
      expect(server.calls, hasLength(1));
      expect(await row(1), '1:same/null@2');
      expect(await waiting(), 0);
    });

    test('merge: the callback gets both; its result is sent with the new version', () async {
      await both();
      ok(await sync(conflicts: FluentConflictPolicy.merge((local, remote) async => Doc(id: local.id, title: '${local.title}+${remote.title}', note: remote.note))));
      expect(server.calls, ['1:mine@1', '1:mine+theirs@2']);
      expect(await row(1), '1:mine+theirs/n@3');
    });

    test('merge while the row is edited: the edit is merged too, with the next try', () async {
      await both();
      int n = 0;
      ok(
        await sync(
          conflicts: FluentConflictPolicy.merge((local, remote) async {
            if (n++ == 0) await edit(1, title: 'newer');
            return Doc(id: local.id, title: '${local.title}+${remote.title}');
          }),
        ),
      );
      expect(server.calls, ['1:mine@1', '1:newer@1', '1:newer+theirs@2']);
      expect(await row(1), '1:newer+theirs/null@3');
    });

    test('among other changes: only the row in conflict is sent again; a refused one stays refused', () async {
      await both();
      await edit(2, title: 'fine');
      await edit(3, title: 'bad');
      final List<String> seen = [];
      final FluentSyncResult<Doc> r = await docs.syncWithServer(
        strategy: FluentSyncStrategy.push,
        onPush: (b) async {
          seen.add([for (final Doc d in b.changed) '${d.id}@${d.rev}'].join(' '));
          return seen.length == 1
              ? FluentPushResult.accepted(updated: [Doc(id: 2, title: 'fine', rev: 2)], rejected: const [3], conflicts: [server.docOf(1), Doc(id: 77, title: 'not in the batch', rev: 1)], deletedConflicts: const [88])
              : FluentPushResult.accepted(updated: [Doc(id: 1, title: 'mine', rev: 3)]);
        },
      );
      ok(r);
      expect((r.pushed, r.rejected, r.conflicts), (2, 1, 1));
      expect(seen, ['1@1 2@1 3@1', '1@2']);
      expect(await rows(), ['1:mine/null@3', '2:fine/null@2', '3:bad/null@1']);
      expect((await docs.rejectedChanges()).single.model.id, 3);
      expect(await docs.findById(77), isNull);
    });

    test('many in small batches, rows and deletions: each goes at most twice, nothing is left behind', () async {
      for (int i = 1; i <= 25; i++) {
        server.write(i, 's');
      }
      ok(await pull());
      for (int i = 1; i <= 25; i++) {
        if (i.isOdd) server.write(i, 'theirs');
        i <= 12 ? await edit(i, title: 'mine') : await docs.trash.deleteForeverById(i);
      }
      final FluentSyncResult<Doc> r = await sync(batchSize: 4);
      ok(r);
      expect((r.pushed, r.conflicts), (25, 13));
      expect(await waiting(), 0);
      expect(server.rows.keys, [for (int i = 1; i <= 12; i++) i]);
      expect(server.rows.values.map((v) => v.title).toSet(), {'mine'});
      expect(server.calls.expand((c) => c.split(' ')).length, 25 + 13);
    });

    test('several changes of one row that wait together are one change of one version', () async {
      await both();
      await edit(1, title: 'two');
      await edit(1, title: 'three');
      ok(await sync());
      expect(server.calls, ['1:three@1', '1:three@2']);
    });

    test('an edit during the push that conflicts is what is sent again', () async {
      await both();
      server.before = (n) async {
        if (n == 0) await edit(1, title: 'newer');
      };
      ok(await sync());
      expect(server.calls, ['1:mine@1', '1:newer@2']);
      expect(await row(1), '1:newer/null@3');
    });

    test('the server changes again and again: at most three more tries, the sync fails, the change waits; the pull still runs', () async {
      await both();
      server.before = (_) async => server.write(1, 'again');
      server.write(4, 'd');
      final FluentSyncResult<Doc> r = await sync(strategy: FluentSyncStrategy.full);
      expect(r.isSuccess, isFalse);
      expect(r.error, isA<FluentSyncException>());
      expect(server.calls, hasLength(4));
      expect((await docs.findById(4))?.title, 'd');
      expect((await docs.findById(1))?.title, 'mine');
      expect(await waiting(), 1);
      server.before = null;
      ok(await sync());
      expect(await waiting(), 0);
      expect(server.rows[1]!.title, 'mine');
    });
  });

  group('deletions', () {
    for (final bool forGood in [false, true]) {
      final String what = forGood ? 'deleted for good' : 'in the trash';
      test('$what here, changed there: keepLocal deletes the new version', () async {
        ok(await pull());
        server.write(1, 'theirs');
        forGood ? await docs.trash.deleteForeverById(1) : await docs.deleteById(1);
        ok(await sync());
        expect(server.calls, forGood ? ['-1@1', '-1@2'] : ['~1@1', '~1@2']);
        expect(server.rows.keys, [2, 3]);
        expect(await waiting(), 0);
        expect(await docs.findById(1), isNull);
      });

      test('$what here, changed there: keepServer brings the row back', () async {
        ok(await pull());
        server.write(1, 'theirs');
        forGood ? await docs.trash.deleteForeverById(1) : await docs.deleteById(1);
        ok(await sync(conflicts: const FluentConflictPolicy.keepServer()));
        expect(server.calls, hasLength(1));
        expect((await rows()).first, '1:theirs/null@2');
        expect(await waiting(), 0);
      });

      test('$what on both sides: nothing to resolve', () async {
        ok(await pull());
        server.remove(1);
        forGood ? await docs.trash.deleteForeverById(1) : await docs.deleteById(1);
        ok(await sync());
        expect(server.calls, hasLength(1));
        expect(await waiting(), 0);
      });
    }

    test('a row whose deletion the server took, or that it deleted itself, comes back as a new one: no conflict', () async {
      ok(await pull());
      await docs.deleteById(1);
      await docs.deleteById(2);
      final Doc undo = (await docs.withTrash.findById(2))!;
      await docs.trash.deleteForeverById(2);
      server.remove(3);
      ok(await sync(strategy: FluentSyncStrategy.full));
      expect(await rows(), isEmpty);
      await docs.trash.restoreById(1);
      await docs.save(Doc(id: 2, title: undo.title, rev: undo.rev));
      await docs.trash.restoreById(3);
      ok(await sync(conflicts: const FluentConflictPolicy.keepServer()));
      expect(server.conflictsAnswered, 0);
      expect(server.calls.last, '1:a@null 2:b@null 3:c@null');
      expect(server.rows.keys.toSet(), {1, 2, 3});
    });

    test('changed here, deleted there: keepLocal creates it again', () async {
      ok(await pull());
      server.remove(1);
      await edit(1, title: 'mine');
      final FluentSyncResult<Doc> r = await sync();
      ok(r);
      expect(r.conflicts, 1);
      expect(server.calls, ['1:mine@1', '1:mine@null']);
      expect(await row(1), '1:mine/null@2');
      expect(server.rows[1]!.title, 'mine');
    });

    for (final (FluentRemoteDeleteBehavior behavior, bool live, bool there) in [(FluentRemoteDeleteBehavior.auto, false, true), (FluentRemoteDeleteBehavior.hard, false, false), (FluentRemoteDeleteBehavior.keep, true, true)]) {
      test('changed here, deleted there: keepServer, remoteDeletes ${behavior.name}; no change waits', () async {
        ok(await pull());
        server.remove(1);
        await edit(1, title: 'mine');
        ok(await sync(conflicts: const FluentConflictPolicy.keepServer(), remoteDeletes: behavior));
        expect(server.calls, hasLength(1));
        expect(await docs.findById(1) != null, live);
        expect(await docs.withTrash.findById(1) != null, there);
        expect(await waiting(), 0);
      });
    }

    test('a pull that brings the deletion first: the change is sent as a new row, without a conflict', () async {
      ok(await pull());
      server.remove(1);
      await edit(1, title: 'mine');
      ok(await pull());
      expect(await row(1), '1:mine/null@null');
      ok(await sync());
      expect(server.calls, ['1:mine@null']);
      expect(server.conflictsAnswered, 0);
    });
  });

  group('a pull before the push', () {
    test('keepLocal decided already: the push is no conflict; the change is another one now (a new key)', () async {
      ok(await pull());
      server.write(1, 'theirs');
      server.write(2, 'theirs');
      server.write(3, 'theirs');
      await edit(1, title: 'mine');
      await docs.deleteById(2);
      await docs.trash.deleteForeverById(3);
      final FluentSyncBatch<Doc> before = await docs.pendingSyncBatch();
      ok(await pull());
      final FluentSyncBatch<Doc> now = await docs.pendingSyncBatch();
      expect(now.rowKeys.values.toSet().intersection(before.rowKeys.values.toSet()), isEmpty);
      expect(now.deletedIdempotencyKeys, isNot(before.deletedIdempotencyKeys));
      ok(await sync());
      expect(server.calls, ['1:mine@2 ~2@2 -3@2']);
      expect(server.conflictsAnswered, 0);
    });

    test('merge: a row edited while the callback ran keeps its old version, so the push meets the conflict', () async {
      ok(await pull());
      server.write(1, 'theirs');
      await edit(1, title: 'mine');
      ok(await pull(conflicts: FluentConflictPolicy.merge((l, r) async {
        await edit(1, title: 'newer');
        return l;
      })));
      expect(await row(1), '1:newer/null@1');
      ok(await pull(conflicts: FluentConflictPolicy.merge((l, r) async => Doc(id: 1, title: '${l.title}+${r.title}'))));
      expect(await row(1), '1:newer+theirs/null@2');
    });

    test('a watchRemote answer decides nothing: the row keeps its version', () async {
      ok(await pull());
      server.write(1, 'theirs');
      await edit(1, title: 'mine');
      await docs.watchRemote(fetch: () async => FluentRemoteResponse([server.docOf(1)]), keepWatching: false).last;
      expect(await row(1), '1:mine/null@1');
      ok(await sync());
      expect(server.conflictsAnswered, 1);
    });

    test('live data counts like a pull', () async {
      ok(await pull());
      server.write(1, 'theirs');
      await edit(1, title: 'mine');
      expect((await docs.applyLive(items: [server.docOf(1)])).isSuccess, isTrue);
      expect(await row(1), '1:mine/null@2');
    });
  });

  group('no conflict with ourselves', () {
    Future<void> lost(int n) async => n == 0 ? throw const SocketException('the answer is lost') : null;

    test('the answer is lost and the same change comes again', () async {
      ok(await pull());
      await edit(1, title: 'mine');
      server.after = lost;
      expect((await sync()).isSuccess, isFalse);
      ok(await sync());
      expect((server.conflictsAnswered, server.rows[1]!.rev), (0, 2));
      expect(await row(1), '1:mine/null@2');
    });

    test('the answer is lost and the row is edited, twice; also after a restart', () async {
      ok(await pull());
      await edit(1, title: 'one');
      server.after = lost;
      expect((await sync()).isSuccess, isFalse);
      await edit(1, title: 'two');
      final FluentDbKey key = FluentDbKey(db.name);
      await FluentDb.close();
      docs = Docs();
      await FluentDb.init([FluentGroup(dbKey: key, providerList: [docs, TodoProvider()])]);
      server.before = (n) async => n == 1 ? throw const SocketException('no network') : null;
      expect((await sync()).isSuccess, isFalse);
      await edit(1, title: 'three');
      ok(await sync());
      expect(server.conflictsAnswered, 0);
      expect(await row(1), '1:three/null@3');
    });

    test('the answer is lost, the row is deleted: past and in the trash', () async {
      ok(await pull());
      await edit(1, title: 'one');
      await edit(2, title: 'two');
      await docs.save(Doc(id: 9, title: 'new'));
      server.after = lost;
      expect((await sync()).isSuccess, isFalse);
      await docs.trash.deleteForeverById(1);
      await docs.deleteById(2);
      await docs.trash.deleteForeverById(9);
      ok(await sync());
      expect(server.conflictsAnswered, 0);
      expect(server.rows.keys, [3]);
    });

    test('the lost change was followed by one of another device: that is a conflict', () async {
      ok(await pull());
      await edit(1, title: 'one');
      server.after = lost;
      expect((await sync()).isSuccess, isFalse);
      server.write(1, 'theirs');
      await edit(1, title: 'two');
      ok(await sync());
      expect(server.conflictsAnswered, 1);
      expect(server.rows[1]!.title, 'two');
    });

    test('a server that does not return the rows: change after change', () async {
      server.returnsUpdated = false;
      ok(await pull());
      for (int i = 0; i < 4; i++) {
        await edit(1, title: 't$i');
        ok(await sync());
      }
      await docs.trash.deleteForeverById(1);
      ok(await sync());
      expect(server.conflictsAnswered, 0);
      expect(server.rows.keys, [2, 3]);
    });

    test('edited or deleted while the push runs', () async {
      ok(await pull());
      await edit(1, title: 'one');
      await edit(2, title: 'one');
      await docs.save(Doc(id: 9, title: 'new'));
      server.before = (n) async {
        if (n > 0) return;
        await edit(1, title: 'two');
        await docs.trash.deleteForeverById(2);
        await docs.trash.deleteForeverById(9);
      };
      ok(await sync());
      expect(await row(1), '1:two/null@2');
      ok(await sync());
      expect(server.conflictsAnswered, 0);
      expect({for (final MapEntry<int, DocRow> e in server.rows.entries) e.key: e.value.title}, {1: 'two', 3: 'c'});
      expect(await waiting(), 0);
    });

    test('the kept keys stay few, and the list of sent changes shows none of them', () async {
      ok(await pull());
      server.before = (_) async => throw const SocketException('offline');
      for (int i = 0; i < 60; i++) {
        await edit(1, title: 't$i');
        await sync();
      }
      final FluentSyncBatch<Doc> b = await docs.pendingSyncBatch();
      expect(b.earlierKeys(b.changed.single).length, inInclusiveRange(49, 50));
      final Map<String, Object?> record = (await docs.outboxRecords()).singleWhere((r) => r['kind'] == 'row');
      expect(FluentOutboxEntry<Doc>.fromRecord(record, docs).key, isNot(contains('[')));
    });
  });

  group('auto sync', () {
    FluentSyncSetup setup({FluentConflictPolicy<Doc> conflicts = const FluentConflictPolicy.keepLocal(), FluentTableMode? mode, List<FluentGroup> groups = const [], FluentWindow window = hold}) => FluentSyncSetup(
      groups: groups,
      stableFor: Duration.zero,
      routes: [
        mode == null
            ? FluentRoute.state<Doc>(onPush: server.push, onPull: server.pull, conflicts: conflicts, window: window)
            : FluentRoute.state<Doc>(onPush: server.push, onPull: server.pull, conflicts: conflicts, window: window, mode: mode),
      ],
    );

    test('a run resolves a conflict with the policy of the route', () async {
      final FluentAutoSync auto = await FluentDb.autoSync(() => setup(conflicts: const FluentConflictPolicy.mergeFields()));
      addTearDown(auto.stop);
      await auto.syncNow();
      server.write(1, 'a', note: 'theirs');
      await edit(1, title: 'mine');
      await auto.syncNow();
      expect('${server.docOf(1)}', '1:mine/theirs@3');
      expect(await waiting(), 0);
    });

    test('a worker: a deletion that wins is left to the app, and no change waits', () async {
      final FluentAutoSync first = await FluentDb.autoSync(setup);
      await first.syncNow();
      await first.stop();
      server.remove(1);
      await edit(1, title: 'mine');
      final FluentDbKey key = FluentDbKey(db.name);
      await FluentDb.close();
      final FluentSyncRunReport report = await FluentDb.runSync(() => setup(conflicts: const FluentConflictPolicy.keepServer(), window: FluentWindow.immediate, groups: [FluentGroup(dbKey: key, providerList: [Docs(), TodoProvider()])]));
      expect(report.errors, isEmpty);
      expect(report.skipped, isNull);
      expect(server.calls, hasLength(1));
      docs = Docs();
      await FluentDb.init([FluentGroup(dbKey: key, providerList: [docs, TodoProvider()])]);
      expect(await waiting(), 0);
      final FluentAutoSync auto = await FluentDb.autoSync(setup);
      addTearDown(auto.stop);
      await auto.syncNow();
      expect(await docs.findById(1), isNull);
      expect(server.rows.keys, [2, 3]);
    });

    test('an online-only table: a conflict refuses the write, nothing is saved and the row is loaded', () async {
      final FluentAutoSync auto = await FluentDb.autoSync(() => setup(mode: FluentTableMode.onlineOnly));
      addTearDown(auto.stop);
      await auto.syncNow();
      server.write(1, 'theirs');
      await expectLater(docs.updateWhere(FluentFilter.eq('id', 1), {'title': 'mine'}), throwsA(isA<FluentSyncException>().having((e) => e.message, 'message', contains('changed on the server'))));
      expect(server.rows[1]!.title, 'theirs');
      await auto.syncNow();
      expect(await row(1), '1:theirs/null@2');
      await docs.updateWhere(FluentFilter.eq('id', 1), {'title': 'mine'});
      await docs.updateWhere(FluentFilter.eq('id', 1), {'title': 'mine 2'});
      expect(server.rows[1]!.title, 'mine 2');
    });
  });

  group('other tables', () {
    test('matched by a server id: rows, conflicts and deletions, one device id unlike the server id', () async {
      await FluentDb.close();
      final _Tickets tickets = _Tickets();
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey('${db.name}_tickets'), providerList: [tickets])]);
      await tickets.save(_Ticket(title: 'local')); // takes the id 1
      await tickets.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => FluentPushResult.accepted(updated: [_Ticket(id: 1, code: 'x', title: 'local', etag: 'v1')]));
      await tickets.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (_) async => FluentPullResult(items: [_Ticket(code: 'y', title: 'other', etag: 'w1'), _Ticket(code: 'z', title: 'third', etag: 'q1')]));
      await tickets.save(_Ticket(id: 1, code: 'x', title: 'mine'));
      await tickets.deleteWhere(FluentFilter.eq('code', 'y'));
      await tickets.updateWhere(FluentFilter.eq('code', 'z'), {'title': 'mine'});
      final List<String> seen = [];
      final FluentSyncResult<_Ticket> r = await tickets.syncWithServer(
        strategy: FluentSyncStrategy.push,
        onPush: (b) async {
          seen.add([for (final _Ticket t in b.changed) '${t.code}@${t.etag}', for (int i = 0; i < b.deletedKeys.length; i++) '-${b.deletedKeys[i]}@${b.deletedVersions[i]}'].join(' '));
          return seen.length > 1
              ? const FluentPushResult.accepted()
              : FluentPushResult.accepted(conflicts: [_Ticket(code: 'x', title: 'theirs', etag: 'v2'), _Ticket(code: 'y', title: 'theirs', etag: 'w2')], deletedConflicts: const ['z']);
        },
      );
      expect(r.isSuccess, isTrue, reason: '${r.error}');
      expect(seen, ['x@v1 z@q1 -y@w1', 'x@v2 z@null -y@w2']);
      expect((await tickets.pendingSyncBatch()).isEmpty, isTrue);
      expect((await tickets.find()).map((t) => t.title), ['mine', 'mine']);
    });

    test('rows moved into another account have no version there', () async {
      await FluentDb.close();
      FluentDbInternals.reset();
      await FluentAccountRegistry.instance.reset();
      addTearDown(() async {
        await FluentDb.close();
        FluentDbInternals.reset();
        await FluentAccountRegistry.instance.reset();
      });
      await FluentDb.init([FluentGroup.account(name: 'user', providers: [Docs.new])], accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none));
      await FluentDb.signIn('guest');
      Docs of() => FluentDb.providerOf<Doc>() as Docs;
      await of().syncWithServer(strategy: FluentSyncStrategy.pull, onPull: server.pull);
      expect((await of().findById(1))!.rev, 1);
      await FluentDb.signIn('anna');
      await FluentDb.moveAccount(from: 'guest', to: 'anna');
      expect([for (final Doc d in await of().find()) d.rev], [null, null, null]);
      expect((await of().pendingSyncBatch()).changed, hasLength(3));
    });

    test('a table of one object: another object takes nothing of the version before', () async {
      await FluentDb.close();
      final _Me me = _Me();
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey('${db.name}_me'), providerList: [me])]);
      await me.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (_) async => FluentPullResult(items: [_Ticket(id: 1, code: 'x', title: 'a', etag: 'v1')]));
      await me.save(_Ticket(id: 1, code: 'x', title: 'b'));
      expect((await me.find()).single.etag, 'v1');
      await me.save(_Ticket(id: 2, code: 'y', title: 'c', etag: 'old'));
      final _Ticket now = (await me.find()).single;
      expect((now.id, now.etag), (2, null));
    });
  });

  group('optional', () {
    test('a server that knows nothing of versions: the last change wins, as before', () async {
      server.knows = false;
      ok(await pull());
      server.write(1, 'theirs');
      server.remove(2);
      await edit(1, title: 'mine');
      await edit(2, title: 'mine');
      await docs.trash.deleteForeverById(3);
      final FluentSyncResult<Doc> r = await sync(strategy: FluentSyncStrategy.full);
      ok(r);
      expect((r.pushed, r.conflicts), (3, 0));
      expect(server.calls, hasLength(1));
      expect({for (final MapEntry<int, DocRow> e in server.rows.entries) e.key: e.value.title}, {1: 'mine', 2: 'mine'});
    });

    test('a table without a version: nothing is read, written or added for it', () async {
      final QueryCounter counter = await QueryCounter.install();
      addTearDown(counter.uninstall);
      await FluentDb.close();
      final TodoProvider todos = TodoProvider();
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey('${db.name}_plain'), providerList: [todos])]);
      await todos.save(Todo(id: 1, title: 'a'));
      await todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async {
        expect((b.earlierKeys(b.changed.single), b.deletedVersions), (isEmpty, isEmpty));
        return const FluentPushResult.accepted();
      });
      await todos.deleteById(1);
      await todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async {
        expect((b.deletedKeys, b.deletedVersions, b.deletedEarlierKeys), ([1], [null], [isEmpty]));
        return const FluentPushResult.accepted();
      });
      expect(counter.statements.where((s) => RegExp(r'\bbase\b|SET entry_key').hasMatch(s) && !s.contains('__fluent_sync_base')), isEmpty);
      expect((await todos.db.rawQuery('PRAGMA table_info(__fluent_tombstones)')).map((c) => c['name']), ['tbl', 'key', 'deleted_at']);
    });

    test('a table without a version can answer conflicts too; the local change is sent again', () async {
      await FluentDb.close();
      final TodoProvider todos = TodoProvider();
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey('${db.name}_plain2'), providerList: [todos])]);
      await todos.save(Todo(id: 1, title: 'a'));
      int calls = 0;
      Future<FluentPushResult<Todo>> once(FluentSyncBatch<Todo> b) async => calls++ == 0 ? FluentPushResult.accepted(conflicts: [Todo(id: 1, title: 'srv')]) : const FluentPushResult.accepted();
      expect((await todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: once)).pushed, 1);
      expect(calls, 2);
      await todos.save(Todo(id: 1, title: 'b'));
      final FluentSyncResult<Todo> r = await todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => FluentPushResult.accepted(conflicts: [Todo(id: 1, title: 'srv')]), conflicts: const FluentConflictPolicy.keepServer());
      expect(r.isSuccess, isTrue);
      expect((await todos.findById(1))!.title, 'srv');
    });

    test('a file from before the version: its unsent deletion meets a conflict once and is resolved', () async {
      ok(await pull());
      await docs.trash.deleteForeverById(1);
      await docs.db.execute('CREATE TABLE t AS SELECT tbl, key, deleted_at FROM __fluent_tombstones');
      await docs.db.execute('DROP TABLE __fluent_tombstones');
      await docs.db.execute('CREATE TABLE __fluent_tombstones (tbl TEXT NOT NULL, key TEXT NOT NULL, deleted_at INTEGER NOT NULL, PRIMARY KEY (tbl, key))');
      await docs.db.execute('INSERT INTO __fluent_tombstones SELECT * FROM t');
      await docs.db.execute('DROP TABLE t');
      final FluentDbKey key = FluentDbKey(db.name);
      await FluentDb.close();
      docs = Docs();
      await FluentDb.init([FluentGroup(dbKey: key, providerList: [docs, TodoProvider()])]);
      ok(await sync());
      expect(server.calls, ['-1@null', '-1@1']);
      expect(server.rows.keys, [2, 3]);
    });
  });
}

class _Ticket extends FluentStorable {
  _Ticket({this.id, this.code, required this.title, this.etag});
  final int? id;
  final String? code;
  final String title;
  final String? etag;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'code': code, 'title': title, 'etag': etag};
  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.text('code', isUnique: true), FluentDbColumn.text('title'), FluentDbColumn.text('etag')];
  @override
  FluentTableConfig get tableConfig => const FluentTableConfig(serverKey: ['code'], serverVersion: 'etag');
}

_Ticket _ticketOf(Map<String, dynamic> j) => _Ticket(id: j['id'] as int?, code: j['code'] as String?, title: j['title'] as String, etag: j['etag'] as String?);

class _Tickets extends FluentProvider<_Ticket> with FluentSyncable<_Ticket> {
  @override
  String get tableName => 'tickets';
  @override
  _Ticket get modelSample => _Ticket(title: '');
  @override
  _Ticket fromJson(Map<String, dynamic> json) => _ticketOf(json);
}

class _Me extends FluentProvider<_Ticket> with FluentSyncable<_Ticket>, FluentSingle<_Ticket> {
  @override
  String get tableName => 'me';
  @override
  _Ticket get modelSample => _Ticket(title: '');
  @override
  _Ticket fromJson(Map<String, dynamic> json) => _ticketOf(json);
}

/// A model whose [version] column cannot hold a version.
class _Cfg extends FluentStorable {
  _Cfg(this.version, {this.id});
  final String version;
  final int? id;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'must': 1, 'bytes': null};
  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.integer('must', isNotNull: true, defaultValue: 0), FluentDbColumn.blob('bytes')];
  @override
  FluentTableConfig get tableConfig => FluentTableConfig(serverVersion: version);
}

class _Cfgs extends FluentProvider<_Cfg> with FluentSyncable<_Cfg> {
  _Cfgs(this.sample);
  final _Cfg sample;
  @override
  String get tableName => 'cfgs';
  @override
  _Cfg get modelSample => sample;
  @override
  _Cfg fromJson(Map<String, dynamic> json) => _Cfg(sample.version, id: json['id'] as int?);
}
