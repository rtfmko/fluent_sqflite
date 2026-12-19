// FluentDb.moveAccount (dev.6 A15): a guest's data moved into a signed-in account. Rows with a key the database makes
// get new keys and every reference follows; rows with their own key (or a server key) are matched and settled by
// FluentMoveConflicts; moved rows are unsent in the target; unsent event entries are carried over; the source is
// deleted only after the move committed; a failure leaves it as it was.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/relation_models.dart';

/// A row with its own key (the product), merged by a rule in the tests.
class CartItem extends FluentStorable {
  CartItem({required this.product, required this.qty});

  final String product;
  final int qty;

  @override
  FluentDbColumn get primaryKey => FluentDbColumn(name: 'product', type: FluentDbDataType.text, isPrimaryKey: true);

  @override
  Map<String, dynamic> buildJson() => {'product': product, 'qty': qty};
}

class CartItemProvider extends FluentProvider<CartItem> {
  @override
  String get tableName => 'cart_items';

  @override
  CartItem get modelSample => CartItem(product: '', qty: 0);

  @override
  CartItem fromJson(Map<String, dynamic> json) => CartItem(product: json['product'] as String, qty: json['qty'] as int);
}

/// Synced, with a key the database makes and a server key: matched by `code`.
class Todo extends FluentStorable {
  Todo({this.id, this.code, required this.title});

  final int? id;
  final String? code;
  final String title;

  @override
  FluentTableConfig get tableConfig => const FluentTableConfig(serverKey: ['code']);

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'code': code, 'title': title};
}

class TodoProvider extends FluentProvider<Todo> with FluentSyncable<Todo> {
  @override
  String get tableName => 'todos';

  @override
  Todo get modelSample => Todo(code: '', title: '');

  @override
  Todo fromJson(Map<String, dynamic> json) => Todo(id: json['id'] as int?, code: json['code'] as String?, title: json['title'] as String);
}

/// Event route source (key made by the database).
class Order extends FluentStorable {
  Order({this.id, required this.status});

  final int? id;
  final String status;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'status': status};
}

class OrderProvider extends FluentProvider<Order> {
  @override
  String get tableName => 'orders';

  @override
  Order get modelSample => Order(status: '');

  @override
  Order fromJson(Map<String, dynamic> json) => Order(id: json['id'] as int?, status: json['status'] as String);
}

/// A model of a shared group (not an account's).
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

String dbOf(String id) => 'user_${FluentAccountIds.short(id)}';

Future<String> fileOf(String id) async => '${await getDatabasesPath()}/${FluentAccountIds.fileName('user', id)}';

Matcher failsWith(FluentErrorCode code) => throwsA(isA<FluentException>().having((e) => e.code, 'code', code));

void main() {
  setUpFluentTests();

  final List<String> sent = [];
  bool down = false;
  FluentAutoSync? sync;

  List<FluentGroup> groups() => [
    FluentGroup.account(
      name: 'user',
      providers: [
        PersonProvider.new,
        ProfileProvider.new,
        CommentProvider.new,
        TagProvider.new,
        ArticleProvider.new,
        CategoryProvider.new,
        CartItemProvider.new,
        TodoProvider.new,
        OrderProvider.new,
      ],
    ),
    FluentGroup(dbKey: FluentDbKey('shared'), providerList: [ProductProvider()]),
  ];

  Future<void> init() => FluentDb.init(groups(), accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none));

  Future<FluentAutoSync> start({bool cart = false}) async => sync = await FluentDb.autoSync(
    () => FluentSyncSetup(
      groups: const [],
      routes: const [],
      accountRoutes: (a) => [
        FluentRoute.event<Order>(
          'status',
          when: (o, n) => n != null,
          send: FluentSend.one((e) async {
            if (down) return const FluentSendResult.retryLater();
            sent.add('${e.account}:${e.model!.id}:${e.model!.status}');
            return const FluentSendResult.sent();
          }),
          window: FluentWindow.immediate,
        ),
        if (cart)
          FluentRoute.event<CartItem>(
            'cart',
            when: (o, n) => n != null,
            send: FluentSend.one((e) async {
              if (down) return const FluentSendResult.retryLater();
              sent.add('cart:${e.account}:${e.model!.product}:${e.model!.qty}');
              return const FluentSendResult.sent();
            }),
            window: FluentWindow.immediate,
          ),
      ],
      stableFor: Duration.zero,
    ),
  );

  Future<List<String>> ids() async => [for (final FluentAccount a in await FluentDb.accounts()) a.id];

  setUp(() async {
    sent.clear();
    down = false;
    await FluentAccountRegistry.instance.reset();
  });

  tearDown(() async {
    await sync?.stop();
    sync = null;
    await FluentDb.close();
    FluentDbInternals.reset();
    await FluentAccountRegistry.instance.reset();
    final Directory dir = Directory(await getDatabasesPath());
    if (dir.existsSync()) {
      for (final FileSystemEntity f in dir.listSync()) {
        if (f is File) f.deleteSync();
      }
    }
  });

  group('keys made by the database', () {
    test('rows get new keys; owned lists, references, many-to-many links and a tree follow; the source is deleted', () async {
      await init();
      await FluentDb.signIn('u42');
      // The target already uses ids 1..2 of every table.
      await Article(title: 'mine', author: Person(name: 'me'), comments: [Comment(text: 'c-mine')], tags: [Tag(label: 'shared-label')]).save();
      await Person(name: 'me too').save();

      await FluentDb.signIn('guest');
      final Person writer = Person(name: 'writer', profile: Profile(bio: 'guest bio'));
      await Article(title: 'guest', author: writer, comments: [Comment(text: 'g1'), Comment(text: 'g2')], tags: [Tag(label: 'g-tag')]).save();
      await Category(name: 'root', children: [Category(name: 'leaf')]).save();

      final FluentMoveReport report = await FluentDb.moveAccount(from: 'guest', to: 'u42');
      expect(report.kept, 0);
      expect(report.merged, 0);
      expect(report.moved, 1 + 1 + 1 + 2 + 1 + 2, reason: 'article, person, profile, 2 comments, tag, 2 categories');

      expect(FluentDb.account, isNull, reason: 'the source was active: nobody is active afterwards');
      expect(await ids(), ['u42']);
      expect(File(await fileOf('guest')).existsSync(), isFalse);

      final List<Article> articles = await FluentDb.find<Article>(account: 'u42', orderBy: 'id');
      expect(articles.map((a) => a.title), ['mine', 'guest']);
      final Article moved = articles.last;
      expect(moved.id, isNot(1), reason: 'a new key: id 1 is the target\'s own article');
      expect(moved.author!.name, 'writer');
      expect(moved.author!.id, greaterThan(2));
      expect(moved.comments!.map((c) => c.text), ['g1', 'g2']);
      expect(moved.tags!.map((t) => t.label), ['g-tag']);
      expect(articles.first.comments!.map((c) => c.text), ['c-mine'], reason: 'the target\'s rows are untouched');
      expect(articles.first.tags!.map((t) => t.label), ['shared-label']);
      expect(articles.first.author!.name, 'me');

      final Person movedWriter = (await FluentDb.find<Person>(account: 'u42', where: FluentFilter.eq('name', 'writer'))).single;
      expect(movedWriter.profile!.bio, 'guest bio');

      final List<Category> roots = await FluentDb.find<Category>(account: 'u42', where: FluentFilter.eq('name', 'root'));
      expect(roots.single.children!.map((c) => c.name), ['leaf']);
    });

    test('the next ids of the target come after the moved rows (AUTOINCREMENT counter kept)', () async {
      await init();
      await FluentDb.signIn('u42');
      await Order(status: 'a').save();
      await Order(status: 'b').save();
      await FluentDb.deleteById<Order>(2); // the counter is 2, the largest key 1
      await FluentDb.signIn('guest');
      await Order(status: 'g').save();
      await FluentDb.moveAccount(from: 'guest', to: 'u42');
      await FluentDb.switchTo('u42');
      await Order(status: 'next').save();
      final List<Order> all = await FluentDb.find<Order>(orderBy: 'id');
      expect([for (final Order o in all) '${o.id}:${o.status}'], ['1:a', '3:g', '4:next']);
    });

    test('an empty source: nothing written, the source is deleted', () async {
      await init();
      await FluentDb.signIn('u42');
      await FluentDb.signIn('guest');
      final FluentMoveReport report = await FluentDb.moveAccount(from: 'guest', to: 'u42');
      expect(report.moved + report.merged + report.kept + report.entries, 0);
      expect(await ids(), ['u42']);
    });

    test('soft-deleted rows move as they are (still in the trash)', () async {
      await init();
      await FluentDb.signIn('u42');
      await FluentDb.signIn('guest');
      final Article a = Article(title: 'g', comments: [Comment(text: 'gone'), Comment(text: 'kept')]);
      await a.save();
      final Comment gone = (await FluentDb.find<Comment>(where: FluentFilter.eq('text', 'gone'))).single;
      await gone.delete();
      await FluentDb.moveAccount(from: 'guest', to: 'u42');
      expect((await FluentDb.find<Comment>(account: 'u42')).map((c) => c.text), ['kept']);
      expect((await FluentDb.trash<Comment>(account: 'u42').find()).map((c) => c.text), ['gone']);
    });
  });

  group('rows with their own key', () {
    test('conflicts keep the target\'s row by default; the others are added', () async {
      await init();
      await FluentDb.signIn('u42');
      await CartItem(product: 'apple', qty: 1).save();
      await FluentDb.signIn('guest');
      await CartItem(product: 'apple', qty: 5).save();
      await CartItem(product: 'pear', qty: 2).save();
      final FluentMoveReport report = await FluentDb.moveAccount(from: 'guest', to: 'u42');
      expect((report.moved, report.kept, report.merged), (1, 1, 0));
      final List<CartItem> cart = await FluentDb.find<CartItem>(account: 'u42', orderBy: 'product');
      expect([for (final CartItem c in cart) '${c.product}:${c.qty}'], ['apple:1', 'pear:2']);
    });

    test('a rule merges both rows (cart quantities added)', () async {
      await init();
      await FluentDb.signIn('u42');
      await CartItem(product: 'apple', qty: 1).save();
      await FluentDb.signIn('guest');
      await CartItem(product: 'apple', qty: 5).save();
      final FluentMoveReport report = await FluentDb.moveAccount(
        from: 'guest',
        to: 'u42',
        onConflict: FluentMoveConflicts()..on<CartItem>((moved, kept) => CartItem(product: kept.product, qty: kept.qty + moved.qty)),
      );
      expect((report.moved, report.kept, report.merged), (0, 0, 1));
      expect((await FluentDb.find<CartItem>(account: 'u42')).single.qty, 6);
    });

    test('more rows than one lookup batch (500): every conflict is found', () async {
      await init();
      await FluentDb.signIn('u42');
      await FluentDb.saveAll<CartItem>([for (int i = 0; i < 600; i += 2) CartItem(product: 'p$i', qty: 1)]);
      await FluentDb.signIn('guest');
      await FluentDb.saveAll<CartItem>([for (int i = 0; i < 601; i++) CartItem(product: 'p$i', qty: 2)]);
      final FluentMoveReport report = await FluentDb.moveAccount(from: 'guest', to: 'u42');
      expect((report.kept, report.moved), (300, 301));
      expect(await FluentDb.count<CartItem>(account: 'u42'), 601);
      expect(await FluentDb.count<CartItem>(account: 'u42', where: FluentFilter.eq('qty', 1)), 300);
    });

    test('a server key matches rows whose own keys differ; a row without one is new', () async {
      await init();
      await FluentDb.signIn('u42');
      await Todo(code: 'T1', title: 'mine').save();
      await FluentDb.signIn('guest');
      await Todo(title: 'local only').save(); // id 1, no server key yet
      await Todo(code: 'T1', title: 'guest copy').save(); // id 2
      final FluentMoveReport report = await FluentDb.moveAccount(
        from: 'guest',
        to: 'u42',
        onConflict: FluentMoveConflicts()..on<Todo>((moved, kept) => Todo(code: kept.code, title: '${kept.title}+${moved.title}')),
      );
      expect((report.moved, report.merged), (1, 1));
      final List<Todo> todos = await FluentDb.find<Todo>(account: 'u42', orderBy: 'id');
      expect([for (final Todo t in todos) '${t.id}:${t.code}:${t.title}'], ['1:T1:mine+guest copy', '2:null:local only']);
    });
  });

  group('sync', () {
    test('moved rows are unsent changes of the target; the source\'s waiting deletions are dropped', () async {
      await init();
      await FluentDb.signIn('u42');
      await FluentDb.signIn('guest');
      await Todo(title: 'a').save();
      await Todo(title: 'b').save();
      // A deletion waiting to be pushed to the guest's server.
      await FluentDb.execute<Todo>("INSERT INTO __fluent_tombstones (tbl, key, deleted_at) VALUES ('todos', '\"T9\"', 1)", account: 'guest');
      expect((await (FluentDb.providerOf<Todo>(account: 'guest') as TodoProvider).pendingWindow()).count, 3);
      await FluentDb.moveAccount(from: 'guest', to: 'u42');
      final TodoProvider p = FluentDb.providerOf<Todo>(account: 'u42') as TodoProvider;
      expect((await p.pendingWindow()).count, 2);
      final List<Map<String, dynamic>> stones = await FluentDb.rawQuery<Todo>('SELECT COUNT(*) AS n FROM __fluent_tombstones', account: 'u42');
      expect(stones.single['n'], 0);
    });

    test('unsent event entries move with the new keys and the same idempotency keys, then go out as the target\'s', () async {
      await init();
      await start();
      await FluentDb.signIn('u42');
      await Order(status: 'mine').save();
      await sync!.syncNow();
      expect(sent, ['u42:1:mine']);
      await FluentDb.signIn('guest');
      down = true;
      await Order(status: 'guest').save(); // guest id 1
      await sync!.syncNow();
      final List<Map<String, dynamic>> before = await FluentDb.rawQuery<Order>("SELECT entry_key FROM __fluent_outbox WHERE kind = 'event' AND status <> 'sent'", account: 'guest');
      expect(before, hasLength(1));

      final FluentMoveReport report = await FluentDb.moveAccount(from: 'guest', to: 'u42');
      expect(report.entries, 1);
      final List<Map<String, dynamic>> after = await FluentDb.rawQuery<Order>(
        "SELECT row_key, entry_key, status, attempts FROM __fluent_outbox WHERE kind = 'event' AND status <> 'sent'",
        account: 'u42',
      );
      expect(after.single['row_key'], '2');
      expect(after.single['entry_key'], before.single['entry_key']);
      expect(after.single['status'], 'pending');
      expect(after.single['attempts'], 0);

      down = false;
      await sync!.syncNow();
      expect(sent, ['u42:1:mine', 'u42:2:guest'], reason: 'the payload follows the new key too');
    });

    test('entries of a row the target kept are dropped', () async {
      await init();
      await start(cart: true);
      await FluentDb.signIn('u42');
      await CartItem(product: 'apple', qty: 1).save();
      await sync!.syncNow();
      await FluentDb.signIn('guest');
      down = true;
      await CartItem(product: 'apple', qty: 5).save();
      await CartItem(product: 'pear', qty: 1).save();
      await sync!.syncNow();
      final FluentMoveReport report = await FluentDb.moveAccount(from: 'guest', to: 'u42');
      expect((report.kept, report.moved), (1, 1));
      expect((report.droppedEntries, report.entries), (1, 1));
      down = false;
      await sync!.syncNow();
      expect(sent.where((s) => s.startsWith('cart')), ['cart:u42:apple:1', 'cart:u42:pear:1']);
    });
  });

  group('dev.8 B8: entries of routes the target account lacks', () {
    FluentRoute status() => FluentRoute.event<Order>(
      'status',
      when: (o, n) => n != null,
      send: FluentSend.one((e) async {
        if (down) return const FluentSendResult.retryLater();
        sent.add('${e.account}:${e.model!.id}:${e.model!.status}');
        return const FluentSendResult.sent();
      }),
      window: FluentWindow.immediate,
    );

    Future<void> startWith(List<FluentRoute> Function(String account) routes) async => sync = await FluentDb.autoSync(
      () => FluentSyncSetup(groups: const [], routes: const [], accountRoutes: (a) => routes(a.id), stableFor: Duration.zero),
    );

    Future<int> unsentOf(String account) async => (await FluentDb.rawQuery<Order>("SELECT COUNT(*) AS n FROM __fluent_outbox WHERE kind = 'event' AND status IN ('pending', 'failed', 'sending')", account: account)).single['n']! as int;

    test('a target with no route at all: the entries are dropped and reported, nothing waits in its outbox', () async {
      await init();
      await startWith((id) => id == 'u42' ? const [] : [status()]);
      await FluentDb.signIn('u42');
      await FluentDb.signIn('guest');
      down = true;
      await Order(status: 'guest').save();
      await sync!.syncNow();
      final FluentMoveReport report = await FluentDb.moveAccount(from: 'guest', to: 'u42');
      expect((report.moved, report.entries, report.droppedEntries), (1, 0, 1));
      expect(await unsentOf('u42'), 0);
      expect(await FluentDb.count<Order>(account: 'u42'), 1, reason: 'the row itself moved');
    });

    test('a target with the same route keeps the entries', () async {
      await init();
      await startWith((id) => [status()]);
      await FluentDb.signIn('u42');
      await FluentDb.signIn('guest');
      down = true;
      await Order(status: 'guest').save();
      await sync!.syncNow();
      final FluentMoveReport kept = await FluentDb.moveAccount(from: 'guest', to: 'u42');
      expect((kept.entries, kept.droppedEntries), (1, 0));
      expect(await unsentOf('u42'), 1);
    });

    test('without a running sync engine nothing is known: the entries are carried over as before', () async {
      await init();
      await start();
      await FluentDb.signIn('u42');
      await FluentDb.signIn('guest');
      down = true;
      await Order(status: 'guest').save();
      await sync!.syncNow();
      await sync!.stop();
      sync = null;
      final FluentMoveReport report = await FluentDb.moveAccount(from: 'guest', to: 'u42');
      expect((report.entries, report.droppedEntries), (1, 0));
    });
  });

  group('failures', () {
    test('argument and state errors', () async {
      await init();
      await FluentDb.signIn('u42');
      await FluentDb.signIn('guest');
      expect(() => FluentDb.moveAccount(from: 'guest', to: 'guest'), failsWith(FluentErrorCode.invalidArgument));
      expect(() => FluentDb.moveAccount(from: '', to: 'u42'), failsWith(FluentErrorCode.invalidArgument));
      expect(() => FluentDb.moveAccount(from: 'nobody', to: 'u42'), failsWith(FluentErrorCode.unknownAccount));
      expect(() => FluentDb.moveAccount(from: 'guest', to: 'nobody'), failsWith(FluentErrorCode.unknownAccount));
      expect(
        () => FluentDb.moveAccount(from: 'guest', to: 'u42', onConflict: FluentMoveConflicts()..on<Product>((m, k) => k)),
        failsWith(FluentErrorCode.invalidArgument),
      );
      expect(await ids(), unorderedEquals(['u42', 'guest']), reason: 'nothing changed');
    });

    test('a retired account (signed out, still sending) is busy', () async {
      await init();
      await start();
      await FluentDb.signIn('u42');
      await FluentDb.signIn('guest');
      down = true;
      await Order(status: 'x').save();
      await sync!.syncNow();
      await FluentDb.signOut(); // guest retires: one entry waits
      expect(() => FluentDb.moveAccount(from: 'guest', to: 'u42'), failsWith(FluentErrorCode.accountBusy));
      expect(() => FluentDb.moveAccount(from: 'u42', to: 'guest'), failsWith(FluentErrorCode.accountBusy));
    });

    test('a failing rule leaves both accounts as they were; a retry moves everything once', () async {
      await init();
      await FluentDb.signIn('u42');
      await CartItem(product: 'apple', qty: 1).save();
      await FluentDb.signIn('guest');
      await CartItem(product: 'apple', qty: 5).save();
      await Order(status: 'g').save();
      await expectLater(
        FluentDb.moveAccount(from: 'guest', to: 'u42', onConflict: FluentMoveConflicts()..on<CartItem>((m, k) => throw StateError('app bug'))),
        throwsA(anything),
      );
      expect(await ids(), unorderedEquals(['u42', 'guest']));
      expect(await FluentDb.find<Order>(account: 'u42'), isEmpty, reason: 'rolled back');
      expect((await FluentDb.find<CartItem>(account: 'guest')).single.qty, 5, reason: 'the source takes calls again');
      await Order(status: 'g2').save(account: 'guest');

      await FluentDb.moveAccount(from: 'guest', to: 'u42');
      expect((await FluentDb.find<Order>(account: 'u42', orderBy: 'id')).map((o) => o.status), ['g', 'g2']);
    });

    test('calls into the source while it moves fail with accountBusy', () async {
      await init();
      await FluentDb.signIn('u42');
      await CartItem(product: 'apple', qty: 1).save();
      await FluentDb.signIn('guest');
      await CartItem(product: 'apple', qty: 5).save();
      Object? error;
      await FluentDb.moveAccount(
        from: 'guest',
        to: 'u42',
        onConflict: FluentMoveConflicts()
          ..on<CartItem>((m, k) {
            unawaited(FluentDb.count<CartItem>(account: 'guest').then<void>((_) {}, onError: (Object e) => error = e));
            return k;
          }),
      );
      await pumpEventQueue();
      expect(error, isA<FluentException>().having((e) => e.code, 'code', FluentErrorCode.accountBusy));
    });

    test('a move repeated after a crash between the commit and the deletion changes nothing in the target', () async {
      await init();
      await FluentDb.signIn('u42');
      await FluentDb.signIn('guest');
      await Order(status: 'g').save();
      final List<FluentProvider> from = FluentDbInternals.providersOf(dbOf('guest'));
      final List<FluentProvider> to = FluentDbInternals.providersOf(dbOf('u42'));
      final FluentMoveReport first = await FluentAccountMove.moveGroup(from: from, to: to, marker: 'moved:test');
      final FluentMoveReport again = await FluentAccountMove.moveGroup(from: from, to: to, marker: 'moved:test');
      expect(first.moved, 1);
      expect(again.moved, 0);
      expect(await FluentDb.count<Order>(account: 'u42'), 1);
    });
  });

  test('watchers of the target see the moved rows', () async {
    await init();
    await FluentDb.signIn('guest');
    await CartItem(product: 'pear', qty: 2).save();
    await FluentDb.signIn('u42');
    final List<int> sizes = [];
    final StreamSubscription<List<CartItem>> sub = FluentDb.watch<CartItem>().listen((l) => sizes.add(l.length));
    await pumpEventQueue();
    await FluentDb.moveAccount(from: 'guest', to: 'u42');
    for (int i = 0; i < 50 && !sizes.contains(1); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await sub.cancel();
    expect(sizes, contains(1));
    expect(FluentDb.account, 'u42', reason: 'the target stays active');
  });
}
