// FluentProvider.table (a provider without a subclass), providerOf(table:) and the group without a dbKey.
@Timeout(Duration(seconds: 20))
library;

import 'dart:io';

import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/src/internal.dart' show FluentDbInternals;
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' show basename;
import 'package:sqflite/sqflite.dart' show getDatabasesPath;

class Note extends FluentStorable {
  Note({this.id, required this.title});

  final int? id;
  final String title;

  static Note fromJson(Map<String, dynamic> json) => Note(id: json['id'] as int?, title: json['title'] as String);

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class Other extends FluentStorable {
  @override
  Map<String, dynamic> buildJson() => {'id': 1};
}

FluentProvider<Note> _table(String name) => FluentProvider<Note>.table(name, sample: Note(title: ''), fromJson: Note.fromJson);

void main() {
  setUpFluentTests();

  group('FluentProvider.table', () {
    late FluentTestDb db;
    late FluentProvider<Note> notes;
    late FluentProvider<Note> archive;

    setUp(() async {
      notes = _table('notes');
      archive = _table('archived_notes');
      db = FluentTestDb();
      await db.open([notes, archive]);
    });

    tearDown(() => db.close());

    test('empty, one and many rows; one model in two tables stays apart', () async {
      expect(await notes.find(), isEmpty);
      await notes.save(Note(title: 'a'));
      await archive.saveAll([Note(title: 'b'), Note(title: 'c')]);
      expect((await notes.find()).map((n) => n.title), ['a']);
      expect((await archive.find(orderBy: 'id')).map((n) => n.title), ['b', 'c']);
    });

    test('providerOf(table:) picks the table; the type alone is ambiguous', () async {
      expect(FluentDb.providerOf<Note>(table: 'archived_notes'), same(archive));
      expect(() => FluentDb.providerOf<Note>(), throwsA(isA<FluentConfigException>().having((e) => e.code, 'code', FluentErrorCode.ambiguousProvider)));
      await expectLater(FluentDb.find<Note>(), throwsA(isA<FluentConfigException>()));
    });

    test('providerOf(table:) refuses an unknown table and a table of another model', () {
      for (final void Function() call in [() => FluentDb.providerOf<Note>(table: 'nope'), () => FluentDb.providerOf<Other>(table: 'notes')]) {
        expect(call, throwsA(isA<FluentConfigException>().having((e) => e.code, 'code', FluentErrorCode.providerNotFound)));
      }
    });

    test('a list big enough for a background isolate is mapped', () async {
      await notes.saveAll([for (int i = 0; i < 2000; i++) Note(title: 'n$i')]);
      expect(await notes.find(), hasLength(2000));
    });
  });

  group('a group without dbKey', () {
    test('the default name never changes', () {
      expect(FluentGroup.defaultDbName, 'fluent');
      expect(FluentGroup(providerList: [_table('notes')]).dbKey.dbName, 'fluent');
      expect(FluentGroup(providerList: [_table('notes')]).copyWith(historyLimit: 1).dbKey.dbName, 'fluent');
    });

    test('opens fluent.db and keeps its rows across a restart of the app', () async {
      addTearDown(FluentDbInternals.reset);
      final FluentProvider<Note> notes = _table('notes');
      await FluentDb.init([FluentGroup(providerList: [notes])]);
      await notes.save(Note(title: 'kept'));
      final String path = (await FluentGroup(providerList: const []).resolvePath());
      expect(basename(path), 'fluent.db');
      expect(path, startsWith(await getDatabasesPath()));
      expect(File(path).existsSync(), isTrue);
      await FluentDb.close();
      await FluentDb.init([FluentGroup(providerList: [notes])]);
      expect((await notes.find()).single.title, 'kept');
    });
  });
}
