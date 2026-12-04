// Muting, console colors and redaction of the library log, found missing by mutation testing.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late List<FluentLogRecord> records;
  late List<FluentIssue> issues;
  late StreamSubscription<FluentIssue> listener;

  setUp(() {
    FluentLog.reset();
    records = [];
    issues = [];
    FluentLog.configure(enabled: true, level: FluentLogLevel.debug, onRecord: records.add, console: false);
    listener = FluentLog.issues.listen(issues.add);
  });

  tearDown(() async {
    await listener.cancel();
    FluentLog.reset();
    debugDefaultTargetPlatformOverride = null;
  });

  group('muting', () {
    test('an entry ending in * mutes every key that starts with the rest, a plain entry only that key', () {
      FluentLog.configure(mute: {'missingIndex:*', 'slowWrite:db:users'});
      expect(FluentLog.isMuted('missingIndex:db:users:age'), isTrue);
      expect(FluentLog.isMuted('missingIndex:'), isTrue);
      expect(FluentLog.isMuted('missingIndex'), isFalse, reason: 'the prefix is "missingIndex:"');
      expect(FluentLog.isMuted('slowWrite:db:users'), isTrue);
      expect(FluentLog.isMuted('slowWrite:db:users2'), isFalse);
      expect(FluentLog.isMuted('slowWrite:db'), isFalse);
      expect(FluentLog.isMuted('like:db:users:bio'), isFalse);
      FluentLog.configure(mute: {'sl*'});
      expect(FluentLog.isMuted('slowWrite:db:users'), isTrue);
      expect(FluentLog.isMuted('s'), isFalse);
      FluentLog.configure(mute: {'*'});
      expect(FluentLog.isMuted('anything'), isTrue);
    });
  });

  group('console colors', () {
    late List<String> lines;
    late DebugPrintCallback original;

    setUp(() {
      lines = [];
      original = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) => lines.add(message ?? '');
      FluentLog.configure(console: true);
    });

    tearDown(() => debugPrint = original);

    bool coloredFor(TargetPlatform? platform) {
      debugDefaultTargetPlatformOverride = platform;
      lines.clear();
      FluentLog.report(StateError('plain failure'), tag: 'test');
      debugDefaultTargetPlatformOverride = null;
      expect(lines, isNotEmpty);
      return lines.any((l) => l.contains('\u001B['));
    }

    test('desktop terminals get ANSI colors, phones do not, and an explicit setting wins', () {
      expect(coloredFor(TargetPlatform.windows), isTrue);
      expect(coloredFor(TargetPlatform.linux), isTrue);
      expect(coloredFor(TargetPlatform.macOS), isTrue);
      expect(coloredFor(TargetPlatform.android), isFalse);
      expect(coloredFor(TargetPlatform.iOS), isFalse);
      FluentLog.configure(colors: false);
      expect(coloredFor(TargetPlatform.windows), isFalse);
      FluentLog.configure(colors: true);
      expect(coloredFor(TargetPlatform.android), isTrue);
    });
  });

  group('redaction', () {
    test('the texts of a published issue are redacted, unless showSqlArguments is on', () async {
      const FluentIssue raw = FluentIssue(
        kind: FluentIssueKind.closeFailed,
        title: 'title with args [secret-title]',
        details: 'details with args [secret-details]',
        fix: 'fix with args [secret-fix]',
      );
      FluentLog.publish(raw);
      await pumpEventQueue();
      final FluentIssue shown = issues.single;
      expect(shown.title, isNot(contains('secret-title')));
      expect(shown.details, isNot(contains('secret-details')));
      expect(shown.fix, isNot(contains('secret-fix')));
      expect(shown.kind, FluentIssueKind.closeFailed);

      FluentLog.forgetIssues();
      issues.clear();
      FluentLog.configure(showSqlArguments: true);
      FluentLog.publish(raw);
      await pumpEventQueue();
      expect(issues.single.title, contains('secret-title'));
      expect(issues.single.details, contains('secret-details'));
      expect(issues.single.fix, contains('secret-fix'));
    });
  });
}
