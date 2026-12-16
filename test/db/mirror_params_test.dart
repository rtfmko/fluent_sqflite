// The named parameters the FluentDb statics and model extensions gained for parity with the provider calls: each one
// reaches the provider.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/sync.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Item extends FluentStorable {
  Item({this.id, required this.title, this.ttl});

  final int? id;
  final String title;
  final Duration? ttl;

  @override
  Duration? get timeToLive => ttl;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};

  static Item fromJson(Map<String, dynamic> json) => Item(id: json['id'] as int?, title: json['title'] as String);
}

class Items extends FluentProvider<Item> with FluentSyncable<Item> {
  @override
  String get tableName => 'items';

  @override
  Item get modelSample => Item(title: '');

  @override
  Item fromJson(Map<String, dynamic> json) => Item.fromJson(json);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late Items items;

  setUp(() async {
    items = Items();
    db = FluentTestDb();
    await db.open([items]);
  });

  tearDown(() => db.close());

  test('syncWithServer(cancel:): a cancelled token sends nothing', () async {
    await items.save(Item(title: 'a'));
    int pushes = 0;
    final FluentSyncResult<Item> result = await FluentDb.syncWithServer<Item>(
      cancel: FluentCancelToken()..cancel(),
      onPush: (batch) async {
        pushes++;
        return const FluentPushResult.accepted();
      },
    );
    expect(result.isSuccess, isFalse);
    expect(pushes, 0);
  });

  test('watch / watchById / watchValue / watchSyncStatus take coalesce: and emit', () async {
    await items.save(Item(title: 'a'));
    const Duration now = Duration.zero;
    expect((await FluentDb.watch<Item>(coalesce: now).first).single.title, 'a');
    expect((await FluentDb.watchById<Item>(1, coalesce: now).first)?.title, 'a');
    expect(await FluentDb.watchValue<Item, int>(items.count, coalesce: now).first, 1);
    expect((await FluentDb.watchSyncStatus<Item>(coalesce: now).first).pending, 1);
  });

  test('watchRemote(fetchPage:) without fetch:', () async {
    final List<Item> rows = await FluentDb.watchRemote<Item>(fetchPage: (request) async => FluentRemoteResponse([Item(id: 7, title: 'remote')]))
        .firstWhere((e) => e.items.isNotEmpty)
        .then((e) => e.items);
    expect(rows.single.title, 'remote');
  });

  test('item.refresh(includeExpired:) reads an expired row', () async {
    final Item item = Item(id: 1, title: 'a', ttl: const Duration(minutes: 1));
    await item.save();
    db.clock.advance(const Duration(hours: 1));
    expect(await item.refresh(), isNull);
    expect((await item.refresh(includeExpired: true))?.title, 'a');
  });
}
