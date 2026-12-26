// The table and the server of the file tests: a note with a photo, a list of photos and a trash.
import 'dart:convert';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';

class Pic extends FluentStorable with FluentSoftDeletable {
  Pic({this.id, required this.title, this.photo, this.album});

  final int? id;
  final String title;
  final String? photo;

  /// Several files, stored as a JSON list.
  final List<String>? album;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title, 'photo': photo, 'album': album == null ? null : jsonEncode(album)};

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.text('title'), FluentDbColumn.text('photo'), FluentDbColumn.text('album')];
}

Pic picOf(Map<String, dynamic> j) =>
    Pic(id: j['id'] as int?, title: j['title'] as String, photo: j['photo'] as String?, album: j['album'] == null ? null : (jsonDecode(j['album'] as String) as List<dynamic>).cast<String>());

class Pics extends FluentProvider<Pic> with FluentSyncable<Pic> {
  @override
  String get tableName => 'pics';
  @override
  Pic get modelSample => Pic(title: '');
  @override
  Pic fromJson(Map<String, dynamic> json) => picOf(json);
}

/// The same table without a mirror: only event routes.
class PlainPics extends FluentProvider<Pic> {
  @override
  String get tableName => 'pics';
  @override
  Pic get modelSample => Pic(title: '');
  @override
  Pic fromJson(Map<String, dynamic> json) => picOf(json);
}

/// A server that keeps files by key and rows by idempotency key, as `doc/server_contract.md` asks for.
class FileServer {
  /// The stored files: key → content.
  final Map<String, String> files = {};

  /// Every upload that reached the server, also repeated ones: the keys.
  final List<String> uploads = [];

  /// The rows as last sent.
  final Map<int, Pic> rows = {};

  /// Ids of the rows the server trashed or deleted.
  final Set<int> deleted = {};

  /// What happened, in order: `file` or `row <id>`.
  final List<String> log = [];

  /// Idempotency keys applied, and how many repeats came.
  final Set<String> applied = {};
  int repeats = 0;

  /// The accounts files came from.
  final List<String?> accounts = [];

  /// Runs before an upload is answered; a throw is the answer.
  Future<void> Function(FluentUpload f)? onFile;

  static String urlOf(String key) => 'https://files.test/$key?a="1"';

  Future<String> upload(FluentUpload f) async {
    await onFile?.call(f);
    uploads.add(f.key);
    log.add('file');
    accounts.add(f.account);
    files.putIfAbsent(f.key, () => f.file.readAsStringSync());
    return urlOf(f.key);
  }

  void _row(Pic p, String key) {
    log.add('row ${p.id}');
    if (!applied.add(key)) {
      repeats++;
      return;
    }
    rows[p.id!] = p;
  }

  Future<FluentPushResult<Pic>> push(FluentSyncBatch<Pic> b) async {
    for (final Pic p in b.changed) {
      _row(p, b.idempotencyKey(p)!);
    }
    deleted.addAll([for (final Pic p in b.deleted) p.id!, for (final Object k in b.deletedKeys) k as int]);
    return const FluentPushResult.accepted();
  }

  FluentSend<Pic> get send => FluentSend.one((e) async {
    if (e.change == 'delete') {
      deleted.add(e.model!.id!);
    } else {
      _row(e.model!, e.key);
    }
    return const FluentSendResult.sent();
  });
}

/// Files the "user" picked, in a folder of their own.
class Picked {
  final Directory folder = Directory.systemTemp.createTempSync('picked_');

  File file(String name, [String? content]) => File('${folder.path}/$name')..writeAsStringSync(content ?? 'content of $name');

  void delete() => folder.deleteSync(recursive: true);
}
