// Temporary device probe (dev.8, serialization audit): where models become rows and rows become models, and what each
// costs the UI. Per cell: calls, per-call time, worst gap of a 1 ms timer, p95 gap, gaps over 16 / 50 ms, frames. Lines
// start with `fluent_ser:`. READ compares the three isolateMapping modes (never = UI isolate, always = a background
// isolate per call, smart = the library decides); WRITE splits the cost (buildJson, manual prepare, raw insert) and
// prototypes the prepare step in an isolate (inside this file only).
//   fvm flutter test integration_test/serialization_probe_test.dart -d <device> --dart-define=FLUENT_TEST_PLATFORM=true
//     [--dart-define=ONLY=read,write,cold,tree] [--dart-define=SHAPES=S,M,B] [--dart-define=MAXS=100000 --dart-define=MAXM=100000 --dart-define=MAXB=10000]
// ignore_for_file: invalid_use_of_internal_member, avoid_print
import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sqflite_common/sqlite_api.dart';

const String only = String.fromEnvironment('ONLY');
const String shapesArg = String.fromEnvironment('SHAPES', defaultValue: 'S,M,B');
const int maxS = int.fromEnvironment('MAXS', defaultValue: 100000);
const int maxM = int.fromEnvironment('MAXM', defaultValue: 100000);
const int maxB = int.fromEnvironment('MAXB', defaultValue: 10000);
const int maxTree = int.fromEnvironment('MAXTREE', defaultValue: 1000);
bool want(String g) => only.isEmpty || only.split(',').contains(g);

/// The mode the next providers are built with (`tableConfig` is read once per provider, so a mode change restarts).
FluentIsolateMapping mode = FluentIsolateMapping.never;
const FluentTableConfig _never = FluentTableConfig(isolateMapping: FluentIsolateMapping.never);
const FluentTableConfig _always = FluentTableConfig(isolateMapping: FluentIsolateMapping.always);
FluentTableConfig get tableCfg => mode == FluentIsolateMapping.never ? _never : mode == FluentIsolateMapping.always ? _always : const FluentTableConfig(isolateMapping: FluentIsolateMapping.smart);

enum Level { low, mid, high, top }

// ---------------------------------------------------------------------------------------------------------------------
// Models: S small flat (3 columns), M medium (14), B big (46: JSON map / list / blob / dates / enums / long text)
// ---------------------------------------------------------------------------------------------------------------------

class S extends FluentStorable {
  S({this.id, this.grp = 0, this.name = ''});
  final int? id;
  final int grp;
  final String name;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'grp': grp, 'name': name};
  @override
  FluentTableConfig get tableConfig => tableCfg;
}

S sFrom(Map<String, dynamic> j) => S(id: j['id'] as int?, grp: j['grp'] as int, name: j['name'] as String);
S sMake(int i) => S(id: i, grp: i % 50, name: 'name$i');

class SP extends FluentProvider<S> {
  @override
  String get tableName => 's_rows';
  @override
  S get modelSample => S();
  @override
  S fromJson(Map<String, dynamic> json) => sFrom(json);
  @override
  S Function(Map<String, dynamic> json)? get isolateFromJson => sFrom;
}

class M extends FluentStorable {
  M({this.id, this.a = 0, this.b = 0, this.c = 0, this.d = 0, this.x = 0, this.y = 0, this.flag = false, DateTime? at, this.level = Level.low, this.s1 = '', this.s2 = '', this.s3 = '', this.note = ''}) : at = at ?? DateTime.utc(2026, 1, 1);
  final int? id;
  final int a, b, c, d;
  final double x, y;
  final bool flag;
  final DateTime at;
  final Level level;
  final String s1, s2, s3, note;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'a': a, 'b': b, 'c': c, 'd': d, 'x': x, 'y': y, 'flag': flag, 'at': at, 'level': level, 's1': s1, 's2': s2, 's3': s3, 'note': note};
  @override
  Map<String, List<Enum>> get enumValues => {'level': Level.values};
  @override
  FluentTableConfig get tableConfig => tableCfg;
}

M mFrom(Map<String, dynamic> j) => M(
  id: j['id'] as int?,
  a: j['a'] as int,
  b: j['b'] as int,
  c: j['c'] as int,
  d: j['d'] as int,
  x: (j['x'] as num).toDouble(),
  y: (j['y'] as num).toDouble(),
  flag: j['flag'] as bool,
  at: j['at'] as DateTime,
  level: j['level'] as Level,
  s1: j['s1'] as String,
  s2: j['s2'] as String,
  s3: j['s3'] as String,
  note: j['note'] as String,
);
M mMake(int i) => M(id: i, a: i, b: i * 2, c: i % 7, d: i % 1000, x: i / 3, y: i * 1.5, flag: i.isEven, at: DateTime.utc(2026, 1, 1).add(Duration(minutes: i)), level: Level.values[i % 4], s1: 'first $i', s2: 'second value $i', s3: 'third $i', note: 'note ${'z' * 60}');

class MP extends FluentProvider<M> {
  @override
  String get tableName => 'm_rows';
  @override
  M get modelSample => M();
  @override
  M fromJson(Map<String, dynamic> json) => mFrom(json);
  @override
  M Function(Map<String, dynamic> json)? get isolateFromJson => mFrom;
}

class B extends FluentStorable {
  B({this.id, this.ints = const [], this.dbls = const [], this.bools = const [], this.dates = const [], this.levels = const [], this.texts = const [], this.meta = const {}, this.tags = const [], this.counts = const {}, Uint8List? blob}) : blob = blob ?? Uint8List(0);
  final int? id;
  final List<int> ints; // 10 columns i0..i9
  final List<double> dbls; // 6 columns d0..d5
  final List<bool> bools; // 4 columns b0..b3
  final List<DateTime> dates; // 4 columns t0..t3
  final List<Level> levels; // 2 columns l0, l1
  final List<String> texts; // 8 columns s0..s7
  final Map<String, dynamic> meta; // JSON column
  final List<String> tags; // JSON column
  final Map<String, dynamic> counts; // JSON column (nested lists)
  final Uint8List blob;
  @override
  Map<String, dynamic> buildJson() => {
    'id': id,
    for (int i = 0; i < 10; i++) 'i$i': ints.isEmpty ? 0 : ints[i],
    for (int i = 0; i < 6; i++) 'd$i': dbls.isEmpty ? 0.0 : dbls[i],
    for (int i = 0; i < 4; i++) 'b$i': bools.isEmpty ? false : bools[i],
    for (int i = 0; i < 4; i++) 't$i': dates.isEmpty ? DateTime.utc(2026) : dates[i],
    for (int i = 0; i < 2; i++) 'l$i': levels.isEmpty ? Level.low : levels[i],
    for (int i = 0; i < 8; i++) 's$i': texts.isEmpty ? '' : texts[i],
    'meta': meta,
    'tags': tags,
    'counts': counts,
    'blob': blob,
  };
  @override
  Map<String, List<Enum>> get enumValues => {'l0': Level.values, 'l1': Level.values};
  @override
  FluentTableConfig get tableConfig => tableCfg;
}

B bFrom(Map<String, dynamic> j) => B(
  id: j['id'] as int?,
  ints: [for (int i = 0; i < 10; i++) j['i$i'] as int],
  dbls: [for (int i = 0; i < 6; i++) (j['d$i'] as num).toDouble()],
  bools: [for (int i = 0; i < 4; i++) j['b$i'] as bool],
  dates: [for (int i = 0; i < 4; i++) j['t$i'] as DateTime],
  levels: [j['l0'] as Level, j['l1'] as Level],
  texts: [for (int i = 0; i < 8; i++) j['s$i'] as String],
  meta: Map<String, dynamic>.from(j['meta'] as Map),
  tags: List<String>.from(j['tags'] as List),
  counts: Map<String, dynamic>.from(j['counts'] as Map),
  blob: j['blob'] as Uint8List,
);
B bMake(int i) => B(
  id: i,
  ints: [for (int k = 0; k < 10; k++) i * (k + 1)],
  dbls: [for (int k = 0; k < 6; k++) i / (k + 2)],
  bools: [for (int k = 0; k < 4; k++) (i + k).isEven],
  dates: [for (int k = 0; k < 4; k++) DateTime.utc(2026, 1, 1).add(Duration(minutes: i + k))],
  levels: [Level.values[i % 4], Level.values[(i + 1) % 4]],
  texts: [for (int k = 0; k < 8; k++) k < 4 ? 'text $k of $i' : 'long text $k of $i ${'lorem ipsum ' * 18}'],
  meta: {for (int k = 0; k < 30; k++) 'key$k': k.isEven ? 'value $k of $i' : k * i},
  tags: [for (int k = 0; k < 20; k++) 'tag$k-${i % 9}'],
  counts: {for (int k = 0; k < 6; k++) 'series$k': [for (int q = 0; q < 12; q++) q * k + i % 5]},
  blob: Uint8List.fromList([for (int k = 0; k < 2048; k++) (k * 31 + i) & 255]),
);

class BP extends FluentProvider<B> {
  @override
  String get tableName => 'b_rows';
  @override
  B get modelSample => bMake(1);
  @override
  B fromJson(Map<String, dynamic> json) => bFrom(json);
  @override
  B Function(Map<String, dynamic> json)? get isolateFromJson => bFrom;
}

// A tree: Customer (small) -> 3 Orders (medium) -> 4 Lines (small) each.
class Line extends FluentStorable {
  Line({this.id, this.sku = '', this.qty = 0});
  final int? id;
  final String sku;
  final int qty;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'sku': sku, 'qty': qty};
  @override
  FluentTableConfig get tableConfig => tableCfg;
}

class Order extends FluentStorable with FluentRelations {
  Order({this.id, this.total = 0, this.note = '', this.placed, this.lines});
  final int? id;
  final double total;
  final String note;
  final DateTime? placed;
  final List<Line>? lines;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'total': total, 'note': note, 'placed': placed ?? DateTime.utc(2026)};
  @override
  List<FluentRelation> get relations => [FluentRelation.many<Order, Line>('lines', (o) => o.lines, orderBy: 'id')];
  @override
  FluentTableConfig get tableConfig => tableCfg;
}

class Customer extends FluentStorable with FluentRelations {
  Customer({this.id, this.name = '', this.orders});
  final int? id;
  final String name;
  final List<Order>? orders;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
  @override
  List<FluentRelation> get relations => [FluentRelation.many<Customer, Order>('orders', (c) => c.orders, orderBy: 'id')];
  @override
  FluentTableConfig get tableConfig => tableCfg;
}

Line lineFrom(Map<String, dynamic> j) => Line(id: j['id'] as int?, sku: j['sku'] as String, qty: j['qty'] as int);
Order orderFrom(Map<String, dynamic> j) => Order(id: j['id'] as int?, total: (j['total'] as num).toDouble(), note: j['note'] as String, placed: j['placed'] as DateTime?, lines: (j['lines'] as List?)?.cast<Line>());
Customer customerFrom(Map<String, dynamic> j) => Customer(id: j['id'] as int?, name: j['name'] as String, orders: (j['orders'] as List?)?.cast<Order>());

class LineP extends FluentProvider<Line> {
  @override
  String get tableName => 'lines';
  @override
  Line get modelSample => Line();
  @override
  Line fromJson(Map<String, dynamic> json) => lineFrom(json);
  @override
  Line Function(Map<String, dynamic> json)? get isolateFromJson => lineFrom;
}

class OrderP extends FluentProvider<Order> {
  @override
  String get tableName => 'orders';
  @override
  Order get modelSample => Order();
  @override
  Order fromJson(Map<String, dynamic> json) => orderFrom(json);
  @override
  Order Function(Map<String, dynamic> json)? get isolateFromJson => orderFrom;
}

class CustomerP extends FluentProvider<Customer> {
  @override
  String get tableName => 'customers';
  @override
  Customer get modelSample => Customer();
  @override
  Customer fromJson(Map<String, dynamic> json) => customerFrom(json);
  @override
  Customer Function(Map<String, dynamic> json)? get isolateFromJson => customerFrom;
}

Customer customerMake(int i) => Customer(id: i, name: 'customer $i', orders: [
  for (int o = 0; o < 3; o++)
    Order(id: i * 10 + o, total: i * 1.25 + o, note: 'order note ${'n' * 40}', placed: DateTime.utc(2026, 1, 1).add(Duration(hours: i + o)), lines: [for (int l = 0; l < 4; l++) Line(id: (i * 10 + o) * 10 + l, sku: 'sku-$l-$o', qty: l + 1)]),
]);

/// What the library's prepare step does by hand: stored values by value type (the UI-isolate cost without its checks).
Map<String, Object?> manualPrepare(Map<String, dynamic> json) => {
  for (final MapEntry<String, dynamic> e in json.entries)
    e.key: switch (e.value) {
      bool v => v ? 1 : 0,
      DateTime v => v.toUtc().toIso8601String(),
      Enum v => v.index,
      Map<dynamic, dynamic> v => jsonEncode(v),
      List<dynamic> v => jsonEncode(v),
      Object? v => v,
    },
};

class Meter {
  final Stopwatch _clock = Stopwatch()..start();
  Timer? _timer;
  int _last = 0;
  final List<int> hist = List.filled(5000, 0); // gaps by millisecond
  int worst = 0;
  int worstAt = 0; // ms since start() when the worst gap ended
  final List<double> frames = []; // build + raster, ms
  int frameCount = 0;

  void start() {
    for (int i = 0; i < hist.length; i++) {
      hist[i] = 0;
    }
    worst = 0;
    worstAt = 0;
    frames.clear();
    _last = _clock.elapsedMilliseconds;
    final int began = _last;
    _timer = Timer.periodic(const Duration(milliseconds: 1), (_) {
      final int now = _clock.elapsedMilliseconds;
      final int gap = now - _last;
      _last = now;
      if (gap > worst) {
        worst = gap;
        worstAt = now - began;
      }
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
    return 'fluent_ser: $name | wall $wallMs ms | worst gap $worst ms (ended at $worstAt ms) | p95 $p95 ms | gaps>16 ${over(16)} | gaps>50 ${over(50)} | frames ${frames.length} worst ${worstFrame.toStringAsFixed(1)} ms >16 $f16 >33 $f33';
  }
}


/// Top level on purpose: the closure sent to the isolate then captures nothing but [input] (not the Meter of main).
Future<List<Map<String, Object?>>> prepareInIsolate(List<FluentStorable> input) => Isolate.run(() => [for (final FluentStorable m in input) manualPrepare(m.buildJson())]);

void main() {
  final IntegrationTestWidgetsFlutterBinding binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  setUpFluentTests();
  final Meter meter = Meter();
  SchedulerBinding.instance.addTimingsCallback(meter.onFrames);

  /// Runs [body] [reps] times as one measured cell; prints the per-call mean next to the gap statistics.
  Future<void> cell(String name, int reps, Future<void> Function() body) async {
    await Future<void>.delayed(const Duration(milliseconds: 120));
    meter.start();
    final Stopwatch sw = Stopwatch()..start();
    for (int r = 0; r < reps; r++) {
      await body();
    }
    final int us = sw.elapsedMicroseconds;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final String per = (us / reps / 1000).toStringAsFixed(reps > 1 || us < 20000 ? 2 : 0);
    print(meter.stop('$name | reps $reps | per call $per ms', us ~/ 1000));
  }

  int repsFor(int n) => n <= 1 ? 100 : n <= 10 ? 60 : n <= 100 ? 20 : n <= 1000 ? 5 : n <= 10000 ? 2 : 1;
  const List<int> sizes = [1, 10, 100, 1000, 10000, 100000];

  Future<void> fill<T extends FluentStorable>(FluentProvider<T> p, T Function(int) make, int n) async {
    for (int k = 1; k <= n; k += 2000) {
      await p.saveAll([for (int i = k; i < min(k + 2000, n + 1); i++) make(i)]);
    }
  }

  testWidgets('serialization probe', (WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: Center(child: CircularProgressIndicator()))));
    await tester.runAsync(() async {
      // --- READ: db -> models, per shape, per mode ---------------------------------------------------------------------
      if (want('read')) {
        for (final String shape in shapesArg.split(',')) {
          final int cap = shape == 'S' ? maxS : shape == 'M' ? maxM : maxB;
          final FluentTestDb db = FluentTestDb(name: 'ser_read_$shape', persistent: true);
          List<FluentProvider<FluentStorable>> providers() => [if (shape == 'S') SP() else if (shape == 'M') MP() else BP()];
          mode = FluentIsolateMapping.never;
          await db.open(providers());
          final Stopwatch fillClock = Stopwatch()..start();
          if (shape == 'S') await fill(FluentDb.providerOf<S>(), sMake, cap);
          if (shape == 'M') await fill(FluentDb.providerOf<M>(), mMake, cap);
          if (shape == 'B') await fill(FluentDb.providerOf<B>(), bMake, cap);
          print('fluent_ser: filled shape $shape with $cap rows in ${fillClock.elapsedMilliseconds} ms');
          for (final FluentIsolateMapping m in [FluentIsolateMapping.never, FluentIsolateMapping.always, FluentIsolateMapping.smart]) {
            mode = m;
            await db.restart(providers());
            Future<void> read(int n) async {
              if (shape == 'S') await FluentDb.providerOf<S>().find(orderBy: 'id', limit: n);
              if (shape == 'M') await FluentDb.providerOf<M>().find(orderBy: 'id', limit: n);
              if (shape == 'B') await FluentDb.providerOf<B>().find(orderBy: 'id', limit: n);
            }
            // smart needs one measured read on the UI isolate before it decides (mapping micros per row)
            await read(min(1000, cap));
            await read(min(1000, cap));
            for (final int n in sizes) {
              if (n > cap) continue;
              await cell('read $shape n=$n mode=${m.name}', repsFor(n), () => read(n));
            }
          }
          await FluentDb.close();
        }
      }

      if (want('idle')) {
        await cell('idle baseline (spinner only, nothing running)', 1, () => Future<void>.delayed(const Duration(seconds: 3)));
      }

      // --- cold vs warm isolate: always mode, small lists ---------------------------------------------------------------
      if (want('cold')) {
        final FluentTestDb db = FluentTestDb(name: 'ser_cold', persistent: true);
        mode = FluentIsolateMapping.never;
        await db.open([SP()]);
        await fill(FluentDb.providerOf<S>(), sMake, 2000);
        mode = FluentIsolateMapping.always;
        await db.restart([SP()]);
        final Stopwatch first = Stopwatch()..start();
        await FluentDb.providerOf<S>().find(orderBy: 'id', limit: 100);
        print('fluent_ser: cold first always-read of 100 S rows: ${first.elapsedMicroseconds / 1000} ms');
        for (final int n in [1, 10, 100, 1000]) {
          final Stopwatch w = Stopwatch()..start();
          for (int r = 0; r < 20; r++) {
            await FluentDb.providerOf<S>().find(orderBy: 'id', limit: n);
          }
          print('fluent_ser: warm always-read of $n S rows: ${(w.elapsedMicroseconds / 20 / 1000).toStringAsFixed(2)} ms per call');
        }
        mode = FluentIsolateMapping.never;
        await db.restart([SP()]);
        for (final int n in [1, 10, 100, 1000]) {
          final Stopwatch w = Stopwatch()..start();
          for (int r = 0; r < 20; r++) {
            await FluentDb.providerOf<S>().find(orderBy: 'id', limit: n);
          }
          print('fluent_ser: UI-isolate read of $n S rows: ${(w.elapsedMicroseconds / 20 / 1000).toStringAsFixed(2)} ms per call');
        }
        // the floor of Isolate.run itself
        final List<int> spawn = [];
        for (int r = 0; r < 30; r++) {
          final Stopwatch w = Stopwatch()..start();
          await Isolate.run(() => 1);
          spawn.add(w.elapsedMicroseconds);
        }
        spawn.sort();
        print('fluent_ser: Isolate.run(() => 1): first ${spawn.first / 1000} ms (min), median ${spawn[15] / 1000} ms, max ${spawn.last / 1000} ms');
        await FluentDb.close();
      }

      // --- WRITE: models -> db ------------------------------------------------------------------------------------------
      if (want('write')) {
        for (final String shape in shapesArg.split(',')) {
          final int cap = shape == 'S' ? maxS : shape == 'M' ? maxM : maxB;
          final FluentTestDb db = FluentTestDb(name: 'ser_write_$shape', persistent: true);
          mode = FluentIsolateMapping.never;
          final FluentProvider<FluentStorable> p = shape == 'S' ? SP() : shape == 'M' ? MP() : BP();
          await db.open([p]);
          final String table = shape == 'S' ? 's_rows' : shape == 'M' ? 'm_rows' : 'b_rows';
          FluentStorable make(int i) => shape == 'S' ? sMake(i) : shape == 'M' ? mMake(i) : bMake(i);
          const int offset = 10000000;
          for (final int n in sizes) {
            if (n > cap) continue;
            final int reps = repsFor(n);
            List<FluentStorable> models(int rep) => [for (int i = 0; i < n; i++) make(offset + rep * n + i)];
            // 1) buildJson only
            final List<List<FluentStorable>> sets = [for (int r = 0; r < reps; r++) models(r)];
            int r1 = 0;
            await cell('write $shape n=$n part=buildJson-only', reps, () async {
              for (final FluentStorable m in sets[r1++]) {
                m.buildJson();
              }
            });
            // 2) buildJson + manual prepare (codecs, jsonEncode)
            int r2 = 0;
            await cell('write $shape n=$n part=buildJson+manual-prepare', reps, () async {
              for (final FluentStorable m in sets[r2++]) {
                manualPrepare(m.buildJson());
              }
            });
            // 3) raw sqflite batch insert of prepared rows (the SQL floor, UI isolate only builds the batch)
            final List<List<Map<String, Object?>>> prepared = [for (final List<FluentStorable> s in sets) [for (final FluentStorable m in s) manualPrepare(m.buildJson())]];
            int r3 = 0;
            await wipe_(p.db, table);
            await cell('write $shape n=$n part=raw-batch-insert(prepared)', reps, () async {
              final Batch b = p.db.batch();
              for (final Map<String, Object?> row in prepared[r3++]) {
                b.insert('"$table"', {for (final MapEntry<String, Object?> e in row.entries) '"${e.key}"': e.value}, conflictAlgorithm: ConflictAlgorithm.replace);
              }
              await b.commit(noResult: true);
            });
            // 4) isolate prototype: copy models in, prepare there, copy rows back, insert on the UI side
            int r4 = 0;
            await wipe_(p.db, table);
            await cell('write $shape n=$n part=PROTOTYPE-isolate(prepare)+raw-insert', reps, () async {
              final List<FluentStorable> input = sets[r4++];
              final List<Map<String, Object?>> rows = await prepareInIsolate(input);
              final Batch b = p.db.batch();
              for (final Map<String, Object?> row in rows) {
                b.insert('"$table"', {for (final MapEntry<String, Object?> e in row.entries) '"${e.key}"': e.value}, conflictAlgorithm: ConflictAlgorithm.replace);
              }
              await b.commit(noResult: true);
            });
            // 5) the library's saveAll (new rows)
            await wipe_(p.db, table);
            int r5 = 0;
            final int pauses0 = FluentProviderInternals.slicerPauses;
            final int pausedUs0 = FluentProviderInternals.slicerPausedMicros;
            FluentProviderInternals.phaseBudgetFactor = const int.fromEnvironment('PHASE', defaultValue: 3); // 0: no pauses in the plain loops
            await cell('write $shape n=$n part=LIBRARY-saveAll(new) phasePauses=${FluentProviderInternals.phaseBudgetFactor}', reps, () async {
              await p.saveAll(sets[r5++].cast());
            });
            print('fluent_ser: write $shape n=$n saveAll pauses of the sliced loops ${FluentProviderInternals.slicerPauses - pauses0}, paused ${(FluentProviderInternals.slicerPausedMicros - pausedUs0) ~/ 1000} ms');
            await wipe_(p.db, table);
          }
          await FluentDb.close();
        }
      }

      // --- TREE: customer -> orders -> lines ------------------------------------------------------------------------------
      if (want('tree')) {
        final FluentTestDb db = FluentTestDb(name: 'ser_tree', persistent: true);
        List<FluentProvider<FluentStorable>> providers() => [CustomerP(), OrderP(), LineP()];
        mode = FluentIsolateMapping.never;
        await db.open(providers());
        for (final int n in [1, 10, 100, 1000]) {
          if (n > maxTree) continue;
          final List<Customer> tree = [for (int i = 1; i <= n; i++) customerMake(i)];
          await cell('write tree n=$n customers (x3 orders x4 lines) LIBRARY-saveAll', 1, () => FluentDb.providerOf<Customer>().saveAll(tree));
        }
        for (final FluentIsolateMapping m in [FluentIsolateMapping.never, FluentIsolateMapping.always, FluentIsolateMapping.smart]) {
          mode = m;
          await db.restart(providers());
          await FluentDb.providerOf<Customer>().find(orderBy: 'id', limit: min(maxTree, 1000));
          for (final int n in [1, 10, 100, 1000]) {
            if (n > maxTree) continue;
            await cell('read tree n=$n customers mode=${m.name}', repsFor(n * 10), () async {
              final List<Customer> got = await FluentDb.providerOf<Customer>().find(orderBy: 'id', limit: n);
              if (got.isNotEmpty && (got.first.orders?.length ?? 0) != 3) print('fluent_ser: WARNING tree not loaded: ${got.first.orders?.length}');
            });
          }
        }
        await FluentDb.close();
      }
    });
  });
}

Future<void> wipe_(Database db, String table) => db.execute('DELETE FROM "$table"');
