// dev.8.4 (audit H1, H2): rows over Android's 2 MB CursorWindow in the sync. The push of a syncable table, the merge of a
// pull and the before / after rows of an event route read whole rows; the outbox holds such a row as its payload. All of
// them are read in chunks when a row does not fit, and cost nothing more when the rows fit.
@Timeout(Duration(seconds: 60))
library;

import 'dart:typed_data';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/relation_models.dart';
import '../../helpers/small_window.dart';
import 'sync_todo_models.dart' show hold;

class Note extends FluentStorable {
  Note({this.id, required this.title, this.body = '', this.data, this.folderId});

  final int? id;
  final String title;
  final String body;
  final Uint8List? data;
  final int? folderId;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title, 'body': body, 'data': data ?? Uint8List(0), 'folder_id': folderId};
}

class NoteProvider extends FluentProvider<Note> with FluentSyncable<Note> {
  @override
  String get tableName => 'notes';

  @override
  Note get modelSample => Note(title: '', data: Uint8List(0), folderId: 0);

  @override
  Note fromJson(Map<String, dynamic> json) =>
      Note(id: json['id'] as int?, title: json['title'] as String, body: json['body'] as String, data: json['data'] as Uint8List?, folderId: json['folder_id'] as int?);
}

/// The window, and the chunks of the tests.
const int window = 60 * 1024;
const int chunk = 8 * 1024;

/// A body over the window, with characters of several bytes at the chunk borders.
String bigText(String mark) => '$mark${List.filled(window ~/ 4, 'дa€').join()}';
Uint8List bigBlob(int seed) => Uint8List.fromList([for (int i = 0; i < window + 500; i++) (i * 7 + seed) % 251]);

void main() {
  setUpFluentTests();

  late SmallWindow small;
  late FluentTestDb db;
  late NoteProvider notes;
  FluentAutoSync? sync;

  Future<void> open({FluentConfig config = const FluentConfig()}) async {
    db = FluentTestDb();
    notes = NoteProvider();
    await db.open([notes], fluentConfig: config);
  }

  setUp(() async {
    small = await SmallWindow.install(window);
    FluentProviderInternals.chunkBytes = chunk;
  });

  tearDown(() async {
    await sync?.stop();
    sync = null;
    FluentProviderInternals.chunkBytes = 512 * 1024;
    FluentDb.configure(const FluentConfig());
    await db.close();
    small.uninstall();
  });

  final List<FluentOutboxEntry<Note>> sent = [];

  Future<FluentAutoSync> events({bool coalesce = false}) async {
    sent.clear();
    return sync = await FluentDb.autoSync(
      () => FluentSyncSetup(
        groups: const [],
        stableFor: Duration.zero,
        routes: [
          FluentRoute.event<Note>('notes', when: (o, n) => o?.title != n?.title, collapse: false, window: hold, coalesce: coalesce, send: FluentSend.one((e) async {
            sent.add(e);
            return const FluentSendResult.sent();
          })),
        ],
      ),
    );
  }

  group('state sync', () {
    for (final int n in [1, 3]) {
      test('$n row(s) over the window among small ones are pushed whole', () async {
        await open();
        await notes.saveAll([for (int i = 1; i <= 5; i++) Note(id: i, title: 't$i', body: i <= n ? bigText('b$i') : 'small', data: i <= n ? bigBlob(i) : null)]);
        final List<Note> got = [];
        final FluentSyncResult<Note> r = await notes.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async {
          got.addAll(b.changed);
          return const FluentPushResult.accepted();
        });
        expect((r.error, r.pushed), (null, 5));
        for (final Note note in got) {
          final bool big = note.id! <= n;
          expect(note.body == (big ? bigText('b${note.id}') : 'small'), isTrue);
          expect(note.data, big ? bigBlob(note.id!) : Uint8List(0));
        }
        expect(await notes.pendingSyncCount(), 0);
      });
    }

    test('a merge gets the whole local row', () async {
      await open();
      await notes.save(Note(id: 1, title: 'local', body: bigText('mine')));
      Note? mine;
      final FluentSyncResult<Note> r = await notes.syncWithServer(
        strategy: FluentSyncStrategy.pull,
        onPull: (q) async => FluentPullResult(items: [Note(id: 1, title: 'server')]),
        conflicts: FluentConflictPolicy.merge((local, remote) async {
          mine = local;
          return Note(id: 1, title: 'merged', body: local.body);
        }),
      );
      expect(r.error, isNull);
      expect(mine!.body == bigText('mine'), isTrue);
      expect((await notes.findById(1))!.title, 'merged');
    });

    test('rows that fit: one read of whole rows, no reading in chunks', () async {
      await open();
      await notes.saveAll([for (int i = 1; i <= 50; i++) Note(id: i, title: 't')]);
      small.statements.clear();
      await notes.pendingSyncBatch();
      expect(small.statements.where((s) => s.startsWith('SELECT') && s.contains('"notes"')), hasLength(2)); // the keys, the rows
      expect(small.failed, 0);
    });

    test('bigValueBytes: the failing first read is skipped', () async {
      await open(config: const FluentConfig(bigValueBytes: 1024));
      await notes.save(Note(id: 1, title: 't', body: bigText('x')));
      small.failed = 0;
      expect((await notes.pendingSyncBatch()).changed.single.body == bigText('x'), isTrue);
      expect(small.failed, 0);
    });
  });

  group('event routes', () {
    test('insert, update, updateWhere and delete of a row over the window become entries that carry it', () async {
      await open();
      final FluentAutoSync s = await events();
      await notes.save(Note(id: 1, title: 'a', body: bigText('one'), data: bigBlob(1)));
      await notes.save(Note(id: 1, title: 'b', body: bigText('two'), data: bigBlob(2)));
      await notes.updateWhere(const FluentFilter('id = ?', [1]), {'title': 'c'});
      await notes.delete((await notes.findById(1))!);
      final List<FluentOutboxEntry<Object?>> waiting = await s.entries();
      expect(waiting, hasLength(4));
      expect(waiting.every((e) => (e.model! as Note).body.length > window ~/ 2), isTrue);
      final FluentSyncRunReport r = await s.syncNow();
      expect((r.sent, r.errors.length), (4, 0));
      expect([for (final e in sent) '${e.change} ${e.model!.title}'], ['insert a', 'update b', 'update c', 'delete c']);
      expect([for (final e in sent) e.model!.body == bigText(e.model!.title == 'a' ? 'one' : 'two')], everyElement(isTrue));
      expect([for (final e in sent) e.model!.data!.first], [1, 2, 2, 2]);
    });

    test('a save that changes nothing of a big row makes no entry', () async {
      await open();
      final FluentAutoSync s = await events();
      await notes.save(Note(id: 1, title: 'a', body: bigText('one')));
      await notes.save(Note(id: 1, title: 'a', body: bigText('one')));
      expect(await s.entries(), hasLength(1));
    });

    test('many rows at once, one of them big: every entry in order; entries that fit together cost one read', () async {
      await open();
      final FluentAutoSync s = await events();
      await notes.saveAll([for (int i = 1; i <= 30; i++) Note(id: i, title: 't$i', body: i == 17 ? bigText('x') : 'small')]);
      expect((await s.syncNow()).sent, 30);
      expect([for (final e in sent) e.model!.id], [for (int i = 1; i <= 30; i++) i]);
      expect(sent[16].model!.body == bigText('x'), isTrue);
    });

    test('a payload over the window while the row itself fits (blobs grow by a third in it)', () async {
      await open();
      final FluentAutoSync s = await events();
      final Uint8List data = Uint8List.fromList(List.filled(window - 4000, 7));
      await notes.save(Note(id: 1, title: 'a', data: data));
      expect((await s.syncNow()).sent, 1);
      expect(sent.single.model!.data, data);
    });

    test('small rows: the capture reads the rows before and after once each', () async {
      await open();
      await events();
      await notes.save(Note(id: 1, title: 'a'));
      small.statements.clear();
      await notes.updateWhere(const FluentFilter('id = ?', [1]), {'title': 'c'});
      expect(small.statements.where((q) => q.startsWith('SELECT * FROM "notes"')), hasLength(2), reason: small.statements.join('\n'));
      expect(small.failed, 0);
    });

    test('a cascade deletes a big child, a FluentSingle changes: their entries carry the big rows', () async {
      db = FluentTestDb();
      notes = NoteProvider();
      final PersonProvider people = PersonProvider();
      final ProfileProvider profiles = ProfileProvider();
      final SingleNotes single = SingleNotes();
      await db.open([notes, people, profiles, single]);
      final List<String> got = [];
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(groups: const [], stableFor: Duration.zero, routes: [
          FluentRoute.event<Profile>('p', when: (o, n) => true, collapse: false, window: hold, send: FluentSend.one((e) async {
            got.add('${e.change} ${e.model!.bio == bigText('bio')}');
            return const FluentSendResult.sent();
          })),
          FluentRoute.event<SingleNote>('s', when: (o, n) => true, window: hold, send: FluentSend.one((e) async {
            got.add('${e.change} ${e.model!.title} ${e.model!.body == bigText('single')}');
            return const FluentSendResult.sent();
          })),
        ]),
      );
      await people.save(Person(id: 1, name: 'a', profile: Profile(id: 10, bio: bigText('bio'))));
      await people.deleteById(1);
      await single.save(SingleNote(id: 1, title: 'a', body: bigText('single')));
      await single.save(SingleNote(id: 1, title: 'b', body: bigText('single')));
      final FluentSyncRunReport r = await sync!.syncNow();
      expect(r.errors, isEmpty);
      expect(got.toSet(), {'insert true', 'delete true', 'insert a true', 'update b true'});
    });
  });

  test('a merge by fields compares rows over the window with their kept server version', () async {
    await open();
    Future<void> pull(Note n) async => expect(
      (await notes.syncWithServer(strategy: FluentSyncStrategy.pull, conflicts: const FluentConflictPolicy.mergeFields(), onPull: (_) async => FluentPullResult(items: [n]))).isSuccess,
      isTrue,
    );
    await pull(Note(id: 1, title: 'a', body: bigText('a'), data: bigBlob(1), folderId: 1));
    await notes.updateById(1, {'title': 'mine'});
    await pull(Note(id: 1, title: 'a', body: bigText('b'), data: bigBlob(2), folderId: 1));
    final Note n = (await notes.findById(1))!;
    expect((n.title, n.body == bigText('b')), ('mine', true));
    expect(n.data, bigBlob(2));
    await notes.updateById(1, {'data': bigBlob(3)});
    await pull(Note(id: 1, title: 'a', body: bigText('b'), data: bigBlob(2), folderId: 9));
    expect((await notes.findById(1))!.data, bigBlob(3));
    expect((await notes.findById(1))!.folderId, 9);
  });
}

class SingleNote extends Note {
  SingleNote({super.id, required super.title, super.body, super.folderId});
}

class SingleNotes extends FluentProvider<SingleNote> with FluentSingle<SingleNote> {
  @override
  String get tableName => 'single_note';

  @override
  SingleNote get modelSample => SingleNote(title: '', folderId: 0);

  @override
  SingleNote fromJson(Map<String, dynamic> json) => SingleNote(id: json['id'] as int?, title: json['title'] as String, body: json['body'] as String);
}
