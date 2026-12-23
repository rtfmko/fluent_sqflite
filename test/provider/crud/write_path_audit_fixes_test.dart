// dev.8 audit, write path: rows are prepared before the write transaction opens, a long batch never sends an empty
// last slice, the byte budget of a slice counts UTF-8 bytes, and the mapping of a long read pauses through the same
// slicer as a save.
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/query_counter.dart';
import '../../helpers/schema_models.dart';

/// Called by every [Watched.buildJson].
void Function() onBuild = () {};

class Watched extends FluentStorable {
  Watched({this.id, this.body = ''});

  final int? id;
  final String body;

  @override
  Map<String, dynamic> buildJson() {
    onBuild();
    return {'id': id, 'body': body};
  }
}

class WatchedProvider extends FluentProvider<Watched> {
  @override
  String get tableName => 'watched';

  @override
  Watched get modelSample => Watched();

  @override
  Watched fromJson(Map<String, dynamic> json) => Watched(id: json['id'] as int?, body: json['body'] as String);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late int savedBytes;

  setUp(() => savedBytes = FluentProviderInternals.sliceBytes);
  tearDown(() async {
    FluentProviderInternals.sliceBytes = savedBytes;
    onBuild = () {};
    await db.close();
  });

  group('rows are prepared before the write transaction opens', () {
    late QueryCounter counter;
    setUp(() async => counter = await QueryCounter.install());
    tearDown(() => counter.uninstall());

    /// Whether a transaction is open now, from the statements sent so far.
    bool inTransaction() {
      int open = -1;
      int closed = -1;
      for (int i = 0; i < counter.statements.length; i++) {
        if (counter.statements[i].contains('BEGIN')) open = i;
        if (counter.statements[i].contains('COMMIT') || counter.statements[i].contains('ROLLBACK')) closed = i;
      }
      return open > closed;
    }

    for (final int n in [1, 2, 299, 1000]) {
      test('saveAll of $n row(s): every buildJson runs before BEGIN, one transaction', () async {
        db = FluentTestDb(name: 'prep_before_begin_$n');
        final WatchedProvider p = WatchedProvider();
        await db.open([p], fluentConfig: const FluentConfig(frameBudget: Duration(microseconds: 1)));
        counter.reset();
        int outside = 0;
        int firstInside = -1;
        int calls = 0;
        onBuild = () {
          if (inTransaction()) {
            if (firstInside < 0) firstInside = calls;
          } else {
            outside++;
          }
          calls++;
        };
        await p.saveAll([for (int i = 1; i <= n; i++) Watched(id: i, body: 'b$i')]);
        // The rows are prepared (one buildJson per model) before BEGIN; inside, only the key hand-back reads the key.
        expect(outside, n, reason: 'every row is prepared before the transaction');
        expect(firstInside < 0 || firstInside >= n, isTrue, reason: 'no row is prepared while the write lock is held');
        expect(counter.statements.where((s) => s.contains('BEGIN')), hasLength(1));
        expect(await p.count(), n);
      });
    }

    test('a model whose buildJson throws fails the call before any transaction: nothing written, no BEGIN', () async {
      db = FluentTestDb(name: 'prep_throws');
      final WatchedProvider p = WatchedProvider();
      await db.open([p]);
      counter.reset();
      int built = 0;
      onBuild = () {
        if (++built == 3) throw StateError('broken model');
      };
      await expectLater(p.saveAll([for (int i = 1; i <= 5; i++) Watched(id: i)]), throwsA(anything));
      expect(counter.statements.where((s) => s.contains('BEGIN')), isEmpty);
      onBuild = () {};
      expect(await p.count(), 0);
    });

    test('inside FluentDb.transaction the rows of a save see the keys an earlier save of it generated', () async {
      db = FluentTestDb(name: 'prep_in_txn');
      final AutoKeyProvider p = AutoKeyProvider();
      await db.open([p]);
      final AutoKey first = AutoKey(tag: 'a');
      await FluentDb.transaction(() async {
        await p.save(first);
        await p.save(first..tag = 'b'); // the second save finds the key the first one generated
      });
      expect(await p.count(), 1);
      expect((await p.findAll()).single.tag, 'b');
    });
  });

  group('sliced batches', () {
    const FluentConfig bytesOnly = FluentConfig(frameBudget: Duration(seconds: 30)); // slices close by bytes only

    DynamicProvider table(String name) => DynamicProvider(name, () => [FluentDbColumn.primary(), FluentDbColumn.text('body')]);

    Future<int> slicesOf(Future<void> Function() action) async {
      final int before = FluentProviderInternals.batchSlices;
      await action();
      return FluentProviderInternals.batchSlices - before;
    }

    test('a slice that closes on the last row leaves nothing to send: no empty batch at the end', () async {
      db = FluentTestDb(name: 'slice_no_empty');
      final DynamicProvider p = table('no_empty');
      await db.open([p], fluentConfig: bytesOnly);
      FluentProviderInternals.sliceBytes = 1; // every row closes its slice
      expect(await slicesOf(() => p.saveAll([for (int i = 0; i < 300; i++) p.row({'body': 'x$i'})])), 300, reason: 'one slice per row, no 301st empty one');
      expect(await p.count(), 300);
      expect(await slicesOf(() => p.saveAll([for (int i = 1; i <= 300; i++) p.row({'id': i, 'body': 'y$i'})])), 300, reason: 'updates too');
    });

    test('an unsliced batch is still one commit', () async {
      db = FluentTestDb(name: 'slice_one');
      final DynamicProvider p = table('one');
      await db.open([p], fluentConfig: bytesOnly);
      expect(await slicesOf(() => p.saveAll([for (int i = 0; i < 10; i++) p.row({'body': 'x'})])), 1);
      expect(await slicesOf(() => p.saveAll([p.row({'body': 'x'})])), 1);
    });

    test('the byte budget counts UTF-8 bytes: Cyrillic text (2 bytes a letter) closes about twice the slices of ASCII', () async {
      db = FluentTestDb(name: 'slice_utf8');
      final DynamicProvider p = table('utf8');
      await db.open([p], fluentConfig: bytesOnly);
      FluentProviderInternals.sliceBytes = 64 << 10;
      final int ascii = await slicesOf(() => p.saveAll([for (int i = 0; i < 400; i++) p.row({'body': 'a' * 1024})]));
      final int cyrillic = await slicesOf(() => p.saveAll([for (int i = 0; i < 400; i++) p.row({'body': 'ж' * 1024})]));
      final int cjk = await slicesOf(() => p.saveAll([for (int i = 0; i < 400; i++) p.row({'body': '字' * 1024})]));
      expect(ascii, inInclusiveRange(6, 8), reason: '400 KB in slices of 64 KB');
      expect(cyrillic, inInclusiveRange(12, 14), reason: '800 KB');
      expect(cjk, inInclusiveRange(18, 21), reason: '1.2 MB');
      expect(await p.count(), 1200);
    });

    test('short values are counted exactly, mixed long text by its first 64 code units', () async {
      db = FluentTestDb(name: 'slice_utf8_mixed');
      final DynamicProvider p = table('mixed');
      await db.open([p], fluentConfig: bytesOnly);
      FluentProviderInternals.sliceBytes = 64 << 10;
      // 64 ASCII letters, then Cyrillic: estimated like ASCII (the sample), a cheap estimate by design.
      final int estimated = await slicesOf(() => p.saveAll([for (int i = 0; i < 400; i++) p.row({'body': '${'a' * 64}${'ж' * 960}'})]));
      expect(estimated, inInclusiveRange(6, 8));
      // A short value with one emoji (surrogate pair: counted 6 bytes, an upper bound).
      final int emoji = await slicesOf(() => p.saveAll([for (int i = 0; i < 400; i++) p.row({'body': '😀' * 32})]));
      expect(emoji, inInclusiveRange(1, 2), reason: '400 x 192 B = 75 KB');
    });
  });

  group('the mapping of a long read pauses through the slicer of saves', () {
    test('a read of sliceAfterRows rows or more counts its pauses in slicerPauses; a short read none', () async {
      db = FluentTestDb(name: 'map_slicer');
      final WatchedProvider p = WatchedProvider();
      await db.open([p], fluentConfig: const FluentConfig(frameBudget: Duration(microseconds: 1)));
      await p.saveAll([for (int i = 1; i <= 400; i++) Watched(id: i, body: 'b$i')]);
      int before = FluentProviderInternals.slicerPauses;
      expect(await p.findAll(), hasLength(400));
      expect(FluentProviderInternals.slicerPauses - before, greaterThan(0));
      before = FluentProviderInternals.slicerPauses;
      expect(await p.find(limit: 299), hasLength(299));
      expect(FluentProviderInternals.slicerPauses - before, 0, reason: 'under sliceAfterRows: one go');
    });

    test('sliceAfterRows: 0 turns the read pauses off; the models are the same', () async {
      db = FluentTestDb(name: 'map_slicer_off');
      final WatchedProvider p = WatchedProvider();
      await db.open([p], fluentConfig: const FluentConfig(sliceAfterRows: 0, frameBudget: Duration(microseconds: 1)));
      await p.saveAll([for (int i = 1; i <= 400; i++) Watched(id: i, body: 'b$i')]);
      final int before = FluentProviderInternals.slicerPauses;
      final List<Watched> all = await p.find(orderBy: 'id');
      expect(FluentProviderInternals.slicerPauses - before, 0);
      expect(all.map((w) => w.body), [for (int i = 1; i <= 400; i++) 'b$i']);
    });
  });

  test('a failing fromJson names what to check in a closed sentence', () async {
    db = FluentTestDb(name: 'map_hint');
    final _BrokenProvider p = _BrokenProvider();
    await db.open([p]);
    await p.save(Watched(id: 1, body: 'x'));
    try {
      await p.findAll();
      fail('fromJson throws');
    } on FluentSchemaException catch (e) {
      expect(e.hint, 'Check fromJson of the provider (it threw for this row; the values it received are listed above).');
    }
  });
}

class _BrokenProvider extends WatchedProvider {
  @override
  String get tableName => 'broken';

  @override
  Watched fromJson(Map<String, dynamic> json) => throw StateError('no');
}

class AutoKey extends FluentStorable {
  AutoKey({this.tag = ''});

  int? id;
  String tag;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'tag': tag};
}

class AutoKeyProvider extends FluentProvider<AutoKey> {
  @override
  String get tableName => 'auto_keys';

  @override
  AutoKey get modelSample => AutoKey();

  @override
  AutoKey fromJson(Map<String, dynamic> json) => AutoKey(tag: json['tag'] as String)..id = json['id'] as int?;
}
