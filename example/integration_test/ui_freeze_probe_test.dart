// Temporary device probe (dev.8, freeze audit): how long the library keeps the UI isolate busy, and when. A 1 ms timer
// measures the gaps between its ticks (the time the event loop was blocked) and, while a spinner animates, the frame
// timings (build + raster) are recorded. Per scenario: wall time, worst gap, p95 gap, gaps over 16 and 50 ms, frames
// over 16 and 33 ms. Lines start with `fluent_freeze:`.
//   fvm flutter test integration_test/ui_freeze_probe_test.dart -d <device> --dart-define=FLUENT_TEST_PLATFORM=true
//     [--dart-define=ONLY=reads,sync]  groups: init, migration, writes, reads, bigrows, watch, relations, sync, accounts, close
//     [--dart-define=MAXROWS=100000]
// ignore_for_file: invalid_use_of_internal_member, avoid_print
import 'dart:async';
import 'dart:math';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const String only = String.fromEnvironment('ONLY');
const int maxRows = int.fromEnvironment('MAXROWS', defaultValue: 100000);
bool want(String g) => only.isEmpty || only.split(',').contains(g);

// ---------------------------------------------------------------------------------------------------------------------
// Models
// ---------------------------------------------------------------------------------------------------------------------

class Row extends FluentStorable {
  Row({this.id, this.grp = 0, this.name = '', this.body = ''});
  final int? id;
  final int grp;
  final String name;
  final String body;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'grp': grp, 'name': name, 'body': body};
}

Row rowFromJson(Map<String, dynamic> json) => Row(id: json['id'] as int?, grp: json['grp'] as int, name: json['name'] as String, body: json['body'] as String);

class Rows extends FluentProvider<Row> {
  @override
  String get tableName => 'rows';
  @override
  Row get modelSample => Row();
  @override
  Row fromJson(Map<String, dynamic> json) => rowFromJson(json);
}

/// The same table read through a background isolate (`isolateFromJson`).
class IsoRows extends FluentProvider<Row> {
  @override
  String get tableName => 'rows';
  @override
  Row get modelSample => Row();
  @override
  Row fromJson(Map<String, dynamic> json) => rowFromJson(json);
  @override
  Row Function(Map<String, dynamic> json)? get isolateFromJson => rowFromJson;
}

class Blob extends FluentStorable {
  Blob({this.id, this.data = ''});
  final int? id;
  final String data;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'data': data};
}

class Blobs extends FluentProvider<Blob> {
  @override
  String get tableName => 'blobs';
  @override
  Blob get modelSample => Blob();
  @override
  Blob fromJson(Map<String, dynamic> json) => Blob(id: json['id'] as int?, data: json['data'] as String);
}

/// A table whose shape changes between "versions" (migration scenarios).
int migVersion = 1;

class Mig extends FluentStorable {
  Mig({this.id, this.a, this.b = 0, this.c});
  final int? id;
  final String? a;
  final int b;
  final String? c;
  @override
  List<FluentDbColumn> get tableSchema => [
    FluentDbColumn.text('a', isNotNull: migVersion >= 3, backfill: migVersion >= 3 ? '' : null),
    FluentDbColumn.integer('b', indexed: migVersion >= 2),
    if (migVersion >= 2) FluentDbColumn.text('c'),
  ];
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'a': a, 'b': b, if (migVersion >= 2) 'c': c};
}

class Migs extends FluentProvider<Mig> {
  @override
  String get tableName => 'migs';
  @override
  Mig get modelSample => Mig();
  @override
  Mig fromJson(Map<String, dynamic> json) => Mig(id: json['id'] as int?, a: json['a'] as String?, b: (json['b'] as int?) ?? 0, c: migVersion >= 2 ? json['c'] as String? : null);
}

class Comment extends FluentStorable {
  Comment({this.id, this.text = ''});
  final int? id;
  final String text;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'text': text};
}

class Article extends FluentStorable with FluentRelations {
  Article({this.id, this.title = '', this.comments});
  final int? id;
  final String title;
  final List<Comment>? comments;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
  @override
  List<FluentRelation> get relations => [FluentRelation.many<Article, Comment>('comments', (a) => a.comments, orderBy: 'id')];
}

class Comments extends FluentProvider<Comment> {
  @override
  String get tableName => 'comments';
  @override
  Comment get modelSample => Comment();
  @override
  Comment fromJson(Map<String, dynamic> json) => Comment(id: json['id'] as int?, text: json['text'] as String);
}

class Articles extends FluentProvider<Article> {
  @override
  String get tableName => 'articles';
  @override
  Article get modelSample => Article();
  @override
  Article fromJson(Map<String, dynamic> json) => Article(id: json['id'] as int?, title: json['title'] as String, comments: (json['comments'] as List?)?.cast<Comment>());
}

class Item extends FluentStorable {
  Item({this.id, this.title = ''});
  final int? id;
  final String title;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class Items extends FluentProvider<Item> with FluentSyncable<Item> {
  @override
  String get tableName => 'items';
  @override
  Item get modelSample => Item();
  @override
  Item fromJson(Map<String, dynamic> json) => Item(id: json['id'] as int?, title: json['title'] as String);
}

class Note extends FluentStorable {
  Note({this.id, this.text = ''});
  final int? id;
  final String text;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'text': text};
}

class Notes extends FluentProvider<Note> {
  @override
  String get tableName => 'notes';
  @override
  Note get modelSample => Note();
  @override
  Note fromJson(Map<String, dynamic> json) => Note(id: json['id'] as int?, text: json['text'] as String);
}

// ---------------------------------------------------------------------------------------------------------------------
// Measuring
// ---------------------------------------------------------------------------------------------------------------------

class Meter {
  final Stopwatch _clock = Stopwatch()..start();
  Timer? _timer;
  int _last = 0;
  final List<int> hist = List.filled(5000, 0); // gaps by millisecond
  int worst = 0;
  final List<double> frames = []; // build + raster, ms
  int frameCount = 0;

  void start() {
    for (int i = 0; i < hist.length; i++) {
      hist[i] = 0;
    }
    worst = 0;
    frames.clear();
    _last = _clock.elapsedMilliseconds;
    _timer = Timer.periodic(const Duration(milliseconds: 1), (_) {
      final int now = _clock.elapsedMilliseconds;
      final int gap = now - _last;
      _last = now;
      worst = max(worst, gap);
      hist[min(gap, hist.length - 1)]++;
    });
  }

  void onFrames(List<FrameTiming> t) {
    for (final FrameTiming f in t) {
      frames.add(f.totalSpan.inMicroseconds / 1000);
    }
  }

  String stop(String name, int wallMs) {
    _timer?.cancel();
    worst = max(worst, _clock.elapsedMilliseconds - _last);
    final int ticks = hist.fold(0, (a, b) => a + b);
    int acc = 0;
    int p95 = 0;
    for (int g = 0; g < hist.length; g++) {
      acc += hist[g];
      if (acc >= ticks * 0.95) {
        p95 = g;
        break;
      }
    }
    int over(int ms) {
      int n = 0;
      for (int g = ms + 1; g < hist.length; g++) {
        n += hist[g];
      }
      return n;
    }

    final double worstFrame = frames.isEmpty ? 0 : frames.reduce(max);
    final int f16 = frames.where((f) => f > 16.7).length;
    final int f33 = frames.where((f) => f > 33.4).length;
    return 'fluent_freeze: $name | wall $wallMs ms | worst gap $worst ms | p95 $p95 ms | gaps>16 ${over(16)} | gaps>50 ${over(50)} | frames ${frames.length} worst ${worstFrame.toStringAsFixed(1)} ms >16 $f16 >33 $f33';
  }
}

void main() {
  final IntegrationTestWidgetsFlutterBinding binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  setUpFluentTests();
  final Meter meter = Meter();
  SchedulerBinding.instance.addTimingsCallback(meter.onFrames);

  Future<T> scenario<T>(String name, Future<T> Function() body) async {
    await Future<void>.delayed(const Duration(milliseconds: 150)); // let the previous scenario's frames settle
    meter.start();
    final Stopwatch sw = Stopwatch()..start();
    final T r = await body();
    final int wall = sw.elapsedMilliseconds;
    await Future<void>.delayed(const Duration(milliseconds: 60)); // the timings arrive a little after the frame
    print(meter.stop(name, wall));
    return r;
  }

  Future<void> fill(Rows rows, int n, {int body = 100}) async {
    for (int k = 1; k <= n; k += 5000) {
      await rows.saveAll([for (int i = k; i < min(k + 5000, n + 1); i++) Row(id: i, grp: i % 20, name: 'n$i', body: 'x' * body)]);
    }
  }

  testWidgets('UI freeze probe', (WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: Center(child: CircularProgressIndicator()))));
    await tester.runAsync(() async {
      // --- init, first open, close / reopen --------------------------------------------------------------------------------
      if (want('init') || want('close')) {
        final Rows rows = Rows();
        final FluentTestDb db = FluentTestDb(name: 'fz_init', persistent: true);
        await scenario('init: first open, 6 tables, empty file', () => db.open([rows, Blobs(), Migs(), Articles(), Comments(), Items()]));
        await fill(rows, 20000);
        await scenario('close (20k rows, read pool open)', () => FluentDb.close());
        await scenario('reopen unchanged schema (20k rows)', () => db.open([rows, Blobs(), Migs(), Articles(), Comments(), Items()]));
        await FluentDb.close();
      }

      // --- schema sync / migration of a table with many rows ------------------------------------------------------------------
      if (want('migration')) {
        const int n = 50000;
        migVersion = 1;
        final Migs migs = Migs();
        final FluentTestDb db = FluentTestDb(name: 'fz_mig', persistent: true);
        await db.open([migs]);
        for (int k = 1; k <= n; k += 5000) {
          await migs.saveAll([for (int i = k; i < min(k + 5000, n + 1); i++) Mig(id: i, a: i.isEven ? 'a$i' : null, b: i % 100)]);
        }
        migVersion = 2;
        await scenario('migration: add column + index on 50k rows', () => db.restart([Migs()]));
        migVersion = 3;
        print('fluent_freeze: v2 columns ${(await FluentDb.providerOf<Mig>().db.rawQuery('PRAGMA table_info("migs")')).map((r) => '${r['name']}${r['notnull'] == 1 ? '!' : ''}').join(',')}');
        await scenario('migration: NOT NULL + backfill (table rebuild) on 50k rows', () => db.restart([Migs()]));
        print('fluent_freeze: v3 columns ${(await FluentDb.providerOf<Mig>().db.rawQuery('PRAGMA table_info("migs")')).map((r) => '${r['name']}${r['notnull'] == 1 ? '!' : ''}').join(',')}, rows ${await FluentDb.providerOf<Mig>().count()}');
        await FluentDb.close();
      }

      // --- writes ------------------------------------------------------------------------------------------------------------
      if (want('writes') || want('reads') || want('watch') || want('bigrows')) {
        final Rows rows = Rows();
        final Blobs blobs = Blobs();
        final FluentTestDb db = FluentTestDb(name: 'fz_main', persistent: true);
        await db.open([rows, blobs]);
        if (want('writes')) {
          await scenario('save: 200 single saves in a row', () async {
            for (int i = 1; i <= 200; i++) {
              await rows.save(Row(id: i, name: 'n$i', body: 'x' * 100));
            }
          });
          await scenario('saveAll 1 000 rows', () => rows.saveAll([for (int i = 1; i <= 1000; i++) Row(id: 1000 + i, name: 'n$i', body: 'x' * 100)]));
          await scenario('saveAll 10 000 rows', () => rows.saveAll([for (int i = 1; i <= 10000; i++) Row(id: 5000 + i, name: 'n$i', body: 'x' * 100)]));
          await scenario('saveAll 100 000 rows in one call', () => rows.saveAll([for (int i = 1; i <= min(100000, maxRows); i++) Row(id: 100000 + i, name: 'n$i', body: 'x' * 100)]));
          await scenario('updateWhere over 100 000 rows', () => rows.updateWhere(FluentFilter.gt('id', 0), {'name': 'u'}));
          await scenario('deleteWhere over 100 000 rows', () => rows.deleteWhere(FluentFilter.gt('id', 100000)));
        }
        if (want('reads') || want('watch')) {
          await db.restart([rows, blobs]); // a clean state, reads from the pool
          await rows.deleteWhere(FluentFilter.gt('id', 0));
          await fill(rows, maxRows);
        }
        if (want('reads')) {
          final IsoRows iso = IsoRows();
          for (final int n in [1000, 10000, maxRows]) {
            await scenario('find $n rows (fromJson on the UI isolate)', () => rows.find(limit: n, orderBy: 'id'));
          }
          await db.restart([iso, blobs]);
          for (final int n in [1000, 10000, maxRows]) {
            await scenario('find $n rows (isolateFromJson)', () => iso.find(limit: n, orderBy: 'id'));
          }
          await scenario('findById x500', () async {
            for (int i = 1; i <= 500; i++) {
              await iso.findById(i * 7);
            }
          });
          await scenario('count over $maxRows rows', () => iso.count());
          await db.restart([rows, blobs]);
        }
        if (want('bigrows')) {
          await blobs.saveAll([for (int i = 1; i <= 200; i++) Blob(id: i, data: 'y' * 200000)]);
          await scenario('find 200 rows of 200 KB (40 MB)', () => blobs.find(orderBy: 'id'));
          await scenario('find 20 rows of 200 KB', () => blobs.find(limit: 20, orderBy: 'id'));
          await scenario('save 20 rows of 200 KB', () => blobs.saveAll([for (int i = 1; i <= 20; i++) Blob(id: 500 + i, data: 'z' * 200000)]));
        }
        if (want('watch')) {
          int emits = 0;
          final StreamSubscription<List<Row>> big = rows.watch(where: FluentFilter.lt('id', 10001), orderBy: 'id').listen((_) => emits++);
          final StreamSubscription<List<Row>> small = rows.watch(where: FluentFilter.eq('grp', 3), limit: 200, orderBy: 'id').listen((_) => emits++);
          await db.settle();
          await scenario('watch: 10 000-row watch + 200-row watch, 30 writes to watched rows', () async {
            for (int i = 1; i <= 30; i++) {
              await rows.save(Row(id: i * 3, grp: 3, name: 'w$i', body: 'x'));
            }
            await db.settle();
          });
          await scenario('watch: one saveAll of 2 000 watched rows', () async {
            await rows.saveAll([for (int i = 1; i <= 2000; i++) Row(id: i, grp: 3, name: 'v$i', body: 'x')]);
            await db.settle();
          });
          print('fluent_freeze: watch emits $emits');
          await big.cancel();
          await small.cancel();
        }
        await FluentDb.close();
      }

      // --- relations --------------------------------------------------------------------------------------------------------
      if (want('relations')) {
        final Articles articles = Articles();
        final FluentTestDb db = FluentTestDb(name: 'fz_rel', persistent: true);
        await db.open([articles, Comments()]);
        await scenario('relations: save 500 article trees (10 comments each)', () => articles.saveAll([
          for (int i = 1; i <= 500; i++) Article(id: i, title: 'a$i', comments: [for (int c = 1; c <= 10; c++) Comment(id: i * 100 + c, text: 'c')]),
        ]));
        for (int k = 501; k <= 5000; k += 500) {
          await articles.saveAll([for (int i = k; i < k + 500; i++) Article(id: i, title: 'a$i', comments: [for (int c = 1; c <= 10; c++) Comment(id: i * 100 + c, text: 'c')])]);
        }
        await scenario('relations: findAll 5 000 articles with 50 000 comments (eager)', () => articles.find(orderBy: 'id'));
        await scenario('relations: findById x300 (eager)', () async {
          for (int i = 1; i <= 300; i++) {
            await articles.findById(i * 10);
          }
        });
        await FluentDb.close();
      }

      // --- sync apply -------------------------------------------------------------------------------------------------------
      if (want('sync')) {
        final Items items = Items();
        final FluentTestDb db = FluentTestDb(name: 'fz_sync', persistent: true);
        await db.open([items]);
        await scenario('sync pull: apply 10 000 server rows', () => items.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (_) async => FluentPullResult(items: [for (int i = 1; i <= 10000; i++) Item(id: i, title: 't$i')])));
        await items.saveAll([for (int i = 1; i <= 10000; i++) Item(id: i, title: 'changed$i')]);
        await scenario('sync push: 10 000 changed rows (batches of 500)', () => items.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (_) async => const FluentPushResult.accepted()));
        await FluentDb.close();
      }

      // --- accounts ---------------------------------------------------------------------------------------------------------
      if (want('accounts')) {
        await FluentAccountRegistry.instance.reset();
        await scenario('accounts: init (account group)', () => FluentDb.init(
          [FluentGroup.account(name: 'fz', providers: [Notes.new])],
          accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none, maxOpen: 3, closeIdleAfter: Duration(minutes: 10)),
        ));
        await scenario('accounts: signIn x4 (new account files)', () async {
          for (int a = 0; a < 4; a++) {
            await FluentDb.signIn('fz-$a');
            await FluentDb.saveAll([for (int i = 0; i < 2000; i++) Note(text: 'x' * 200)]);
          }
        });
        await scenario('accounts: switchTo x20 (open and over the limit)', () async {
          for (int i = 0; i < 20; i++) {
            await FluentDb.switchTo('fz-${i % 4}');
          }
        });
        await scenario('accounts: memory pressure', () => FluentDbInternals.memoryPressure());
        await scenario('accounts: moveAccount 2000 rows', () => FluentDb.moveAccount(from: 'fz-0', to: 'fz-1'));
        await scenario('accounts: signOut (delete data)', () => FluentDb.signOut(account: 'fz-2'));
        await FluentDb.close();
      }
    });
  }, timeout: const Timeout(Duration(minutes: 40)));
}
