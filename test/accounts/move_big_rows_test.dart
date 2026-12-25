// dev.8.4: FluentDb.moveAccount with rows and event entries over Android's 2 MB CursorWindow. The plan of the move reads
// only the columns that say which rows are the same; the rows to copy, the target's rows a rule merges with and the
// payloads of unsent entries are read in chunks when they do not fit (before: the move failed with rowTooBig).
@Timeout(Duration(seconds: 60))
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/small_window.dart';

/// The window, and the chunks of the tests.
const int window = 60 * 1024;
const int chunk = 8 * 1024;

String bigText(String mark) => '$mark${List.filled(window ~/ 4, 'дa€').join()}\u0000end';
Uint8List bigBlob(int seed) => Uint8List.fromList([for (int i = 0; i < window + 500; i++) (i * 7 + seed) % 251]);

/// Own key, or one the database makes; `code` is UNIQUE.
class File0 extends FluentStorable {
  File0({this.id, required this.code, this.body = '', this.data});

  final int? id;
  final String code;
  final String body;
  final Uint8List? data;

  @override
  List<FluentDbColumn> get tableSchema => [
    FluentDbColumn(name: 'id', type: FluentDbDataType.integer, isPrimaryKey: true, isAutoIncrement: true),
    FluentDbColumn(name: 'code', type: FluentDbDataType.text, isUnique: true),
    FluentDbColumn(name: 'body', type: FluentDbDataType.text),
    FluentDbColumn(name: 'data', type: FluentDbDataType.blob),
  ];

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'code': code, 'body': body, 'data': data ?? Uint8List(0)};
}

class File0Provider extends FluentProvider<File0> with FluentSyncable<File0> {
  @override
  String get tableName => 'files';

  @override
  File0 get modelSample => File0(code: '', data: Uint8List(0));

  @override
  File0 fromJson(Map<String, dynamic> json) => File0(id: json['id'] as int?, code: json['code'] as String, body: json['body'] as String, data: json['data'] as Uint8List?);
}

void main() {
  setUpFluentTests();

  late SmallWindow small;
  FluentAutoSync? sync;

  setUp(() async {
    await FluentAccountRegistry.instance.reset();
    small = await SmallWindow.install(window);
    FluentProviderInternals.chunkBytes = chunk;
    await FluentDb.init([FluentGroup.account(name: 'user', providers: [File0Provider.new])], accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none));
  });

  tearDown(() async {
    await sync?.stop();
    sync = null;
    FluentProviderInternals.chunkBytes = 512 * 1024;
    await FluentDb.close();
    FluentDbInternals.reset();
    await FluentAccountRegistry.instance.reset();
    small.uninstall();
    for (final FileSystemEntity f in Directory(await getDatabasesPath()).listSync()) {
      if (f is File) f.deleteSync();
    }
  });

  Future<void> as(String account, List<File0> files) async {
    await FluentDb.signIn(account);
    if (files.isNotEmpty) await FluentDb.saveAll<File0>(files);
  }

  Future<List<File0>> of(String account) => FluentDb.find<File0>(account: account, orderBy: 'code');

  void same(File0 a, File0 b) {
    expect(a.code, b.code);
    expect(a.body == b.body, isTrue, reason: 'the text of ${a.code}');
    expect(a.data ?? Uint8List(0), b.data ?? Uint8List(0), reason: 'the blob of ${a.code}');
  }

  test('big texts, blobs and small rows arrive as they were, with new keys', () async {
    final List<File0> files = [File0(code: 'a', body: bigText('a')), File0(code: 'b', body: 'small'), File0(code: 'c', data: bigBlob(3)), File0(code: 'd', body: bigText('d'), data: bigBlob(4))];
    await as('u42', [File0(code: 'mine', body: bigText('mine'))]);
    await as('guest', [for (final File0 f in files) File0(code: f.code, body: f.body, data: f.data)]);
    final FluentMoveReport r = await FluentDb.moveAccount(from: 'guest', to: 'u42');
    expect((r.moved, r.merged, r.kept), (4, 0, 0));
    final List<File0> got = await of('u42');
    expect(got.map((f) => f.code), ['a', 'b', 'c', 'd', 'mine']);
    for (int i = 0; i < files.length; i++) {
      same(got[i], files[i]);
    }
    expect(got.map((f) => f.id).toSet(), hasLength(5));
    expect(await FluentDb.accounts(), hasLength(1), reason: 'the source is deleted');
  });

  for (final bool rule in [false, true]) {
    test('big rows on both sides with the same UNIQUE value: ${rule ? 'the rule gets both whole' : 'the target\'s stays'}', () async {
      await as('u42', [File0(code: 'x', body: bigText('kept')), File0(code: 'y', body: 'kept y')]);
      await as('guest', [File0(code: 'x', body: bigText('moved')), File0(code: 'y', body: bigText('moved y'))]);
      final List<(int, int)> seen = [];
      final FluentMoveReport r = await FluentDb.moveAccount(
        from: 'guest',
        to: 'u42',
        onConflict: !rule
            ? null
            : (FluentMoveConflicts()
                ..on<File0>((moved, kept) {
                  seen.add((moved.body.length, kept.body.length));
                  return File0(id: kept.id, code: kept.code, body: moved.body, data: bigBlob(9));
                })),
      );
      expect((r.merged, r.kept), rule ? (2, 0) : (0, 2));
      final List<File0> got = await of('u42');
      expect(got, hasLength(2));
      expect(got.first.body == bigText(rule ? 'moved' : 'kept'), isTrue);
      expect(got.last.body == (rule ? bigText('moved y') : 'kept y'), isTrue);
      if (rule) {
        expect(seen, [(bigText('moved').length, bigText('kept').length), (bigText('moved y').length, 6)]);
        expect(got.first.data, bigBlob(9));
      }
    });
  }

  test('more than a page of rows, big ones on every page and at its borders', () async {
    final Set<int> big = {1, 499, 500, 501, 1000, 1003};
    await as('u42', const []);
    await as('guest', [for (int i = 1; i <= 1003; i++) File0(code: i.toString().padLeft(5, '0'), body: big.contains(i) ? bigText('$i') : 'b$i')]);
    final FluentMoveReport r = await FluentDb.moveAccount(from: 'guest', to: 'u42');
    expect(r.moved, 1003);
    final List<File0> got = await of('u42');
    expect(got, hasLength(1003));
    for (int i = 1; i <= 1003; i++) {
      expect(got[i - 1].body == (big.contains(i) ? bigText('$i') : 'b$i'), isTrue, reason: 'row $i');
    }
  });

  test('a column the model no longer has moves too when the target has it', () async {
    await as('u42', const []);
    await as('guest', [File0(code: 'a', body: bigText('a')), File0(code: 'b')]);
    for (final String account in ['u42', 'guest']) {
      await FluentDb.rawQuery<File0>('SELECT 1', account: account);
      final String path = [for (final FileSystemEntity f in Directory(await getDatabasesPath()).listSync()) if (f.path.endsWith('user_${FluentAccountIds.short(account)}.db')) f.path].single;
      final Database raw = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
      await raw.execute('ALTER TABLE files ADD COLUMN legacy TEXT');
      await raw.execute("UPDATE files SET legacy = 'old ' || code");
      await raw.close();
    }
    await FluentDb.moveAccount(from: 'guest', to: 'u42');
    final List<Map<String, dynamic>> rows = await FluentDb.rawQuery<File0>('SELECT code, legacy FROM files ORDER BY code', account: 'u42');
    expect(rows.map((r) => r['legacy']), ['old a', 'old b']);
  });

  test('unsent event entries with a big payload are carried over and sent whole', () async {
    final Map<String, bool> sent = {};
    bool down = true;
    sync = await FluentDb.autoSync(
      () => FluentSyncSetup(
        groups: const [],
        routes: const [],
        accountRoutes: (a) => [
          FluentRoute.event<File0>('files', when: (o, n) => n != null, window: FluentWindow.immediate, send: FluentSend.one((e) async {
            if (down) return const FluentSendResult.retryLater();
            sent['${e.account}:${e.model!.code}'] = e.model!.body == bigText('p');
            return const FluentSendResult.sent();
          })),
        ],
        stableFor: Duration.zero,
      ),
    );
    await as('u42', const []);
    await as('guest', [File0(code: 'a', body: bigText('p')), File0(code: 'b')]);
    await sync!.syncNow();
    final FluentMoveReport r = await FluentDb.moveAccount(from: 'guest', to: 'u42');
    expect((r.entries, r.droppedEntries), (2, 0));
    down = false;
    await FluentDb.signIn('u42');
    await sync!.syncNow();
    expect(sent, {'u42:a': true, 'u42:b': false});
  });

  test('unsent entries are read about 4 MB at a time; one that is bigger goes alone; none is lost', () async {
    String text(int mb) => 'x' * (mb * 1024 * 1024);
    final List<int> sizes = [1, 1, 1, 1, 5, 1, 0, 0]; // MB
    final List<String> sent = [];
    bool down = true;
    sync = await FluentDb.autoSync(
      () => FluentSyncSetup(
        groups: const [],
        routes: const [],
        accountRoutes: (a) => [
          FluentRoute.event<File0>('files', when: (o, n) => n != null, window: FluentWindow.immediate, send: FluentSend.one((e) async {
            if (down) return const FluentSendResult.retryLater();
            sent.add('${e.account}:${e.model!.code}:${e.model!.body.length ~/ (1024 * 1024)}');
            return const FluentSendResult.sent();
          })),
        ],
        stableFor: Duration.zero,
      ),
    );
    FluentProviderInternals.chunkBytes = 512 * 1024;
    small.uninstall();
    small = await SmallWindow.install(600 * 1024);
    await as('u42', const []);
    await as('guest', [for (int i = 0; i < sizes.length; i++) File0(code: 'c$i', body: text(sizes[i]))]);
    small.statements.clear();
    final FluentMoveReport r = await FluentDb.moveAccount(from: 'guest', to: 'u42');
    expect((r.entries, r.droppedEntries), (8, 0));
    // 1+1+1 (a payload is a little over 1 MB) | 1 | 5 | 1+0+0, then nothing left.
    expect(small.statements.where((s) => s.startsWith('SELECT id, LENGTH(CAST(payload')), hasLength(5));
    down = false;
    await FluentDb.signIn('u42');
    await sync!.syncNow();
    expect(sent..sort(), [for (int i = 0; i < sizes.length; i++) 'u42:c$i:${sizes[i]}']);
  });

  test('rows that fit cost no extra statement', () async {
    await as('u42', const []);
    await as('guest', [for (int i = 0; i < 20; i++) File0(code: 'c$i')]);
    small.statements.clear();
    await FluentDb.moveAccount(from: 'guest', to: 'u42');
    expect(small.failed, 0);
    expect(small.statements.where((s) => s.contains('__fluent_b0') || s.contains('SUBSTR(')), isEmpty);
    expect(small.statements.where((s) => s.contains('FROM "files"') && s.contains(' LIMIT ')), hasLength(2), reason: 'the check and the plan; the copy uses the page of the plan');
  });
}
