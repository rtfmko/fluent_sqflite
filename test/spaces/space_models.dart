// Small models of an "app" and of a "package" for the tests of spaces.
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:path/path.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

final FluentDbKey mainKey = FluentDbKey('main');

/// A model of the app, in the table `notes`.
class AppNote extends FluentStorable {
  AppNote({this.id, required this.text});

  final int? id;
  final String text;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'text': text};
}

class AppNoteProvider extends FluentProvider<AppNote> {
  @override
  String get tableName => 'notes';

  @override
  AppNote get modelSample => AppNote(text: '');

  @override
  AppNote fromJson(Map<String, dynamic> json) => AppNote(id: json['id'] as int?, text: json['text'] as String);
}

/// A model of a package, in a table of the same name.
class PackNote extends FluentStorable {
  PackNote({this.id, required this.text});

  final int? id;
  final String text;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'text': text};
}

class PackNoteProvider extends FluentProvider<PackNote> with FluentSyncable<PackNote> {
  @override
  String get tableName => 'notes';

  @override
  PackNote get modelSample => PackNote(text: '');

  @override
  PackNote fromJson(Map<String, dynamic> json) => PackNote(id: json['id'] as int?, text: json['text'] as String);
}

/// A folder with files (an owned list), and a file.
class Folder extends FluentStorable with FluentRelations {
  Folder({this.id, required this.name, this.docs});

  final int? id;
  final String name;
  final List<Doc>? docs;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};

  @override
  List<FluentRelation> get relations => [FluentRelation.many<Folder, Doc>('docs', (f) => f.docs, orderBy: 'id')];
}

class FolderProvider extends FluentProvider<Folder> {
  @override
  String get tableName => 'folders';

  @override
  Folder get modelSample => Folder(name: '');

  @override
  Folder fromJson(Map<String, dynamic> json) => Folder(id: json['id'] as int?, name: json['name'] as String, docs: (json['docs'] as List?)?.cast<Doc>());
}

class Doc extends FluentStorable {
  Doc({this.id, required this.title});

  final int? id;
  final String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class DocProvider extends FluentProvider<Doc> {
  @override
  String get tableName => 'docs';

  @override
  Doc get modelSample => Doc(title: '');

  @override
  Doc fromJson(Map<String, dynamic> json) => Doc(id: json['id'] as int?, title: json['title'] as String);
}

FluentGroup appGroup({String db = 'main', bool reset = false, String? directory}) => FluentGroup(dbKey: FluentDbKey(db), providerList: [AppNoteProvider()], resetOnSchemaError: reset, directory: directory);
FluentGroup packGroup({String db = 'main', bool reset = false, String? directory}) => FluentGroup(dbKey: FluentDbKey(db), providerList: [PackNoteProvider()], resetOnSchemaError: reset, directory: directory);

/// The path of the file [name] below the databases folder.
Future<String> fileIn(String name) async => join(await getDatabasesPath(), name);

/// The owner stored in the file at [path] (`null`: no mark).
Future<String?> ownerOf(String path) => onFile(path, (db) async {
  if ((await db.rawQuery("SELECT 1 FROM sqlite_master WHERE name = '__fluent_owner'")).isEmpty) return null;
  return (await db.rawQuery('SELECT space FROM __fluent_owner')).single['space'] as String?;
});

/// Runs [body] on a connection of its own to the closed file at [path].
Future<R> onFile<R>(String path, Future<R> Function(Database db) body) async {
  final Database db = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
  try {
    return await body(db);
  } finally {
    await db.close();
  }
}

/// Closes every space, forgets their names and deletes every file: each test starts like a new app.
Future<void> resetSpaces() async {
  for (final FluentSpace s in FluentDbInternals.spaces) {
    await s.close();
  }
  FluentDbInternals.reset();
  final Directory dir = Directory(await getDatabasesPath());
  if (!dir.existsSync()) return;
  for (final FileSystemEntity f in dir.listSync()) {
    f.deleteSync(recursive: true);
  }
}

/// Ends the "app" without deleting anything: the next lines are its next start.
Future<void> restartApp() async {
  for (final FluentSpace s in FluentDbInternals.spaces) {
    await s.close();
  }
  await FluentAccountRegistry.instance.reset();
  FluentDbInternals.reset();
}
