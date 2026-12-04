// Mutation-driven tests of watch / watchValue: how deep related tables are followed, what counts as a new value.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/relation_models.dart';

class Lease extends FluentStorable {
  Lease({this.id, this.val = ''});

  int? id;
  String val;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'val': val};

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.integer('id'), FluentDbColumn.text('val')];
}

class LeaseProvider extends FluentProvider<Lease> {
  @override
  String get tableName => 'leases';

  @override
  Lease get modelSample => Lease();

  @override
  Lease fromCacheJson(Map<String, dynamic> json) => Lease(id: json['id'] as int?, val: json['val'] as String? ?? '');
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late ArticleProvider articles;
  late ProfileProvider profiles;
  late LeaseProvider leases;

  setUp(() async {
    db = FluentTestDb(name: 'wd_${DateTime.now().microsecondsSinceEpoch}');
    final List<FluentProvider> providers = relationProviders();
    leases = LeaseProvider();
    await db.open([...providers, leases]);
    articles = providers.whereType<ArticleProvider>().single;
    profiles = providers.whereType<ProfileProvider>().single;
  });

  tearDown(() => db.close());

  Future<List<T>> emissions<T>(Stream<T> stream, Future<void> Function() action) async {
    final List<T> seen = [];
    final StreamSubscription<T> sub = stream.listen(seen.add);
    await db.settle();
    seen.clear();
    await action();
    await db.settle();
    await sub.cancel();
    return seen;
  }

  group('watch follows related tables as deep as it loads them', () {
    test('a change two levels down wakes a watch that loads two levels, not one that loads one', () async {
      await articles.save(Article(id: 1, title: 'a', author: Person(id: 1, name: 'ann', profile: Profile(id: 1, bio: 'old'))));
      Future<void> edit() => profiles.save(Profile(id: 1, bio: 'new'));
      expect(await emissions(articles.watch(), edit), isEmpty, reason: 'the profile is the second level, not loaded at depth 1');
      expect(await emissions(articles.watch(maxDepth: 2), edit), hasLength(1));
      expect(await emissions(articles.watch(maxDepth: 3), () => profiles.save(Profile(id: 1, bio: 'newer'))), hasLength(1));
    });
  });

  group('watchValue emits only when the value changed', () {
    test('equal lists and maps are not emitted again, different ones are', () async {
      dynamic current = <String, int>{'a': 1};
      int n = 0;
      Future<void> poke() => leases.save(Lease(id: ++n, val: 'v$n'));
      final List<dynamic> seen = await emissions<dynamic>(leases.watchValue<dynamic>(() async => current), () async {
        await poke(); // same map
        current = <String, int>{'b': 1}; // same size, another key
        await poke();
        await db.settle();
        current = <String, int>{'b': 2}; // another value
        await poke();
        await db.settle();
        current = <String, int>{'b': 2}; // equal
        await poke();
        await db.settle();
        current = <dynamic>[1, 2];
        await poke();
        await db.settle();
        current = <dynamic>[1, 3]; // another item
        await poke();
        await db.settle();
        current = <dynamic>[1, 3, 4]; // longer
        await poke();
        await db.settle();
        current = <dynamic>[1, 3, 4]; // equal
        await poke();
        await db.settle();
        current = <dynamic>[
          <String, int>{'x': 1},
        ];
        await poke();
        await db.settle();
        current = <dynamic>[
          <String, int>{'x': 1},
        ]; // equal, nested
        await poke();
      });
      expect(seen, [
        {'b': 1},
        {'b': 2},
        [1, 2],
        [1, 3],
        [1, 3, 4],
        [
          {'x': 1},
        ],
      ]);
    });

    test('a value that is null from the start is emitted once', () async {
      final List<int?> first = [];
      final StreamSubscription<int?> sub = leases.watchValue<int?>(() async => null).listen(first.add);
      await db.settle();
      await leases.save(Lease(id: 1, val: 'x'));
      await db.settle();
      await sub.cancel();
      expect(first, [null], reason: 'null is a value: emitted once, not again while it stays null');
    });
  });
}

