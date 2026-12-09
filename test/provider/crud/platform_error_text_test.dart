// SQL errors as the iOS sqflite plugin words them: the SQLite text sits in quotes inside an NSError description
// (`Error Domain=SqfliteDarwinDatabase Code=1 "no such table: nope" UserInfo={...}`). The names the library takes out
// of the text must stop at the closing quote.
@Timeout(Duration(seconds: 20))
library;

// ignore_for_file: implementation_imports
import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/src/exception.dart' show SqfliteDatabaseException;

import '../../helpers/faults.dart';

class Item extends FluentStorable {
  Item({this.id, this.code});

  final int? id;
  final String? code;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'code': code};

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.integer('id'), FluentDbColumn.text('code', isUnique: true)];
}

class ItemProvider extends FluentProvider<Item> {
  @override
  String get tableName => 'items';

  @override
  Item get modelSample => Item();

  @override
  Item fromCacheJson(Map<String, dynamic> json) => Item(id: json['id'] as int?, code: json['code'] as String?);
}

/// The text the iOS plugin gives for a SQLite error with [code] and [message].
String darwinText(int code, String message) => 'Error Domain=SqfliteDarwinDatabase Code=$code "$message" UserInfo={NSLocalizedDescription=$message}';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late ItemProvider items;
  late FaultyDatabaseFactory faults;

  setUp(() async {
    faults = await FaultyDatabaseFactory.install();
    db = FluentTestDb(name: 'platform_error_text');
    items = ItemProvider();
    await db.open([items]);
  });

  tearDown(() async {
    await db.close();
    faults.uninstall();
  });

  /// The next statement that contains [sql] fails with [text].
  void failNext(String sql, String text) {
    bool done = false;
    faults.beforeEach = (SqlCall call) {
      if (done || call.sql == null || !call.sql!.contains(sql)) return;
      done = true;
      throw SqfliteDatabaseException(text, null);
    };
  }

  test('a missing table is named without the closing quote', () async {
    failNext('FROM nope', darwinText(1, 'no such table: nope'));
    await expectLater(
      items.rawQuery('SELECT * FROM nope'),
      throwsA(isA<FluentQueryException>().having((e) => e.code, 'code', FluentErrorCode.noSuchTable).having((e) => e.message, 'message', startsWith('Table "nope" does not exist'))),
    );
  });

  // Phones read through a cursor (paged reads) and measure the rows first with a statement that also names "code"
  // (its failure is harmless and swallowed): the read itself is matched by its condition, on both paths.
  for (final bool paged in [false, true]) {
    group(paged ? 'paged read (cursor)' : 'one-message read', () {
      setUp(() => FluentProviderInternals.pagedReads = paged);
      tearDown(() => FluentProviderInternals.pagedReads = null);

      test('a missing column is named without the closing quote', () async {
        failNext('"code" = ?', darwinText(1, 'no such column: codee'));
        await expectLater(items.find(where: FluentFilter.eq('code', 'x')), throwsA(isA<FluentQueryException>().having((e) => e.message, 'message', endsWith('no such column "codee"'))));
        expect(faults.calls.where((c) => c.sql != null && c.sql!.contains('"code" = ?')).single.opensCursor, paged);
      });

      test('a missing column with a space in its name is named whole', () async {
        failNext('"code" = ?', darwinText(1, 'no such column: "first name"'));
        await expectLater(items.find(where: FluentFilter.eq('code', 'x')), throwsA(isA<FluentQueryException>().having((e) => e.message, 'message', endsWith('no such column "first name"'))));
      });
    });
  }

  test('a failure on a later page of a paged read reaches the caller as a typed error; the next read works', () async {
    FluentProviderInternals.pagedReads = true;
    addTearDown(() => FluentProviderInternals.pagedReads = null);
    // Rows of 1 MB: 4 rows per page, so 6 rows take two pages.
    await items.saveAll([for (int i = 1; i <= 6; i++) Item(id: i, code: '$i${'x' * (1 << 20)}')]);
    faults.failWhere((c) => c.isCursorPage && c.matches('FROM "items"'), times: 1);
    await expectLater(items.find(where: FluentFilter.isNotNull('code')), throwsA(isA<FluentException>()));
    expect(faults.injected.single.isCursorPage, isTrue, reason: 'the second page failed');
    expect(faults.injected.single.sql, contains('"code" IS NOT NULL'), reason: 'a page carries the SQL of its query');
    expect(await items.find(where: FluentFilter.isNotNull('code')), hasLength(6));
  });

  test('a constraint names only the column, not the rest of the platform text', () async {
    failNext('INSERT', darwinText(2067, 'UNIQUE constraint failed: items.code'));
    await expectLater(
      items.save(Item(id: 1, code: 'a')),
      throwsA(isA<FluentConstraintException>().having((e) => e.code, 'code', FluentErrorCode.uniqueViolation).having((e) => e.message, 'message', endsWith(': items.code'))),
    );
  });
}
