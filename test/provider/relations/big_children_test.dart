// Related rows over Android's 2 MB CursorWindow: relation reads (owned lists, limited lists through ROW_NUMBER(),
// many-to-many through the link table) fall back to reading the rows by key with their big values in chunks, like
// `find` does (dev.8 audit). Desktop SQLite has no window: the tests make one (`FluentProviderInternals.cursorWindowBytes`).
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/faults.dart';
import '../../helpers/relation_models.dart';
import '../../helpers/silent_window_factory.dart';

const int _window = 60 * 1024;
const int _chunk = 8 * 1024;

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late ArticleProvider articles;

  setUp(() async {
    FluentProviderInternals.cursorWindowBytes = _window;
    FluentProviderInternals.chunkBytes = _chunk;
    db = FluentTestDb(name: 'big_children_${DateTime.now().microsecondsSinceEpoch}');
    final List<FluentProvider> providers = relationProviders();
    await db.open(providers);
    articles = providers.whereType<ArticleProvider>().single;
  });

  tearDown(() async {
    FluentProviderInternals.cursorWindowBytes = null;
    FluentProviderInternals.chunkBytes = 512 * 1024;
    await db.close();
  });

  final String bigText = 'c' * 100000;
  final String bigLabel = 't' * 90000;

  Future<int> seed() async {
    await articles.save(
      Article(
        id: 1,
        title: 'A',
        comments: [Comment(text: bigText, likes: 3), Comment(text: 'small', likes: 1), Comment(text: 'none')],
        tags: [Tag(label: bigLabel), Tag(label: 'dart')],
      ),
    );
    return 1;
  }

  test('an owned list and a many-to-many list with a child over the window come whole', () async {
    final int id = await seed();
    final Article a = (await articles.findById(id))!;
    expect(a.comments!.map((c) => c.text), [bigText, 'small', 'none']);
    expect(a.tags!.map((t) => t.label), ['dart', bigLabel], reason: 'orderBy label of the link is kept');
  });

  test('a limited list (ROW_NUMBER per owner) with a child over the window comes whole', () async {
    final int id = await seed();
    final Article a = await articles.loadRelations((await articles.findById(id))!, names: ['topComments']);
    expect(a.topComments!.map((c) => c.text), [bigText, 'small'], reason: 'likes > 0, likes DESC, limit 2');
  });

  test('two owners linked to the same big child: each owner gets it', () async {
    final Tag shared = Tag(id: 10, label: bigLabel);
    await articles.save(Article(id: 1, title: 'A', tags: [shared]));
    await articles.save(Article(id: 2, title: 'B', tags: [shared, Tag(id: 11, label: 'x')]));
    final List<Article> both = await articles.findAll(orderBy: 'id');
    expect(both.map((x) => x.id), [1, 2]);
    expect(both[0].tags!.map((t) => t.label), [bigLabel]);
    expect(both[1].tags!.map((t) => t.label), [bigLabel, 'x']..sort());
  });

  test('children that fit need no fallback', () async {
    final int before = FluentProviderInternals.chunkedRows;
    await articles.save(Article(id: 1, title: 'A', comments: [Comment(text: 'a')], tags: [Tag(label: 'b')]));
    expect((await articles.findById(1))!.comments!.single.text, 'a');
    expect(FluentProviderInternals.chunkedRows - before, 0);
  });

  // `loadRelations` reads the row of the model itself first. The window of `setUp` only covers reads that already have the
  // fallback, so the platform is played below the library here, or is the real one.
  group('loadRelations of a model whose own row is over the window', () {
    late FluentTestDb own;
    late ArticleProvider mine;

    Future<void> open() async {
      FluentProviderInternals.cursorWindowBytes = null;
      own = FluentTestDb(name: 'big_owner_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
      final List<FluentProvider> providers = relationProviders();
      await own.open(providers);
      mine = providers.whereType<ArticleProvider>().single;
    }

    Article big(String title) => Article(id: 1, title: title, author: Person(name: 'Ann'), comments: [Comment(text: bigText, likes: 2), Comment(text: 'small')], tags: [Tag(label: bigLabel)]);

    void expectWhole(Article a, String title) {
      expect(a.title, title);
      expect(a.author!.name, 'Ann');
      expect(a.comments!.map((c) => c.text), [bigText, 'small']);
      expect(a.tags!.map((t) => t.label), [bigLabel]);
    }

    test('Android before 9, which returns the row as nulls', () async {
      final SilentWindowFactory window = await SilentWindowFactory.install(windowBytes: _window);
      try {
        await open();
        final String title = 'o' * 100000;
        await mine.save(big(title));
        final Article bare = (await mine.findById(1, relations: FluentLoad.none))!;
        expectWhole(await mine.loadRelations(bare), title);
        final Article named = await mine.loadRelations(bare, names: ['topComments']);
        expect(named.title, title);
        expect(named.topComments!.map((c) => c.text), [bigText]);
        expectWhole(await FluentDb.transaction(() => mine.loadRelations(bare)), title);
        // The loaded copy saved again keeps everything.
        await mine.save(await mine.loadRelations(bare));
        expectWhole((await mine.findById(1))!, title);
      } finally {
        await own.close();
        window.uninstall();
      }
    });

    test('Android 9 and later, which fails the read', () async {
      final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
      try {
        await open();
        final String title = 'o' * 100000;
        await mine.save(big(title));
        final Article bare = (await mine.findById(1, relations: FluentLoad.none))!;
        faults.failWhere((SqlCall c) => c.isRead && c.matches('SELECT * FROM "articles"'), message: FaultyDatabaseFactory.androidRowTooBig);
        expectWhole(await mine.loadRelations(bare), title);
        expect(faults.injected, isNotEmpty);
      } finally {
        faults.heal();
        await own.close();
        faults.uninstall();
      }
    });

    test('a row that fits is read with one statement; a row that is gone gives the model back', () async {
      final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
      try {
        await open();
        await mine.save(Article(id: 1, title: 'small'));
        final Article bare = (await mine.findById(1, relations: FluentLoad.none))!;
        faults.calls.clear();
        await mine.loadRelations(bare);
        expect(faults.calls.where((SqlCall c) => c.isRead && c.matches('FROM "articles"')), hasLength(1));
        final Article gone = Article(id: 99, title: 'gone');
        expect(await mine.loadRelations(gone), same(gone));
      } finally {
        await own.close();
        faults.uninstall();
      }
    });

    test('real sizes: the model, its child and its tag are 3 MB each', () async {
      FluentProviderInternals.chunkBytes = 512 * 1024;
      await open();
      try {
        String text(String c) => c * (3 << 20);
        await mine.save(Article(id: 1, title: text('a'), comments: [Comment(text: text('b'), likes: 1)], tags: [Tag(label: text('c'))]));
        final Article bare = (await mine.findById(1, relations: FluentLoad.none))!;
        final Article full = await mine.loadRelations(bare);
        expect(full.title == text('a'), isTrue);
        expect(full.comments!.single.text == text('b'), isTrue);
        expect(full.tags!.single.label == text('c'), isTrue);
      } finally {
        await own.close();
      }
    });

    test('real sizes: a small model with a child of 3 MB', () async {
      FluentProviderInternals.chunkBytes = 512 * 1024;
      await open();
      try {
        final String text = 'b' * (3 << 20);
        await mine.save(Article(id: 1, title: 'small', comments: [Comment(text: text, likes: 1)]));
        final Article full = await mine.loadRelations((await mine.findById(1, relations: FluentLoad.none))!);
        expect(full.comments!.single.text == text, isTrue);
      } finally {
        await own.close();
      }
    });
  });
}
