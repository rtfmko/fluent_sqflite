// Values written into the SQL text instead of passed as arguments: the `sqlValues` hint (the same SQL with changing
// text values, only while hints are collected) and the `sqlInjection` warning (text that looks like an injection,
// always). Both observe only: the call runs as written. Both can be muted.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late DynamicProvider users;

  Future<void> open({FluentDiagnostics diagnostics = const FluentDiagnostics()}) async {
    db = FluentTestDb();
    users = DynamicProvider.spec('users', TableSpec(columns: () => [FluentDbColumn.integer('id'), FluentDbColumn.text('email'), FluentDbColumn.text('status')]));
    await db.open([users], fluentConfig: FluentConfig(diagnostics: diagnostics));
    FluentLog.forgetIssues();
    await users.saveAll([users.row({'id': 1, 'email': 'a@x.io', 'status': 'active'}), users.row({'id': 2, 'email': 'b@y.io', 'status': 'archived'})]);
  }

  tearDown(() async {
    FluentDb.setupLogging(mute: const {});
    await db.close();
  });

  List<FluentIssue> issuesOf(FluentIssueKind kind) => [for (final FluentIssue i in db.issues) if (i.kind == kind) i];

  /// Runs a filter that SQLite may refuse (the warning is about the text, not the outcome).
  Future<void> attempt(String sql) async {
    try {
      await users.find(where: FluentFilter(sql));
    } on FluentException catch (_) {}
  }

  Future<List<DynamicModel>> where(String sql, [List<Object?> args = const []]) => users.find(where: FluentFilter(sql, args));

  group('sqlValues: the same SQL with text values written into it', () {
    setUp(open);

    test('changing text values in a filter give one hint with the fix; the values are not in it', () async {
      expect(await where("\"email\" = 'a@x.io'"), hasLength(1));
      expect(await where("\"email\" = 'b@y.io'"), hasLength(1), reason: 'the call still runs as written');
      await where("\"email\" = 'c@z.io'");
      final List<FluentIssue> hints = issuesOf(FluentIssueKind.sqlValues);
      expect(hints, hasLength(1));
      expect(hints.single.type, FluentIssueType.hint);
      expect(hints.single.table, 'users');
      expect(hints.single.code, contains('?'));
      expect('${hints.single.title} ${hints.single.details} ${hints.single.fix} ${hints.single.code}', allOf(isNot(contains('a@x.io')), isNot(contains('b@y.io'))));
    });

    test('a constant text value, or a few name-like ones (enum names), give no hint', () async {
      for (int i = 0; i < 20; i++) {
        await where("\"status\" = 'active'");
      }
      for (final String s in const ['active', 'archived', 'new', 'paid', 'done']) {
        await where("\"status\" = '$s' AND \"email\" LIKE '%' ESCAPE '\\'");
      }
      expect(issuesOf(FluentIssueKind.sqlValues), isEmpty);
    });

    test('many different name-like values (user ids) give the hint', () async {
      for (int i = 0; i < FluentAnalyzer.sqlValuesDistinct; i++) {
        await where("\"email\" = 'user$i'");
      }
      expect(issuesOf(FluentIssueKind.sqlValues), hasLength(1));
    });

    test('rawQuery and execute are checked too; the code is the SQL with ? and its arguments', () async {
      await users.rawQuery("SELECT * FROM \"users\" WHERE \"email\" = 'a@x.io' AND \"id\" > 0");
      await users.rawQuery("SELECT * FROM \"users\" WHERE \"email\" = 'b@y.io' AND \"id\" > 0");
      final FluentIssue hint = issuesOf(FluentIssueKind.sqlValues).single;
      expect(hint.code, contains('rawQuery<DynamicModel>(\'SELECT * FROM "users" WHERE "email" = ? AND "id" > 0\', arguments: [value])'));
      await users.execute("UPDATE \"users\" SET \"status\" = 'x y' WHERE \"id\" = 1");
      await users.execute("UPDATE \"users\" SET \"status\" = 'z w' WHERE \"id\" = 1");
      expect(issuesOf(FluentIssueKind.sqlValues), hasLength(2));
    });

    test('values passed as arguments never give the hint (raw filters, built filters, LIKE helpers)', () async {
      for (final String e in const ['a@x.io', 'b@y.io', 'c d', "it's"]) {
        await where('"email" = ?', [e]);
        await users.find(where: FluentFilter.eq('email', e));
        await users.find(where: FluentFilter.contains('email', e));
        await users.rawQuery('SELECT * FROM "users" WHERE "email" = ?', arguments: [e]);
      }
      expect(issuesOf(FluentIssueKind.sqlValues), isEmpty);
    });

    test('quotes inside quoted identifiers and comments are no values', () async {
      for (final String c in const ['a', 'b', 'c d']) {
        await where('"email" = ? /* it\'s $c */', ['x']);
      }
      expect(issuesOf(FluentIssueKind.sqlValues), isEmpty);
    });

    test('muted: no hint', () async {
      FluentDb.setupLogging(mute: {'sqlValues:*'});
      await where("\"email\" = 'a b'");
      await where("\"email\" = 'c d'");
      expect(issuesOf(FluentIssueKind.sqlValues), isEmpty);
    });
  });

  group('sqlInjection: SQL that looks like an injection', () {
    test('an always-true comparison of texts, a comment after a text and a second statement are warned of, also without hints', () async {
      await open(diagnostics: FluentDiagnostics.none);
      expect(await where("\"email\" = 'nobody' OR 'a' = 'a'"), hasLength(2), reason: 'observed only: the call runs as written');
      // The classic value `admin' --`: the comment swallows the closing quote (and what the library adds after it).
      await attempt("\"email\" = 'admin' --'");
      await attempt("\"email\" = 'x'; DROP TABLE \"users\"");
      final List<FluentIssue> warnings = issuesOf(FluentIssueKind.sqlInjection);
      expect(warnings, hasLength(3));
      expect(warnings.every((w) => w.type == FluentIssueType.warning), isTrue);
      expect(warnings.map((w) => w.details).join(' '), allOf(isNot(contains('nobody')), isNot(contains('admin'))), reason: 'no values in the text');
      expect(await users.count(), 2, reason: 'nothing was dropped');
      expect(issuesOf(FluentIssueKind.sqlValues), isEmpty, reason: 'hints off');
    });

    test('ordinary SQL is not warned of: comparisons of a column, comments without texts, texts with dashes', () async {
      await open();
      await where("\"email\" = 'a--b' OR \"status\" = 'x'");
      await where("\"status\" = 'a' -- a note\n OR \"status\" = 'b'");
      await where('1 = 1 OR "status" = ?', ['a']);
      await where("\"status\" = 'a' /* the active ones */ OR \"email\" = 'a' || 'b'");
      await users.rawQuery("SELECT 'a' = 'a' AS \"same\" FROM \"users\"");
      expect(issuesOf(FluentIssueKind.sqlInjection), isEmpty);
    });

    test('a comment after a text: only a quote that starts the comment is a sign (KNOWN_BUGS 16)', () async {
      await open();
      await where("\"status\" = 'a' -- don't show the archived ones\n OR \"status\" = 'b'");
      await where("\"status\" = 'a' /* it's the active ones */");
      expect(issuesOf(FluentIssueKind.sqlInjection), isEmpty, reason: 'an apostrophe inside the comment is prose');
      await attempt("\"email\" = 'admin' -- ' AND \"status\" = 'x'");
      await attempt("\"email\" = 'admin' /*' AND \"status\" = 'x' */");
      expect(issuesOf(FluentIssueKind.sqlInjection), hasLength(1), reason: 'the swallowed quote right after the marker (one warning per shape kind)');
    });

    test('a long script is scanned in one pass (a copy of the rest per `;` was quadratic: KNOWN_BUGS 9)', () async {
      await open();
      // 100 000 statements (~1.3 MB): a copy of the rest per `;` would copy ~65 GB.
      await attempt("\"status\" = 'a'; ${List.filled(100000, "SELECT 'x'").join('; ')}");
      expect(issuesOf(FluentIssueKind.sqlInjection).single.details, contains('second statement'));
    });

    test('muted: no warning', () async {
      await open();
      FluentDb.setupLogging(mute: {'sqlInjection:*'});
      await where("\"email\" = 'nobody' OR 'a' = 'a'");
      expect(issuesOf(FluentIssueKind.sqlInjection), isEmpty);
    });
  });
}
