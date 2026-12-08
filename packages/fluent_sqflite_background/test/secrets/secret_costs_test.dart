// Cost guards of the secrets store (the background budget is short): SQL statements per read (one when nothing
// changed), per write and per session, exactly one provider call per isolate however many calls, and no timer in a
// task (nothing waits or polls there). Counts, never wall-clock times.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secrets.dart' show secretsInBackground, secretsResetForTests;
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import 'secret_test_helpers.dart';

void main() {
  setUpFluentTests();

  late String dir;
  late CountingProvider provider;
  late StatementCounter sql;

  setUp(() async {
    dir = '${await databaseFactory.getDatabasesPath()}/secret_costs_${DateTime.now().microsecondsSinceEpoch}';
    await Directory(dir).create(recursive: true);
    provider = newProvider();
    sql = await StatementCounter.install();
    await FluentSecrets.open(keyProvider: provider, directory: dir);
    await FluentSecrets.writeAll({'token': 't', 'refresh': 'r', 'baseUrl': 'https://api'});
    await secretsResetForTests(); // the app goes; a task starts
    secretsInBackground(keyProvider: provider, directory: dir);
    provider.unwraps = 0;
  });

  tearDown(() async {
    await secretsResetForTests();
    sql.uninstall();
  });

  test('a read: at most 4 statements the first time, 1 while nothing changed', () async {
    await FluentSecrets.state(); // open: the file, the schema version, the key slot
    sql.reset();
    expect(await FluentSecrets.read('token'), 't');
    expect(sql.count, lessThanOrEqualTo(4), reason: sql.statements.join('\n'));
    sql.reset();
    for (int i = 0; i < 10; i++) {
      await FluentSecrets.read('token');
    }
    expect(sql.count, 10, reason: 'one PRAGMA data_version per read:\n${sql.statements.toSet().join('\n')}');
  });

  test('a session: every value in at most 5 statements; a write: at most 7', () async {
    await FluentSecrets.state();
    sql.reset();
    final FluentSecretSession s = await FluentSecrets.session();
    expect(s['baseUrl'], 'https://api');
    expect(sql.count, lessThanOrEqualTo(5), reason: sql.statements.join('\n'));
    await secretsResetForTests();
    await FluentSecrets.open(keyProvider: provider, directory: dir);
    await FluentSecrets.read('token');
    sql.reset();
    await FluentSecrets.write('token', 't2');
    expect(sql.count, lessThanOrEqualTo(7), reason: sql.statements.join('\n'));
  });

  test('one provider call per isolate, however many calls', () async {
    final int wraps = provider.wraps;
    for (int i = 0; i < 20; i++) {
      await FluentSecrets.read('token');
      await FluentSecrets.session();
      await FluentSecrets.main.names();
    }
    expect(provider.unwraps, 1);
    expect(provider.wraps - wraps, 0);
  });

  test('no timer in a task: reads, sessions and a watch start none (the lock-warning timers of sqflite itself aside)', () async {
    int timers = 0;
    bool ours() => !StackTrace.current.toString().contains('package:sqflite_common/');
    await runZoned(
      () async {
        await FluentSecrets.read('token');
        await FluentSecrets.session();
        final StreamSubscription<String?> w = FluentSecrets.watch('token').listen((_) {});
        await FluentSecrets.read('refresh');
        await w.cancel();
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (Zone self, ZoneDelegate parent, Zone zone, Duration d, void Function() f) {
          if (ours()) timers++;
          return parent.createTimer(zone, d, f);
        },
        createPeriodicTimer: (Zone self, ZoneDelegate parent, Zone zone, Duration d, void Function(Timer) f) {
          if (ours()) timers++;
          return parent.createPeriodicTimer(zone, d, f);
        },
      ),
    );
    expect(timers, 0);
  });
}
