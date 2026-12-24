// FluentSingle: a table that holds one object.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/relation_models.dart';
import '../../helpers/schema_models.dart';

FluentDbColumn _text(String name, {bool key = false}) => FluentDbColumn(name: name, type: FluentDbDataType.text, isPrimaryKey: key);

class Single extends DynamicProvider with FluentSingle<DynamicModel> {
  Single([String table = 'me', List<FluentDbColumn> Function()? columns, FluentDbColumn Function()? key]) : super(table, columns ?? _columns, key: key);

  Single.spec(super.table, super.spec) : super.spec();

  static List<FluentDbColumn> _columns() => [_text('name'), _text('note')];
}

class SingleComments extends CommentProvider with FluentSingle<Comment> {}

class SinglePeople extends PersonProvider with FluentSingle<Person> {}

/// Its row carries `created_at` / `updated_at` and can go to the trash.
class Dated extends FluentStorable with FluentTimestamps, FluentSoftDeletable {
  Dated({this.id, required this.name, super.timeToLive});

  final int? id;
  final String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class DatedProvider extends FluentProvider<Dated> with FluentSingle<Dated> {
  @override
  String get tableName => 'dated';

  @override
  Dated get modelSample => Dated(name: '');

  @override
  Dated fromJson(Map<String, dynamic> json) => Dated(id: json['id'] as int?, name: json['name'] as String);
}

/// [Dated] pulled from a server that matches it by `code`.
class DatedRemote extends FluentStorable with FluentTimestamps {
  DatedRemote({this.id, required this.code});

  final int? id;
  final String code;

  @override
  FluentTableConfig get tableConfig => const FluentTableConfig(serverKey: ['code']);

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'code': code};
}

class DatedRemoteProvider extends FluentProvider<DatedRemote> with FluentSingle<DatedRemote>, FluentSyncable<DatedRemote> {
  @override
  String get tableName => 'dated_remote';

  @override
  DatedRemote get modelSample => DatedRemote(code: '');

  @override
  DatedRemote fromJson(Map<String, dynamic> json) => DatedRemote(id: json['id'] as int?, code: json['code'] as String);
}

/// Synced, matched with the server by `code`.
class Account extends FluentStorable {
  Account({this.id, this.code, required this.title});

  final int? id;
  final String? code;
  final String title;

  @override
  FluentTableConfig get tableConfig => const FluentTableConfig(serverKey: ['code']);

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'code': code, 'title': title};
}

class AccountProvider extends FluentProvider<Account> with FluentSingle<Account>, FluentSyncable<Account> {
  @override
  String get tableName => 'account';

  @override
  Account get modelSample => Account(code: '', title: '');

  @override
  Account fromJson(Map<String, dynamic> json) => Account(id: json['id'] as int?, code: json['code'] as String?, title: json['title'] as String);
}

/// Synced, its key is the server's.
class Me extends FluentStorable {
  Me({required this.id, required this.name});

  final String id;
  final String name;

  @override
  FluentDbColumn get primaryKey => _text('id', key: true);

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class MeProvider extends FluentProvider<Me> with FluentSingle<Me>, FluentSyncable<Me> {
  @override
  String get tableName => 'profile';

  @override
  Me get modelSample => Me(id: '', name: '');

  @override
  Me fromJson(Map<String, dynamic> json) => Me(id: json['id'] as String, name: json['name'] as String);
}

Matcher _fails(FluentErrorCode code) => throwsA(isA<FluentException>().having((e) => e.code, 'code', code));

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  setUp(() => db = FluentTestDb());
  tearDown(() => db.close());

  Future<List<String>> rows(DynamicProvider p) async => [for (final DynamicModel m in await p.findAll()) '${m['id']}:${m['name']}'];

  group('save', () {
    late Single me;
    setUp(() async {
      me = Single();
      await db.open([me]);
    });

    test('empty table, insert, update, replace by another key, key taken from the stored row', () async {
      expect(await me.findFirst(), isNull);
      expect(await me.findLast(), isNull);
      expect((await me.save(me.row({'id': 1, 'name': 'Ann'}))).inserted, 1);
      expect((await me.save(me.row({'id': 1, 'name': 'Ann2'}))).updated, 1);
      expect((await me.save(me.row({'id': 7, 'name': 'Bob', 'note': 'n'}))).updated, 1);
      expect(await rows(me), ['7:Bob']);
      final DynamicModel noKey = me.row({'name': 'Cid', 'note': null});
      await me.save(noKey);
      expect(noKey.primaryKeyValue, 7);
      expect(await rows(me), ['7:Cid']);
      expect((await me.findFirst())!['note'], isNull, reason: 'the whole object is replaced');
      expect(await me.findFirst(where: FluentFilter.eq('name', 'Ann')), isNull);
      expect((await me.findLast())!['name'], 'Cid');
      expect(await me.count(), 1);
    });

    test('saveAll keeps the last model and warns once; repeats of one model do not warn', () async {
      final FluentSaveResult r = await me.saveAll([for (int i = 1; i <= 100; i++) me.row({'id': i, 'name': 'u$i'})]);
      expect((r.inserted, r.skipped), (1, 99));
      expect(await rows(me), ['100:u100']);
      await db.settle();
      expect(db.warnings.map((i) => i.kind), [FluentIssueKind.singleExtraModels]);
      FluentLog.forgetIssues();
      final int before = db.warnings.length;
      final DynamicModel same = me.row({'id': 100, 'name': 'x'});
      await me.saveAll([same, same]);
      await me.saveAll([]);
      await db.settle();
      expect(db.warnings.length, before);
    });

    test('concurrent and merged saves leave one row with the last one', () async {
      await Future.wait([for (int i = 1; i <= 20; i++) me.save(me.row({'id': i, 'name': 'u$i'}))]);
      expect(await rows(me), ['20:u20']);
    });

    test('inside a transaction; a rollback keeps the old object and its key', () async {
      await me.save(me.row({'id': 1, 'name': 'a'}));
      await expectLater(
        FluentDb.transaction(() async {
          await me.save(me.row({'id': 2, 'name': 'b'}));
          throw StateError('no');
        }),
        throwsA(anything),
      );
      expect(await rows(me), ['1:a']);
    });

    test('insertOnly, updateOnly and patch leave another object alone', () async {
      await me.save(me.row({'id': 1, 'name': 'a'}));
      for (final FluentSaveStrategy s in [FluentSaveStrategy.insertOnly, FluentSaveStrategy.updateOnly, FluentSaveStrategy.patch]) {
        expect((await me.save(me.row({'id': 2, 'name': 'b'}), strategy: s)).skipped, 1, reason: s.name);
      }
      expect((await me.save(me.row({'name': 'b'}), strategy: FluentSaveStrategy.insertOnly)).skipped, 1);
      expect(await me.update(me.row({'id': 2, 'name': 'b'})), 0);
      expect(await me.update(me.row({'name': 'c'})), 1);
      await me.save(me.row({'note': 'n'}), strategy: FluentSaveStrategy.patch);
      expect(await rows(me), ['1:c']);
      expect(await me.updateById(1, {'name': 'd'}), 1);
    });

    test('the database refuses a second row', () async {
      await me.save(me.row({'id': 1, 'name': 'a'}));
      await expectLater(me.execute("INSERT INTO me (id, name) VALUES (2, 'b')"), _fails(FluentErrorCode.uniqueViolation));
      expect(await rows(me), ['1:a']);
    });

    test('a watcher sees the replacement', () async {
      final List<String> seen = [];
      final StreamSubscription<List<DynamicModel>> sub = me.watch().listen((l) => seen.add(l.map((m) => m['name']).join()));
      await me.save(me.row({'id': 1, 'name': 'a'}));
      await db.settle();
      await me.save(me.row({'id': 2, 'name': 'b'}));
      await db.settle();
      expect(seen.last, 'b');
      await sub.cancel();
    });
  });

  test('a server UUID key replaces the object', () async {
    final Single me = Single('me', null, () => _text('id', key: true));
    await db.open([me]);
    await me.save(me.row({'id': 'local', 'name': 'a'}));
    await me.save(me.row({'id': '6f9b0c2e-1111', 'name': 'b'}));
    expect(await rows(me), ['6f9b0c2e-1111:b']);
    expect((await me.findLast())!['name'], 'b', reason: 'a single table needs no orderBy');
  });

  test('a composite key is replaced as a whole', () async {
    final Single me = Single.spec(
      'me',
      TableSpec(columns: () => [_text('name')], keys: () => [FluentDbColumn(name: 'a', type: FluentDbDataType.integer, isPrimaryKey: true), FluentDbColumn(name: 'b', type: FluentDbDataType.integer, isPrimaryKey: true)]),
    );
    await db.open([me]);
    await me.save(me.row({'a': 1, 'b': 1, 'name': 'x'}));
    await me.save(me.row({'a': 1, 'b': 2, 'name': 'y'}));
    expect([for (final DynamicModel m in await me.findAll()) '${m['a']}${m['b']}${m['name']}'], ['12y']);
  });

  test('conflictOn keeps the stored key', () async {
    final Single me = Single('me', () => [_text('name'), _text('server_id')]);
    await db.open([me]);
    await me.save(me.row({'id': 1, 'name': 'a', 'server_id': 's1'}));
    final DynamicModel next = me.row({'id': 50, 'name': 'b', 'server_id': 's2'});
    await me.save(next, conflictOn: ['server_id']);
    expect(await rows(me), ['1:b']);
    expect(next.primaryKeyValue, 1);
  });

  test('expired object: insertOnly writes over it', () async {
    final Single me = Single();
    await db.open([me]);
    await me.execute("INSERT INTO me (id, name, expiry_date) VALUES (1, 'old', 1)");
    expect(await me.findFirst(), isNull);
    expect((await me.save(me.row({'id': 2, 'name': 'new'}), strategy: FluentSaveStrategy.insertOnly)).inserted, 1);
    expect(await rows(me), ['2:new']);
  });

  test('soft delete: a save brings the row back, also with another key', () async {
    final SingleComments c = SingleComments();
    await db.open([c]);
    await c.save(Comment(id: 1, text: 'a'));
    await c.deleteById(1);
    expect(await c.findFirst(), isNull);
    expect((await c.save(Comment(id: 2, text: 'b'), strategy: FluentSaveStrategy.insertOnly)).restored, 1);
    expect([for (final Comment x in await c.findAll()) '${x.id}:${x.text}'], ['2:b']);
    expect(await c.trash.count(), 0);
  });

  group('timestamps', () {
    Future<({int age, bool touched})> dates(FluentProvider p) async {
      final Map<String, Object?> r = (await p.rawQuery('SELECT created_at AS c, updated_at AS u FROM "${p.tableName}"')).single;
      final int now = db.clock.now.millisecondsSinceEpoch;
      return (age: Duration(milliseconds: now - (r['c']! as int)).inDays, touched: now - (r['u']! as int) < const Duration(hours: 1).inMilliseconds);
    }

    late DatedProvider p;
    Future<void> start() async {
      p = DatedProvider();
      await db.open([p]);
      await p.save(Dated(id: 1, name: 'Ann'));
      db.clock.advance(const Duration(days: 3));
    }

    test('an object with another key is a new one: its created-at is new', () async {
      await start();
      await p.save(Dated(id: 2, name: 'Bob'));
      expect(await dates(p), (age: 0, touched: true));
      db.clock.advance(const Duration(days: 2));
      await p.save(Dated(id: 2, name: 'Bob2'));
      expect(await dates(p), (age: 2, touched: true));
    });

    test('the same key, no key or conflictOn keep the date', () async {
      await start();
      await p.save(Dated(id: 1, name: 'Ann2'));
      expect(await dates(p), (age: 3, touched: true));
      await p.save(Dated(name: 'Ann3'));
      expect(await dates(p), (age: 3, touched: true));
      await p.save(Dated(id: 9, name: 'Ann4'), conflictOn: ['name']);
      expect(await dates(p), (age: 3, touched: true));
    });

    test('from the trash: another key gets a new date, the same key keeps it', () async {
      await start();
      await p.deleteById(1);
      await p.save(Dated(id: 1, name: 'Ann'));
      expect((await dates(p)).age, 3);
      await p.deleteById(1);
      await p.save(Dated(id: 2, name: 'Bob'));
      expect((await dates(p)).age, 0);
    });

    test('a refused save and a rolled back one keep the date', () async {
      await start();
      await p.save(Dated(id: 2, name: 'Bob'), strategy: FluentSaveStrategy.insertOnly);
      await p.save(Dated(id: 2, name: 'Bob'), strategy: FluentSaveStrategy.updateOnly);
      expect((await dates(p)).age, 3);
      await expectLater(
        FluentDb.transaction(() async {
          await p.save(Dated(id: 2, name: 'Bob'));
          throw StateError('no');
        }, dbKey: db.key),
        throwsStateError,
      );
      expect((await dates(p)).age, 3);
    });

    test('a pulled object: new with another server key, kept with the same one', () async {
      final DatedRemoteProvider r = DatedRemoteProvider();
      await db.open([r]);
      Future<void> pull(DatedRemote m) => r.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (_) async => FluentPullResult(items: [m]));
      await pull(DatedRemote(code: 's1'));
      db.clock.advance(const Duration(days: 3));
      await pull(DatedRemote(code: 's1'));
      expect((await dates(r)).age, 3);
      await pull(DatedRemote(code: 's2'));
      expect((await dates(r)).age, 0);
    });
  });

  test('a referenced object keeps its key: replacing it fails and changes nothing', () async {
    final SinglePeople people = SinglePeople();
    final ArticleProvider articles = ArticleProvider();
    await db.open([people, ProfileProvider(), CommentProvider(), TagProvider(), articles, CategoryProvider()]);
    await articles.save(Article(id: 1, title: 't', author: Person(id: 1, name: 'Ann')));
    await expectLater(people.save(Person(id: 2, name: 'Bob')), _fails(FluentErrorCode.foreignKeyViolation));
    expect((await people.findFirst())!.name, 'Ann');
    await expectLater(people.save(Person(id: 2, name: 'Bob')), throwsA(isA<FluentConstraintException>().having((e) => e.hint, 'hint', allOf(contains('accounts'), contains('re-link')))));
    await people.save(Person(id: 1, name: 'Anna'));
    expect((await people.findFirst())!.name, 'Anna');
    await articles.deleteById(1);
    await people.save(Person(id: 2, name: 'Bob'));
    expect((await people.findFirst())!.id, 2);
  });

  test('full-text search follows a changed key', () async {
    final Single me = Single.spec('me', TableSpec(columns: () => [_text('name')], indexes: const [FluentIndex.fullText(['name'])]));
    await db.open([me]);
    await me.save(me.row({'id': 1, 'name': 'alpha'}));
    await me.save(me.row({'id': 2, 'name': 'alpha'}));
    expect((await me.find(where: FluentFilter.search('alpha'))).length, 1);
    await me.deleteById(2);
    expect(await me.find(where: FluentFilter.search('alpha')), isEmpty);
  });

  group('schema', () {
    DynamicProvider plain([List<FluentDbMigration> steps = const []]) => DynamicProvider.spec('me', TableSpec(columns: Single._columns, migrations: steps));

    setUp(() => db = FluentTestDb(persistent: true));

    test('turning it on keeps one row, turning it off allows many again', () async {
      final DynamicProvider many = plain();
      await db.open([many]);
      await many.save(many.row({'id': 1, 'name': 'a'}));
      final Single me = Single();
      await db.restart([me]);
      expect(await rows(me), ['1:a']);
      await me.save(me.row({'id': 2, 'name': 'b'}));
      expect(await rows(me), ['2:b']);
      final DynamicProvider again = plain();
      await db.restart([again]);
      await again.save(again.row({'id': 3, 'name': 'c'}));
      expect(await rows(again), ['2:b', '3:c']);
    });

    test('several rows stop the start and none is deleted, also with resetOnSchemaError', () async {
      final DynamicProvider many = plain();
      await db.open([many]);
      await many.saveAll([many.row({'id': 1, 'name': 'a'}), many.row({'id': 2, 'name': 'b'})]);
      for (final bool reset in [false, true]) {
        await expectLater(db.restart([Single()], resetOnSchemaError: reset), _fails(FluentErrorCode.migrationRefused));
        FluentDbInternals.reset();
      }
      final DynamicProvider again = plain();
      await db.open([again]);
      expect(await rows(again), ['1:a', '2:b']);
    });

    test('a migration step that leaves one row lets the mixin in; the index survives a rebuild', () async {
      final DynamicProvider many = plain();
      await db.open([many]);
      await many.saveAll([many.row({'id': 1, 'name': 'a'}), many.row({'id': 2, 'name': 'b'})]);
      final Single me = Single.spec('me', const TableSpec(columns: Single._columns, migrations: [FluentDbMigration(id: 'one', rawSql: ['DELETE FROM me WHERE id <> 2'])]));
      await db.restart([me]);
      expect(await rows(me), ['2:b']);
      final Single rebuilt = Single.spec('me', TableSpec(columns: () => [_text('name'), FluentDbColumn(name: 'note', type: FluentDbDataType.integer)]));
      await db.restart([rebuilt]);
      await expectLater(rebuilt.execute("INSERT INTO me (id, name) VALUES (9, 'x')"), _fails(FluentErrorCode.uniqueViolation));
    });
  });

  group('sync', () {
    late AccountProvider account;
    setUp(() async {
      account = AccountProvider();
      await db.open([account]);
    });

    Future<FluentSyncResult<Account>> pull(List<Account> items, {List<Object> deleted = const []}) =>
        account.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (r) async => FluentPullResult(items: items, deletedKeys: deleted));

    Future<String> state() async => [for (final Account a in await account.findAll()) '${a.id}:${a.code}:${a.title}'].join(',');

    test('a pulled object with another server key replaces a pushed one', () async {
      await pull([Account(code: 's1', title: 'a')]);
      expect(await state(), '1:s1:a');
      await pull([Account(code: 's2', title: 'b')], deleted: ['s1']);
      expect(await state(), '1:s2:b');
      await pull([Account(id: 40, code: 's3', title: 'c'), Account(id: 41, code: 's4', title: 'd')]);
      expect(await state(), '1:s4:d', reason: 'matched by the server key, so the local key is kept');
    });

    test('a local change that was not pushed is not replaced', () async {
      await account.save(Account(id: 1, code: 's1', title: 'mine'));
      await pull([Account(code: 's2', title: 'theirs')]);
      expect(await state(), '1:s1:mine');
    });
  });

  test('a pulled object with another key replaces the stored one; an unpushed local one stays', () async {
    final MeProvider me = MeProvider();
    await db.open([me]);
    Future<void> pull(String id) => me.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (r) async => FluentPullResult(items: [Me(id: id, name: id)]));
    await pull('a');
    await pull('b');
    expect([for (final Me m in await me.findAll()) m.id], ['b']);
    await me.save(Me(id: 'b', name: 'edited'));
    await pull('c');
    expect((await me.findFirst())!.name, 'edited');
    await me.deleteById('b');
    await me.save(Me(id: 'd', name: 'd'));
    expect([for (final Me m in await me.findAll()) m.id], ['d']);
  });

  group('event routes', () {
    late AccountProvider account;
    FluentAutoSync? sync;
    setUp(() async {
      account = AccountProvider();
      await db.open([account]);
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: Duration.zero,
          routes: [FluentRoute.event<Account>('me', when: (o, n) => true, window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1)), send: FluentSend.one((e) async => const FluentSendResult.sent()))],
        ),
      );
    });
    tearDown(() async => sync?.stop());

    test('a replaced key is a change of one object, never a deletion; waiting entries follow it', () async {
      await account.save(Account(id: 1, title: 'a'));
      await account.save(Account(id: 2, title: 'b'));
      await account.save(Account(id: 3, title: 'b'), strategy: FluentSaveStrategy.insertOnly); // skipped: no entry
      final List<FluentOutboxEntry<Object?>> entries = (await sync!.entries()).reversed.toList();
      expect([for (final FluentOutboxEntry<Object?> e in entries) (e.rowKey, e.change)], [(2, 'insert'), (2, 'update')]);
    });
  });
}
