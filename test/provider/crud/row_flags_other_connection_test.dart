// The trash / expiry flags of a table (`_mayHaveTrash`, `_mayExpire`) follow commits of other connections (KNOWN_BUGS
// 3): a worker isolate that soft-deletes a row or writes a row with an expiry is noticed by `PRAGMA data_version` (the
// sync engine when the app comes back, the count cache), and the table checks trash and expiry again.
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/sqflite.dart' show Database, OpenDatabaseOptions, databaseFactory; // the platform's on a device

import '../../helpers/relation_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late CommentProvider comments;
  FluentAutoSync? sync;

  setUp(() async {
    db = FluentTestDb(persistent: true);
    db.clock.set(DateTime.utc(2026, 12, 9, 12));
    comments = CommentProvider();
    await db.open([comments]);
    await comments.saveAll([Comment(id: 1, text: 'a'), Comment(id: 2, text: 'b')]);
  });

  tearDown(() async {
    await sync?.stop();
    sync = null;
    await db.close();
  });

  /// Runs [sql] on a second connection to the same file (as a worker isolate would).
  Future<void> other(String sql, [List<Object?> args = const []]) async {
    final Database o = await databaseFactory.openDatabase(comments.db.path, options: OpenDatabaseOptions(singleInstance: false));
    try {
      await o.rawUpdate(sql, args);
    } finally {
      await o.close();
    }
  }

  Future<int> dataVersion() async => (await comments.db.rawQuery('PRAGMA data_version')).single.values.single! as int;

  test('another connection soft-deletes: after the version is seen, a save of that key revives the row', () async {
    await other('UPDATE comments SET deleted_at = ? WHERE id = 1', [db.clock.now.millisecondsSinceEpoch]);
    FluentEngine().noteDataVersion(comments.dbName, await dataVersion());
    await comments.save(Comment(id: 1, text: 'again'));
    expect((await comments.findById(1))?.text, 'again');
    expect(await comments.count(), 2);
  });

  test('another connection writes an expired row: after the version is seen, reads hide it', () async {
    await other('UPDATE comments SET expiry_date = ? WHERE id = 2', [db.clock.now.millisecondsSinceEpoch - 1000]);
    FluentEngine().noteDataVersion(comments.dbName, await dataVersion());
    expect([for (final Comment c in await comments.findAll()) c.id], [1]);
  });

  test('the same version again changes nothing (no extra probes); our own commits do not move it', () async {
    final int v = await dataVersion();
    await comments.save(Comment(id: 3, text: 'c'));
    expect(await dataVersion(), v, reason: 'data_version moves only for commits of other connections');
    FluentEngine().noteDataVersion(comments.dbName, v);
    await other("UPDATE comments SET text = 'changed' WHERE id = 3");
    expect(await dataVersion(), isNot(v));
  });

  test('the sync engine coming back to the foreground notices a worker\'s soft delete', () async {
    sync = await FluentDb.autoSync(
      () => FluentSyncSetup(
        groups: const [],
        stableFor: Duration.zero,
        routes: [FluentRoute.event<Comment>('c', when: (o, n) => false, send: FluentSend.one((e) async => const FluentSendResult.sent()))],
      ),
    );
    await sync!.handleLifecycle(AppLifecycleState.paused);
    await other('UPDATE comments SET deleted_at = ? WHERE id = 2', [db.clock.now.millisecondsSinceEpoch]);
    await sync!.handleLifecycle(AppLifecycleState.resumed);
    await comments.save(Comment(id: 2, text: 'back'));
    expect((await comments.findById(2))?.text, 'back');
  });
}
