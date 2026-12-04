// Mutation-driven tests of what a graph save writes: owners repeated in one call, lists that show only a part, links
// to rows in the trash, skipped roots, cycles.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Shelf extends FluentStorable with FluentRelations {
  Shelf({this.id, this.name = '', this.books, this.hidden, this.topics, this.parent, this.keepers, this.firstTopic});

  int? id;
  String name;
  List<Book>? books;
  List<Book>? hidden;
  List<Topic>? topics;
  Shelf? parent;
  List<Topic>? keepers;
  List<Topic>? firstTopic;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};

  @override
  List<FluentRelation> get relations => [
    FluentRelation<Shelf, Book>(name: 'books', type: FluentRelationType.many, select: (s) => s.books, foreignKey: 'shelf_id', orderBy: 'title'),
    // Shows no row at all: saving what was read must never take the children for removed.
    FluentRelation<Shelf, Book>(name: 'hidden', type: FluentRelationType.many, select: (s) => s.hidden, foreignKey: 'shelf_id', limit: 0),
    FluentRelation.manyToMany<Shelf, Topic>('topics', (s) => s.topics, orderBy: 'name'),
    FluentRelation.one<Shelf, Shelf>('parent', (s) => s.parent),
    FluentRelation.manyToMany<Shelf, Topic>('keepers', (s) => s.keepers, linkTable: 'shelf_keepers', keepMissing: true),
    FluentRelation.manyToMany<Shelf, Topic>('firstTopic', (s) => s.firstTopic, linkTable: 'shelf_first', orderBy: 'name', limit: 1),
  ];
}

class Book extends FluentStorable {
  Book({this.id, this.title = ''});

  int? id;
  String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class Topic extends FluentStorable with FluentSoftDeletable {
  Topic({this.id, this.name = ''});

  int? id;
  String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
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
    hidden: (json['hidden'] as List?)?.cast<Book>(),
    topics: (json['topics'] as List?)?.cast<Topic>(),
    parent: json['parent'] as Shelf?,
    keepers: (json['keepers'] as List?)?.cast<Topic>(),
    firstTopic: (json['firstTopic'] as List?)?.cast<Topic>(),
  );
}

class BookProvider extends FluentProvider<Book> {
  @override
  String get tableName => 'books';

  @override
  Book get modelSample => Book();

  @override
  Book fromCacheJson(Map<String, dynamic> json) => Book(id: json['id'] as int?, title: json['title'] as String? ?? '');
}

class TopicProvider extends FluentProvider<Topic> {
  @override
  String get tableName => 'topics';

  @override
  Topic get modelSample => Topic();

  @override
  Topic fromCacheJson(Map<String, dynamic> json) => Topic(id: json['id'] as int?, name: json['name'] as String? ?? '');
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late ShelfProvider shelves;
  late BookProvider books;
  late TopicProvider topics;

  setUp(() async {
    db = FluentTestDb(name: 'rw_${DateTime.now().microsecondsSinceEpoch}');
    shelves = ShelfProvider();
    books = BookProvider();
    topics = TopicProvider();
    await db.open([shelves, books, topics]);
  });

  tearDown(() => db.close());

  Future<List<int?>> bookIds() async => [for (final Book b in await books.find(orderBy: 'id')) b.id];
  Future<List<int?>> topicIdsOf(int shelf) async => [for (final Topic t in (await shelves.findById(shelf))!.topics ?? const <Topic>[]) t.id];

  group('an owner repeated in one call', () {
    test('every list replaces the one before it, as when saved one by one', () async {
      await shelves.save(Shelf(id: 1, name: 's', books: [Book(id: 11, title: 'old')], topics: [Topic(id: 1, name: 'x')]));
      await shelves.saveAll([
        Shelf(id: 1, name: 's', books: [Book(id: 12, title: 'first')], topics: [Topic(id: 2, name: 'y')]),
        Shelf(id: 1, name: 's', books: [Book(id: 13, title: 'second')], topics: [Topic(id: 3, name: 'z')]),
      ]);
      expect(await bookIds(), [12, 13], reason: 'the old child goes; rows this very save inserted are never taken for missing');
      expect(await topicIdsOf(1), [3]);
      expect(await topics.count(), 3, reason: 'shared rows stay, only links go');
    });

  });

  group('lists that show only a part', () {
    test('saving a model read with a relation that shows no row removes nothing', () async {
      await shelves.save(Shelf(id: 1, name: 's', books: [Book(id: 11, title: 'a'), Book(id: 12, title: 'b')]));
      final Shelf read = (await shelves.findById(1))!;
      expect(read.hidden, isEmpty);
      expect(read.books!.map((b) => b.id), [11, 12]);
      await shelves.save(read);
      expect(await bookIds(), [11, 12]);
    });
  });


  group('lists that keep or show a part', () {
    test('a shared list that keeps missing links, and one that shows only its first row, never remove a link', () async {
      final Topic x = Topic(id: 1, name: 'x');
      final Topic y = Topic(id: 2, name: 'y');
      await shelves.save(Shelf(id: 1, name: 's', keepers: [x, y], firstTopic: [x, y]));
      await shelves.save(Shelf(id: 1, name: 's', keepers: [x], firstTopic: [x]));
      final Shelf read = (await shelves.findById(1, relations: FluentLoad.all))!;
      expect(read.keepers!.map((t) => t.id), [1, 2], reason: 'keepMissing');
      expect(read.firstTopic!.map((t) => t.id), [1], reason: 'the list shows one row');
      final List<Map<String, Object?>> links = await shelves.rawQuery('SELECT COUNT(*) AS n FROM shelf_first');
      expect(links.single['n'], 2, reason: 'the second link was not shown, so it was not removed');
      await shelves.save(read);
      expect((await shelves.rawQuery('SELECT COUNT(*) AS n FROM shelf_first')).single['n'], 2);
    });
  });

}
