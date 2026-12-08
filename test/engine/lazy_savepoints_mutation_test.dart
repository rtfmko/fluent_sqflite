// Savepoints that are never sent, and the ones that are rolled back, found missing by mutation testing.
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/query_counter.dart';
import '../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late DynamicProvider items;
  late QueryCounter counter;

  setUp(() async {
    counter = await QueryCounter.install();
    db = FluentTestDb(name: 'lazymut_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
    items = DynamicProvider('lm_items', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('code', isUnique: true)]);
    await db.open([items]);
    await db.settle();
    counter.reset();
  });

  tearDown(() async {
    counter.uninstall();
    await db.close();
  });

  List<String> control() => [
    for (final String s in [...counter.statements, ...counter.batchStatements])
      if (RegExp(r'(^|: )(/\* savepoint \*/ )?(SAVEPOINT|RELEASE|ROLLBACK TO)').hasMatch(s)) s,
  ];

  test('calls that write nothing open no savepoint at all', () async {
    await FluentDb.transaction(() async {
      await items.saveAll(const []);
      await items.saveAll(const []);
    }, dbKey: db.key);
    expect(control(), isEmpty);
    await FluentDb.transaction(() async {
      await items.save(items.row({'id': 1, 'code': 'a'}));
      await items.saveAll(const []);
      await items.save(items.row({'id': 2, 'code': 'b'}));
    }, dbKey: db.key);
    final List<String> c = control();
    expect(c.where((s) => s.contains('SAVEPOINT')), hasLength(2), reason: c.join(' | '));
    expect(c.where((s) => s.contains('RELEASE')), hasLength(1), reason: 'the first savepoint is released with the next statement, the last one by the commit');
  });

  test('a call that fails after its statement ran is rolled back and released; the calls before it stay', () async {
    await FluentDb.transaction(() async {
      await items.save(items.row({'id': 1, 'code': 'a'}));
      counter.reset();
      await expectLater(items.save(items.row({'id': 2, 'code': 'a'})), throwsA(isA<FluentConstraintException>()));
      final List<String> c = control();
      expect(c.where((s) => s.contains('ROLLBACK TO')), hasLength(1), reason: c.join('\n'));
      expect(c.where((s) => s.contains('RELEASE')).length, greaterThanOrEqualTo(2), reason: 'the release of the call before, and of the rolled back savepoint');
      await items.save(items.row({'id': 3, 'code': 'c'}));
    }, dbKey: db.key);
    expect((await items.findAll(orderBy: 'id')).map((r) => r['code']), ['a', 'c']);
  });

  test('a nested transaction that runs no statement sends no savepoint, finished or failed', () async {
    await FluentDb.transaction(() async {
      await items.save(items.row({'id': 1, 'code': 'a'}));
      counter.reset();
      await FluentDb.transaction(() async {}, dbKey: db.key);
      await items.save(items.row({'id': 2, 'code': 'b'}));
      expect(control().where((s) => s.contains('SAVEPOINT')), hasLength(1), reason: 'only the one of the save: the empty nested transaction sends none');
      counter.reset();
      await expectLater(FluentDb.transaction(() async => throw StateError('before any statement'), dbKey: db.key), throwsStateError);
      await FluentDb.transaction(() async {
        try {
          await FluentDb.transaction(() async => throw StateError('inner'), dbKey: db.key);
        } on StateError {
          // goes on
        }
      }, dbKey: db.key);
      expect(control(), isEmpty, reason: 'nothing was sent, so nothing is rolled back or released');
      await items.save(items.row({'id': 3, 'code': 'c'}));
    }, dbKey: db.key);
    expect((await items.findAll(orderBy: 'id')).map((r) => r['code']), ['a', 'b', 'c']);
  });

  test('savepoint rollbacks never look like the end of the transaction to sqflite (iOS rolls it all back)', () async {
    // sqflite flags a statement whose first word is ROLLBACK as leaving the transaction; sqflite_darwin then forgets
    // the transaction, and when the statement fails it rolls the whole transaction back (KNOWN_BUGS: ROLLBACK TO).
    await FluentDb.transaction(() async {
      await items.save(items.row({'id': 1, 'code': 'a'}));
      await expectLater(items.save(items.row({'id': 2, 'code': 'a'})), throwsA(isA<FluentConstraintException>()));
      await expectLater(FluentDb.transaction(() async {
        await items.save(items.row({'id': 4, 'code': 'd'}));
        throw StateError('inner');
      }, dbKey: db.key), throwsStateError);
      await items.save(items.row({'id': 3, 'code': 'c'}));
    }, dbKey: db.key);
    expect(control().where((s) => s.contains('ROLLBACK TO')), isNotEmpty, reason: 'the savepoints were rolled back');
    expect(counter.leavingTransaction, ['COMMIT'], reason: 'only the commit ends the transaction');
    expect((await items.findAll(orderBy: 'id')).map((r) => r['code']), ['a', 'c']);
  });
}
