// dev.8.2 audit L5: an insert a user trigger skips with `RAISE(IGNORE)` returns -1 on Android and 0 elsewhere; neither
// is a key of a stored row.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  test('a save a trigger ignored gives the model no key', () async {
    final FluentTestDb db = FluentTestDb(name: 'ignored_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
    final DynamicProvider p = DynamicProvider('t', () => [FluentDbColumn.text('a')]);
    await db.open([p]);
    addTearDown(db.close);
    await p.execute("CREATE TRIGGER t_skip BEFORE INSERT ON t WHEN NEW.a = 'skip' BEGIN SELECT RAISE(IGNORE); END");

    final DynamicModel one = p.row({'a': 'skip'});
    await p.save(one);
    final DynamicModel inBatch = p.row({'a': 'skip'});
    await p.saveAll([inBatch, p.row({'a': 'kept'})]);
    // ignore: avoid_print
    print('[dev82] key of an ignored insert: save ${one.primaryKeyValue}, saveAll ${inBatch.primaryKeyValue}');
    expect(await p.count(), 1);
    expect(one.primaryKeyValue, isNull);
    expect(inBatch.primaryKeyValue, isNull);
  });

  test('the generated ids -1, 0 and 1 are stored rows with keys, one by one and in a batch', () async {
    final FluentTestDb db = FluentTestDb(name: 'row_id_0_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
    FluentDbColumn key() => FluentDbColumn.primary(isAutoIncrement: false);
    final DynamicProvider p = DynamicProvider('t', () => [key(), FluentDbColumn.text('a')], key: key);
    await db.open([p]);
    addTearDown(db.close);
    FluentLifecycleHooks.skippedInsertIsMinusOne = false;
    addTearDown(() => FluentLifecycleHooks.skippedInsertIsMinusOne = null);
    await p.save(p.row({'id': -2, 'a': 'temporary'}));
    for (final int id in [-1, 0, 1]) {
      final DynamicModel m = p.row({'a': 'one'});
      expect((await p.save(m)).inserted, 1, reason: 'id $id');
      expect(m.primaryKeyValue, id);
    }
    await p.deleteWhere(FluentFilter.gt('id', -2));
    final List<DynamicModel> batch = [for (int i = 0; i < 3; i++) p.row({'a': 'many'})];
    expect((await p.saveAll(batch)).inserted, 3);
    expect([for (final DynamicModel m in batch) m.primaryKeyValue], [-1, 0, 1]);
  });

  for (final bool android in const [false, true]) {
    test('the id -1 is ${android ? "a skipped row where the platform answers it for one" : "a stored row elsewhere"}', () async {
      FluentLifecycleHooks.skippedInsertIsMinusOne = android;
      addTearDown(() => FluentLifecycleHooks.skippedInsertIsMinusOne = null);
      final FluentTestDb db = FluentTestDb(name: 'minus_one_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
      FluentDbColumn key() => FluentDbColumn.primary(isAutoIncrement: false);
      final DynamicProvider p = DynamicProvider('t', () => [key(), FluentDbColumn.text('a')], key: key);
      await db.open([p]);
      addTearDown(db.close);
      await p.save(p.row({'id': -2, 'a': 'temporary'}));

      final DynamicModel next = p.row({'a': 'next'});
      final FluentSaveResult result = await p.save(next);
      expect(await p.count(), 2);
      expect(result.inserted, android ? 0 : 1);
      expect(next.primaryKeyValue, android ? isNull : -1);
    });
  }
}
