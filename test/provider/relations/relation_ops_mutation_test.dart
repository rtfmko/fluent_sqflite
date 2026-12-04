// Mutation-driven tests of the relation calls: loadRelations, countRelated, attach, detach, findRelated, findParents.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Shelf extends FluentStorable with FluentRelations {
  Shelf({this.id, this.name = '', this.books, this.liked, this.topics});

  int? id;
  String name;
  List<Book>? books;
  List<Book>? liked;
  List<Topic>? topics;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};

  @override
  List<FluentRelation> get relations => [
    // The filtered view is declared first: findParents must still use the unfiltered list.
    FluentRelation<Shelf, Book>(name: 'liked', type: FluentRelationType.many, select: (s) => s.liked, foreignKey: 'shelf_id', where: FluentFilter.gt('rank', 0), lazy: true, keepMissing: true),
    FluentRelation<Shelf, Book>(name: 'books', type: FluentRelationType.many, select: (s) => s.books, foreignKey: 'shelf_id', orderBy: 'title'),
    FluentRelation.manyToMany<Shelf, Topic>('topics', (s) => s.topics, orderBy: 'name'),
  ];
}

class Book extends FluentStorable with FluentSoftDeletable {
  Book({this.id, this.title = '', this.rank = 0});

  int? id;
  String title;
  int rank;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title, 'rank': rank};
}

class Topic extends FluentStorable {
  Topic({this.id, this.name = ''});

  int? id;
  String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class Card extends FluentStorable with FluentRelations {
  Card({this.id, this.label = '', this.shelf});

  int? id;
  String label;
  Shelf? shelf;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'label': label};

  @override
  List<FluentRelation> get relations => [FluentRelation.one<Card, Shelf>('shelf', (c) => c.shelf)];
}

class ShelfProvider extends FluentProvider<Shelf> {
  @override
  String get tableName => 'shelves';

  @override
  Shelf get modelSample => Shelf();

  @override
  Shelf fromCacheJson(Map<String, dynamic> json) => Shelf(
    id: json['id'] as int?,
    name: json['name'] as String? ?? '',
    books: (json['books'] as List?)?.cast<Book>(),
    liked: (json['liked'] as List?)?.cast<Book>(),
    topics: (json['topics'] as List?)?.cast<Topic>(),
  );
}

class BookProvider extends FluentProvider<Book> {
  @override
  String get tableName => 'books';

  @override
  Book get modelSample => Book();

  @override
  Book fromCacheJson(Map<String, dynamic> json) => Book(id: json['id'] as int?, title: json['title'] as String? ?? '', rank: json['rank'] as int? ?? 0);
}

class TopicProvider extends FluentProvider<Topic> {
  @override
  String get tableName => 'topics';

  @override
  Topic get modelSample => Topic();

  @override
  Topic fromCacheJson(Map<String, dynamic> json) => Topic(id: json['id'] as int?, name: json['name'] as String? ?? '');
}

class CardProvider extends FluentProvider<Card> {
  @override
  String get tableName => 'cards';

  @override
  Card get modelSample => Card();

  @override
  Card fromCacheJson(Map<String, dynamic> json) => Card(id: json['id'] as int?, label: json['label'] as String? ?? '', shelf: json['shelf'] as Shelf?);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late ShelfProvider shelves;
  late BookProvider books;
  late TopicProvider topics;
  late CardProvider cards;

  setUp(() async {
    db = FluentTestDb(name: 'ro_${DateTime.now().microsecondsSinceEpoch}');
    shelves = ShelfProvider();
    books = BookProvider();
    topics = TopicProvider();
    cards = CardProvider();
    await db.open([shelves, books, topics, cards]);
  });

  tearDown(() => db.close());

  Iterable<FluentIssue> ignored() => db.issues.where((i) => i.kind == FluentIssueKind.ignoredCall);

  Future<void> seed() async {
    await shelves.save(Shelf(id: 1, name: 's1', books: [Book(id: 11, title: 'a', rank: 1), Book(id: 12, title: 'b', rank: 0)], topics: [Topic(id: 1, name: 'x'), Topic(id: 2, name: 'y')]));
    await shelves.save(Shelf(id: 2, name: 's2', books: [Book(id: 21, title: 'c', rank: 2)], topics: [Topic(id: 3, name: 'z'), Topic(id: 2, name: 'y')]));
  }

  Future<Shelf> bare(int id) async => (await shelves.findById(id, relations: FluentLoad.none))!;

  group('loadRelations', () {
    test('loads the eager relations, or the named ones including lazy ones; unknown names are reported, known ones are not', () async {
      await seed();
      final Shelf eager = await shelves.loadRelations(await bare(1));
      expect(eager.books!.map((b) => b.id), [11, 12]);
      expect(eager.liked!.map((b) => b.id), [11], reason: 'without names every relation is loaded, lazy ones too');
      expect((await shelves.loadRelations(await bare(1), names: ['topics'])).liked ?? const <Book>[], isEmpty, reason: 'with names only these and the eager ones');
      expect(ignored(), isEmpty, reason: 'nothing unknown was asked');
      final Shelf named = await shelves.loadRelations(await bare(1), names: ['liked']);
      expect(named.liked!.map((b) => b.id), [11]);
      expect(ignored(), isEmpty);
      await shelves.loadRelations(await bare(1), names: ['liked', 'nope']);
      expect(ignored(), hasLength(1));
      expect(ignored().single.title, contains('nope'));
    });
  });




  group('findParents', () {
    test('takes the unfiltered relation when a filtered view over the same reference is declared first', () async {
      await seed();
      final List<Shelf> parents = await books.findParents<Shelf>(Book(id: 12));
      expect(parents.map((s) => s.id), [1], reason: 'book 12 has rank 0: the "liked" view would not show it');
      expect((await books.findParents<Shelf>(Book(id: 21))).map((s) => s.id), [2]);
      expect(await books.findParents<Shelf>(Book(title: 'no key')), isEmpty);
    });
  });
}
