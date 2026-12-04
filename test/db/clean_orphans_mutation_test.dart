// cleanOrphans(dbKey:) touches only that database, found missing by mutation testing, round 2.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/relation_models.dart';

void main() {
  setUpFluentTests();

  late FluentDbKey keyA;
  late FluentDbKey keyB;
  late PersonProvider peopleA;
  late PersonProvider peopleB;

  setUp(() async {
    await FluentDb.close();
    FluentDbInternals.reset();
    final int now = DateTime.now().microsecondsSinceEpoch;
    keyA = FluentDbKey('co_a_$now');
    keyB = FluentDbKey('co_b_$now');
    peopleA = PersonProvider();
    peopleB = PersonProvider();
    const FluentDbConfig noKeys = FluentDbConfig(enableForeignKeys: false);
    await FluentDb.init([
      FluentGroup(dbKey: keyA, providerList: [peopleA, ProfileProvider(), TagProvider()], inMemory: true, config: noKeys),
      FluentGroup(dbKey: keyB, providerList: [peopleB, ProfileProvider(), TagProvider()], inMemory: true, config: noKeys),
    ]);
  });

  tearDown(() async {
    await FluentDb.close();
    FluentDbInternals.reset();
  });

  Future<int> dangling(PersonProvider people) async => (await people.db.rawQuery('SELECT * FROM people WHERE name = ? AND manager_id IS NOT NULL', ['orphan'])).length;

  Future<void> orphan(PersonProvider people) async {
    final List<String> fk = [for (final Map<String, Object?> r in await people.db.rawQuery("PRAGMA foreign_key_list('people')")) r['from']! as String];
    await people.db.execute('INSERT INTO people (name, ${fk.first.quotedIdentifier}) VALUES (?, ?)', ['orphan', 12345]);
  }

  test('cleanOrphans(dbKey:) cleans that database only; without a key it cleans every database', () async {
    await orphan(peopleA);
    await orphan(peopleB);
    await FluentDb.cleanOrphans(dbKey: keyA);
    expect(await dangling(peopleA), 0);
    expect(await dangling(peopleB), 1, reason: 'the other database was not asked for');
    await FluentDb.cleanOrphans();
    expect(await dangling(peopleB), 0);
  });

}
