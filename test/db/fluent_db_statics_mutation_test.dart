// Mutation-driven tests of the FluentDb statics: models of several types in one call, subtypes, issue and event
// filters, settings that cannot work.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Alpha extends FluentStorable {
  Alpha({this.id, this.name = ''});

  int? id;
  String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class Beta extends FluentStorable {
  Beta({this.id, this.name});

  int? id;
  String? name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.integer('id'), FluentDbColumn.text('name', isNotNull: true)];
}

/// A model and its subtype, in tables of their own.
class Base extends FluentStorable {
  Base({this.id, this.name = ''});

  int? id;
  String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class Special extends Base {
  Special({super.id, super.name});
}

class AlphaProvider extends FluentProvider<Alpha> {
  @override
  String get tableName => 'alphas';

  @override
  Alpha get modelSample => Alpha();

  @override
  Alpha fromCacheJson(Map<String, dynamic> json) => Alpha(id: json['id'] as int?, name: json['name'] as String? ?? '');
}

class BetaProvider extends FluentProvider<Beta> {
  @override
  String get tableName => 'betas';

  @override
  Beta get modelSample => Beta(name: '');

  @override
  Beta fromCacheJson(Map<String, dynamic> json) => Beta(id: json['id'] as int?, name: json['name'] as String?);
}

class BaseProvider extends FluentProvider<Base> {
  @override
  String get tableName => 'bases';

  @override
  Base get modelSample => Base();

  @override
  Base fromCacheJson(Map<String, dynamic> json) => Base(id: json['id'] as int?, name: json['name'] as String? ?? '');
}

class SpecialProvider extends FluentProvider<Special> {
  @override
  String get tableName => 'specials';

  @override
  Special get modelSample => Special();

  @override
  Special fromCacheJson(Map<String, dynamic> json) => Special(id: json['id'] as int?, name: json['name'] as String? ?? '');
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late AlphaProvider alphas;
  late BetaProvider betas;
  late BaseProvider bases;
  late SpecialProvider specials;

  setUp(() async {
    db = FluentTestDb(name: 'st_${DateTime.now().microsecondsSinceEpoch}');
    alphas = AlphaProvider();
    betas = BetaProvider();
    bases = BaseProvider();
    specials = SpecialProvider();
    await db.open([alphas, betas, bases, specials]);
  });

  tearDown(() async {
    FluentDb.configure(const FluentConfig());
    await db.close();
  });

  group('streams', () {
    test('onIssue follows types and kinds', () async {
      final List<String> byKind = [];
      final List<String> byType = [];
      final List<String> all = [];
      final List<StreamSubscription<FluentIssue>> subs = [
        FluentDb.onIssue(kinds: {FluentIssueKind.configFallback}).listen((i) => byKind.add(i.kind.name)),
        FluentDb.onIssue(types: {FluentIssueType.hint}).listen((i) => byType.add(i.kind.name)),
        FluentDb.onIssue().listen((i) => all.add(i.kind.name)),
      ];
      FluentLog.publish(const FluentIssue(kind: FluentIssueKind.unordered, table: 'alphas', title: 'A hint', details: 'details', fix: 'fix it'));
      FluentDb.configure(const FluentConfig(transactionWatchdog: Duration.zero));
      await db.settle();
      for (final StreamSubscription<FluentIssue> s in subs) {
        await s.cancel();
      }
      expect(byKind, ['configFallback']);
      expect(byType, ['unordered']);
      expect(all, containsAll(['configFallback', 'unordered']));
    });
  });

  group('settings that cannot work are replaced by a default with a warning', () {
    Future<List<FluentIssue>> fallbacks() async {
      await db.settle();
      return [for (final FluentIssue i in db.issues) if (i.kind == FluentIssueKind.configFallback) i];
    }

    test('a zero or negative interval', () async {
      FluentDb.configure(const FluentConfig(transactionWatchdog: Duration.zero, pauseWatchdog: Duration(seconds: -5)));
      final List<FluentIssue> issues = await fallbacks();
      expect(issues.length, 2);
      expect(issues.map((i) => '${i.title} ${i.details}'), everyElement(contains('zero or negative')));
      expect(issues.map((i) => i.subject), containsAll(['transactionWatchdog', 'pauseWatchdog']));
      expect(FluentEngine().config.transactionWatchdog, const FluentConfig().transactionWatchdog);
      expect(FluentEngine().config.pauseWatchdog, const FluentConfig().pauseWatchdog);
    });

    test('a maintenance interval shorter than the minimum is raised to it, with another explanation', () async {
      FluentDb.configure(const FluentConfig(trashPurgeInterval: Duration(milliseconds: 5)));
      final FluentIssue issue = (await fallbacks()).single;
      expect('${issue.title} ${issue.details}', contains('as soon as it ends'));
      expect('${issue.title} ${issue.details}', isNot(contains('zero or negative')));
      expect(FluentEngine().config.trashPurgeInterval, FluentConfig.minMaintenanceInterval);
    });

    test('a zero maintenance interval is replaced by its default', () async {
      FluentDb.configure(const FluentConfig(optimizeInterval: Duration.zero));
      final FluentIssue issue = (await fallbacks()).single;
      expect('${issue.title} ${issue.details}', contains('zero or negative'));
      expect(FluentEngine().config.optimizeInterval, const FluentConfig().optimizeInterval);
    });

    test('a number of read connections outside 0 to 4 is clamped and says so', () async {
      FluentDb.configure(const FluentConfig(readConnections: 9));
      final FluentIssue issue = (await fallbacks()).single;
      expect('${issue.title} ${issue.details}', contains('readConnections is 9'));
      expect('${issue.title} ${issue.details}', contains('0 to 4'));
      expect(FluentEngine().config.readConnections, 4);
      FluentDb.configure(const FluentConfig(readConnections: 2));
      expect(FluentEngine().config.readConnections, 2);
      expect((await fallbacks()).length, 1, reason: 'a valid value reports nothing');
    });
  });
}

class Strange extends FluentStorable {
  @override
  Map<String, dynamic> buildJson() => {'id': null};
}
