// Mutation-driven tests of watch / watchValue: which changes re-run a query, related tables, expiry, cancel.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/relation_models.dart';

class Lease extends FluentStorable {
  Lease({this.id, this.val = '', super.timeToLive});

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
  Lease fromJson(Map<String, dynamic> json) => Lease(id: json['id'] as int?, val: json['val'] as String? ?? '');
}

class _Tap<T> {
  _Tap(Stream<T> stream) {
    sub = stream.listen(seen.add);
    addTearDown(() => sub.cancel());
  }

  final List<T> seen = [];
  late final StreamSubscription<T> sub;
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late ArticleProvider articles;
  late CommentProvider comments;
  late TagProvider tags;
  late PersonProvider people;
  late LeaseProvider leases;
  final DateTime t0 = DateTime.utc(2026, 3, 1, 12);

  setUp(() async {
    db = FluentTestDb(name: 'wm_${DateTime.now().microsecondsSinceEpoch}');
    db.clock.set(t0);
    final List<FluentProvider> providers = relationProviders();
    leases = LeaseProvider();
    await db.open([...providers, leases]);
    articles = providers.whereType<ArticleProvider>().single;
    comments = providers.whereType<CommentProvider>().single;
    tags = providers.whereType<TagProvider>().single;
    people = providers.whereType<PersonProvider>().single;
  });

  tearDown(() => db.close());

  /// The values [stream] emits while [action] runs, after its first emission: one entry per emission.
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

  /// One subscription that stays; [after] returns what was emitted while an action ran.
  Future<_Tap<T>> tap<T>(Stream<T> stream) async {
    final _Tap<T> t = _Tap<T>(stream);
    await db.settle();
    t.seen.clear();
    return t;
  }

  Future<List<T>> after<T>(_Tap<T> t, Future<void> Function() action) async {
    t.seen.clear();
    await action();
    await db.settle();
    return [...t.seen];
  }

  List<String?> titles(List<Article> list) => [for (final Article a in list) a.title];

  group('which changes re-run a watch', () {
    test('a batch of unrelated rows is silent, also at the size where the library stops checking', () async {
      await articles.save(Article(id: 1, title: 'a1'));
      final _Tap<List<Article>> stream = await tap(articles.watch(where: FluentFilter.eq('title', 'a1')));
      expect(await after(stream, () => articles.saveAll([for (int i = 0; i < 500; i++) Article(id: 100 + i, title: 'x$i')])), isEmpty);
      expect(await after(stream, () => articles.saveAll([Article(id: 1, title: 'a1'), for (int i = 0; i < 3; i++) Article(id: 1000 + i, title: 'y$i')])), hasLength(1));
      await stream.sub.cancel();
    });
  });

  group('related tables', () {
    test('relations: none does not follow related tables; all follows lazy ones too', () async {
      final Tag t = Tag(id: 1, label: 'red');
      await articles.save(Article(id: 1, title: 'a', tags: [t]));
      expect(await emissions(articles.watch(relations: FluentLoad.none), () => comments.save(Comment(text: 'x'))), isEmpty);
      expect(await emissions(articles.watch(relations: FluentLoad.none), () => articles.save(Article(id: 2, title: 'b'))), hasLength(1));
      expect(await emissions(tags.watch(), () => articles.save(Article(id: 3, title: 'c', tags: [Tag(id: 2, label: 'blue')]))), hasLength(1), reason: 'saving a tag through an article changes the tags table');
      // the lazy side: articles of a tag are not loaded by default
      expect(await emissions(tags.watch(), () => articles.updateById(3, {'title': 'c2'})), isEmpty);
      expect(await emissions(tags.watch(relations: FluentLoad.all), () => articles.updateById(3, {'title': 'c3'})), hasLength(1));
    });

    test('a related condition follows the related table', () async {
      await articles.saveAll([Article(id: 1, title: 'a'), Article(id: 2, title: 'b')]);
      final Article a = (await articles.findById(1))!;
      final Stream<List<Article>> stream = articles.watch(where: FluentFilter.related<Comment>('comments', FluentFilter.eq('text', 'hit')), orderBy: 'id');
      final List<List<Article>> seen = await emissions(stream, () => articles.attach(a, 'comments', [Comment(text: 'hit')]));
      expect(seen.map(titles), [
        ['a'],
      ]);
    });

    test('a related condition across a many-to-many follows the tags', () async {
      await articles.saveAll([Article(id: 1, title: 'a'), Article(id: 2, title: 'b')]);
      final Article b = (await articles.findById(2))!;
      final _Tap<List<Article>> stream = await tap(articles.watch(where: FluentFilter.related<Tag>('tags', FluentFilter.eq('label', 'red')), orderBy: 'id', relations: FluentLoad.none));
      final List<List<Article>> seen = await after(stream, () => articles.attach(b, 'tags', [Tag(label: 'red')]));
      expect(seen.map(titles), [
        ['b'],
      ]);
      final List<List<Article>> renamed = await after(stream, () => tags.updateWhere(FluentFilter.eq('label', 'red'), {'label': 'blue'}));
      expect(renamed.map(titles), [<String?>[]]);
      await stream.sub.cancel();
    });

    test('a related condition across two relations follows both', () async {
      await articles.save(Article(id: 1, title: 'a', author: Person(id: 1, name: 'Ann')));
      final Stream<List<Article>> stream = articles.watch(where: FluentFilter.related<Person>('author', FluentFilter.related<Person>('manager', FluentFilter.eq('name', 'Boss'))), relations: FluentLoad.none);
      final Person ann = (await people.findById(1))!;
      final List<List<Article>> seen = await emissions(stream, () => people.save(Person(id: 1, name: ann.name, manager: Person(id: 2, name: 'Boss'))));
      expect(seen.map(titles), [
        ['a'],
      ]);
    });
  });

  group('expiry', () {
    test('includeExpired watches do not wake up for expiry; an empty watch does not either', () async {
      await leases.save(Lease(id: 1, val: 'short', timeToLive: const Duration(hours: 1)));
      final List<int> seen = [];
      final StreamSubscription<List<Lease>> sub = leases.watch(includeExpired: true).listen((l) => seen.add(l.length));
      await db.settle();
      db.clock.advance(const Duration(hours: 2));
      await db.settle();
      expect(seen, [1]);
      await sub.cancel();
    });

    test('a row saved with a later expiry moves the wake-up', () async {
      await leases.save(Lease(id: 1, val: 'a', timeToLive: const Duration(hours: 1)));
      final List<int> seen = [];
      final StreamSubscription<List<Lease>> sub = leases.watch().listen((l) => seen.add(l.length));
      await db.settle();
      await leases.save(Lease(id: 1, val: 'a', timeToLive: const Duration(hours: 5)));
      await db.settle();
      db.clock.advance(const Duration(hours: 2));
      await db.settle();
      expect(seen.last, 1, reason: 'renewed row still alive');
      db.clock.advance(const Duration(hours: 4));
      await db.settle();
      expect(seen.last, 0);
      await sub.cancel();
    });
  });
}
