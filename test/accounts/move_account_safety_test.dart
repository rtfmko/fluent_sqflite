// FluentDb.moveAccount safety (dev.6): every account group is checked before anything is written (a row that matches
// two different target rows fails the move, a UNIQUE clash on another column is settled like any conflict), the source
// is read in pages (composite keys, polymorphic references across pages), and a move interrupted between groups keeps
// the source blocked until the next moveAccount call or the next start finishes it.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/query_counter.dart';

/// A key made by the database and a UNIQUE e-mail.
class Member extends FluentStorable {
  Member({this.id, required this.email, required this.name});

  final int? id;
  final String email;
  final String name;

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.text('email', isUnique: true), FluentDbColumn.text('name')];

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'email': email, 'name': name};
}

class MemberProvider extends FluentProvider<Member> {
  @override
  String get tableName => 'members';

  @override
  Member get modelSample => Member(email: '', name: '');

  @override
  Member fromJson(Map<String, dynamic> json) => Member(id: json['id'] as int?, email: json['email'] as String, name: json['name'] as String);
}

class Post extends FluentStorable {
  Post({this.id, required this.title});

  final int? id;
  final String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class PostProvider extends FluentProvider<Post> {
  @override
  String get tableName => 'posts';

  @override
  Post get modelSample => Post(title: '');

  @override
  Post fromJson(Map<String, dynamic> json) => Post(id: json['id'] as int?, title: json['title'] as String);
}

/// A composite key of its own (user + day): equal keys in both accounts are the same row.
class DayStat extends FluentStorable {
  DayStat({required this.userId, required this.day, this.views = 0});

  final int userId;
  final String day;
  final int views;

  @override
  List<FluentDbColumn> get primaryKeys => [FluentDbColumn.integer('user_id'), FluentDbColumn.text('day')];

  @override
  Map<String, dynamic> buildJson() => {'user_id': userId, 'day': day, 'views': views};
}

class DayStatProvider extends FluentProvider<DayStat> {
  @override
  String get tableName => 'day_stats';

  @override
  DayStat get modelSample => DayStat(userId: 0, day: '');

  @override
  DayStat fromJson(Map<String, dynamic> json) => DayStat(userId: json['user_id'] as int, day: json['day'] as String, views: json['views'] as int);
}

/// A polymorphic reference to a post (key made by the database) or a day stat (composite key).
class Note extends FluentStorable with FluentRelations {
  Note({this.id, required this.text, this.target});

  final int? id;
  final String text;
  final FluentStorable? target;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'text': text};

  @override
  List<FluentRelation> get relations => [FluentRelation.oneOf<Note>('target', (n) => n.target, types: [Post, DayStat])];
}

class NoteProvider extends FluentProvider<Note> {
  @override
  String get tableName => 'notes';

  @override
  Note get modelSample => Note(text: '');

  @override
  Note fromJson(Map<String, dynamic> json) => Note(id: json['id'] as int?, text: json['text'] as String, target: json['target'] as FluentStorable?);
}

/// Second account group: its own key (the phone) and a UNIQUE e-mail.
class Contact extends FluentStorable {
  Contact({required this.phone, required this.email, this.name = ''});

  final String phone;
  final String email;
  final String name;

  @override
  FluentDbColumn get primaryKey => FluentDbColumn(name: 'phone', type: FluentDbDataType.text, isPrimaryKey: true);

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.text('email', isUnique: true), FluentDbColumn.text('name')];

  @override
  Map<String, dynamic> buildJson() => {'phone': phone, 'email': email, 'name': name};
}

class ContactProvider extends FluentProvider<Contact> {
  @override
  String get tableName => 'contacts';

  @override
  Contact get modelSample => Contact(phone: '', email: '');

  @override
  Contact fromJson(Map<String, dynamic> json) => Contact(phone: json['phone'] as String, email: json['email'] as String, name: json['name'] as String? ?? '');
}

Matcher failsWith(FluentErrorCode code) => throwsA(isA<FluentException>().having((e) => e.code, 'code', code));

void main() {
  setUpFluentTests();

  final List<FluentIssue> issues = [];

  List<FluentGroup> groups() => [
    FluentGroup.account(name: 'user', providers: [MemberProvider.new, PostProvider.new, DayStatProvider.new, NoteProvider.new]),
    FluentGroup.account(name: 'book', providers: [ContactProvider.new]),
  ];

  Future<void> init() async {
    await FluentDb.init(groups(), accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none));
  }

  Future<List<String>> ids() async => [for (final FluentAccount a in await FluentDb.accounts()) a.id];

  /// u42 holds a member and a contact; guest has its own member and the same contact phone (a conflict in 'book').
  Future<void> twoAccounts() async {
    await init();
    await FluentDb.signIn('u42');
    await Contact(phone: '1', email: 'shared@x', name: 'u42').save();
    await FluentDb.signIn('guest');
    await Member(email: 'g@x', name: 'guest').save();
    await Contact(phone: '1', email: 'shared@x', name: 'guest').save();
  }

  setUp(() async {
    issues.clear();
    FluentLog.forgetIssues();
    final StreamSubscription<FluentIssue> listening = FluentDb.onIssue().listen(issues.add);
    addTearDown(listening.cancel);
    await FluentAccountRegistry.instance.reset();
  });

  tearDown(() async {
    await FluentDb.close();
    FluentDbInternals.reset();
    await FluentAccountRegistry.instance.reset();
    final Directory dir = Directory(await getDatabasesPath());
    if (dir.existsSync()) {
      for (final FileSystemEntity f in dir.listSync()) {
        if (f is File) f.deleteSync();
      }
    }
  });

  group('checked before anything is written', () {
    test('a UNIQUE clash on another column is a conflict: the target row is kept by default', () async {
      await init();
      await FluentDb.signIn('u42');
      await Member(email: 'same@x', name: 'kept').save();
      await FluentDb.signIn('guest');
      await Member(email: 'same@x', name: 'moved').save();
      await Member(email: 'other@x', name: 'new').save();
      final FluentMoveReport r = await FluentDb.moveAccount(from: 'guest', to: 'u42');
      expect((r.moved, r.kept), (1, 1));
      expect({for (final Member m in await FluentDb.findAll<Member>(account: 'u42')) m.email: m.name}, {'same@x': 'kept', 'other@x': 'new'});
    });

    test('a UNIQUE clash goes through the rule: merged into the target row', () async {
      await init();
      await FluentDb.signIn('u42');
      await Member(email: 'same@x', name: 'a').save();
      await FluentDb.signIn('guest');
      await Member(email: 'same@x', name: 'b').save();
      final FluentMoveReport r = await FluentDb.moveAccount(
        from: 'guest',
        to: 'u42',
        onConflict: FluentMoveConflicts()..on<Member>((moved, kept) => Member(id: kept.id, email: kept.email, name: '${kept.name}+${moved.name}')),
      );
      expect(r.merged, 1);
      expect((await FluentDb.findAll<Member>(account: 'u42')).single.name, 'a+b');
    });

    test('a row matching two different target rows fails the move before any group is written', () async {
      await init();
      await FluentDb.signIn('u42');
      await Contact(phone: '1', email: 'a@x').save();
      await Contact(phone: '2', email: 'b@x').save();
      await FluentDb.signIn('guest');
      await Member(email: 'g@x', name: 'guest').save(); // the first group, which would move fine
      await Contact(phone: '1', email: 'b@x').save(); // its phone is row 1, its e-mail row 2
      await expectLater(FluentDb.moveAccount(from: 'guest', to: 'u42'), failsWith(FluentErrorCode.uniqueViolation));
      expect(await FluentDb.count<Member>(account: 'u42'), 0, reason: 'the first group was not written either');
      expect(await ids(), unorderedEquals(['u42', 'guest']));
      expect(await FluentAccountRegistry.instance.pendingMoves(), isEmpty);
      expect(await FluentDb.count<Member>(account: 'guest'), 1, reason: 'the source takes calls');
      // Settled by the app: the move goes through.
      await FluentDb.delete<Contact>(Contact(phone: '1', email: 'b@x'), account: 'guest');
      await FluentDb.moveAccount(from: 'guest', to: 'u42');
      expect(await FluentDb.count<Member>(account: 'u42'), 1);
    });
  });

  group('paged', () {
    test('more rows than a page: composite keys, polymorphic references and conflicts across pages', () async {
      await init();
      await FluentDb.signIn('u42');
      await FluentDb.saveAll<DayStat>([for (int d = 0; d < 300; d++) DayStat(userId: 1, day: 'd$d', views: 1000)]); // conflicts
      await FluentDb.saveAll<Post>([for (int i = 0; i < 50; i++) Post(title: 'own $i')]);
      await FluentDb.signIn('guest');
      await FluentDb.saveAll<DayStat>([for (int u = 1; u <= 3; u++) for (int d = 0; d < 400; d++) DayStat(userId: u, day: 'd$d', views: u)]); // 1200
      await FluentDb.saveAll<Post>([for (int i = 0; i < 700; i++) Post(title: 'p$i')]);
      final List<Post> posts = await FluentDb.findAll<Post>();
      final List<Note> notes = [
        for (int i = 0; i < 700; i += 7) Note(text: 'post p$i', target: posts.firstWhere((p) => p.title == 'p$i')),
        for (int d = 0; d < 400; d += 9) Note(text: 'stat 3/d$d', target: DayStat(userId: 3, day: 'd$d', views: 3)),
      ];
      await FluentDb.saveAll<Note>(notes);
      final FluentMoveReport r = await FluentDb.moveAccount(from: 'guest', to: 'u42');
      expect(r.kept, 300, reason: 'user 1, days 0..299 are the target\'s rows');
      expect(await FluentDb.count<DayStat>(account: 'u42'), 300 + 1200 - 300);
      expect(await FluentDb.count<Post>(account: 'u42'), 750);
      final List<Note> moved = await FluentDb.findAll<Note>(account: 'u42');
      expect(moved, hasLength(notes.length));
      for (final Note n in moved) {
        final FluentStorable? t = n.target;
        if (n.text.startsWith('post ')) {
          expect(t, isA<Post>().having((p) => p.title, 'title', n.text.substring(5)), reason: 'follows the post\'s new key');
        } else {
          expect(t, isA<DayStat>().having((s) => 'stat ${s.userId}/${s.day}', 'key', n.text));
        }
      }
    });

    test('the source is read in pages: no statement reads a whole table', () async {
      final QueryCounter counter = await QueryCounter.install();
      addTearDown(counter.uninstall);
      await init();
      await FluentDb.signIn('u42');
      await FluentDb.signIn('guest');
      await FluentDb.saveAll<DayStat>([for (int d = 0; d < 1200; d++) DayStat(userId: 1, day: 'd${d.toString().padLeft(4, '0')}')]);
      counter.statements.clear();
      await FluentDb.moveAccount(from: 'guest', to: 'u42');
      final List<String> reads = [for (final String s in counter.statements) if (s.contains('FROM "day_stats"') && s.contains(' LIMIT ')) s];
      expect(reads, everyElement(contains('LIMIT 500')));
      // 3 pages (1200 rows) for each pass: the check, the plan and the copy.
      expect(reads, hasLength(9));
      expect(await FluentDb.count<DayStat>(account: 'u42'), 1200);
    });

    test('a call for an account that was never signed in fails typed and opens no database for it (mutation check)', () async {
      await init();
      await FluentDb.signIn('u42');
      await expectLater(FluentDb.count<DayStat>(account: 'ghost'), throwsA(isA<FluentException>()));
      final List<String> files = [for (final FileSystemEntity f in Directory(await getDatabasesPath()).listSync()) f.path.split(Platform.pathSeparator).last];
      expect(files.where((n) => n.contains('ghost')), isEmpty, reason: '$files');
      expect(await FluentDb.count<DayStat>(account: 'u42'), 0, reason: 'the known account is not affected');
    });

    // A table that fits one page is read for the check and for the plan; the copy reuses the plan's page (the source is
    // blocked by then). A table of a full page or more is read page by page in all three passes.
    for (final (int rows, int expected) in [(1, 2), (100, 2), (499, 2), (500, 6), (501, 6)]) {
      test('a source table of $rows row(s) is read $expected times, and all its rows arrive', () async {
        final QueryCounter counter = await QueryCounter.install();
        addTearDown(counter.uninstall);
        await init();
        await FluentDb.signIn('u42');
        await FluentDb.signIn('guest');
        await FluentDb.saveAll<DayStat>([for (int d = 0; d < rows; d++) DayStat(userId: 1, day: 'd${d.toString().padLeft(4, '0')}')]);
        counter.statements.clear();
        final FluentMoveReport r = await FluentDb.moveAccount(from: 'guest', to: 'u42');
        final List<String> reads = [for (final String s in counter.statements) if (s.contains('FROM "day_stats"') && s.contains(' LIMIT ')) s];
        expect(reads, hasLength(expected), reason: '$reads');
        expect(r.moved, rows);
        expect(await FluentDb.count<DayStat>(account: 'u42'), rows);
      });
    }
  });

  group('unfinished moves', () {
    final FluentMoveConflicts failing = FluentMoveConflicts()..on<Contact>((moved, kept) => throw StateError('app bug'));
    final FluentMoveConflicts working = FluentMoveConflicts()..on<Contact>((moved, kept) => moved);

    test('a rule failing in the second group: the source stays blocked; the next call finishes it once', () async {
      await twoAccounts();
      await expectLater(FluentDb.moveAccount(from: 'guest', to: 'u42', onConflict: failing), throwsA(anything));
      expect(await FluentDb.count<Member>(account: 'u42'), 1, reason: 'the first group is in the target');
      await expectLater(FluentDb.count<Member>(account: 'guest'), failsWith(FluentErrorCode.accountBusy));
      await expectLater(FluentDb.switchTo('guest'), failsWith(FluentErrorCode.accountBusy));
      await expectLater(FluentDb.signIn('guest'), failsWith(FluentErrorCode.accountBusy));
      await expectLater(FluentDb.signOut(account: 'guest', data: FluentAccountData.keep), failsWith(FluentErrorCode.accountBusy));
      await FluentDb.signIn('other');
      await expectLater(FluentDb.moveAccount(from: 'guest', to: 'other'), failsWith(FluentErrorCode.accountBusy), reason: 'only into the same target');
      expect([for (final FluentAccount a in await FluentDbInternals.workerAccounts()) a.id], isNot(contains('guest')), reason: 'a worker leaves it alone');

      final FluentMoveReport r = await FluentDb.moveAccount(from: 'guest', to: 'u42', onConflict: working);
      expect(r.moved, 0, reason: 'the first group is not moved twice');
      expect(r.merged, 1);
      expect(await FluentDb.count<Member>(account: 'u42'), 1);
      expect((await FluentDb.findAll<Contact>(account: 'u42')).single.name, 'guest');
      expect(await ids(), unorderedEquals(['u42', 'other']));
      expect(await FluentAccountRegistry.instance.pendingMoves(), isEmpty);
    });

    test('with rules: after a restart it stays blocked with a moveUnfinished warning until the app calls again', () async {
      await twoAccounts();
      await expectLater(FluentDb.moveAccount(from: 'guest', to: 'u42', onConflict: failing), throwsA(anything));
      await FluentDb.close();
      await init();
      await pumpEventQueue(); // issues arrive on a stream
      expect(issues.where((i) => i.kind == FluentIssueKind.moveUnfinished), hasLength(1));
      await expectLater(FluentDb.count<Member>(account: 'guest'), failsWith(FluentErrorCode.accountBusy));
      await FluentDb.moveAccount(from: 'guest', to: 'u42', onConflict: working);
      expect(await ids(), ['u42']);
      expect(await FluentDb.count<Member>(account: 'u42'), 1);
    });

    test('the source was the active account: the next start does not make it active while it is blocked', () async {
      await twoAccounts(); // guest is active
      await expectLater(FluentDb.moveAccount(from: 'guest', to: 'u42', onConflict: failing), throwsA(anything));
      await FluentDb.close();
      await FluentDb.init(groups());
      expect(FluentDb.account, isNull);
    });

    test('without rules: a crash between the groups is finished at the next start', () async {
      await twoAccounts();
      final FluentAccount guest = (await FluentAccountRegistry.instance.get('guest'))!;
      final String marker = 'moved:${FluentAccountIds.hash('guest\u0000${guest.createdAt.millisecondsSinceEpoch}')}';
      await FluentAccountRegistry.instance.beginMove('guest', 'u42', rules: false);
      // The first group moved, then the app was killed.
      await FluentAccountMove.moveGroup(
        from: FluentDbInternals.providersOf('user_${FluentAccountIds.short('guest')}'),
        to: FluentDbInternals.providersOf('user_${FluentAccountIds.short('u42')}'),
        marker: marker,
      );
      await FluentDb.close();
      await init();
      expect(await ids(), ['u42'], reason: 'finished: the source is deleted');
      expect(await FluentDb.count<Member>(account: 'u42'), 1, reason: 'the first group once');
      expect((await FluentDb.findAll<Contact>(account: 'u42')).single.name, 'u42', reason: 'no rule: the target row kept');
      expect(await FluentAccountRegistry.instance.pendingMoves(), isEmpty);
    });

    test('removeAccount of the source ends the move', () async {
      await twoAccounts();
      await expectLater(FluentDb.moveAccount(from: 'guest', to: 'u42', onConflict: failing), throwsA(anything));
      await FluentDb.removeAccount('guest');
      expect(await ids(), ['u42']);
      expect(await FluentAccountRegistry.instance.pendingMoves(), isEmpty);
      await FluentDb.signIn('guest');
      expect(await FluentDb.count<Member>(), 0, reason: 'a new, empty account');
    });

    test('removeAccount of the target lets the source take calls again, complete', () async {
      await twoAccounts();
      await expectLater(FluentDb.moveAccount(from: 'guest', to: 'u42', onConflict: failing), throwsA(anything));
      await FluentDb.removeAccount('u42');
      expect(await FluentAccountRegistry.instance.pendingMoves(), isEmpty);
      expect(await FluentDb.count<Member>(account: 'guest'), 1);
      expect(await FluentDb.count<Contact>(account: 'guest'), 1);
    });
  });
}
