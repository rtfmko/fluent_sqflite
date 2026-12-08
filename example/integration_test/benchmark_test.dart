// The benchmark on a phone, in profile mode (numbers of debug builds mean nothing):
//   fvm flutter drive --profile -d <device> --driver=test_driver/integration_test.dart \
//     --target=integration_test/benchmark_test.dart
// The reports go to build/integration_response_data.json and to the log (`fluent_bench:`).
import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite_benchmark/fluent_sqflite_benchmark.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sqflite/sqflite.dart';

void main() {
  final IntegrationTestWidgetsFlutterBinding binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final Map<String, Object?> data = {};

  tearDownAll(() => binding.reportData = data);

  test('the SQLite of the device', () async {
    final Database db = await openDatabase(inMemoryDatabasePath);
    final Object? version = (await db.rawQuery('SELECT sqlite_version() AS v')).single['v'];
    final List<String> options = [for (final Map<String, Object?> r in await db.rawQuery('PRAGMA compile_options')) '${r.values.first}'];
    await db.close();
    data['sqlite'] = {'version': version, 'compileOptions': options};
    debugPrint('fluent_bench: SQLite $version; ${options.join(', ')}');
  });

  test('reads: read pool and the UI isolate', () async {
    FluentDb.setupLogging(enabled: false);
    final String report = await FluentBenchmark.run();
    data['reads'] = report;
    for (final String line in report.split('\n')) {
      debugPrint('fluent_bench: $line');
    }
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('scenarios: queue, saves, relations, deletes', () async {
    final FluentBenchmarkReport report = await FluentBenchmark.runScenarios();
    data['scenarios'] = report.toJson();
    data['scenariosText'] = report.toString();
    data['nPlusOneSuspects'] = report.nPlusOneSuspects.map((Object? s) => '$s').toList();
    for (final String line in report.toString().split('\n')) {
      debugPrint('fluent_bench: $line');
    }
    expect(report.nPlusOneSuspects, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 20)));
}
