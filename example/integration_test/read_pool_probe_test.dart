// Temporary probe for the read pool sizing note (dev.8 D2): throughput and latency of reads, a mixed load and watches
// with readConnections 1 / 2 / 4, plus what an idle pool costs (open time, memory, file descriptors). It changes no
// library code. Lines start with `fluent_pool:`.
//   fvm flutter test integration_test/read_pool_probe_test.dart -d <device> [--dart-define=FLUENT_TEST_PLATFORM=true]
//     [--dart-define=POOLS=1,2,4] [--dart-define=ROWS=50000] [--dart-define=OPS=1500]
// ignore_for_file: invalid_use_of_internal_member
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

class Row extends FluentStorable {
  Row({this.id, this.grp = 0, this.name = '', this.body = ''});

  final int? id;
  final int grp;
  final String name;
  final String body;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'grp': grp, 'name': name, 'body': body};
}

class Rows extends FluentProvider<Row> {
  @override
  String get tableName => 'pool_rows';

  @override
  Row get modelSample => Row();

  @override
  Row fromJson(Map<String, dynamic> json) => Row(id: json['id'] as int?, grp: json['grp'] as int, name: json['name'] as String, body: json['body'] as String);
}

const String pools = String.fromEnvironment('POOLS', defaultValue: '1,2,4');
const int rowCount = int.fromEnvironment('ROWS', defaultValue: 50000);
const int ops = int.fromEnvironment('OPS', defaultValue: 1500);
const int concurrency = 16;

int fds() {
  try {
    return Directory('/proc/self/fd').listSync().length;
  } catch (_) {
    return -1; // not Linux / Android
  }
}

double pct(List<int> sorted, double p) => sorted.isEmpty ? 0 : sorted[math.min(sorted.length - 1, (sorted.length * p).floor())] / 1000;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpFluentTests();

  testWidgets('read pool probe', (WidgetTester tester) async {
    await tester.runAsync(() async {
      // Idle cost: open with 0 and with n readers, the same file; time to open, RSS, descriptors.
      for (final int n in [0, ...pools.split(',').map(int.parse)]) {
        final String name = 'pool_idle_$n';
        final Rows rows = Rows();
        final FluentTestDb db = FluentTestDb(name: name, persistent: true);
        final Stopwatch w = Stopwatch()..start();
        await db.open([rows], config: FluentDbConfig(readConnections: n));
        final int openMs = w.elapsedMilliseconds;
        await rows.saveAll([for (int i = 0; i < 2000; i++) Row(id: i + 1, grp: i % 20, name: 'n$i', body: 'x' * 100)]);
        for (int i = 0; i < 40; i++) {
          await Future.wait([for (int k = 0; k < 8; k++) rows.findMaps(where: FluentFilter.eq('grp', (i + k) % 20))]); // warm every connection
        }
        final int readers = FluentEngine().readConnectionCount(name);
        debugPrint('fluent_pool: idle readConnections=$n readers=$readers openMs=$openMs rssMB=${(ProcessInfo.currentRss / 1048576).toStringAsFixed(1)} fds=${fds()}');
        await db.close();
      }

      for (final int n in pools.split(',').map(int.parse)) {
        final String name = 'pool_load_$n';
        final Rows rows = Rows();
        final FluentTestDb db = FluentTestDb(name: name, persistent: true);
        await db.open([rows], config: FluentDbConfig(readConnections: n));
        final int have = FluentEngine().readConnectionCount(name);
        // 50k rows, `grp` has no index: a read of one group scans the table (the work of a report query).
        for (int from = 0; from < rowCount; from += 5000) {
          await rows.saveAll([for (int i = from; i < from + 5000 && i < rowCount; i++) Row(id: i + 1, grp: i % 1000, name: 'name $i', body: 'y' * 120)]);
        }

        final List<int> busy = [];
        Timer? sampler;
        void startSampling() {
          busy.clear();
          sampler = Timer.periodic(const Duration(milliseconds: 2), (_) => busy.add(FluentEngine().stats.activeReads));
        }

        Map<String, Object?> summary(String load, List<int> latenciesUs, int wallMs, {int writes = 0}) {
          sampler?.cancel();
          final List<int> sorted = List.of(latenciesUs)..sort();
          final double avgBusy = busy.isEmpty ? 0 : busy.reduce((a, b) => a + b) / busy.length;
          return {
            'load': load,
            'pool': have,
            'ops': latenciesUs.length,
            'wallMs': wallMs,
            'opsPerSec': (latenciesUs.length * 1000 / wallMs).round(),
            'p50ms': pct(sorted, 0.5),
            'p95ms': pct(sorted, 0.95),
            'peakBusy': busy.isEmpty ? 0 : busy.reduce(math.max),
            'avgBusy': avgBusy.toStringAsFixed(2),
            if (writes > 0) 'writes': writes,
          };
        }

        // Read-heavy: `ops` distinct scans, `concurrency` in flight.
        Future<List<int>> readWave(int count, {int seed = 0}) async {
          final List<int> lat = [];
          int next = 0;
          Future<void> worker() async {
            while (next < count) {
              final int i = next++;
              final Stopwatch w = Stopwatch()..start();
              await rows.findMaps(where: FluentFilter.eq('grp', (i * 7 + seed) % 1000));
              lat.add(w.elapsedMicroseconds);
            }
          }

          await Future.wait([for (int k = 0; k < concurrency; k++) worker()]);
          return lat;
        }

        await readWave(100); // warm
        startSampling();
        Stopwatch w = Stopwatch()..start();
        List<int> lat = await readWave(ops);
        debugPrint('fluent_pool: ${summary('read-heavy', lat, w.elapsedMilliseconds)}');

        // Mixed: the same reads, plus a writer saving 5 rows after every 10 reads.
        startSampling();
        w = Stopwatch()..start();
        int writes = 0;
        bool stop = false;
        final Future<void> writer = () async {
          int i = 0;
          while (!stop) {
            await rows.saveAll([for (int k = 0; k < 5; k++) Row(id: 1 + (i * 5 + k) % rowCount, grp: (i + k) % 1000, name: 'upd $i', body: 'z' * 120)]);
            writes++;
            i++;
            await Future<void>.delayed(const Duration(milliseconds: 4));
          }
        }();
        lat = await readWave(ops, seed: 3);
        stop = true;
        await writer;
        debugPrint('fluent_pool: ${summary('mixed', lat, w.elapsedMilliseconds, writes: writes)}');

        // Watch-heavy: 20 watches on distinct groups, then 100 writes touching all of them; the latency is from the
        // write to the last watch that showed it.
        final List<StreamSubscription<List<Row>>> subs = [];
        final List<int> seen = List.filled(20, 0);
        final List<int> emits = [];
        for (int k = 0; k < 20; k++) {
          subs.add(rows.watch(where: FluentFilter.eq('grp', k)).listen((_) {
            seen[k]++;
            emits.add(DateTime.now().microsecondsSinceEpoch);
          }));
        }
        await Future<void>.delayed(const Duration(seconds: 2));
        startSampling();
        w = Stopwatch()..start();
        final List<int> roundUs = [];
        for (int i = 0; i < 100; i++) {
          final int before = seen.fold(0, (a, b) => a + b);
          final Stopwatch r = Stopwatch()..start();
          await rows.saveAll([for (int k = 0; k < 20; k++) Row(id: 1 + k, grp: k, name: 'w$i', body: 'w' * 120)]);
          while (seen.fold(0, (a, b) => a + b) - before < 20) {
            await Future<void>.delayed(const Duration(milliseconds: 1));
            if (r.elapsedMilliseconds > 20000) break;
          }
          roundUs.add(r.elapsedMicroseconds);
        }
        debugPrint('fluent_pool: ${summary('watch-heavy (20 watches, a write refreshes all)', roundUs, w.elapsedMilliseconds, writes: 100)}');
        for (final StreamSubscription<List<Row>> s in subs) {
          await s.cancel();
        }
        await db.close();
      }
    });
  }, timeout: const Timeout(Duration(minutes: 30)));
}
