// Big reads on a phone: sqflite on Android sends a whole query result as one platform-channel message built in the
// Java heap, and a result of about 100 MB kills the app (OutOfMemoryError, nothing reaches Dart). On phones a read
// that may return many rows is fetched through a cursor in pages of a few MB; small and bounded reads stay one
// statement. `AndroidLikeDatabaseFactory` measures every read message on the desktop.
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/android_factory.dart';
import '../../helpers/platform.dart';

class Doc extends FluentStorable {
  Doc({this.id, this.body = '', this.kind = 'a'});

  final int? id;
  final String body;
  final String kind;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'body': body, 'kind': kind};
}

class Docs extends FluentProvider<Doc> {
  @override
  String get tableName => 'docs';

  @override
  Doc get modelSample => Doc();

  @override
  Doc fromCacheJson(Map<String, dynamic> json) => Doc(id: json['id'] as int?, body: json['body'] as String, kind: json['kind'] as String);
}

class Box extends FluentStorable with FluentRelations {
  Box({this.id, this.name = '', this.docs});

  final int? id;
  final String name;
  final List<Doc>? docs;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};

  @override
  List<FluentRelation> get relations => [FluentRelation.many<Box, Doc>('docs', (b) => b.docs, orderBy: 'id')];
}

class Boxes extends FluentProvider<Box> {
  @override
  String get tableName => 'boxes';

  @override
  Box get modelSample => Box();

  @override
  Box fromCacheJson(Map<String, dynamic> json) => Box(id: json['id'] as int?, name: json['name'] as String, docs: (json['docs'] as List<Object?>?)?.cast<Doc>());
}

void main() {
  setUpFluentTests();

  late AndroidLikeDatabaseFactory android;
  late FluentTestDb db;
  late Docs docs;
  late Boxes boxes;

  /// The most a page may carry: the page target plus one row (a page is cut by rows, not bytes).
  int pageLimit(int rowBytes) => FluentProviderInternals.pageBytes + rowBytes + 4096;

  setUp(() async {
    android = await AndroidLikeDatabaseFactory.install();
    FluentProviderInternals.pagedReads = true;
    db = FluentTestDb(name: 'big_reads', persistent: true);
    docs = Docs();
    boxes = Boxes();
    await db.open([docs, boxes]);
  });

  tearDown(() async {
    await db.close();
    FluentProviderInternals.pagedReads = null;
    android.uninstall();
  });

  Future<void> fill(int count, int bytes, {String kind = 'a'}) async {
    await docs.saveAll([for (int i = 0; i < count; i++) Doc(body: '${i % 10}' * bytes, kind: kind)]);
  }

  test('a full read of 20 MB arrives in pages of a few MB, every row intact and in order', () async {
    await fill(160, 128 << 10);
    android.reads.clear();
    final List<Doc> all = await docs.findAll(orderBy: 'id');
    expect(all, hasLength(160));
    for (int i = 0; i < all.length; i++) {
      expect(all[i].body, '${i % 10}' * (128 << 10));
    }
    expect(android.cursorPages, isNotEmpty, reason: 'an unbounded read uses a cursor on a phone');
    expect(android.largestRead, lessThan(pageLimit(128 << 10)), reason: 'no single message carries the whole 20 MB');
    expect(android.reads.length, greaterThan(3));
  });

  test('find with a filter, findMaps and a read inside a transaction are paged as well', () async {
    await fill(80, 128 << 10, kind: 'big');
    await fill(5, 10, kind: 'small');
    android.reads.clear();
    expect(await docs.find(where: FluentFilter.eq('kind', 'big')), hasLength(80));
    expect(await docs.findMaps(where: FluentFilter.eq('kind', 'big')), hasLength(80));
    expect(await FluentDb.transaction(() => docs.findAll(), dbKey: db.key), hasLength(85));
    expect(android.largestRead, lessThan(pageLimit(128 << 10)));
  });

  test('the page follows the rows: rows saved later that are wider shrink the next page', () async {
    await fill(40, 100);
    await docs.findAll();
    final int narrow = android.cursorPages.last;
    await fill(80, 512 << 10); // 40 MB
    android.reads.clear();
    expect(await docs.findAll(), hasLength(120));
    expect(android.cursorPages.last, lessThan(narrow), reason: 'the wide rows are known from their save, before the next read');
    // Pages are sized by the average row; rows as big as the biggest seen never fill a page past 32 MB.
    expect(android.largestRead, lessThan((32 << 20) + (512 << 10)));
    android.reads.clear();
    expect(await docs.findAll(), hasLength(120));
    expect(android.largestRead, lessThan(pageLimit(512 << 10) * 2), reason: 'the read taught the real average');
  });

  test('the children of a relation and merged findById calls are paged as well', () async {
    await boxes.save(Box(name: 'b', docs: [for (int i = 0; i < 80; i++) Doc(body: '${i % 10}' * (128 << 10))]));
    android.reads.clear();
    final Box box = (await boxes.findAll()).single;
    expect(box.docs, hasLength(80));
    expect(box.docs!.last.body, '9' * (128 << 10));
    expect(android.largestRead, lessThan(pageLimit(128 << 10)), reason: 'the children of a relation load');
    android.reads.clear();
    final List<Doc?> found = await Future.wait([for (int id = 1; id <= 80; id++) docs.findById(id)]);
    expect(found.nonNulls, hasLength(80));
    expect(android.largestRead, lessThan(pageLimit(128 << 10)), reason: 'adjacent findById calls merged into one IN read');
  });

  test('a filtered read of small rows does not let the next full read forget the wide rows (32 MB cap holds)', () async {
    await fill(200, 100, kind: 'small');
    await fill(80, 512 << 10, kind: 'big'); // 40 MB
    await docs.findAll();
    expect(await docs.find(where: FluentFilter.eq('kind', 'small')), hasLength(200));
    android.reads.clear();
    expect(await docs.findAll(), hasLength(280));
    expect(android.largestRead, lessThan((32 << 20) + (512 << 10)), reason: 'the biggest row seen is not forgotten after one read');
  });

  test('an empty table is sampled once, not before every read', () async {
    android.reads.clear();
    expect(await docs.findAll(), isEmpty);
    expect(await docs.find(where: FluentFilter.eq('kind', 'a')), isEmpty); // the first filter reads the table's columns once
    final int first = android.reads.length;
    android.reads.clear();
    expect(await docs.findAll(), isEmpty);
    expect(await docs.find(where: FluentFilter.eq('kind', 'a')), isEmpty);
    expect(android.reads, hasLength(2), reason: 'one message per read after the first (which took $first)');
  });

  test('rawQuery and aggregates with big results are paged too; a small aggregate stays one message', () async {
    await fill(80, 128 << 10);
    android.reads.clear();
    expect(await docs.rawQuery('SELECT * FROM "docs"'), hasLength(80));
    expect(android.largestRead, lessThan(pageLimit(128 << 10)));
    android.reads.clear();
    final List<Map<String, dynamic>> totals = await docs.aggregate(groupBy: ['kind'], values: const {'n': FluentAggregate.count()});
    expect(totals.single['n'], 80);
    expect(android.reads, hasLength(1));
  });

  test('long results are measured on a spread sample: wide rows all through a 1000-row read still shrink the page', () async {
    await docs.saveAll([for (int i = 0; i < 1000; i++) Doc(body: i % 4 == 0 ? 'w' * (64 << 10) : 'n')]);
    await docs.findAll(limit: 10); // nothing learned from a bounded read
    await docs.findAll();
    android.cursorPages.clear();
    await docs.findAll();
    expect(android.cursorPages.single, lessThanOrEqualTo((32 << 20) ~/ (64 << 10)), reason: 'the biggest row (64 KB) caps the page');
  });

  test('small and bounded reads stay one statement', () async {
    await fill(10, 100);
    await docs.findAll(); // the first unbounded read may learn the row size once
    android.reads.clear();
    android.cursorPages.clear();
    expect(await docs.findAll(limit: 5), hasLength(5));
    expect(android.reads, hasLength(1));
    expect(android.cursorPages, isEmpty, reason: 'a small limit needs no cursor');
    android.reads.clear();
    expect(await docs.findAll(), hasLength(10));
    expect(android.reads, hasLength(1), reason: 'all rows fit the first page: no second message');
    android.reads.clear();
    expect(await docs.findById(1), isNotNull);
    expect(android.reads, hasLength(1));
  });

  test('on the desktop (no platform channel) reads are not paged', skip: desktopOnly('phones page reads by default'), () async {
    FluentProviderInternals.pagedReads = null;
    await fill(20, 100);
    android.cursorPages.clear();
    expect(await docs.findAll(), hasLength(20));
    expect(android.cursorPages, isEmpty);
  });

  test('on a phone reads are paged by default', skip: phoneOnly('the desktop does not page reads'), () async {
    FluentProviderInternals.pagedReads = null;
    await fill(20, 100);
    android.cursorPages.clear();
    expect(await docs.findAll(), hasLength(20));
    expect(android.cursorPages, isNotEmpty);
  });
}
