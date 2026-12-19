// Temporary device probe (dev.8 e): UI stall of the sync engine on a big queue. Copy of test/stress/sync_ui_stall_test.dart.
// Lines start with `fluent_stall:`.
//   fvm flutter test integration_test/sync_ui_stall_probe_test.dart -d <device> --dart-define=FLUENT_TEST_PLATFORM=true
//     [--dart-define=SIZES=10000,50000]
// ignore_for_file: invalid_use_of_internal_member, avoid_print
import 'dart:async';
import 'dart:math';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const String sizes = String.fromEnvironment('SIZES', defaultValue: '10000,50000');

class Item extends FluentStorable {
  Item({this.id, required this.status});
  final int? id;
  final String status;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'status': status};
}

class ItemProvider extends FluentProvider<Item> {
  @override
  String get tableName => 'items';
  @override
  Item get modelSample => Item(status: '');
  @override
  Item fromJson(Map<String, dynamic> json) => Item(id: json['id'] as int?, status: json['status'] as String);
}

/// The longest gap between ticks of a 1 ms timer while a step runs.
class StallMeter {
  final Stopwatch _clock = Stopwatch()..start();
  Timer? _timer;
  int _last = 0;
  int longest = 0;
  int ticks = 0;

  void start() {
    _last = _clock.elapsedMilliseconds;
    longest = 0;
    ticks = 0;
    _timer = Timer.periodic(const Duration(milliseconds: 1), (_) {
      final int now = _clock.elapsedMilliseconds;
      longest = max(longest, now - _last);
      _last = now;
      ticks++;
    });
  }

  int stop() {
    _timer?.cancel();
    return max(longest, _clock.elapsedMilliseconds - _last);
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpFluentTests();

  testWidgets('sync engine UI stall', (WidgetTester tester) async {
    await tester.runAsync(() async {
      for (final int entries in sizes.split(',').map(int.parse)) {
        final Set<int> server = {};
        int duplicates = 0;
        FluentSyncSetup setup() => FluentSyncSetup(
          groups: [FluentGroup(dbKey: FluentDbKey('stall_sync_$entries'), providerList: [ItemProvider()])],
          routes: [
            FluentRoute.event<Item>(
              'status',
              when: (old, now) => now != null && old == null,
              concurrency: 8,
              send: FluentSend.batch((b) async {
                for (final FluentOutboxEntry<Item> e in b) {
                  if (!server.add(e.id)) duplicates++;
                }
                return [for (final FluentOutboxEntry<Item> _ in b) const FluentSendResult.sent()];
              }),
              window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1 << 30),
            ),
          ],
        );
        final FluentAutoSync sync = await FluentDb.autoSync(setup);
        final FluentProvider<Item> p = FluentDb.providerOf<Item>(table: 'items');
        final StallMeter meter = StallMeter();
        Future<void> measured(String name, Future<void> Function() body) async {
          meter.start();
          final Stopwatch sw = Stopwatch()..start();
          await body();
          sw.stop();
          final int stall = meter.stop();
          print('fluent_stall: n=$entries $name: ${sw.elapsedMilliseconds} ms, longest UI stall $stall ms (${meter.ticks} ticks)');
        }

        late FluentSyncStats stats;
        await measured('write rows with entries (500 per batch)', () async {
          for (int k = 1; k <= entries; k += 500) {
            await p.saveAll([for (int i = k; i < min(k + 500, entries + 1); i++) Item(id: i, status: 'new')]);
          }
        });
        await measured('stats() full queue', () async {
          stats = await sync.stats();
        });
        expect(stats.pending, entries);
        await measured('syncNow() sends the queue', () async {
          await sync.syncNow();
        });
        await measured('stats() after', () async {
          stats = await sync.stats();
        });
        print('fluent_stall: n=$entries pending ${stats.pending}, server ${server.length}, duplicates $duplicates');
        expect(stats.pending, 0);
        expect(server.length, entries);
        expect(duplicates, 0);
        await sync.stop();
        await FluentDb.close();
      }
    });
  }, timeout: const Timeout(Duration(minutes: 20)));
}
