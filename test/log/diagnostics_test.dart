// Issues, diagnostics, the tuner, typed errors and their logging (dev.8: errors_logging was merged in).

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';

import '../helpers/platform.dart';
import '../helpers/schema_models.dart';

class _Unregistered extends FluentStorable {
  @override
  Map<String, dynamic> buildJson() => {'id': 1};
}

void main() {
  setUpFluentTests();

  // Issues (hints, automatic changes, warnings, errors), their routing and report, the diagnostics modes, and the tuner.
  group('diagnostics', () {
    late FluentTestDb db;
    setUp(() => db = FluentTestDb()); // some tests open none, and may run alone
    late DynamicProvider users;
    final List<FluentIssue> issues = [];
    StreamSubscription<FluentIssue>? sub;

    DynamicProvider usersTable() => DynamicProvider('users', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('status'), FluentDbColumn.integer('age')]);

    Future<void> open({FluentConfig config = const FluentConfig(), FluentDbConfig dbConfig = const FluentDbConfig()}) async {
      db = FluentTestDb(name: 'diag_${DateTime.now().microsecondsSinceEpoch}');
      users = usersTable();
      FluentLog.reset();
      FluentDb.setupLogging(console: false);
      await db.open([users], fluentConfig: config, config: dbConfig);
      issues.clear();
      await sub?.cancel();
      sub = FluentDb.onIssue().listen(issues.add);
    }

    tearDown(() async {
      await sub?.cancel();
      FluentLog.reset();
      FluentDb.setupLogging(enabled: false);
      await db.close();
    });

    Future<void> until(bool Function() done) async {
      for (int i = 0; i < 200 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(done(), isTrue, reason: 'it never happened');
    }

    FluentTask read(String column) => FluentTask(
      table: users.tableName,
      dbName: users.dbName,
      action: FluentDbAction.find,
      helper: TableHelper(where: '"$column" = ?', whereArgs: const ['a'], shape: '"$column" = ?'),
    );

    Future<Set<String>> indexes() async => {for (final r in await users.rawQuery("SELECT name FROM sqlite_master WHERE type = 'index'")) r['name']! as String};

    group('Issues', () {
      test('hints and warnings are reported once, automatic changes and errors every time', () async {
        await open();
        const FluentIssue warning = FluentIssue(kind: FluentIssueKind.schemaFallback, table: 't', title: 'W', fix: 'f');
        const FluentIssue change = FluentIssue(kind: FluentIssueKind.tuned, database: 'd', title: 'C', fix: 'f');
        FluentLog.publish(warning);
        FluentLog.publish(warning);
        FluentLog.publish(change);
        FluentLog.publish(change);
        await pumpEventQueue();
        expect(issues.map((i) => i.title), ['W', 'C', 'C']);
        expect(warning.key, 'schemaFallback::t');
        expect(change.key, 'tuned:d');
      });

      test('onIssue filters by type and kind; muting a kind drops it everywhere', () async {
        await open();
        final List<FluentIssue> crashes = [];
        final StreamSubscription<FluentIssue> s = FluentDb.onIssue(types: {FluentIssueType.warning, FluentIssueType.error}).listen(crashes.add);
        FluentDb.setupLogging(mute: {'unordered:*'});
        FluentLog.publish(const FluentIssue(kind: FluentIssueKind.slowRead, table: 'a', title: 'hint'));
        FluentLog.publish(const FluentIssue(kind: FluentIssueKind.unordered, table: 'a', title: 'muted'));
        FluentLog.issue(FluentIssueKind.maintenanceFailed, 'error', hint: 'h', error: StateError('x'));
        FluentLog.issue(FluentIssueKind.ignoredCall, 'warning', hint: 'h');
        await pumpEventQueue();
        await s.cancel();
        expect(crashes.map((i) => i.title), ['error', 'warning']);
        expect(issues.map((i) => i.title), isNot(contains('muted')));
      });

      test('the report groups hints by impact, then automatic changes, warnings and errors', () async {
        await open();
        FluentLog.publish(const FluentIssue(kind: FluentIssueKind.redundantIndex, table: 'a', title: 'small'));
        FluentLog.publish(const FluentIssue(kind: FluentIssueKind.missingIndex, table: 'a', subject: 'x', title: 'big', code: 'code();'));
        FluentLog.issue(FluentIssueKind.tuned, 'changed', hint: 'h');
        FluentLog.issue(FluentIssueKind.configFallback, 'warned', hint: 'h');
        final FluentReport report = FluentDb.report();
        expect(report.issues.map((i) => i.title).take(2), ['big', 'small']);
        final String text = '$report';
        expect(text.indexOf('Important — fix first'), lessThan(text.indexOf('Small wins')));
        expect(text, allOf(contains('Changed automatically'), contains('Warnings'), contains('code();')));
      });

      test('a forgotten pause is resumed and reported as an automatic change', () async {
        await open(config: const FluentConfig(pauseWatchdog: Duration(milliseconds: 50)));
        await FluentDb.pauseQueue();
        expect((await users.save(users.row(const {'id': 1, 'status': 'a'}))).inserted, 1);
        await pumpEventQueue();
        expect(issues.where((i) => i.kind == FluentIssueKind.queueResumed).single.type, FluentIssueType.autoFix);
      });
    });

    group('Diagnostics modes', () {
      test('none: nothing is measured, stored or suggested', () async {
        await open(dbConfig: const FluentDbConfig(diagnostics: FluentDiagnostics.none));
        for (int i = 0; i < 5; i++) {
          await users.find(where: FluentFilter.eq('status', 'a'));
        }
        expect(FluentDb.queryStats(dbKey: FluentDbKey(db.name)).queries, isEmpty);
        final List<Map<String, Object?>> stats = await users.rawQuery("SELECT name FROM sqlite_master WHERE name = '__fluent_stats'");
        expect(stats, isEmpty);
        FluentLog.publish(FluentIssue(kind: FluentIssueKind.slowRead, database: users.dbName, title: 'x'));
        expect(FluentLog.shownHints, isEmpty, reason: 'hints of this database are not collected');
      });

      test('the database setting wins over the global one', () async {
        await open(config: const FluentConfig(diagnostics: FluentDiagnostics.quiet), dbConfig: const FluentDbConfig(diagnostics: FluentDiagnostics.recommend));
        FluentLog.publish(FluentIssue(kind: FluentIssueKind.slowRead, database: users.dbName, title: 'kept'));
        FluentLog.publish(const FluentIssue(kind: FluentIssueKind.slowRead, database: 'other', title: 'dropped'));
        expect(FluentLog.shownHints.map((i) => i.title), ['kept']);
      });
    });

    group('Tuner', () {
      test('creates an index for a slow read, reports it with the code, and drops it when it does not help', () async {
        await open(config: const FluentConfig(diagnostics: FluentDiagnostics.auto));
        final FluentTask task = read('status');
        FluentTuner().proposeIndex(task, users, const ['status']);
        await until(() => issues.any((i) => i.kind == FluentIssueKind.tuned));
        expect(await indexes(), contains('fluent_auto_users_status'));
        final FluentIssue created = issues.firstWhere((i) => i.kind == FluentIssueKind.tuned);
        expect(created.code, contains("FluentIndex(['status'])"));

        FluentTuner().onMeasured(FluentTableStatsTracker.keyOf(task), 10000);
        await until(() => issues.any((i) => i.kind == FluentIssueKind.tuningReverted));
        expect(await indexes(), isNot(contains('fluent_auto_users_status')));
      });

      test('keeps an index that helps, respects the cap, and does nothing without tuning', () async {
        await open(config: FluentConfig(diagnostics: FluentDiagnostics(tuning: FluentTuning.full.copyWith(maxIndexes: 1))));
        final FluentTask byStatus = read('status');
        FluentTuner().proposeIndex(byStatus, users, const ['status']);
        FluentTuner().proposeIndex(read('age'), users, const ['age']);
        await until(() => issues.any((i) => i.kind == FluentIssueKind.tuned));
        FluentTuner().onMeasured(FluentTableStatsTracker.keyOf(byStatus), 1);
        await pumpEventQueue();
        expect(await indexes(), containsAll(['fluent_auto_users_status']));
        expect(await indexes(), isNot(contains('fluent_auto_users_age')), reason: 'maxIndexes: 1');
        await db.close();

        await open();
        FluentTuner().proposeIndex(read('status'), users, const ['status']);
        await pumpEventQueue();
        expect(await indexes(), isNot(contains('fluent_auto_users_status')), reason: 'recommend only suggests');
      });

      test('memory pressure frees SQLite memory and the cache comes back with the app', () async {
        await open(config: const FluentConfig(diagnostics: FluentDiagnostics.auto));
        await FluentTuner().handleMemoryPressure();
        await pumpEventQueue();
        expect(issues.where((i) => i.kind == FluentIssueKind.tuningReverted), isEmpty);
        expect(issues.where((i) => i.kind == FluentIssueKind.tuned && i.subject == 'memory'), hasLength(1), reason: issues.map((i) => i.title).join(' | '));
        await FluentTuner().handleLifecycle(AppLifecycleState.resumed);
        await pumpEventQueue();
        expect(issues.where((i) => i.kind == FluentIssueKind.tuned && i.subject == 'memory'), hasLength(2));
        expect((await users.rawQuery('PRAGMA cache_size')).single.values.single, isNot(-FluentTuner.lowMemoryCacheKib));
      });

      test('in the background maintenance runs once and periodic maintenance waits', () async {
        await open(config: const FluentConfig(diagnostics: FluentDiagnostics.auto));
        await users.save(users.row(const {'id': 1, 'status': 'a'}));
        await FluentTuner().handleLifecycle(AppLifecycleState.paused);
        expect(FluentTuner().defersMaintenance(users.dbName), isTrue);
        await FluentTuner().handleLifecycle(AppLifecycleState.resumed);
        expect(FluentTuner().defersMaintenance(users.dbName), isFalse);
        expect(await users.count(), 1);
      });

      test('the read pool follows the cores only with the readConnections lever', () {
        final FluentGroup group = FluentGroup(dbKey: FluentDbKey('pool'), providerList: [usersTable()]);
        expect(FluentTuner.readConnections(group, const FluentConfig()), 2);
        expect(FluentTuner.readConnections(group, const FluentConfig(diagnostics: FluentDiagnostics.auto)), (Platform.numberOfProcessors ~/ 2).clamp(1, 4));
      });
    });

    group('Source rules', () {
      test('every exception the library creates says how to fix it', skip: desktopOnly('reads lib/ of the repository'), () {
        final RegExp create = RegExp(r'(?<!class )\bFluent\w+Exception\(');
        final List<String> missing = [];
        for (final FileSystemEntity f in Directory('lib/src').listSync(recursive: true)) {
          if (f is! File || !f.path.endsWith('.dart') || f.path.endsWith('fluent_exceptions.dart')) continue;
          final String s = f.readAsStringSync();
          for (final RegExpMatch m in create.allMatches(s)) {
            int depth = 1;
            int i = m.end;
            while (depth > 0 && i < s.length) {
              if (s[i] == '(') depth++;
              if (s[i] == ')') depth--;
              i++;
            }
            if (!s.substring(m.start, i).contains('hint:')) missing.add('${f.path}: ${s.substring(m.start, i).split('\n').first}');
          }
        }
        expect(missing, isEmpty);
      });
    });
  });

  // Errors & logging: typed errors with code / hint / cause, each error logged once, merged-batch failures,
  // SQL errors of reads, masking of SQL arguments, levels, analyzer hints.
  group('errors_logging', () {
    late FluentTestDb db;
    late DynamicProvider users;
    final List<FluentLogRecord> records = [];

    setUp(() async {
      db = FluentTestDb(name: 'errors_${DateTime.now().microsecondsSinceEpoch}');
      users = DynamicProvider('users', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('email', isUnique: true)]);
      await db.open([users]);
      records.clear();
      FluentLog.reset();
      FluentDb.setupLogging(console: false, onRecord: records.add);
    });

    tearDown(() async {
      FluentLog.reset();
      FluentDb.setupLogging(enabled: false);
      await db.close();
    });

    List<FluentLogRecord> warnings() => records.where((r) => r.level == FluentLogLevel.warning).toList();

    test('a failing save reaches the caller typed, with code, hint and cause, and is logged once as a warning', () async {
      await users.save(users.row({'id': 1, 'email': 'ann@x'}));
      records.clear();

      final Object error = await users.save(users.row({'id': 2, 'email': 'ann@x'})).then<Object>((_) => 'saved', onError: (Object e) => e);
      expect(error, isA<FluentConstraintException>().having((e) => e.code, 'code', FluentErrorCode.uniqueViolation));
      final FluentConstraintException e = error as FluentConstraintException;
      expect(e.hint, contains('conflictOn'));
      expect(e.cause, isNotNull);

      expect(warnings(), hasLength(1));
      expect(warnings().single.error, same(e));
      expect(warnings().single.code, FluentErrorCode.uniqueViolation);
      expect(records.where((r) => r.level == FluentLogLevel.error), isEmpty, reason: 'the caller received it: not an error nobody saw');
    });

    test('a merged batch that fails logs only the call that really fails', () async {
      await users.save(users.row({'id': 1, 'email': 'a'}));
      records.clear();

      final List<Object?> results = await Future.wait([
        users.save(users.row({'id': 2, 'email': 'b'})).then<Object?>((r) => r, onError: (Object e) => e),
        users.save(users.row({'id': 3, 'email': 'a'})).then<Object?>((r) => r, onError: (Object e) => e),
        users.save(users.row({'id': 4, 'email': 'c'})).then<Object?>((r) => r, onError: (Object e) => e),
      ]);
      expect(results.map((r) => r is FluentConstraintException), [false, true, false]);
      expect(warnings(), hasLength(1));
    });

    test('SQL errors of reads become FluentQueryException with a hint, logged once', () async {
      await expectLater(
        users.rawQuery('SELECT * FROM nope'),
        throwsA(isA<FluentQueryException>().having((e) => e.code, 'code', FluentErrorCode.noSuchTable).having((e) => e.message, 'message', contains('"nope"'))),
      );
      await expectLater(users.find(where: FluentFilter.eq('missing_column', 1)), throwsA(isA<FluentQueryException>().having((e) => e.message, 'message', contains('missing_column'))));
      expect(warnings(), hasLength(2));
      expect(warnings().every((r) => r.hint != null), isTrue);
    });

    test('SQL arguments and paths are hidden in error texts unless showSqlArguments is on', () async {
      await users.save(users.row({'id': 1, 'email': 'secret@mail'}));
      final Object hidden = await users.save(users.row({'id': 2, 'email': 'secret@mail'})).then<Object>((_) => '', onError: (Object e) => e);
      expect('$hidden', contains('UNIQUE'));
      expect('$hidden', isNot(contains('secret@mail')));
      expect(records.map((r) => r.format()).join('\n'), isNot(contains('secret@mail')));

      FluentDb.setupLogging(showSqlArguments: true);
      final Object shown = await users.save(users.row({'id': 3, 'email': 'secret@mail'})).then<Object>((_) => '', onError: (Object e) => e);
      expect('$shown', contains('secret@mail'));
    });

    test('levels: records below the level are dropped; the level can be changed at any time', () async {
      FluentDb.setupLogging(level: FluentLogLevel.warning);
      await users.findById(1);
      expect(records, isEmpty);

      FluentDb.setupLogging(level: FluentLogLevel.debug);
      await users.findById(1);
      expect(records.where((r) => r.level == FluentLogLevel.debug), isNotEmpty, reason: 'switching to debug works after logs were written');

      records.clear();
      FluentDb.setupLogging(enabled: false);
      await users.findById(1);
      expect(records, isEmpty);
    });

    test('analyzer hints are published once per key and printed as hint records', () async {
      final List<FluentIssue> published = [];
      final sub = FluentDb.onIssue(types: {FluentIssueType.hint}).listen(published.add);
      const FluentIssue hint = FluentIssue(kind: FluentIssueKind.slowRead, table: 't', title: 'Do it faster', details: 'measured', code: 'code();');
      FluentLog.publish(hint);
      FluentLog.publish(hint);
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();

      expect(published, [hint]);
      final List<FluentLogRecord> printed = records.where((r) => r.level == FluentLogLevel.hint).toList();
      expect(printed, hasLength(1));
      expect(printed.single.format(), allOf(contains('Do it faster'), contains('code();')));
    });

    test('errors outside provider calls are logged once too; a failing onRecord callback does not break the call', () async {
      // FluentDb statics never throw synchronously: lookup errors arrive as failed futures / stream errors.
      final Future<_Unregistered?> lookup = FluentDb.findById<_Unregistered>(1);
      await expectLater(lookup, throwsA(isA<FluentConfigException>().having((e) => e.code, 'code', FluentErrorCode.providerNotFound)));
      expect(await FluentDb.count<_Unregistered>().catchError((Object _) => -1), -1);
      await expectLater(FluentDb.watch<_Unregistered>(), emitsError(isA<FluentConfigException>()));
      await expectLater(FluentDb.transaction(() async => 1, dbKey: FluentDbKey('nope')), throwsA(isA<FluentConfigException>().having((e) => e.code, 'code', FluentErrorCode.databaseNotOpen)));
      expect(warnings(), hasLength(4));
      records.clear();

      FluentDb.setupLogging(onRecord: (_) => throw StateError('sink'), level: FluentLogLevel.debug);
      expect(await users.findById(1), isNull);
    });

    test('the formatted record shows the code, the hint and the cause', () {
      final FluentQueryException e = FluentQueryException('Boom', hint: 'Fix it', cause: Exception("DatabaseException(x) sql 'SELECT ?' args [42]"));
      final String text = FluentLogRecord(level: FluentLogLevel.warning, message: e.message, time: DateTime(2026), error: e).format(redact: FluentLog.redact);
      expect(text, allOf(contains('sqlError: Boom'), contains('HINT: Fix it'), contains('CAUSE'), contains('args [hidden]')));
      expect(text, isNot(contains('42')));
    });
  });
}
