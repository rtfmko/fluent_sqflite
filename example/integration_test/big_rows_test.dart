// Rows over Android's CursorWindow on a real device (dev.8 A1). Part 1 saves rows of up to 5 MB, reads them back
// as the platform allows and reports whether it raised `rowTooBig` (measured: Android 16 widens the window to about
// 3 MB, so rows from 4 MB fail and come back through the chunk reader). Part 2 simulates a 2 MB window
// (`FluentProviderInternals.cursorWindowBytes`) on top of the real SQLite and channel: the rows come back intact through
// chunks, a raw query keeps the typed `rowTooBig` error, and the write warned early (`largeValue`).
// Not part of the device suite; run it alone:
//   fvm flutter test integration_test/big_rows_test.dart -d <device> --dart-define=FLUENT_TEST_PLATFORM=true
// Without the define the test runs on the desktop SQLite (FFI) and part 1 proves nothing about the platform.
// The numbers go to the log (`fluent_big_rows:`) and to the integration response data.
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

class Doc extends FluentStorable {
  Doc({this.id, this.title = '', this.body = '', Uint8List? data}) : data = data ?? Uint8List(0);

  final int? id;
  final String title;
  final String body;
  final Uint8List data;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title, 'body': body, 'data': data};
}

class Docs extends FluentProvider<Doc> {
  @override
  String get tableName => 'docs';

  @override
  Doc get modelSample => Doc();

  @override
  Doc fromJson(Map<String, dynamic> json) => Doc(id: json['id'] as int?, title: json['title'] as String, body: json['body'] as String, data: json['data'] as Uint8List?);
}

Uint8List pattern(int n) => Uint8List.fromList([for (int i = 0; i < n; i++) (i * 7 + 3) % 251]);

void main() {
  final IntegrationTestWidgetsFlutterBinding binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpFluentTests();

  testWidgets('big rows: intact values, chunked read under a 2 MB window, warnings, typed error for a raw query', (WidgetTester tester) async {
    await tester.runAsync(() async {
      final Map<String, Object?> data = {'platform': Platform.operatingSystem};
      final FluentTestDb db = FluentTestDb(name: 'big_rows_device', persistent: true);
      final Docs docs = Docs();
      await db.open([docs]);
      final String emoji = '😀' * 400000; // 1.6 MB of UTF-8, four bytes a character
      final String text = 'b' * (3 << 20);
      final Uint8List blob = pattern(5 << 20);
      await docs.saveAll([
        Doc(id: 1, title: 'small', body: 'a'),
        Doc(id: 2, title: 'big text', body: text),
        Doc(id: 3, title: 'big blob', data: blob),
        Doc(id: 4, title: 'both', body: emoji, data: pattern(1 << 20)),
      ]);
      final List<FluentIssue> large = [for (final FluentIssue i in db.issues) if (i.kind == FluentIssueKind.largeValue) i];
      data['largeValueWarnings'] = [for (final FluentIssue i in large) i.subject];
      expect(large, isNotEmpty, reason: 'the write warned early');

      void expectIntact(List<Doc> rows) {
        expect(rows.map((d) => d.id), [1, 2, 3, 4]);
        expect(rows[0].body, 'a');
        expect(rows[1].body, text);
        expect(rows[2].data, blob);
        expect(rows[3].body, emoji);
        expect(rows[3].data, pattern(1 << 20));
      }

      // Part 1: the platform as it is.
      final Stopwatch watch = Stopwatch()..start();
      int chunkedBefore = FluentProviderInternals.chunkedRows;
      expectIntact(await docs.findAll(orderBy: 'id'));
      data['platformFindAllMs'] = watch.elapsedMilliseconds;
      data['platformRowsInChunks'] = FluentProviderInternals.chunkedRows - chunkedBefore; // > 0: the platform raised rowTooBig
      try {
        await docs.rawQuery('SELECT * FROM "docs" WHERE id = 3');
        data['platformRawQuery'] = 'ok';
      } on FluentException catch (e) {
        data['platformRawQuery'] = '${e.code}';
        expect(e.code, FluentErrorCode.rowTooBig);
      }

      // Part 2: a 2 MB window on top of it.
      FluentProviderInternals.cursorWindowBytes = 2 << 20;
      try {
        chunkedBefore = FluentProviderInternals.chunkedRows;
        watch.reset();
        expectIntact(await docs.findAll(orderBy: 'id'));
        data['simulatedFindAllMs'] = watch.elapsedMilliseconds;
        final int chunked = FluentProviderInternals.chunkedRows - chunkedBefore;
        data['simulatedRowsInChunks'] = chunked;
        expect(chunked, 4, reason: 'the rowTooBig path was hit and every row came through the chunk reader');
        watch.reset();
        expect((await docs.findById(3))!.data, blob);
        data['simulatedFindByIdMs'] = watch.elapsedMilliseconds;
        expect((await Future.wait([docs.findById(2), docs.findById(4)])).map((d) => d!.body.length), [text.length, emoji.length]);
        final FluentException e = await docs.rawQuery('SELECT * FROM "docs" WHERE id = 3').then<FluentException>((_) => fail('a raw read of a big row cannot fit the window'), onError: (Object e) => e as FluentException);
        expect(e.code, FluentErrorCode.rowTooBig);
        expect(e.hint, contains('file'));
      } finally {
        FluentProviderInternals.cursorWindowBytes = null;
      }
      debugPrint('fluent_big_rows: $data');
      binding.reportData = {...?binding.reportData, 'big_rows': data};
      await db.close();
    });
  }, timeout: const Timeout(Duration(minutes: 3)));
}
