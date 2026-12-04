// What a rolled-back nested transaction takes back with it (events, touched tables, after-commit changes).
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/relation_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late ArticleProvider articles;
  late PersonProvider people;
  late List<FluentChangeEvent<dynamic>> events;
  late StreamSubscription<FluentChangeEvent<dynamic>> sub;

  setUp(() async {
    db = FluentTestDb();
    final List<FluentProvider> providers = relationProviders();
    articles = providers.whereType<ArticleProvider>().single;
    people = providers.whereType<PersonProvider>().single;
    await db.open(providers);
    events = [];
    sub = FluentEngine().changeStream.listen(events.add);
  });

  tearDown(() async {
    await sub.cancel();
    await db.close();
  });

  test('a nested transaction that fails announces nothing of what it wrote, the rest of the outer transaction does', () async {
    await FluentDb.transaction(() async {
      await people.save(Person(id: 1, name: 'outer'));
      try {
        await FluentDb.transaction(() async {
          await people.save(Person(id: 2, name: 'inner'));
          await articles.save(Article(title: 'inner', comments: [Comment(text: 'c')]));
          throw StateError('inner');
        }, dbKey: db.key);
      } on StateError {
        // the outer transaction goes on
      }
    }, dbKey: db.key);
    await db.settle();
    expect(await people.count(), 1);
    expect(await articles.count(), 0);
    final Map<String, List<Object?>> byTable = {};
    for (final FluentChangeEvent<dynamic> e in events) {
      byTable.putIfAbsent(e.table, () => []).addAll(e.items);
    }
    expect(byTable.keys.toSet(), {'people'}, reason: 'nothing of the rolled-back savepoint, not even the tables it only touched');
    expect([for (final Object? p in byTable['people']!) (p! as Person).name], ['outer']);
  });

  test('a transaction announces the tables a graph save wrote into, but only after the commit', () async {
    await FluentDb.transaction(() async {
      await articles.save(Article(title: 'graph', comments: [Comment(text: 'c1')]));
      await pumpEventQueue();
      expect(events, isEmpty, reason: 'nothing is announced before the commit');
    }, dbKey: db.key);
    await db.settle();
    expect({for (final FluentChangeEvent<dynamic> e in events) e.table}, containsAll(['articles', 'comments']));
  });
}
