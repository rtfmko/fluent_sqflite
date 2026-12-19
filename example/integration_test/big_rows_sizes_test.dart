// How big a row may get on a real Android device (dev.8 A1 follow-up): for every size, text / blob, one / two columns
// it writes a row straight through sqflite, reads it plain (the platform's own answer: the exception, its text, the
// time), then through the library (the chunk fallback: time, whether it ran, whether the value is intact).
// Not part of the device suite; run it alone, the lines start with `fluent_probe:`:
//   fvm flutter test integration_test/big_rows_sizes_test.dart -d <device> --dart-define=PROBE_MB=1,3,12,48

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

class Probe extends FluentStorable with FluentSoftDeletable, FluentTimestamps {
  Probe({this.id, this.t = '', this.t2 = '', Uint8List? b, Uint8List? b2}) : b = b ?? Uint8List(0), b2 = b2 ?? Uint8List(0);

  final int? id;
  final String t;
  final String t2;
  final Uint8List b;
  final Uint8List b2;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 't': t, 't2': t2, 'b': b, 'b2': b2};
}

class Probes extends FluentProvider<Probe> with FluentSyncable<Probe> {
  @override
  String get tableName => 'probe';

  @override
  Probe get modelSample => Probe();

  @override
  Probe fromJson(Map<String, dynamic> json) => Probe(id: json['id'] as int?, t: json['t'] as String, t2: json['t2'] as String, b: json['b'] as Uint8List?, b2: json['b2'] as Uint8List?);
}

const String sizes = String.fromEnvironment('PROBE_MB', defaultValue: '1,2,3,5,12,24,48,96,128');

/// `raw` writes through sqflite; `library` through `save` (what the app does).
/// The plain read's SQL: `byid` (WHERE id = ?) or `all` (no filter, like a `findAll`).
const String plainKind = String.fromEnvironment('PROBE_PLAIN', defaultValue: 'byid');
final String plainSql = plainKind == 'byid' ? 'SELECT * FROM "probe" WHERE id = ?' : 'SELECT * FROM "probe"';
List<Object?> plainArgs(int id) => plainKind == 'byid' ? [id] : const [];

/// Only the cases whose name contains this text (all when empty).
const String only = String.fromEnvironment('PROBE_ONLY');

/// false: an in-memory database (what most library tests use).
const bool persistent = bool.fromEnvironment('PROBE_PERSISTENT', defaultValue: true);

/// `FluentConfig.bigValueBytes` for the run (0: not set).
const int bigValue = int.fromEnvironment('PROBE_BIG', defaultValue: 0);

const String writeVia = String.fromEnvironment('PROBE_WRITE', defaultValue: 'raw');

String short(Object e) {
  final String s = '${e.runtimeType}: $e'.replaceAll('\n', ' ');
  return s.length > 150 ? '${s.substring(0, 150)}…' : s;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpFluentTests();

  testWidgets('row size probe', (WidgetTester tester) async {
    await tester.runAsync(() async {
      final FluentTestDb db = FluentTestDb(name: 'big_rows_sizes', persistent: persistent);
      final Probes probes = Probes();
      await db.open([probes], fluentConfig: FluentConfig(bigValueBytes: bigValue == 0 ? null : bigValue));
      final database = probes.db;
      for (final String mbText in sizes.split(',')) {
        final int mb = int.parse(mbText);
        final int n = mb << 20;
        // kind, columns, a value factory of n bytes
        final List<(String, int, Object Function(int))> cases = [
          ('text ascii', 1, (int k) => 'a' * k),
          ('blob', 1, (int k) => Uint8List(k)..fillRange(0, k, 7)),
          ('text 2x', 2, (int k) => 'a' * (k ~/ 2)),
          ('blob 2x', 2, (int k) => Uint8List(k ~/ 2)..fillRange(0, k ~/ 2, 7)),
          if (mb <= 12) ('text é (2 bytes)', 1, (int k) => 'é' * (k ~/ 2)),
          if (mb <= 12) ('text 😀 (4 bytes)', 1, (int k) => '😀' * (k ~/ 4)),
        ];
        for (final (String kind, int columns, Object Function(int) make) in cases) {
          final String tag = '${mb}MB $kind';
          if (only.isNotEmpty && !kind.contains(only)) continue;
          int? id;
          try {
            final Stopwatch w = Stopwatch()..start();
            final Object v = make(n);
            final bool isText = v is String;
            final Map<String, Object?> row = columns == 1 ? {isText ? 't' : 'b': v} : {isText ? 't' : 'b': v, isText ? 't2' : 'b2': v};
            row.putIfAbsent('t', () => '');
            row.putIfAbsent('t2', () => '');
            row.putIfAbsent('b', () => Uint8List(0));
            row.putIfAbsent('b2', () => Uint8List(0));
            if (writeVia == 'library') {
              final Probe item = Probe(t: row['t']! as String, t2: row['t2']! as String, b: row['b']! as Uint8List, b2: row['b2']! as Uint8List);
              await probes.save(item);
              id = (await database.rawQuery('SELECT MAX(id) AS m FROM probe')).first['m']! as int;
            } else {
              id = await database.insert('probe', row);
            }
            debugPrint('fluent_probe: $tag write ok ${w.elapsedMilliseconds} ms');
          } catch (e) {
            debugPrint('fluent_probe: $tag write FAILED ${short(e)}');
            continue;
          }
          bool plainFailed = false;
          try {
            final Stopwatch w = Stopwatch()..start();
            final rows = await database.rawQuery(plainSql, plainArgs(id));
            debugPrint('fluent_probe: $tag plain read ok ${w.elapsedMilliseconds} ms rows=${rows.length}');
          } catch (e) {
            plainFailed = true;
            debugPrint('fluent_probe: $tag plain read FAILED ${short(e)}');
          }
          try {
            final int before = FluentProviderInternals.chunkedRows;
            final Stopwatch w = Stopwatch()..start();
            final List<Probe> all = await probes.findAll();
            final Probe? back = all.isEmpty ? null : all.first;
            final int chunked = FluentProviderInternals.chunkedRows - before;
            final bool intact = back != null && back.t.length + back.t2.length + back.b.length + back.b2.length > 0;
            debugPrint('fluent_probe: $tag library read ok ${w.elapsedMilliseconds} ms chunked=$chunked intact=$intact plainFailed=$plainFailed');
          } catch (e) {
            debugPrint('fluent_probe: $tag library read FAILED ${short(e)}');
          }
          await database.delete('probe', where: 'id = ?', whereArgs: [id]);
        }
      }
      await db.close();
    });
  }, timeout: const Timeout(Duration(minutes: 25)));
}
