// dev.8.4 (audit M1): a pull in pages that is interrupted (budget, hand-over, no network, the app killed) goes on from
// its last stored page in the next run, instead of from the first page forever. A cursor the server refuses starts over.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sync_todo_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late TodoProvider todos;
  final DateTime t0 = DateTime.utc(2026, 12, 9, 12);

  /// The requests the server saw: `since@cursor#page`.
  final List<String> asked = [];

  setUp(() async {
    asked.clear();
    db = FluentTestDb(persistent: true);
    db.clock.set(t0);
    todos = TodoProvider();
    await db.open([todos]);
  });

  tearDown(() => db.close());

  /// A server with [pages] pages of one row; `fail` answers for a request (by its number in `asked`, from 0).
  Future<FluentSyncResult<Todo>> pull({int pages = 4, Object? Function(int call, FluentPullRequest q)? fail, Object Function(int page)? cursorOf, bool noCursor = false, int retries = 0, FluentCancelToken? cancel}) {
    int call = 0;
    final Object Function(int) cursor = cursorOf ?? (p) => 'c$p';
    return todos.syncWithServer(
      strategy: FluentSyncStrategy.pull,
      retries: retries,
      retryDelay: Duration.zero,
      cancel: cancel,
      onPull: (q) async {
        asked.add('${q.since?.difference(t0).inMinutes}@${q.cursor}#${q.page}');
        final Object? error = fail?.call(call++, q);
        if (error != null) throw error;
        int page = 0;
        for (int p = 1; p < pages; p++) {
          if ('${q.cursor}' == '${cursor(p)}') page = p;
        }
        if (noCursor) page = q.page;
        return FluentPullResult(items: [Todo(id: page + 1, title: 'p$page')], hasMore: page + 1 < pages, cursor: page + 1 < pages && !noCursor ? cursor(page + 1) : null, serverTime: FluentClock.now());
      },
    );
  }

  Object offline(int call, FluentPullRequest q) => const SocketException('offline');

  test('a pull that broke off goes on from its last page; the since is the time of its first page', () async {
    await pull(pages: 1);
    db.clock.advance(const Duration(minutes: 10));
    expect((await pull(fail: (n, q) => n == 2 ? offline(n, q) : null)).isSuccess, isFalse);
    db.clock.advance(const Duration(minutes: 10));
    asked.clear();
    final FluentSyncResult<Todo> r = await pull();
    expect((r.isSuccess, r.pulled), (true, 2));
    expect(asked, ['0@c2#2', '0@c3#3']);
    expect(await todos.count(), 4);
    asked.clear();
    await pull(pages: 1);
    expect(asked, ['10@null#0'], reason: 'rows changed on the server since the first page come again');
  });

  test('it ends however short the runs are: one page per run', () async {
    int runs = 0;
    while (!(await pull(pages: 6, fail: (n, q) => n == 1 ? offline(n, q) : null)).isSuccess) {
      expect(++runs, lessThan(10));
    }
    expect(await todos.count(), 6);
    expect(asked.where((a) => a.endsWith('#0')), hasLength(1));
  });

  for (final int status in [400, 404, 410, 422]) {
    test('the server refuses the old cursor ($status): the pull starts from the first page at once', () async {
      await pull(fail: (n, q) => n == 2 ? offline(n, q) : null);
      asked.clear();
      final FluentSyncResult<Todo> r = await pull(fail: (n, q) => n == 0 ? FluentSyncException('gone', statusCode: status) : null);
      expect((r.isSuccess, r.pulled), (true, 4));
      expect(asked, ['null@c2#2', 'null@null#0', 'null@c1#1', 'null@c2#2', 'null@c3#3']);
    });
  }

  for (final (String name, Object error) in [
    ('no network', const SocketException('offline')),
    ('a timeout', TimeoutException('slow')),
    ('401', FluentSyncException('sign in', statusCode: 401)),
    ('429', FluentSyncException('busy', statusCode: 429)),
    ('500', FluentSyncException('down', statusCode: 500)),
    ('503', FluentSyncException('down', statusCode: 503)),
  ]) {
    test('$name says nothing about the cursor: it is kept, the first page is not asked', () async {
      await pull(fail: (n, q) => n == 2 ? offline(n, q) : null);
      asked.clear();
      expect((await pull(fail: (n, q) => error)).isSuccess, isFalse);
      expect(asked, ['null@c2#2']);
      expect((await pull()).pulled, 2);
    });
  }

  test('the first page fails too: the error is reported, the cursor stays for the next run', () async {
    await pull(fail: (n, q) => n == 2 ? offline(n, q) : null);
    asked.clear();
    expect((await pull(fail: (n, q) => FluentSyncException('gone', statusCode: 404))).isSuccess, isFalse);
    expect(asked, ['null@c2#2', 'null@null#0']);
    expect((await pull()).pulled, 2);
  });

  test('a server that answers 5xx to the cursor every time: the pull starts over a day after its first page, not before', () async {
    Object? broken(int n, FluentPullRequest q) => q.cursor == 'c2' ? FluentSyncException('bug', statusCode: 500) : null;
    await pull(fail: (n, q) => n == 2 ? offline(n, q) : null);
    db.clock.advance(const Duration(hours: 23, minutes: 59));
    asked.clear();
    expect((await pull(fail: broken)).isSuccess, isFalse);
    expect(asked, ['null@c2#2']);
    db.clock.advance(const Duration(minutes: 1));
    asked.clear();
    expect((await pull(fail: (n, q) => n == 0 ? broken(n, q) : null)).isSuccess, isTrue);
    expect(asked, ['null@c2#2', 'null@null#0', 'null@c1#1', 'null@c2#2', 'null@c3#3']);
  });

  test('a refusal in the middle of a pull is an error as before', () async {
    expect((await pull(fail: (n, q) => n == 1 ? FluentSyncException('bad', statusCode: 400) : null)).isSuccess, isFalse);
    expect(asked, ['null@null#0', 'null@c1#1']);
  });

  test('retries go on from the page that failed', () async {
    expect((await pull(retries: 2, fail: (n, q) => n == 2 ? offline(n, q) : null)).isSuccess, isTrue);
    expect(asked, ['null@null#0', 'null@c1#1', 'null@c2#2', 'null@c2#2', 'null@c3#3']);
  });

  test('a cancelled pull goes on too', () async {
    final FluentCancelToken cancel = FluentCancelToken();
    expect((await pull(cancel: cancel, fail: (n, q) {
      if (n == 2) cancel.cancel();
      return null;
    })).isCancelled, isTrue);
    expect((await pull()).pulled, 2);
  });

  for (final (String name, Object Function(int) cursor, bool kept) in [
    ('a number', (int p) => p * 100, true),
    ('a map', (int p) => {'id': p, 'after': ['x', p]}, true),
    ('an object JSON does not know', (int p) => DateTime.utc(2026, 1, p), false),
    ('not a number', (int p) => [0, double.infinity, double.negativeInfinity, double.nan][p], false),
  ]) {
    test('cursor: $name ${kept ? 'is kept' : 'is not kept: the next pull starts from the first page'}', () async {
      await pull(cursorOf: cursor, fail: (n, q) => n == 2 ? offline(n, q) : null);
      asked.clear();
      expect((await pull(cursorOf: cursor)).isSuccess, isTrue);
      expect(asked.first, kept ? 'null@${cursor(2)}#2' : 'null@null#0');
      expect(await todos.count(), 4);
    });
  }

  test('pages without a cursor (by page number) start over: a number may mean other rows by then', () async {
    await pull(noCursor: true, fail: (n, q) => n == 2 ? offline(n, q) : null);
    asked.clear();
    expect((await pull(noCursor: true)).pulled, 4);
  });

  test('reset and clearTable forget the cursor', () async {
    await pull(fail: (n, q) => n == 2 ? offline(n, q) : null);
    await todos.forgetPendingChanges();
    asked.clear();
    await pull(fail: (n, q) => n == 2 ? offline(n, q) : null);
    expect(asked.first, 'null@null#0');
    await todos.clearTable();
    asked.clear();
    await pull();
    expect(asked.first, 'null@null#0');
  });

  test('a database of dev.8.3 (no cursor columns) gets them with the first pull in pages; the since stays', () async {
    await pull(pages: 1);
    await todos.db.execute('ALTER TABLE __fluent_sync_state RENAME TO s');
    await todos.db.execute('CREATE TABLE __fluent_sync_state (tbl TEXT PRIMARY KEY, last_pull INTEGER)');
    await todos.db.execute('INSERT INTO __fluent_sync_state SELECT tbl, last_pull FROM s');
    await todos.db.execute('DROP TABLE s');
    await db.restart([todos = TodoProvider()]); // the update of the app: a new connection
    asked.clear();
    await pull(fail: (n, q) => n == 2 ? offline(n, q) : null);
    await pull();
    expect(asked, ['0@null#0', '0@c1#1', '0@c2#2', '0@c2#2', '0@c3#3']);
  });
}
