// Values too large for a phone: Android reads rows through a 2 MB CursorWindow, so a row with a value that big is
// saved but cannot be read back there. A save of such a value reports `largeValue` (once per column), and the read
// error Android gives says why and what to do.
@Timeout(Duration(seconds: 20))
library;

import 'dart:typed_data';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/faults.dart';

class Doc extends FluentStorable {
  Doc({this.id, this.body = '', Uint8List? data}) : data = data ?? Uint8List(0);

  final int? id;
  final String body;
  final Uint8List data;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'body': body, 'data': data};
}

class Docs extends FluentProvider<Doc> {
  @override
  String get tableName => 'docs';

  @override
  Doc get modelSample => Doc();

  @override
  Doc fromCacheJson(Map<String, dynamic> json) => Doc(id: json['id'] as int?, body: json['body'] as String, data: json['data'] as Uint8List?);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late Docs docs;

  setUp(() async {
    db = FluentTestDb(name: 'large_values');
    docs = Docs();
    await db.open([docs]);
  });

  tearDown(() => db.close());

  List<FluentIssue> large() => [for (final FluentIssue i in db.issues) if (i.kind == FluentIssueKind.largeValue) i];

  test('a value over 1 MB is saved, read back here and reported once per column as largeValue', () async {
    final String big = 'x' * (FluentSqlSanitizer.largeValueBytes + 1);
    await docs.save(Doc(body: big));
    await docs.save(Doc(body: big));
    expect([for (final Doc d in await docs.findAll()) d.body], [big, big], reason: 'the values are kept: only Android cannot read them');
    expect(large(), hasLength(1), reason: 'once per column and run');
    final FluentIssue issue = large().single;
    expect(issue.type, FluentIssueType.warning);
    expect('${issue.title} ${issue.details}', contains('"body"'));
    expect('${issue.title} ${issue.details}', contains('docs'));
    expect(issue.fix, contains('file'));
  });

  test('a blob over 1 MB and an update over 1 MB are reported too; values below stay quiet', () async {
    await docs.save(Doc(body: 'y' * 1000, data: Uint8List(1000)));
    expect(large(), isEmpty);
    await docs.save(Doc(data: Uint8List(FluentSqlSanitizer.largeValueBytes + 1)));
    expect([for (final FluentIssue i in large()) i.subject], ['data']);
    await docs.updateById((await docs.findAll()).last.id, {'body': 'z' * (FluentSqlSanitizer.largeValueBytes + 1)});
    expect([for (final FluentIssue i in large()) i.subject], ['data', 'body']);
  });

  test('the threshold edges: ASCII up to 1 MB stays quiet, one byte more is reported; multi-byte text by its UTF-8 size', () async {
    await docs.save(Doc(body: 'a' * FluentSqlSanitizer.largeValueBytes));
    await docs.save(Doc(body: 'a' * 600000));
    expect(large(), isEmpty, reason: '1 MB exactly is not over it');
    await docs.save(Doc(body: 'é' * 524288)); // two bytes each: exactly 1 MB
    expect(large(), isEmpty);
    await docs.save(Doc(body: 'é' * 524289));
    expect([for (final FluentIssue i in large()) i.subject], ['body']);
  });

  test('text counts its UTF-8 bytes: 400k three-byte characters are over 1 MB', () async {
    await docs.save(Doc(body: '€' * 400000));
    expect([for (final FluentIssue i in large()) i.subject], ['body']);
  });

  group('Android CursorWindow', () {
    late FaultyDatabaseFactory faults;

    setUp(() async {
      await db.close();
      faults = await FaultyDatabaseFactory.install();
      db = FluentTestDb(name: 'large_values_android', persistent: true);
      docs = Docs();
      await db.open([docs]);
    });

    tearDown(() async {
      faults.heal();
      await db.close();
      faults.uninstall();
    });

    test('a read Android cannot fit fails typed with a hint about the 2 MB row limit', () async {
      await docs.save(Doc(body: 'a'));
      faults.failWhere((c) => c.isRead && c.matches('"docs"'), times: 1, message: FaultyDatabaseFactory.androidRowTooBig);
      final FluentException e = await docs.findAll().then<FluentException>((_) => fail('the read must fail'), onError: (Object e) => e as FluentException);
      expect(e, isA<FluentQueryException>());
      expect(e.code, FluentErrorCode.rowTooBig);
      expect(e.message, contains('2 MB'));
      expect(e.hint, contains('file'));
      expect(e.hint, isNot(contains('Check the SQL')));
      expect(e.cause, isNotNull);
    });
  });
}
