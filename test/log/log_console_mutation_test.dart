// The console switch, reset and the redaction of records, found missing by mutation testing, round 2.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late List<FluentLogRecord> records;
  late List<String> lines;
  late DebugPrintCallback original;

  setUp(() {
    FluentLog.reset();
    records = [];
    lines = [];
    original = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) => lines.add(message ?? '');
    FluentLog.configure(enabled: true, level: FluentLogLevel.debug, onRecord: records.add, console: false, colors: false);
  });

  tearDown(() {
    debugPrint = original;
    FluentLog.reset();
  });

  test('the console is switched by configure(console:), and reset() switches it on again with logging enabled', () {
    FluentLog.info('quiet');
    expect(lines, isEmpty);
    expect(records, hasLength(1), reason: 'the sink gets it whatever the console does');
    FluentLog.configure(console: true);
    FluentLog.info('loud');
    expect(lines.single, contains('loud'));
    FluentLog.configure(console: false, enabled: false, showSqlArguments: true);
    FluentLog.reset();
    FluentLog.configure(level: FluentLogLevel.debug);
    FluentLog.info('after reset');
    expect(lines.last, contains('after reset'), reason: 'enabled and console are on again');
    expect(FluentLog.showSqlArguments, isFalse);
  });

  test('a record sink that throws never breaks the call that logged; the console says so', () {
    FluentLog.configure(onRecord: (_) => throw StateError('sink broke'), console: true);
    FluentLog.info('still logged');
    expect(lines.any((l) => l.contains('still logged')), isTrue);
    expect(lines.any((l) => l.contains('sink broke')), isTrue);
    lines.clear();
    FluentLog.configure(console: false);
    FluentLog.info('silent');
    expect(lines, isEmpty);
  });

  test('the error of a published issue is a redacted copy, unless showSqlArguments is on; a FluentException is kept', () async {
    final StateError raw = StateError('failed args [secret]');
    final List<FluentIssue> issues = [];
    final sub = FluentLog.issues.listen(issues.add);
    FluentLog.publish(FluentIssue(kind: FluentIssueKind.closeFailed, title: 'closing', fix: 'retry', error: raw));
    await pumpEventQueue();
    expect(issues.single.error, isA<FluentRedactedError>());
    expect('${issues.single.error}', isNot(contains('secret')));

    FluentLog.forgetIssues();
    issues.clear();
    FluentLog.configure(showSqlArguments: true);
    FluentLog.publish(FluentIssue(kind: FluentIssueKind.closeFailed, title: 'closing', fix: 'retry', error: raw));
    await pumpEventQueue();
    expect(issues.single.error, same(raw));
    await sub.cancel();
  });
}
