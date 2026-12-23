// Settings that cannot work are replaced by safe values (one configFallback warning each), and the settings that are
// valid are used as given: found missing by mutation testing.
@Timeout(Duration(seconds: 20))
library;

import 'dart:io' show Platform;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/schema_models.dart';

List<FluentDbColumn> _two() => [FluentDbColumn.primary(), FluentDbColumn.text('name'), FluentDbColumn.text('old')];
List<FluentDbColumn> _one() => [FluentDbColumn.primary(), FluentDbColumn.text('name')];

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  int counter = 0;
  setUp(() => db = FluentTestDb(name: 'dbset_${counter++}', persistent: true));
  tearDown(() => db.close());

  Iterable<FluentIssue> fallbacks() => db.issues.where((i) => i.kind == FluentIssueKind.configFallback);

  Future<List<String>> columnsOf(Database d, String table) async => [for (final r in await d.rawQuery("PRAGMA table_info('$table')")) r['name']! as String];

  group('readConnections', () {
    test('a valid number of read connections (0 and 4 included) is used as given, without a warning', () async {
      for (final int n in [0, 1, 4]) {
        await db.open([DynamicProvider('t', _one)], config: FluentDbConfig(readConnections: n));
        expect(FluentEngine().readConnectionCount(db.name), n, reason: 'readConnections: $n');
        expect(fallbacks(), isEmpty, reason: 'readConnections: $n is valid');
      }
    });

    test('more than 4 read connections are opened, with a costlySetting warning', () async {
      await db.open([DynamicProvider('t', _one)], config: const FluentDbConfig(readConnections: 5));
      expect(FluentEngine().readConnectionCount(db.name), 5);
      expect(fallbacks(), isEmpty);
      expect(db.issues.where((i) => i.kind == FluentIssueKind.costlySetting && i.subject == 'readConnections').single.fix, isNotEmpty);
    });

    test('as many read connections as help on the platform warn nothing', () async {
      await db.open([DynamicProvider('t', _one)], config: FluentDbConfig(readConnections: Platform.isAndroid ? 2 : 4));
      expect(db.issues.where((i) => i.kind == FluentIssueKind.costlySetting), isEmpty);
    });

    test('a negative number of read connections falls back to none and says so', () async {
      await db.open([DynamicProvider('t', _one)], config: const FluentDbConfig(readConnections: -1));
      expect(FluentEngine().readConnectionCount(db.name), 0);
      expect(FluentEngine().dbConfig(db.name)?.readConnections, 0);
      expect(fallbacks(), hasLength(1));
    });

    test('a database that is not in WAL mode gets no read connections although they were asked for', () async {
      await db.open([DynamicProvider('t', _one)], config: const FluentDbConfig(journalMode: FluentJournalMode.delete, readConnections: 2));
      expect(FluentEngine().readConnectionCount(db.name), 0);
    });
  });

  group('a negative busyTimeout', () {
    test('is replaced by the default (no limit), with a warning; the database stays usable', () async {
      final DynamicProvider p = DynamicProvider('t', _one);
      await db.open([p], config: const FluentDbConfig(busyTimeout: Duration(seconds: -1)));
      expect(FluentEngine().dbConfig(db.name)?.busyTimeout, isNull);
      expect(fallbacks(), hasLength(1));
      expect(fallbacks().single.title, contains('no limit'));
      await p.save(p.row({'name': 'x'}));
      expect(await p.count(), 1);
    });
  });

  group('archiveRetention', () {
    test('a negative retention does not purge the archive of a removed column at once; it warns', () async {
      await db.open([DynamicProvider('t', _two)]);
      await db.restart([DynamicProvider('t', _one)]);
      final DynamicProvider p = DynamicProvider('t', _one);
      await db.restart([p], archiveRetention: const Duration(days: -1));
      expect((await columnsOf(p.db, 't')).where((c) => c.startsWith('__fluent_removed_')), hasLength(1), reason: 'the archive is kept (default 30 days)');
      expect(fallbacks(), hasLength(1));
    });
  });

  group('historyLimit', () {
    test('a limit below 1 falls back to the default: the history of a table is not erased', () async {
      await db.open([DynamicProvider('t', () => [FluentDbColumn.primary(), FluentDbColumn.text('a')])], historyLimit: 0);
      await db.restart([DynamicProvider('t', () => [FluentDbColumn.primary(), FluentDbColumn.text('a'), FluentDbColumn.text('b')])], historyLimit: 0);
      final DynamicProvider p = DynamicProvider('t', () => [FluentDbColumn.primary(), FluentDbColumn.text('a'), FluentDbColumn.text('b'), FluentDbColumn.text('c')]);
      await db.restart([p], historyLimit: 0);
      final List<Map<String, Object?>> rows = await p.db.rawQuery('SELECT COUNT(*) AS c FROM __fluent_schema_history WHERE table_name = ?', ['t']);
      expect(rows.first['c'], 3, reason: 'three revisions, all kept with the default limit of 100');
      expect(fallbacks(), isNotEmpty);
    });
  });
}
