// Calls that are left out because nothing needs them: the next-expiry query of a watch and the expired-row lookup of
// `insertOnly` while no row can expire, the second read of a known account, and the separate round trip of
// `updateById` / `updateWhere`. Every one of them is still made when it matters.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import '../../helpers/query_counter.dart';

class Entry extends FluentStorable {
  Entry({this.id, this.code = '', this.views = 0, this.at, super.timeToLive});

  final int? id;
  final String code;
  final int views;
  final DateTime? at;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'code': code, 'views': views, 'at': at};

  @override
  List<FluentIndex> get indexes => const [FluentIndex(['code'], unique: true)];
}

class Entries extends FluentProvider<Entry> {
  @override
  String get tableName => 'entries';

  @override
  Entry get modelSample => Entry(at: DateTime.utc(2000));

  @override
  Entry fromJson(Map<String, dynamic> json) => Entry(id: json['id'] as int?, code: json['code'] as String, views: json['views'] as int, at: json['at'] as DateTime?);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late Entries entries;
  late QueryCounter counter;

  setUp(() async {
    counter = await QueryCounter.install();
    db = FluentTestDb(name: 'spared_${DateTime.now().microsecondsSinceEpoch}');
    entries = Entries();
    await db.open([entries]);
    await entries.saveAll([for (int i = 1; i <= 3; i++) Entry(id: i, code: 'c$i', at: DateTime.utc(2024, 1, i))]);
    counter.reset();
  });

  tearDown(() async {
    await db.close();
    counter.uninstall();
  });

  Iterable<String> sent() => [...counter.statements, ...counter.batchStatements];
  int nextExpiry() => sent().where((String s) => s.contains('SELECT MIN(')).length;

  group('updateById / updateWhere', () {
    test('the metadata read and the update travel in one batch', () async {
      expect(await entries.updateById(1, {'views': 5}), 1);
      expect(counter.statements, hasLength(3), reason: 'BEGIN, the batch, COMMIT: ${counter.statements.join('\n')}');
      expect(counter.batchStatements, [startsWith('SELECT'), startsWith('UPDATE')]);
    });

    test('the count is the number of rows changed: none, one, all', () async {
      expect(await entries.updateById(99, {'views': 1}), 0);
      expect(await entries.updateWhere(FluentFilter.eq('code', 'c2'), {'views': 1}), 1);
      expect(await entries.updateWhere(FluentFilter.gt('id', 0), {'views': FluentUpdate.increment()}), 3);
      expect((await entries.findById(2))!.views, 2);
    });

    test('a filter on the updated column still replaces the tags of the rows it matched', () async {
      // The stored UTC tag must go with the new local value, although no row matches the filter after the update.
      expect(await entries.updateWhere(FluentFilter.eq('at', DateTime.utc(2024, 1, 2)), {'at': DateTime(2030)}), 1);
      expect((await entries.findById(2))!.at, DateTime(2030));
      expect((await entries.findById(1))!.at!.isUtc, isTrue);
    });

    test('a refused update changes nothing and reports the constraint', () async {
      await expectLater(entries.updateById(1, {'code': 'c2'}), throwsA(isA<FluentConstraintException>()));
      expect((await entries.findById(1))!.code, 'c1');
      expect(await entries.updateById(1, {'code': 'c9'}), 1);
    });

    test('inside a transaction it stays one batch and rolls back with it', () async {
      await expectLater(
        FluentDb.transaction(() async {
          await entries.updateById(1, {'views': 7});
          throw StateError('no');
        }, dbKey: db.key),
        throwsStateError,
      );
      expect((await entries.findById(1))!.views, 0);
    });
  });

  group('insertOnly', () {
    test('rows that exist are skipped with one lookup while no row can expire', () async {
      await entries.save(Entry(id: 1, code: 'c1'), strategy: FluentSaveStrategy.insertOnly);
      expect(counter.statements.where((String s) => s.startsWith('query:')), hasLength(1), reason: counter.statements.join('\n'));
    });

    test('a row another connection wrote with an expiry is written over, with the same one lookup', () async {
      await db.close();
      db = FluentTestDb(name: 'spared_file_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
      entries = Entries();
      await db.open([entries]);
      final int now = db.clock.now.millisecondsSinceEpoch;
      final Database other = await databaseFactory.openDatabase(entries.db.path, options: OpenDatabaseOptions(singleInstance: false));
      for (final (int id, int? expiry) in [(1, 1), (2, now + 3600000), (3, null)]) {
        await other.insert('entries', {'id': id, 'code': 'other$id', 'views': 0, 'expiry_date': expiry});
      }
      await other.close();
      counter.reset();
      final FluentSaveResult r = await entries.saveAll([for (int i = 1; i <= 4; i++) Entry(id: i, code: 'new$i')], strategy: FluentSaveStrategy.insertOnly);
      expect((r.inserted, r.skipped), (2, 2));
      expect(counter.statements.where((String s) => s.startsWith('query:')), hasLength(1), reason: counter.statements.join('\n'));
      expect((await entries.findMaps(columns: ['code'], orderBy: 'id', includeExpired: true)).map((m) => m['code']), ['new1', 'other2', 'other3', 'new4']);
      expect((await entries.findById(1))!.code, 'new1', reason: 'the expiry went with the old row');
    });

    test('an expired row is still written over, also when the expiry appeared after the start', () async {
      await entries.save(Entry(id: 9, code: 'c9', timeToLive: const Duration(minutes: 1)));
      db.clock.advance(const Duration(minutes: 2));
      await entries.save(Entry(id: 9, code: 'new'), strategy: FluentSaveStrategy.insertOnly);
      expect((await entries.findById(9))!.code, 'new');
    });
  });

  group('watch', () {
    test('asks for no next expiry while no row can expire', () async {
      final List<List<Entry>> seen = [];
      final StreamSubscription<List<Entry>> sub = entries.watch().listen(seen.add);
      await db.settle();
      await entries.save(Entry(id: 4, code: 'c4'));
      await db.settle();
      await sub.cancel();
      expect(seen.last, hasLength(4));
      expect(nextExpiry(), 0);
    });

    test('a row with a time to live saved later leaves the stream when it expires', () async {
      final StreamIterator<List<Entry>> it = StreamIterator(entries.watch());
      addTearDown(it.cancel);
      expect(await it.moveNext().timeout(const Duration(seconds: 5)), isTrue);
      expect(it.current, hasLength(3));
      await entries.save(Entry(id: 4, code: 'c4', timeToLive: const Duration(milliseconds: 300)));
      expect(await it.moveNext().timeout(const Duration(seconds: 5)), isTrue);
      expect(it.current, hasLength(4));
      expect(await it.moveNext().timeout(const Duration(seconds: 5)), isTrue);
      expect(it.current, hasLength(3));
      expect(nextExpiry(), greaterThan(0));
    });
  });

  test('a known account is read once when it is added again', () async {
    final FluentAccountRegistry registry = FluentAccountRegistry.instance;
    addTearDown(() => registry.remove('spared_user'));
    expect((await registry.add('spared_user', meta: {'n': 1})).created, isTrue);
    counter.reset();
    final ({FluentAccount account, bool created}) again = await registry.add('spared_user');
    expect(again.created, isFalse);
    expect(again.account.meta, {'n': 1});
    expect(counter.statements.where((String s) => s.startsWith('query:')), hasLength(1), reason: counter.statements.join('\n'));
    final ({FluentAccount account, bool created}) renamed = await registry.add('spared_user', meta: {'n': 2});
    expect(renamed.account.meta, {'n': 2});
    expect((await registry.add('spared_user')).account.meta, {'n': 2}, reason: 'stored, not only returned');
  });
}
