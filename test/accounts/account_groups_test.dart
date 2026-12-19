// Account groups (FluentGroup.account): declared once with provider constructors, no file at init, one database per
// account opened when first used (FluentDbInternals.openAccount): created, migrated, tied to its account, joined with
// the open databases; restart / close / deleteDatabases / planMigrations keep the declaration apart from the files.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/query_counter.dart';

/// A row of an account's data.
class Item extends FluentStorable {
  Item({this.id, required this.title});

  final int? id;
  final String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class ItemProvider extends FluentProvider<Item> {
  ItemProvider([this.table = 'items']);

  final String table;

  @override
  String get tableName => table;

  @override
  Item get modelSample => Item(title: '');

  @override
  Item fromJson(Map<String, dynamic> json) => Item(id: json['id'] as int?, title: json['title'] as String);
}

/// The next version of [Item]: one more column.
class ItemV2 extends FluentStorable {
  ItemV2({this.id, required this.title, this.note = ''});

  final int? id;
  final String title;
  final String note;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title, 'note': note};
}

class ItemV2Provider extends FluentProvider<ItemV2> {
  @override
  String get tableName => 'items';

  @override
  ItemV2 get modelSample => ItemV2(title: '');

  @override
  ItemV2 fromJson(Map<String, dynamic> json) => ItemV2(id: json['id'] as int?, title: json['title'] as String, note: (json['note'] as String?) ?? '');
}

/// A second account model (a second account group, or a second table).
class Tag extends FluentStorable {
  Tag({this.id, required this.label});

  final int? id;
  final String label;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'label': label};
}

class TagProvider extends FluentProvider<Tag> {
  @override
  String get tableName => 'tags';

  @override
  Tag get modelSample => Tag(label: '');

  @override
  Tag fromJson(Map<String, dynamic> json) => Tag(id: json['id'] as int?, label: json['label'] as String);
}

/// Shared data (nobody's in particular).
class Product extends FluentStorable {
  Product({this.id, required this.name});

  final int? id;
  final String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class ProductProvider extends FluentProvider<Product> {
  @override
  String get tableName => 'products';

  @override
  Product get modelSample => Product(name: '');

  @override
  Product fromJson(Map<String, dynamic> json) => Product(id: json['id'] as int?, name: json['name'] as String);
}

final FluentDbKey catalog = FluentDbKey('catalog');

FluentAccountGroup users({List<FluentProviderFactory>? providers, String name = 'user', bool resetOnSchemaError = false}) =>
    FluentAccountGroup(name: name, providers: providers ?? [ItemProvider.new], resetOnSchemaError: resetOnSchemaError);

FluentGroup shared() => FluentGroup(dbKey: catalog, providerList: [ProductProvider()]);

Future<String> pathOf(String dbName) async => '${await getDatabasesPath()}/$dbName.db';

Matcher failsWith<T extends FluentException>(FluentErrorCode code) => throwsA(isA<T>().having((e) => e.code, 'code', code));

/// The columns of [table] in the file [dbName] read with a connection of its own.
Future<List<String>> columnsOf(String dbName, String table) async {
  final Database db = await databaseFactory.openDatabase(await pathOf(dbName), options: OpenDatabaseOptions(singleInstance: false));
  try {
    return [for (final Map<String, Object?> r in await db.rawQuery('PRAGMA table_info("$table")')) r['name']! as String];
  } finally {
    await db.close();
  }
}

void main() {
  setUpFluentTests();

  final List<FluentIssue> issues = [];
  StreamSubscription<FluentIssue>? listening;

  setUp(() {
    issues.clear();
    listening = FluentDb.onIssue().listen(issues.add);
  });

  tearDown(() async {
    await listening?.cancel();
    FluentLifecycleHooks.afterOpenDatabase.clear();
    FluentLifecycleHooks.workerMode = false;
    await FluentDb.close();
    FluentDbInternals.reset();
    final Directory dir = Directory(await getDatabasesPath());
    if (dir.existsSync()) {
      for (final FileSystemEntity f in dir.listSync()) {
        if (f is File) f.deleteSync();
      }
    }
  });

  group('declaration', () {
    test('FluentGroup.account keeps the name, the constructors, one template instance each and the settings', () {
      final FluentGroup g = FluentGroup.account(name: 'user', providers: [ItemProvider.new, TagProvider.new], historyLimit: 7, config: const FluentDbConfig(readConnections: 1));
      expect(g, isA<FluentAccountGroup>());
      final FluentAccountGroup a = g as FluentAccountGroup;
      expect(a.name, 'user');
      expect(a.providers, hasLength(2));
      expect(a.providerList.map((p) => p.tableName), ['items', 'tags']);
      expect(a.historyLimit, 7);
      expect(a.config.readConnections, 1);
      expect(a.providerList.every((p) => p.dbOrNull == null), isTrue, reason: 'templates are never opened');
      expect(() => a.providers.add(ItemProvider.new), throwsUnsupportedError);
    });

    test('copyWith keeps the type, name and constructors; readOnly is ignored', () {
      final FluentAccountGroup a = users();
      final FluentAccountGroup b = a.copyWith(historyLimit: 3, readOnly: true, archiveRetention: null);
      expect(b.name, 'user');
      expect(identical(b.providers, a.providers), isTrue);
      expect(b.historyLimit, 3);
      expect(b.archiveRetention, isNull);
      expect(b.readOnly, isFalse);
    });

    test('two constructors with the same table fail when declared', () {
      expect(() => FluentGroup.account(name: 'user', providers: [ItemProvider.new, ItemProvider.new]), throwsA(isA<FluentSchemaException>()));
    });

    test('dbNameOf: <name>_<12 hex digits>, stable per id, exact (case-sensitive), never the id', () {
      final FluentAccountGroup a = users();
      final String one = a.dbNameOf('u42@mail.test');
      expect(one, matches(RegExp(r'^user_[0-9a-f]{12}$')));
      expect(one, isNot(contains('u42')));
      expect(a.dbNameOf('u42@mail.test'), one);
      expect(a.dbNameOf('U42@mail.test'), isNot(one));
      expect(a.dbNameOf(' u42@mail.test'), isNot(one));
      expect(a.ownsDbName(one), isTrue);
      expect(a.ownsDbName('user_0123'), isFalse);
      expect(a.ownsDbName('other_${FluentAccountIds.short('x')}'), isFalse);
    });

    test('an empty or blank id is refused', () {
      expect(() => users().dbNameOf(''), failsWith<FluentArgumentException>(FluentErrorCode.invalidArgument));
      expect(() => users().forAccount('  '), failsWith<FluentArgumentException>(FluentErrorCode.invalidArgument));
    });

    test('forAccount makes new instances every time, never the templates', () {
      final FluentAccountGroup a = users(providers: [ItemProvider.new, TagProvider.new]);
      final FluentAccountDatabase one = a.forAccount('u1');
      final FluentAccountDatabase two = a.forAccount('u1');
      expect(one.dbKey.dbName, a.dbNameOf('u1'));
      expect(one.accountId, 'u1');
      expect(identical(one.group, a), isTrue);
      for (final FluentProvider p in one.providerList) {
        expect(a.providerList.any((t) => identical(t, p)), isFalse);
        expect(two.providerList.any((t) => identical(t, p)), isFalse);
      }
      expect(one.toString(), isNot(contains('u1')));
      expect(one.copyWith(historyLimit: 5), isA<FluentAccountDatabase>().having((d) => d.accountId, 'accountId', 'u1'));
    });

    test('a constructor that returns the same instance, or another class, is refused', () {
      final ItemProvider single = ItemProvider();
      expect(() => users(providers: [() => single]).forAccount('u1'), failsWith<FluentConfigException>(FluentErrorCode.invalidConfiguration));
      int calls = 0;
      final FluentAccountGroup changing = users(providers: [() => calls++ == 0 ? ItemProvider() : ItemProvider('other')]);
      expect(() => changing.forAccount('u1'), failsWith<FluentConfigException>(FluentErrorCode.invalidConfiguration));
    });
  });

  group('init', () {
    test('only account groups: initialized, nothing opened, no file, no noGroups issue', () async {
      await FluentDb.init([users()]);
      expect(FluentDb.isOpen(), isTrue);
      expect(FluentDbInternals.accountGroups.map((g) => g.name), ['user']);
      expect(File(await pathOf('user')).existsSync(), isFalse);
      expect(issues.where((i) => i.kind == FluentIssueKind.noGroups), isEmpty);
    });

    test('shared and account groups: the shared one opens, no account file is made', () async {
      await FluentDb.init([shared(), users()]);
      expect(FluentDb.isOpen(dbKey: catalog), isTrue);
      await FluentDb.save(Product(name: 'tea'));
      final List<FileSystemEntity> files = Directory(await getDatabasesPath()).listSync();
      expect(files.where((f) => f.uri.pathSegments.last.startsWith('user_')), isEmpty); // the phone's path has /user/ in it
    });

    test('a model type in a shared group and an account group fails init; nothing stays open', () async {
      final FluentGroup alsoItems = FluentGroup(dbKey: catalog, providerList: [ProductProvider(), ItemProvider()]);
      await expectLater(FluentDb.init([alsoItems, users()]), failsWith<FluentConfigException>(FluentErrorCode.invalidConfiguration));
      expect(FluentDb.isOpen(), isFalse);
      expect(FluentDb.isOpen(dbKey: catalog), isFalse);
    });

    test('a model type in two account groups fails init', () async {
      await expectLater(FluentDb.init([users(), users(name: 'work', providers: [() => ItemProvider('work_items')])]), failsWith<FluentConfigException>(FluentErrorCode.invalidConfiguration));
    });

    test('one model in two tables of one account group is allowed (the usual warning)', () async {
      await FluentDb.init([users(providers: [ItemProvider.new, () => ItemProvider('archived')])]);
      expect(FluentDb.isOpen(), isTrue);
    });

    test('a shared group named like an account database is refused', () async {
      final String taken = users().dbNameOf('u1');
      await expectLater(
        FluentDb.init([users(), FluentGroup(dbKey: FluentDbKey(taken), providerList: [ProductProvider()])]),
        failsWith<FluentConfigException>(FluentErrorCode.invalidDatabaseName),
      );
    });

    test('an account group name that cannot be a file name is refused', () async {
      await expectLater(FluentDb.init([users(name: 'my-user')]), failsWith<FluentConfigException>(FluentErrorCode.invalidDatabaseName));
    });

    test('a second account group with the same name is reported and ignored', () async {
      await FluentDb.init([users(), users(providers: [TagProvider.new])]);
      expect(FluentDbInternals.accountGroups.single.providerList.single, isA<ItemProvider>());
      expect(issues.where((i) => i.kind == FluentIssueKind.duplicateGroup), hasLength(1));
    });

    test('an account group without providers is ignored', () async {
      await FluentDb.init([shared(), FluentGroup.account(name: 'user', providers: const [])]);
      expect(FluentDbInternals.accountGroups, isEmpty);
    });

    test('accountGroupOf finds the group by model type, provider class and table; shared models give null', () async {
      final FluentAccountGroup a = users(providers: [ItemProvider.new, TagProvider.new]);
      await FluentDb.init([shared(), a]);
      expect(FluentDbInternals.accountGroupOf(modelType: Item), same(a));
      expect(FluentDbInternals.accountGroupOf(providerType: TagProvider), same(a));
      expect(FluentDbInternals.accountGroupOf(tableName: 'tags'), same(a));
      expect(FluentDbInternals.accountGroupOf(modelType: Product), isNull);
      expect(FluentDbInternals.accountGroupOf(tableName: 'products'), isNull);
      expect(FluentDbInternals.accountGroupOf(), isNull);
    });

    test('planMigrations plans the shared groups only', () async {
      final List<FluentMigrationPlan> plans = await FluentDb.planMigrations([shared(), users()]);
      expect(plans.map((p) => p.database), ['catalog']);
      expect(File(await pathOf('user')).existsSync(), isFalse);
    });
  });

  group('openAccount', () {
    test('the first use creates the file, returns its name and binds new providers to it', () async {
      final FluentAccountGroup a = users();
      await FluentDb.init([shared(), a]);
      final String name = await FluentDbInternals.openAccount('u1');

      expect(name, a.dbNameOf('u1'));
      expect(File(await pathOf(name)).existsSync(), isTrue);
      expect(FluentDb.isOpen(dbKey: FluentDbKey(name)), isTrue);
      final ItemProvider items = FluentDbInternals.providersOf(name).single as ItemProvider;
      expect(identical(items, a.providerList.single), isFalse);
      expect(items.dbName, name);
      expect(FluentDbInternals.accountOf(name), 'u1');
      expect(FluentOutboxCore.accountsByDb[name], 'u1');
      await FluentDb.save(Item(title: 'mine'), dbKey: FluentDbKey(name));
      expect((await FluentDb.find<Item>(dbKey: FluentDbKey(name))).single.title, 'mine');
      expect(a.providerList.single.dbOrNull, isNull, reason: 'the template stays unopened');
    });

    test('two accounts: two files, own rows, own providers', () async {
      await FluentDb.init([users()]);
      final String one = await FluentDbInternals.openAccount('u1');
      final String two = await FluentDbInternals.openAccount('u2');
      expect(one, isNot(two));
      await FluentDb.save(Item(title: 'a'), dbKey: FluentDbKey(one));
      await FluentDb.saveAll([Item(title: 'b'), Item(title: 'c')], dbKey: FluentDbKey(two));
      expect(await FluentDb.count<Item>(dbKey: FluentDbKey(one)), 1);
      expect(await FluentDb.count<Item>(dbKey: FluentDbKey(two)), 2);
      expect(identical(FluentDbInternals.providersOf(one).single, FluentDbInternals.providersOf(two).single), isFalse);
      expect(FluentDbInternals.accountOf(two), 'u2');
    });

    test('every group of a second account group opens on its own (group:)', () async {
      await FluentDb.init([users(), users(name: 'work', providers: [TagProvider.new])]);
      final String items = await FluentDbInternals.openAccount('u1', group: 'user');
      final String tags = await FluentDbInternals.openAccount('u1', group: 'work');
      expect(FluentDbInternals.providersOf(items).single, isA<ItemProvider>());
      expect(FluentDbInternals.providersOf(tags).single, isA<TagProvider>());
      await expectLater(FluentDbInternals.openAccount('u1'), failsWith<FluentConfigException>(FluentErrorCode.invalidConfiguration));
      await expectLater(FluentDbInternals.openAccount('u1', group: 'nope'), failsWith<FluentConfigException>(FluentErrorCode.invalidConfiguration));
    });

    test('concurrent and repeated opens open the file once and keep the providers', () async {
      await FluentDb.init([users()]);
      final List<String> names = await Future.wait([for (int i = 0; i < 5; i++) FluentDbInternals.openAccount('u1')]);
      expect(names.toSet(), hasLength(1));
      final FluentProvider first = FluentDbInternals.providersOf(names.first).single;
      expect(await FluentDbInternals.openAccount('u1'), names.first);
      expect(identical(FluentDbInternals.providersOf(names.first).single, first), isTrue);
    });

    test('an open account is returned at once, without waiting for a lifecycle call in progress', () async {
      await FluentDb.init([users(), shared()]);
      final String name = await FluentDbInternals.openAccount('u1');
      final Completer<void> hold = Completer<void>();
      FluentLifecycleHooks.afterOpenDatabase.add((_) => hold.future);
      final Future<void> other = FluentDbInternals.openAccount('u2'); // holds the lifecycle queue in its hook
      await pumpEventQueue();
      expect(await FluentDbInternals.openAccount('u1').timeout(const Duration(seconds: 2)), name);
      hold.complete();
      await other;
    });

    test('before init and after close it fails with notInitialized; no account group: invalidConfiguration', () async {
      await expectLater(FluentDbInternals.openAccount('u1'), failsWith<FluentConfigException>(FluentErrorCode.notInitialized));
      await FluentDb.init([users()]);
      await FluentDb.close();
      await expectLater(FluentDbInternals.openAccount('u1'), failsWith<FluentConfigException>(FluentErrorCode.notInitialized));
      expect(FluentDbInternals.accountGroups, isEmpty);
      await FluentDb.init([shared()]);
      await expectLater(FluentDbInternals.openAccount('u1'), failsWith<FluentConfigException>(FluentErrorCode.invalidConfiguration));
    });

    test('an open called right after init (not awaited) waits for it', () async {
      final Future<void> starting = FluentDb.init([users()]);
      final String name = await FluentDbInternals.openAccount('u1');
      await starting;
      expect(FluentDb.isOpen(dbKey: FluentDbKey(name)), isTrue);
      expect(await FluentDbInternals.openAccount('u1'), name, reason: 'opened again: the same database, not a second one');
    });

    test('an empty id fails and opens nothing', () async {
      await FluentDb.init([users()]);
      await expectLater(FluentDbInternals.openAccount(''), failsWith<FluentArgumentException>(FluentErrorCode.invalidArgument));
      expect(Directory(await getDatabasesPath()).listSync().whereType<File>().where((f) => f.path.contains('user_')), isEmpty);
    });

    test('an account group cannot be opened as a database, a shared group with an account model cannot join', () async {
      final FluentAccountGroup a = users();
      await FluentDb.init([shared(), a]);
      await expectLater(FluentDbInternals.openDatabase(a), failsWith<FluentConfigException>(FluentErrorCode.invalidConfiguration));
      await expectLater(
        FluentDbInternals.openDatabase(FluentGroup(dbKey: FluentDbKey('extra'), providerList: [ItemProvider()])),
        failsWith<FluentConfigException>(FluentErrorCode.invalidConfiguration),
      );
      await expectLater(
        FluentDbInternals.openDatabase(FluentGroup(dbKey: FluentDbKey(a.dbNameOf('u9')), providerList: [TagProvider()])),
        failsWith<FluentConfigException>(FluentErrorCode.invalidDatabaseName),
      );
      expect(File(await pathOf('user')).existsSync(), isFalse);
    });
  });

  group('migrate on first open', () {
    test('a newer model migrates an account when it is opened; an account not opened keeps its file as it was', () async {
      await FluentDb.init([users()]);
      final String one = await FluentDbInternals.openAccount('u1');
      final String two = await FluentDbInternals.openAccount('u2');
      await FluentDb.save(Item(title: 'old'), dbKey: FluentDbKey(one));
      await FluentDb.close();

      await FluentDb.init([FluentGroup.account(name: 'user', providers: [ItemV2Provider.new])]);
      expect(await FluentDbInternals.openAccount('u1'), one);
      final List<ItemV2> rows = await FluentDb.find<ItemV2>(dbKey: FluentDbKey(one));
      expect(rows.single.title, 'old');
      expect(rows.single.note, '');
      await FluentDb.save(ItemV2(title: 'new', note: 'n'), dbKey: FluentDbKey(one));
      expect(await columnsOf(two, 'items'), isNot(contains('note')), reason: 'u2 is migrated when it is opened, not at init');
    });

    test('an unchanged account opens with the fast start: no table is created or changed again', () async {
      await FluentDb.init([users()]);
      final String name = await FluentDbInternals.openAccount('u1');
      await FluentDbInternals.closeAccount('u1');
      final QueryCounter counter = await QueryCounter.install();
      try {
        expect(await FluentDbInternals.openAccount('u1'), name);
        final Iterable<String> ddl = counter.statements.where((s) => RegExp(r'CREATE TABLE "items"|ALTER TABLE|__fluent_schema_history').hasMatch(s));
        expect(counter.opened, hasLength(greaterThanOrEqualTo(1)), reason: 'the reopen went through the counter');
        expect(ddl, isEmpty);
      } finally {
        counter.uninstall();
      }
    });
  });

  group('the file belongs to its account', () {
    test('a file copied to another account\'s name is refused and kept, also with resetOnSchemaError', () async {
      final FluentAccountGroup a = users(resetOnSchemaError: true);
      await FluentDb.init([a]);
      final String one = await FluentDbInternals.openAccount('u1');
      await FluentDb.save(Item(title: 'u1 data'), dbKey: FluentDbKey(one));
      await FluentDbInternals.closeAccount('u1');
      final String two = a.dbNameOf('u2');
      File(await pathOf(one)).copySync(await pathOf(two));

      await expectLater(FluentDbInternals.openAccount('u2'), failsWith<FluentConfigException>(FluentErrorCode.invalidConfiguration));
      expect(FluentDb.isOpen(dbKey: FluentDbKey(two)), isFalse);
      expect(FluentDbInternals.accountOf(two), isNull);
      expect(File(await pathOf(two)).existsSync(), isTrue, reason: 'never deleted: the data belongs to u1');
      expect(issues.where((i) => i.kind == FluentIssueKind.databaseRecreated), isEmpty);
      expect(issues.where((i) => RegExp(r'\bu[12]\b').hasMatch('${i.title} ${i.details} ${i.error}')), isEmpty, reason: 'ids never appear');
      // The right account still opens its own file.
      await FluentDbInternals.openAccount('u1');
      expect(await FluentDb.count<Item>(dbKey: FluentDbKey(one)), 1);
    });

    test('the id is stored once; clear() keeps it', () async {
      await FluentDb.init([users()]);
      final String name = await FluentDbInternals.openAccount('u1');
      await FluentDb.save(Item(title: 'x'), dbKey: FluentDbKey(name));
      await FluentDb.clear(dbKey: FluentDbKey(name));
      await FluentDbInternals.closeAccount('u1');
      await FluentDbInternals.openAccount('u1');
      final Database db = FluentDbInternals.providersOf(name).single.db;
      expect(await db.rawQuery('SELECT "id" FROM "__fluent_account"'), [
        {'id': 'u1'},
      ]);
    });

    test('a background worker opens an account file without writing to it, and refuses another account\'s file', () async {
      final FluentAccountGroup a = users();
      await FluentDb.init([a]);
      final String one = await FluentDbInternals.openAccount('u1');
      await FluentDb.close();
      File(await pathOf(one)).copySync(await pathOf(a.dbNameOf('u2')));

      FluentLifecycleHooks.workerMode = true;
      await FluentDb.init([a]);
      expect(await FluentDbInternals.openAccount('u1'), one);
      expect(FluentDbInternals.accountOf(one), 'u1');
      await expectLater(FluentDbInternals.openAccount('u2'), failsWith<FluentConfigException>(FluentErrorCode.invalidConfiguration));
    });
  });

  group('lifecycle', () {
    test('restart reopens the active account only, not every account that was open', () async {
      await FluentDb.init([shared(), users()]);
      final String one = await FluentDbInternals.openAccount('u1');
      await FluentDb.signIn('u2');
      final String two = users().dbNameOf('u2');
      await FluentDb.save(Item(title: 'kept'), dbKey: FluentDbKey(one));

      await FluentDb.restart();

      expect(FluentDbInternals.accountGroups.map((g) => g.name), ['user']);
      expect(FluentDb.isOpen(dbKey: FluentDbKey(two)), isTrue);
      expect(FluentDb.isOpen(dbKey: FluentDbKey(one)), isFalse, reason: 'open before, but not the active account');
      expect(FluentDbInternals.accountOf(two), 'u2');
      expect(FluentDbInternals.accountOf(one), isNull);
      await FluentDbInternals.openAccount('u1');
      expect((await FluentDb.find<Item>(dbKey: FluentDbKey(one))).single.title, 'kept');
    });

    test('restart(update:) keeps account groups what they are and is not given account databases', () async {
      await FluentDb.init([users()]);
      await FluentDb.signIn('u1');
      final List<FluentGroup> seen = [];
      await FluentDb.restart(
        update: (groups) {
          seen.addAll(groups);
          return [for (final FluentGroup g in groups) g.copyWith(historyLimit: 9)];
        },
      );
      expect(seen, everyElement(isA<FluentAccountGroup>()));
      expect(FluentDbInternals.accountGroups.single.historyLimit, 9);
      expect(FluentDbInternals.accountOf(users().dbNameOf('u1')), 'u1');
    });

    test('closeAccount closes every database of the account, once', () async {
      await FluentDb.init([users(), users(name: 'work', providers: [TagProvider.new])]);
      final String items = await FluentDbInternals.openAccount('u1', group: 'user');
      final String tags = await FluentDbInternals.openAccount('u1', group: 'work');
      final String other = await FluentDbInternals.openAccount('u2', group: 'user');

      expect(await FluentDbInternals.closeAccount('u1'), isTrue);
      expect(await FluentDbInternals.closeAccount('u1'), isFalse);
      expect(FluentDb.isOpen(dbKey: FluentDbKey(items)), isFalse);
      expect(FluentDb.isOpen(dbKey: FluentDbKey(tags)), isFalse);
      expect(FluentDb.isOpen(dbKey: FluentDbKey(other)), isTrue);
      expect(FluentDbInternals.accountOf(items), isNull);
      expect(FluentDbInternals.accountOf(other), 'u2');
      await expectLater(FluentDbInternals.closeAccount(''), failsWith<FluentArgumentException>(FluentErrorCode.invalidArgument));
    });

    test('closeAccount inside a transaction is ignored', () async {
      await FluentDb.init([shared(), users()]);
      final String name = await FluentDbInternals.openAccount('u1');
      bool? closed;
      await FluentDb.transaction(() async => closed = await FluentDbInternals.closeAccount('u1'), dbKey: catalog);
      expect(closed, isFalse);
      expect(FluentDb.isOpen(dbKey: FluentDbKey(name)), isTrue);
      expect(issues.where((i) => i.kind == FluentIssueKind.ignoredCall), isNotEmpty);
    });

    test('close forgets the account groups and the accounts it set, not entries set by others', () async {
      await FluentDb.init([users()]);
      final String name = await FluentDbInternals.openAccount('u1');
      FluentOutboxCore.accountsByDb['someone_else'] = 'x';
      await FluentDb.close();
      expect(FluentDbInternals.accountGroups, isEmpty);
      expect(FluentOutboxCore.accountsByDb.containsKey(name), isFalse);
      expect(FluentOutboxCore.accountsByDb['someone_else'], 'x');
      FluentOutboxCore.accountsByDb.remove('someone_else');
    });

    test('deleteDatabases of a shared database keeps the accounts and their rows', () async {
      await FluentDb.init([shared(), users()]);
      await FluentDb.signIn('u1');
      await FluentDb.save(Item(title: 'x'));

      await FluentDb.deleteDatabases(dbKey: catalog);

      expect(FluentDb.account, 'u1');
      expect((await FluentDb.find<Item>()).single.title, 'x');
    });
  });

  group('inside a task', () {
    test('an account opens from inside a shared-zone transaction while no lifecycle call is queued', () async {
      await FluentDb.init([shared(), users()]);
      String? name;
      await FluentDb.transaction(() async {
        await FluentDb.save(Product(name: 'tea'));
        name = await FluentDbInternals.openAccount('u1').timeout(const Duration(seconds: 5));
      }, dbKey: catalog);
      expect(FluentDb.isOpen(dbKey: FluentDbKey(name!)), isTrue);
      await FluentDb.save(Item(title: 'after'), dbKey: FluentDbKey(name!));
      expect(await FluentDb.count<Product>(), 1);
    });

    test('an open account is found inside a transaction at once', () async {
      await FluentDb.init([shared(), users()]);
      final String name = await FluentDbInternals.openAccount('u1');
      String? found;
      await FluentDb.transaction(() async => found = await FluentDbInternals.openAccount('u1'), dbKey: catalog);
      expect(found, name);
    });

    test('with a lifecycle call queued behind the task it fails with deadlock instead of waiting', () async {
      await FluentDb.init([shared(), users()]);
      final Completer<void> inside = Completer<void>();
      final Completer<void> go = Completer<void>();
      Object? error;
      final Future<void> txn = FluentDb.transaction(() async {
        inside.complete();
        await go.future;
        try {
          await FluentDbInternals.openAccount('u1').timeout(const Duration(seconds: 5));
        } catch (e) {
          error = e;
        }
      }, dbKey: catalog);
      await inside.future;
      final Future<void> restarting = FluentDb.restart(); // waits for the transaction
      await pumpEventQueue();
      go.complete();
      await txn;
      await restarting;
      expect(error, isA<FluentConfigException>().having((e) => e.code, 'code', FluentErrorCode.deadlock));
      expect(await FluentDbInternals.openAccount('u1'), isNotEmpty, reason: 'after the restart it opens');
    });
  });
}
