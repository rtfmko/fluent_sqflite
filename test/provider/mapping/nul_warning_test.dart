// A text with an embedded NUL is reported where the platform's sqflite cuts it (iOS), so it is not lost silently (limit A4).
@Timeout(Duration(seconds: 20))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late DynamicProvider notes;

  setUp(() {
    FluentSqlSanitizer.nulCuts = null;
  });
  tearDown(() async {
    FluentSqlSanitizer.nulCuts = null;
    await db.close();
  });

  Future<void> open(String name) async {
    db = FluentTestDb(name: name);
    notes = DynamicProvider('${name}_notes', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('body')]);
    await db.open([notes]);
  }

  List<FluentIssue> nulIssues() => [for (final FluentIssue i in db.issues) if (i.kind == FluentIssueKind.precisionLost && (i.subject ?? '').endsWith(':nul')) i];

  test('the default follows the platform (desktop: no report, the NUL is kept)', () async {
    await open('nul_default');
    await notes.save(notes.row({'id': 1, 'body': 'a\u0000b'}));
    // On iOS the default is the feature: the platform cuts the text, so the NUL is reported.
    expect(nulIssues(), Platform.isIOS ? hasLength(1) : isEmpty);
    expect(FluentSqlSanitizer.nulCutsText, Platform.isIOS);
  });

  test('where the platform cuts at a NUL: one warning per column with a hint, the value is still saved', () async {
    await open('nul_cut');
    FluentSqlSanitizer.nulCuts = true;
    await notes.save(notes.row({'id': 1, 'body': 'a\u0000b'}));
    await notes.save(notes.row({'id': 2, 'body': 'c\u0000'}));
    expect(nulIssues(), hasLength(1), reason: 'once per column');
    expect(nulIssues().single.title, contains('"body"'));
    expect(nulIssues().single.fix, contains('NUL'));
    // The library hands the value over unchanged; on iOS sqflite itself stores it only up to the NUL (what the warning is about).
    expect((await notes.findById(1))?.values['body'], Platform.isIOS ? 'a' : 'a\u0000b', reason: 'the library does not change the value');
  });

  test('texts without a NUL, empty text and null report nothing even where the platform cuts', () async {
    await open('nul_clean');
    FluentSqlSanitizer.nulCuts = true;
    await notes.save(notes.row({'id': 1, 'body': 'plain'}));
    await notes.save(notes.row({'id': 2, 'body': ''}));
    await notes.save(notes.row({'id': 3, 'body': null}));
    expect(nulIssues(), isEmpty);
  });

  test('a NUL as the first character is reported too (nothing at all would be stored)', () async {
    await open('nul_first');
    FluentSqlSanitizer.nulCuts = true;
    await notes.save(notes.row({'id': 1, 'body': '\u0000abc'}));
    expect(nulIssues(), hasLength(1));
  });
}
