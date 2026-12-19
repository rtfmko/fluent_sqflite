// Mutation-driven tests of what relations load and what a graph save changes: per-owner limits, trashed and deleted
// children, lists that replace, keep or leave rows, many-to-many links, related conditions with raw SQL.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Shelf extends FluentStorable with FluentRelations, FluentSoftDeletable {
  Shelf({this.id, this.name = '', this.books, this.top, this.everything, this.topics});

  int? id;
  String name;
  List<Book>? books;
  List<Book>? top;
  List<Book>? everything;
  List<Topic>? topics;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};

  @override
  List<FluentRelation> get relations => [
    FluentRelation.many<Shelf, Book>('books', (s) => s.books, orderBy: 'title'),
    FluentRelation<Shelf, Book>(name: 'top', type: FluentRelationType.many, select: (s) => s.top, foreignKey: 'shelf_id', orderBy: 'title', limit: 2, lazy: true, keepMissing: true),
    FluentRelation<Shelf, Book>(name: 'everything', type: FluentRelationType.many, select: (s) => s.everything, foreignKey: 'shelf_id', orderBy: 'title', includeDeleted: true, lazy: true, keepMissing: true),
    FluentRelation.manyToMany<Shelf, Topic>('topics', (s) => s.topics, orderBy: 'name'),
  ];
}

class Book extends FluentStorable with FluentSoftDeletable {
  Book({this.id, this.title = ''});

  int? id;
  String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class Topic extends FluentStorable {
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
  Shelf fromJson(Map<String, dynamic> json) => Shelf(
    id: json['id'] as int?,
    name: json['name'] as String? ?? '',
    books: (json['books'] as List?)?.cast<Book>(),
    top: (json['top'] as List?)?.cast<Book>(),
    everything: (json['everything'] as List?)?.cast<Book>(),
    topics: (json['topics'] as List?)?.cast<Topic>(),
  );
}

class BookProvider extends FluentProvider<Book> {
  @override
  String get tableName => 'books';

  @override
  Book get modelSample => Book();

  @override
  Book fromJson(Map<String, dynamic> json) => Book(id: json['id'] as int?, title: json['title'] as String? ?? '');
}

class TopicProvider extends FluentProvider<Topic> {
  @override
  String get tableName => 'topics';

  @override
  Topic get modelSample => Topic();

  @override
  Topic fromJson(Map<String, dynamic> json) => Topic(id: json['id'] as int?, name: json['name'] as String? ?? '');
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late ShelfProvider shelves;
  late BookProvider books;
  late TopicProvider topics;

  setUp(() async {
    db = FluentTestDb(name: 'rc_${DateTime.now().microsecondsSinceEpoch}');
    shelves = ShelfProvider();
    books = BookProvider();
    topics = TopicProvider();
    await db.open([shelves, books, topics]);
  });

  tearDown(() => db.close());

  Future<void> seed() async {
    await shelves.save(Shelf(id: 1, name: 's1', books: [Book(id: 11, title: 'd'), Book(id: 12, title: 'a'), Book(id: 13, title: 'c'), Book(id: 14, title: 'b')]));
    await shelves.save(Shelf(id: 2, name: 's2', books: [Book(id: 21, title: 'x')]));
    await shelves.save(Shelf(id: 3, name: 's3', books: const []));
  }

  group('related conditions', () {
    test('hand-written SQL around a related condition: question marks in quotes and comments are not arguments', () async {
      await seed();
      Future<List<int?>> ids(FluentFilter f) async => [for (final Shelf s in await shelves.find(where: f, orderBy: 'id', relations: FluentLoad.none)) s.id];
      final FluentFilter hasBooks = FluentFilter.related<Book>('books');
      expect(await ids(const FluentFilter("name <> 'what?' AND name <> ?", ['s2']).and(hasBooks)), [1]);
      expect(await ids(const FluentFilter("name <> ? /* is it ? */", ['s1']).and(hasBooks)), [2]);
      expect(await ids(const FluentFilter('name <> ? -- is it ?\n', ['s1']).and(hasBooks)), [2]);
      expect(await ids(const FluentFilter("name <> 'it''s ?' AND name <> ?", ['s1']).and(hasBooks)), [2]);
      expect(await ids(const FluentFilter('[name] <> ? AND "name" <> ? AND `name` <> ?', ['s9', 's9', 's1']).and(hasBooks)), [2]);
      expect(await ids(hasBooks.and(const FluentFilter("name <> '?' AND name <> ?", ['s1']))), [2]);
      expect(await ids(const FluentFilter('name = ? OR name = ?', ['s1', 's3']).and(FluentFilter.notRelated<Book>('books').or(FluentFilter.eq('name', 's1')))), [1, 3]);
      await expectLater(ids(const FluentFilter('name = ? AND name <> ?', ['a']).and(hasBooks)), throwsA(isA<FluentArgumentException>().having((e) => e.message, 'message', contains('more "?" placeholders'))));
    });
  });
}
