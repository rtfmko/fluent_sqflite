// The queue-wait hint names the slowest call before it, but only a recent one, found missing by mutation testing.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late DynamicProvider items;
  int now = 0;

  setUp(() async {
    db = FluentTestDb(name: 'aq_${DateTime.now().microsecondsSinceEpoch}');
    items = DynamicProvider('aq_items', () => [FluentDbColumn.primary(), FluentDbColumn.text('t')]);
    await db.open([items]);
    FluentAnalyzer().reset();
    now = 0;
    FluentAnalyzer.clock = () => now;
  });

  tearDown(() async {
    FluentAnalyzer.clock = null;
    await db.close();
  });

  FluentTask task(FluentDbAction action) => FluentTask(table: 'aq_items', dbName: items.dbName, action: action);

  /// The details of the queue-wait hint raised when a call that waited [waited] ms starts now.
  String details(int waited) {
    FluentLog.forgetIssues();
    FluentAnalyzer().onStart(task(FluentDbAction.find), waited);
    return FluentLog.shownHints.where((h) => h.kind == FluentIssueKind.queueWait).last.details ?? '';
  }

  test('a call that waited long is told which call held the queue, while that call is recent enough to be the cause', () {
    FluentAnalyzer().onDone(task(FluentDbAction.transaction), 400);
    now = 2500;
    expect(details(1500), contains('a transaction (400 ms)'), reason: 'it ended within the wait and a second before it');
    now = 2501;
    expect(details(1500), isNot(contains('a transaction')), reason: 'it ended before the wait began: not the cause');
    now = 2000;
    expect(details(1500), contains('a transaction (400 ms)'));
  });

  test('the slowest recent call is remembered: a quicker one does not replace it, an equal or slower one does, an old one is replaced by any', () {
    FluentAnalyzer().onDone(task(FluentDbAction.delete), 400);
    now = 100;
    FluentAnalyzer().onDone(task(FluentDbAction.save), 300);
    expect(details(1500), contains('delete on "aq_items" (400 ms)'));
    now = 200;
    FluentAnalyzer().onDone(task(FluentDbAction.update), 400);
    expect(details(1500), contains('update on "aq_items" (400 ms)'), reason: 'equal: the later call wins');
    now = 200 + FluentAnalyzer.window.inMilliseconds;
    FluentAnalyzer().onDone(task(FluentDbAction.count), 250);
    expect(details(1500), contains('update on "aq_items" (400 ms)'), reason: 'exactly one window later it is still recent');
    now += 1;
    FluentAnalyzer().onDone(task(FluentDbAction.find), 250);
    expect(details(1500), contains('find on "aq_items" (250 ms)'), reason: 'older than the window: any call replaces it');
  });
}
