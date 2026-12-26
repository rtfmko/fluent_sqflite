// Whose rows a `watchRemote` of an account table stores when the active account changes during the load (H3).
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class Item extends FluentStorable {
  Item({this.id, required this.title});
  final int? id;
  final String title;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class ItemProvider extends FluentProvider<Item> {
  @override
  String get tableName => 'items';
  @override
  Item get modelSample => Item(title: '');
  @override
  Item fromJson(Map<String, dynamic> j) => Item(id: j['id'] as int?, title: j['title'] as String);
}

class Shared extends FluentStorable {
  Shared({this.id});
  final int? id;
  @override
  Map<String, dynamic> buildJson() => {'id': id};
}

class SharedProvider extends FluentProvider<Shared> {
  @override
  String get tableName => 'shared';
  @override
  Shared get modelSample => Shared();
  @override
  Shared fromJson(Map<String, dynamic> j) => Shared(id: j['id'] as int?);
}

Future<void> tick() async {
  for (int i = 0; i < 15; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await pumpEventQueue();
  }
}

void main() {
  setUpFluentTests();
  setUp(() async => FluentAccountRegistry.instance.reset());
  tearDown(() async {
    await FluentDb.close();
    FluentDbInternals.reset();
    await FluentAccountRegistry.instance.reset();
    final Directory dir = Directory(await getDatabasesPath());
    if (dir.existsSync()) {
      for (final FileSystemEntity f in dir.listSync()) {
        if (f is File) f.deleteSync();
      }
    }
  });

  Future<void> init() => FluentDb.init([FluentGroup.account(name: 'user', providers: [ItemProvider.new]), FluentGroup(dbKey: FluentDbKey('c'), providerList: [SharedProvider()])]);

  Future<Map<String, List<String>>> stored() async => {for (final String a in ['a', 'b']) a: [for (final Item i in await FluentDb.find<Item>(account: a)) i.title]};

  /// Starts a load whose page [slow] waits for the returned gate; the phases it shows and its last error.
  Future<({Completer<void> gate, List<String> shown, List<Object?> errors, List<int> pages})> start(
    Stream<FluentRemoteEvent<Item>> Function(Future<FluentRemoteResponse<Item>> Function(FluentRemoteRequest r) fetchPage) open, {
    required int slow,
    String? token,
  }) async {
    await init();
    await FluentDb.signIn('b');
    await FluentDb.signIn('a');
    final Completer<void> gate = Completer();
    final List<String> shown = [];
    final List<Object?> errors = [];
    final List<int> pages = [];
    final StreamSubscription<FluentRemoteEvent<Item>> sub = open((r) async {
      pages.add(r.page);
      if (r.page == slow && !gate.isCompleted) await gate.future;
      final Item row = Item(id: r.page + 1, title: 'of ${token ?? FluentDb.account}');
      return FluentRemoteResponse([row], hasMore: r.page == 0, cursor: 'n');
    }).listen((e) {
      shown.add('${e.phase.name} ${[for (final Item i in e.items) i.title]}');
      errors.add(e.error);
    }, onError: errors.add);
    addTearDown(sub.cancel);
    await tick();
    return (gate: gate, shown: shown, errors: errors, pages: pages);
  }

  for (final int slow in [0, 1]) {
    test('a stream of a provider: a switch during page $slow stops the load, the other user rows are not stored', () async {
      final load = await start((fetch) => FluentDb.providerOf<Item>().watchRemote(fetchPage: fetch), slow: slow);
      await FluentDb.switchTo('b');
      load.gate.complete();
      await tick();
      final Map<String, List<String>> now = await stored();
      expect(now['a'], slow == 0 ? isEmpty : ['of a']);
      expect(now['b'], isEmpty);
      expect(load.shown.last, startsWith('failed'));
      expect((load.errors.last! as FluentSyncException).code, FluentErrorCode.syncCancelled);
      expect((load.errors.last! as FluentSyncException).hint, contains('account:'));
    });
  }

  test('no request is sent for the wrong account: the switch comes between two pages', () async {
    final load = await start((fetch) {
      int calls = 0;
      return FluentDb.providerOf<Item>().watchRemote(
        fetchPage: (r) async {
          final FluentRemoteResponse<Item> page = await fetch(r);
          if (++calls == 1) unawaited(FluentDb.switchTo('b'));
          return page;
        },
      );
    }, slow: 9);
    await tick();
    expect(load.pages, [0]);
    expect((await stored())['b'], isEmpty);
  });

  test('without a switch, or after switching back before the answer, everything is stored', () async {
    final load = await start((fetch) => FluentDb.providerOf<Item>().watchRemote(fetchPage: fetch), slow: 1);
    await FluentDb.switchTo('b');
    await FluentDb.switchTo('a');
    load.gate.complete();
    await tick();
    expect((await stored())['a'], ['of a', 'of a']);
    expect(load.shown.last, startsWith('fresh'));
  });

  test('account: names the account, so the load goes on after a switch (fetch sends its token)', () async {
    final load = await start((fetch) => FluentDb.providerOf<Item>().watchRemote(fetchPage: fetch, account: 'a'), slow: 1, token: 'a');
    await FluentDb.switchTo('b');
    load.gate.complete();
    await tick();
    expect(await stored(), {'a': ['of a', 'of a'], 'b': <String>[]});
    expect(load.shown.last, startsWith('fresh'));
  });

  test('FluentDb.watchRemote follows: each account gets its own rows', () async {
    final load = await start((fetch) => FluentDb.watchRemote<Item>(fetchPage: fetch), slow: 1);
    await FluentDb.switchTo('b');
    load.gate.complete();
    await tick();
    final Map<String, List<String>> now = await stored();
    expect(now['a'], ['of a']);
    expect(now['b'], ['of b', 'of b']);
  });

  test('a shared table does not care about the account', () async {
    await init();
    await FluentDb.signIn('a');
    final Completer<FluentRemoteResponse<Shared>> gate = Completer();
    final Future<FluentRemoteEvent<Shared>> last = FluentDb.providerOf<Shared>().watchRemote(fetch: () => gate.future, keepWatching: false).last;
    await tick();
    await FluentDb.signIn('b');
    gate.complete(FluentRemoteResponse([Shared(id: 1)]));
    expect((await last).items, hasLength(1));
  });
}
