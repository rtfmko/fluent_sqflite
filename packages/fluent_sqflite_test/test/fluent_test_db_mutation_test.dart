// settle / failOnWarnings / warnings of the test helpers, found missing by mutation testing, round 2.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/diagnostics.dart';
import 'package:fluent_sqflite/fluent_sqflite.dart';
// ignore: implementation_imports
import 'package:fluent_sqflite/src/internal.dart' show FluentClock, FluentLog;
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Note extends FluentStorable {
  Note({this.id});

  final int? id;

  @override
  Map<String, dynamic> buildJson() => {'id': id};
}

class NoteProvider extends FluentProvider<Note> {
  @override
  String get tableName => 'mnotes';

  @override
  Note get modelSample => Note();

  @override
  Note fromJson(Map<String, dynamic> json) => Note(id: json['id'] as int?);
}

void main() {
  setUpFluentTests();

  test('settle fails the test, instead of waiting for ever, when a transaction keeps the library busy past its timeout', () async {
    final FluentTestDb db = FluentTestDb();
    await db.open([NoteProvider()]);
    final Completer<void> started = Completer<void>();
    final Completer<void> release = Completer<void>();
    final Future<void> tx = FluentDb.transaction(() async {
      started.complete();
      await release.future;
    }, dbKey: db.key);
    await started.future;
    try {
      await expectLater(
        db.settle(timeout: const Duration(milliseconds: 50)).timeout(const Duration(seconds: 3)),
        throwsA(isA<TestFailure>().having((f) => f.message, 'message', contains('still busy'))),
      );
    } finally {
      release.complete();
      await tx;
      await db.close();
    }
  });

  test('failOnWarnings: errors count as warnings, the failure names every warning with its fix, and closing again passes', () async {
    final FluentTestDb db = FluentTestDb(failOnWarnings: true);
    await db.open([NoteProvider()]);
    FluentLog.publish(const FluentIssue(kind: FluentIssueKind.callbackFailed, title: 'a callback broke', fix: 'fix the callback'));
    await pumpEventQueue();
    expect(db.warnings.map((i) => i.kind), [FluentIssueKind.callbackFailed], reason: 'an error is a warning for the helper');
    await expectLater(
      db.close(),
      throwsA(isA<TestFailure>().having((f) => f.message, 'message', allOf(contains('1 warning(s)'), contains('callbackFailed'), contains('a callback broke'), contains('fix the callback')))),
    );
    await db.close();
  });

  test('failOnWarnings does not fail a close that raised no warning', () async {
    final FluentTestDb db = FluentTestDb(failOnWarnings: true);
    await db.open([NoteProvider()]);
    await db.close();
  });

  // KNOWN_BUGS 25: issues of another database are not this test's; global ones are.
  test("issues of this database and of none are collected, another database's are not", () async {
    final FluentTestDb db = FluentTestDb(failOnWarnings: true);
    await db.open([NoteProvider()]);
    FluentLog.publish(const FluentIssue(kind: FluentIssueKind.callbackFailed, database: 'some_other_db', title: 'not mine', fix: 'x'));
    FluentLog.publish(FluentIssue(kind: FluentIssueKind.configFallback, database: db.name, title: 'mine', fix: 'x'));
    FluentLog.publish(const FluentIssue(kind: FluentIssueKind.configFallback, subject: 'global', title: 'global', fix: 'x'));
    await pumpEventQueue();
    expect(db.issues.map((i) => i.title), ['mine', 'global']);
    expect(db.warnings.map((i) => i.title), ['mine', 'global'], reason: 'an error of another database does not fail this test');
    await expectLater(db.close(), throwsA(isA<TestFailure>()));
    await db.close();
  });

  // KNOWN_BUGS 25: closing a test database puts back only its own clock.
  test("close() leaves another test clock that was moved later in place", () async {
    final FluentTestDb a = FluentTestDb();
    final FluentTestDb b = FluentTestDb();
    a.clock.advance(const Duration(days: 1));
    b.clock.set(DateTime(2030));
    await a.close();
    expect(FluentClock.now(), DateTime(2030), reason: "b's clock stays");
    await b.close();
    expect(FluentClock.testNow, isNull);
    expect(FluentClock.now().year, DateTime.now().year);
  });

  test('close() puts back its own clock; twice is safe', () async {
    final FluentTestDb a = FluentTestDb();
    a.clock.set(DateTime(2031));
    expect(FluentClock.now(), DateTime(2031));
    await a.close();
    expect(FluentClock.testNow, isNull);
    await a.close();
    expect(FluentClock.testNow, isNull);
  });
}
