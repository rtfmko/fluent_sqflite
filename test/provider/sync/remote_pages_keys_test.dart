// dev.8.4 (audit L5): a paged `watchRemote` with `mirror` / `replace` keeps the server keys of a large answer in a
// temporary table of the main connection (before: all in memory, with a warning past 50 000). Same result whatever the
// size, keys of any kind, no table left behind (end, failure, cancel), nothing deleted when the connection was replaced.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/query_counter.dart';

/// The server key of the test (set before the database opens).
List<String> serverKey = const ['id'];

class Doc extends FluentStorable {
  Doc({this.id, required this.code, required this.region, this.owner = 1});

  final int? id;
  final String code;
  final int region;
  final int owner;

  @override
  FluentTableConfig get tableConfig => FluentTableConfig(serverKey: serverKey);

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'code': code, 'region': region, 'owner': owner};
}

class DocProvider extends FluentProvider<Doc> {
  @override
  String get tableName => 'docs';

  @override
  Doc get modelSample => Doc(code: '', region: 0);

  @override
  Doc fromJson(Map<String, dynamic> json) => Doc(id: json['id'] as int?, code: json['code'] as String, region: json['region'] as int, owner: json['owner'] as int);
}

void main() {
  setUpFluentTests();

  late QueryCounter counter;
  late FluentTestDb db;
  late DocProvider docs;
  late int saved;

  Future<void> open([List<String> key = const ['id'], FluentDbConfig config = const FluentDbConfig()]) async {
    db = FluentTestDb(persistent: true);
    serverKey = key;
    docs = DocProvider();
    await db.open([docs], config: config);
  }

  setUp(() async {
    saved = FluentProviderInternals.pageKeysInMemory;
    FluentProviderInternals.pageKeysInMemory = 5;
    counter = await QueryCounter.install();
  });

  tearDown(() async {
    FluentProviderInternals.pageKeysInMemory = saved;
    await db.close();
    counter.uninstall();
  });

  Future<List<String>> tempTables() async => [for (final Map<String, Object?> r in await docs.db.rawQuery("SELECT name FROM sqlite_temp_master WHERE type = 'table' AND name LIKE '%answered%'")) r['name']! as String];
  int created() => counter.statements.where((s) => s.contains('CREATE TABLE temp.')).length;
  Future<List<int>> ids() async => [for (final Doc d in await docs.find(orderBy: 'id')) d.id!];

  Doc doc(int id) => Doc(id: id, code: 'c$id', region: 1);

  Future<FluentRemoteEvent<Doc>> watch(List<List<Doc>> pages, {FluentRemoteStore store = FluentRemoteStore.mirror, FluentFilter? where, int? failAt}) => docs
      .watchRemote(
        fetchPage: (r) async => r.page == failAt ? const FluentRemoteResponse<Doc>.failed(500) : FluentRemoteResponse(pages[r.page], hasMore: r.page + 1 < pages.length, cursor: '${r.page + 1}'),
        store: store,
        where: where,
        keepWatching: false,
      )
      .last;

  for (final FluentRemoteStore store in [FluentRemoteStore.mirror, FluentRemoteStore.replace]) {
    test('${store.name}: rows of every page stay, the others go; the table is dropped', () async {
      await open();
      await docs.saveAll([for (int i = 1; i <= 40; i++) doc(i)]);
      final FluentRemoteEvent<Doc> last = await watch([for (int p = 0; p < 4; p++) [for (int i = 1; i <= 7; i++) doc(p * 10 + i)]], store: store);
      expect(last.phase, FluentRemotePhase.fresh);
      expect(await ids(), [for (int p = 0; p < 4; p++) for (int i = 1; i <= 7; i++) p * 10 + i]);
      expect(created(), 1);
      expect(await tempTables(), isEmpty);
    });
  }

  test('at the limit the keys stay in memory (no statement), one more makes the table', () async {
    await open();
    await docs.saveAll([for (int i = 1; i <= 9; i++) doc(i)]);
    await watch([[doc(1), doc(2), doc(3)], [doc(4), doc(5)]]);
    expect(await ids(), [1, 2, 3, 4, 5]);
    expect(created(), 0);
    await watch([[doc(1), doc(2), doc(3)], [doc(4), doc(5), doc(6)]]);
    expect(await ids(), [1, 2, 3, 4, 5, 6]);
    expect(created(), 1);
  });

  test('merge, none and a single answer make no table; an empty last page and repeated rows are fine', () async {
    await open();
    await docs.saveAll([for (int i = 1; i <= 20; i++) doc(i)]);
    final List<Doc> ten = [for (int i = 1; i <= 10; i++) doc(i)];
    await watch([ten, ten], store: FluentRemoteStore.merge);
    await watch([ten, ten], store: FluentRemoteStore.none);
    expect((await ids()).length, 20);
    await watch([ten]);
    expect(await ids(), [for (int i = 1; i <= 10; i++) i]);
    expect(created(), 0);
    await watch([ten, ten.sublist(0, 6), const []]);
    expect(await ids(), [for (int i = 1; i <= 10; i++) i]);
    expect(created(), 1);
  });

  for (final bool cuts in [false, true]) {
    test('composite, text and unusual keys; rows outside the filter are left alone${cuts ? ' (a platform that cuts at a NUL)' : ''}', () async {
      if (cuts) FluentSqlSanitizer.nulCuts = true;
      await open(['code', 'region']);
      final List<String> codes = ["o'brien", 'ü', '1', '01', 'A', 'a', '', ' ', 'nul\u0000x', 'nul\u0000y', 'x' * 3000];
      await docs.saveAll([
        for (int i = 0; i < codes.length; i++) ...[Doc(id: i + 1, code: codes[i], region: 1), Doc(id: i + 101, code: codes[i], region: 2)],
        Doc(id: 900, code: 'other', region: 1, owner: 2),
      ]);
      final List<Doc> answer = [for (final String c in codes) if (c != '01' && c != 'nul\u0000y') Doc(code: c, region: 1)];
      await watch([answer.sublist(0, 6), answer.sublist(6)], where: FluentFilter.eq('owner', 1));
      expect(created(), 1);
      final List<Doc> left = await docs.findAll();
      expect({for (final Doc d in left) if (d.owner == 1) (d.code, d.region)}, {for (final Doc d in answer) (d.code, 1)});
      expect(left.where((d) => d.owner == 2).length, 1);
    });
  }

  test('a failed page and a failed store delete nothing and leave no table', () async {
    await open();
    await docs.saveAll([for (int i = 1; i <= 30; i++) doc(i)]);
    final FluentRemoteEvent<Doc> last = await watch([[for (int i = 1; i <= 8; i++) doc(i)], const []], failAt: 1);
    expect(last.phase, FluentRemotePhase.failed);
    expect(created(), 1);
    expect((await ids()).length, 30);
    expect(await tempTables(), isEmpty);
  });

  test('cancelled between two pages: the table goes, nothing is deleted', () async {
    await open();
    await docs.saveAll([for (int i = 1; i <= 30; i++) doc(i)]);
    final Completer<void> second = Completer<void>(), go = Completer<void>();
    final StreamSubscription<FluentRemoteEvent<Doc>> sub = docs.watchRemote(
      fetchPage: (r) async {
        if (r.page == 1) {
          second.complete();
          await go.future;
        }
        return FluentRemoteResponse([for (int i = 1; i <= 8; i++) doc(i)], hasMore: r.page == 0, cursor: 'x');
      },
      store: FluentRemoteStore.mirror,
    ).listen((_) {});
    await second.future;
    expect(await tempTables(), hasLength(1));
    await sub.cancel();
    go.complete();
    await db.settle();
    expect(await tempTables(), isEmpty);
    expect((await ids()).length, 30);
  });

  test('two watches at once do not mix their keys', () async {
    await open();
    await docs.saveAll([for (int i = 1; i <= 30; i++) Doc(id: i, code: 'c', region: 1, owner: i <= 15 ? 1 : 2)]);
    await Future.wait([
      watch([[for (int i = 1; i <= 6; i++) doc(i)], [doc(7)]], where: FluentFilter.eq('owner', 1)),
      watch([[for (int i = 16; i <= 21; i++) Doc(id: i, code: 'c', region: 1, owner: 2)], [Doc(id: 22, code: 'c', region: 1, owner: 2)]], where: FluentFilter.eq('owner', 2)),
    ]);
    expect(created(), 2);
    expect(await ids(), [1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22]);
    expect(await tempTables(), isEmpty);
  });

  test('the database closed and opened again during the fetch: the keys are gone, so nothing is deleted', () async {
    await open();
    await docs.saveAll([for (int i = 1; i <= 30; i++) doc(i)]);
    final List<FluentRemoteEvent<Doc>> events = [];
    await docs.watchRemote(
      fetchPage: (r) async {
        if (r.page == 1) {
          await db.restart([docs]);
        }
        return FluentRemoteResponse([for (int i = 1; i <= 8; i++) doc(i + r.page * 8)], hasMore: r.page == 0, cursor: 'x');
      },
      store: FluentRemoteStore.mirror,
      keepWatching: false,
    ).forEach(events.add);
    expect(events.last.phase, FluentRemotePhase.failed);
    expect((await ids()).length, 30);
  });

  test('with read connections; statements grow with the pages, not with the rows; at most 999 arguments', () async {
    FluentProviderInternals.pageKeysInMemory = 1000;
    await open(const ['id'], const FluentDbConfig(readConnections: 2));
    await docs.saveAll([for (int i = 1; i <= 6000; i++) doc(i)]);
    counter.reset();
    await watch([for (int p = 0; p < 5; p++) [for (int i = 1; i <= 1100; i++) doc(p * 1100 + i)]]);
    expect(await docs.count(), 5500);
    expect(counter.maxArguments, lessThanOrEqualTo(999));
    final int answered = counter.statements.where((s) => s.contains('__fluent_answered_')).length;
    expect(answered, lessThanOrEqualTo(1 + 5 * 2 + 13 + 1), reason: 'create, two inserts per page, one lookup per 500 cached rows, drop');
  });
}
