// Stress: how long the UI isolate stalls while the sync engine writes, sends and reports a queue of 10 000 x scale
// event entries (ROADMAP: UI-stall benchmark of the sync engine). A 1 ms timer measures the longest gap between its
// ticks (the longest time the UI could not draw a frame) per step; the gaps are reported, never asserted (a wall-clock
// bound would be a flaky test; read the report: build/stress_report.md). Checked: every entry reaches the server once.
//
// FLUENT_STRESS=1 fvm flutter test test/stress/sync_ui_stall_test.dart      (10 000 entries)
// On a device: copy to example/integration_test and run with FLUENT_TEST_PLATFORM=true.
@Timeout(Duration(minutes: 20))
library;

import 'dart:async';
import 'dart:math';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import 'stress.dart';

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
  setUpFluentTests();

  test('the sync engine on a queue of 10 000 entries keeps the UI isolate responsive', timeout: Timeout(stressLimit(secondsPerScale: 300)), () async {
    final StressReport report = StressReport('sync engine, UI stall');
    final int entries = scaled(10000);
    final Set<int> server = {};
    int duplicates = 0;
    FluentSyncSetup setup() => FluentSyncSetup(
      groups: [FluentGroup(dbKey: FluentDbKey('stall_sync'), providerList: [ItemProvider()])],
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
    final FluentProvider<Item> p = FluentDb.providerOf<Item>();
    final StallMeter meter = StallMeter();
    Future<void> measured(String name, Future<void> Function() body) async {
      meter.start();
      final Stopwatch sw = Stopwatch()..start();
      await body();
      sw.stop();
      final int stall = meter.stop();
      report.note('$name: ${sw.elapsedMilliseconds} ms, longest UI stall $stall ms (${meter.ticks} ticks)');
    }

    try {
      await measured('write $entries rows with entries (batches of 500)', () async {
        for (int k = 1; k <= entries; k += 500) {
          await p.saveAll([for (int i = k; i < min(k + 500, entries + 1); i++) Item(id: i, status: 'new')]);
        }
      });
      late FluentSyncStats stats;
      await measured('stats() on the full queue', () async {
        stats = await sync.stats();
      });
      expect(stats.pending, entries);
      await measured('syncNow() sends the whole queue', () async {
        await sync.syncNow();
      });
      await measured('stats() after the send', () async {
        stats = await sync.stats();
      });
      expect(stats.pending, 0);
      expect(server.length, entries);
      expect(duplicates, 0);
    } finally {
      await sync.stop();
      report.save();
    }
  });
}
