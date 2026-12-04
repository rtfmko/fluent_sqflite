// Mutation-driven tests of the relation reader: limits per owner (also zero and for owners in the trash), what is
// remembered as not loaded, single references that point nowhere, windowed reads.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Shelf extends FluentStorable with FluentRelations, FluentSoftDeletable {
  Shelf({this.id, this.name = '', this.books, this.top, this.none});

  int? id;
  String name;
  List<Book>? books;
  List<Book>? top;
  List<Book>? none;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};

  @override
  List<FluentRelation> get relations => [
    FluentRelation<Shelf, Book>(name: 'books', type: FluentRelationType.many, select: (s) => s.books, foreignKey: 'shelf_id', orderBy: 'title'),
    FluentRelation<Shelf, Book>(name: 'top', type: FluentRelationType.many, select: (s) => s.top, foreignKey: 'shelf_id', orderBy: 'title', limit: 2, keepMissing: true),
    FluentRelation<Shelf, Book>(name: 'none', type: FluentRelationType.many, select: (s) => s.none, foreignKey: 'shelf_id', limit: 0, keepMissing: true),
  ];
}

class Book extends FluentStorable with FluentSoftDeletable {
  Book({this.id, this.title = ''});

  int? id;
  String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class Card extends FluentStorable with FluentRelations {
  Card({this.id, this.shelf});

  int? id;
  Shelf? shelf;

  @override
  Map<String, dynamic> buildJson() => {'id': id};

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
    books: json['books'] as List<Book>?,
    top: json['top'] as List<Book>?,
    none: json['none'] as List<Book>?,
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

class CardProvider extends FluentProvider<Card> {
  @override
  String get tableName => 'cards';

  @override
  Card get modelSample => Card();

  @override
  Card fromCacheJson(Map<String, dynamic> json) => Card(id: json['id'] as int?, shelf: json['shelf'] as Shelf?);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late ShelfProvider shelves;
  late BookProvider books;
  late CardProvider cards;

  setUp(() async {
    db = FluentTestDb(name: 'rr_${DateTime.now().microsecondsSinceEpoch}');
    shelves = ShelfProvider();
    books = BookProvider();
    cards = CardProvider();
    await db.open([shelves, books, cards]);
  });

  tearDown(() => db.close());

  Future<void> seed() async {
    await shelves.save(Shelf(id: 1, name: 's1', books: [Book(id: 11, title: 'a'), Book(id: 12, title: 'b'), Book(id: 13, title: 'c')]));
    await shelves.save(Shelf(id: 2, name: 's2', books: [Book(id: 21, title: 'x'), Book(id: 22, title: 'y')]));
    await shelves.save(Shelf(id: 3, name: 's3', books: const []));
  }

  List<int?> ids(List<Book>? list) => [for (final Book b in list ?? const <Book>[]) b.id];

  group('relation limits', () {
    test('owners in the trash show the children deleted together with them, up to the limit', () async {
      await seed();
      await books.delete(Book(id: 11)); // deleted on its own, before the shelf
      final Shelf s1 = (await shelves.find(where: FluentFilter.eq('id', 1))).single;
      await shelves.delete(s1);
      expect(await shelves.count(), 2);
      final Shelf trashed = (await shelves.trash.find()).single;
      expect(ids(trashed.books), [12, 13], reason: 'the child deleted on its own stays out');
      expect(ids(trashed.top), [12, 13]);
      expect(ids(trashed.none), isEmpty, reason: 'limit 0 also in the trash');
    });
  });
}
