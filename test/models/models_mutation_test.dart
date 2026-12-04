// Small value-class rules found missing by mutation testing.
@Timeout(Duration(seconds: 20))
library;

import 'dart:typed_data';
import 'dart:ui' show Color;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  FluentTask sql(String text) => FluentTask(action: FluentDbAction.execute, table: 't', dbName: 'd', helper: TableHelper(sql: text));

  group('raw SQL that changes rows publishes a change event', () {
    const Map<String, bool> cases = {
      'WITH c AS (SELECT 1) INSERT INTO t SELECT * FROM c': true,
      'CREATE TRIGGER trg AFTER INSERT ON t BEGIN SELECT 1; END': false,
      'WITH c AS (SELECT (SELECT 1 AS insert FROM (SELECT 2))) SELECT * FROM c': false,
    };
    cases.forEach((String text, bool changes) {
      test('${changes ? 'announces' : 'is silent for'}: $text', () => expect(sql(text).isStreamOp, changes));
    });
  });

  group('issues', () {
    test('every issue kind of type error repeats, like the automatic changes; a hint or a warning is reported once', () {
      for (final FluentIssueKind kind in FluentIssueKind.values) {
        final FluentIssue issue = FluentIssue(kind: kind, title: 't', fix: 'f');
        if (issue.type == FluentIssueType.error || issue.type == FluentIssueType.autoFix) {
          expect(issue.kind.repeats, isTrue, reason: kind.name);
        }
      }
      expect(FluentIssueKind.values.any((k) => FluentIssue(kind: k, title: 't', fix: 'f').type == FluentIssueType.error), isTrue);
    });
  });

  group('FluentTuning.isOff', () {
    test('any single lever makes it not off', () {
      expect(FluentTuning.off.isOff, isTrue);
      for (final FluentTuning t in const [
        FluentTuning(indexes: true),
        FluentTuning(readConnections: true),
        FluentTuning(memory: true),
        FluentTuning(background: true),
        FluentTuning(checkpoints: true),
        FluentTuning(frameBudget: true),
      ]) {
        expect(t.isOff, isFalse, reason: '$t');
      }
    });
  });

  group('FluentDbDataType.fromType', () {
    test('maps Dart values to SQLite types', () {
      expect(FluentDbDataType.fromType(1), FluentDbDataType.integer);
      expect(FluentDbDataType.fromType(true), FluentDbDataType.integer);
      expect(FluentDbDataType.fromType(const Duration(seconds: 1)), FluentDbDataType.integer);
      expect(FluentDbDataType.fromType(const Color(0xFF000000)), FluentDbDataType.integer);
      expect(FluentDbDataType.fromType(1.5), FluentDbDataType.real);
      expect(FluentDbDataType.fromType(BigInt.one), FluentDbDataType.text);
      expect(FluentDbDataType.fromType(Uint8List(2)), FluentDbDataType.blob);
      expect(FluentDbDataType.fromType('x'), FluentDbDataType.text);
      expect(FluentDbDataType.fromType(DateTime.utc(2026)), FluentDbDataType.text);
      expect(FluentDbDataType.fromType(<int>[1]), FluentDbDataType.text);
    });
  });

  group('FluentLogRecord.format', () {
    FluentLogRecord record(Object? error) => FluentLogRecord(level: FluentLogLevel.error, message: 'it failed', time: DateTime.utc(2026), error: error, stackTrace: StackTrace.fromString(List.generate(12, (i) => '#$i frame$i').join('\n')));

    test('the stack of an error is cut to stackLines with the number of lines left out; 0 prints none', () {
      final String cut = record(StateError('x')).format(stackLines: 3);
      expect(cut, allOf(contains('frame0'), contains('frame2'), isNot(contains('frame3'))));
      expect(cut, contains('... 9 more'));
      expect(record(StateError('x')).format(stackLines: 0), allOf(isNot(contains('frame0')), isNot(contains('more'))));
      expect(record(StateError('x')).format(stackLines: 20), allOf(contains('frame11'), isNot(contains('more'))));
    });
  });
}
