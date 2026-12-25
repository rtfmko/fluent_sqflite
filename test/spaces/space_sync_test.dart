// Sync per space: each has its own auto sync, worker run and accounts; stopping or closing one leaves the other.
@Timeout(Duration(seconds: 10))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import 'space_models.dart';

class AppTodo extends PackNote {
  AppTodo({super.id, required super.text});
}

class AppTodoProvider extends FluentProvider<AppTodo> with FluentSyncable<AppTodo> {
  @override
  String get tableName => 'notes';

  @override
  AppTodo get modelSample => AppTodo(text: '');

  @override
  AppTodo fromJson(Map<String, dynamic> json) => AppTodo(id: json['id'] as int?, text: json['text'] as String);
}

void main() {
  setUpFluentTests();
  final List<String> sent = [];
  bool down = false;
  final List<FluentAutoSync> running = [];

  setUp(() async {
    await resetSpaces();
    sent.clear();
    down = false;
  });
  tearDown(() async {
    for (final FluentAutoSync s in running) {
      await s.stop();
    }
    running.clear();
    await resetSpaces();
    expect(FluentLifecycleHooks.workerMode, isFalse);
  });

  FluentRoute route<T extends PackNote>(String who) => FluentRoute.event<T>(
    'created',
    when: (old, now) => old == null && now != null,
    send: FluentSend.one((e) async {
      if (down) return const FluentSendResult.retryLater();
      sent.add('$who:${e.model!.text}');
      return const FluentSendResult.sent();
    }),
    window: FluentWindow.immediate,
  );

  FluentGroup todos() => FluentGroup(dbKey: mainKey, providerList: [AppTodoProvider()]);
  FluentSyncSetup appSetup() => FluentSyncSetup(groups: [todos()], routes: [route<AppTodo>('app')]);
  FluentSyncSetup packSetup() => FluentSyncSetup(groups: [packGroup()], routes: [route<PackNote>('pack')]);

  Future<void> until(bool Function() done) async {
    while (!done()) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  test('two auto syncs next to each other; stopping and closing one leaves the other', () async {
    final FluentSpace pack = FluentSpace('pack');
    final FluentAutoSync a = await FluentDb.autoSync(appSetup);
    final FluentAutoSync p = await pack.autoSync(packSetup);
    running.addAll([a, p]);
    await AppTodo(text: '1').save();
    await PackNote(text: '1').save();
    await until(() => sent.length == 2);
    expect(sent.toSet(), {'app:1', 'pack:1'});
    await a.stop();
    await FluentDb.close();
    await PackNote(text: '2').save();
    await until(() => sent.contains('pack:2'));
    expect(pack.isOpen(), isTrue);
  });

  test('a private space syncs', () async {
    final FluentSpace pack = FluentSpace('pack', private: true);
    running.add(await pack.autoSync(packSetup));
    await pack.save(PackNote(text: '1'));
    await until(() => sent.isNotEmpty);
    expect(sent, ['pack:1']);
  });

  test('worker runs of a space: its own files only, closed afterwards', () async {
    FluentSpace pack = FluentSpace('pack');
    down = true;
    await pack.autoSync(packSetup);
    await pack.save(PackNote(text: 'unsent'));
    await restartApp();
    down = false;
    pack = FluentSpace('pack');
    final FluentSyncRunReport r = await pack.runSync(packSetup);
    expect(r.errors, isEmpty);
    expect(r.skipped, isNull);
    expect(sent, ['pack:unsent']);
    expect(pack.isOpen(), isFalse);

    // The app is open in this isolate, the space is not: its run neither closes nor changes the app.
    await FluentDb.init([todos()]);
    down = true;
    await pack.autoSync(packSetup);
    await pack.save(PackNote(text: 'second'));
    await pack.close();
    down = false;
    sent.clear();
    final Future<FluentSyncRunReport> run = pack.runSync(packSetup);
    await AppTodo(text: 'meanwhile').save();
    expect((await run).errors, isEmpty);
    expect(sent, ['pack:second']);
    expect(FluentDb.isOpen(), isTrue);
    expect(await FluentDb.count<AppTodo>(), 1);
  });

  test('worker runs of the app and a space at once', () async {
    final FluentSpace first = FluentSpace('pack');
    down = true;
    await FluentDb.autoSync(appSetup);
    await first.autoSync(packSetup);
    await AppTodo(text: 'a').save();
    await first.save(PackNote(text: 'p'));
    await restartApp();
    down = false;
    final FluentSpace pack = FluentSpace('pack');
    final List<FluentSyncRunReport> r = await Future.wait([FluentDb.runSync(appSetup), pack.runSync(packSetup)]);
    expect([for (final FluentSyncRunReport x in r) ...x.errors], isEmpty);
    expect(sent.toSet(), {'app:a', 'pack:p'});
    expect(FluentDb.isOpen() || pack.isOpen(), isFalse);
  });

  test('a provider added later sends what waited for it', () async {
    FluentGroup both() => FluentGroup(dbKey: mainKey, providerList: [DocProvider(), PackNoteProvider()]);
    down = true;
    await FluentDb.autoSync(() => FluentSyncSetup(groups: [both()], routes: [route<PackNote>('app')]));
    await PackNote(text: 'waits').save();
    await restartApp();
    down = false;
    // The next start does not know the provider yet: its entry waits and is no error.
    await FluentDb.init([
      FluentGroup(dbKey: mainKey, providerList: [DocProvider()]),
    ]);
    final List<FluentIssue> issues = [];
    final sub = FluentDb.onIssue().listen(issues.add);
    await FluentDb.addProviders([PackNoteProvider()]);
    running.add(await FluentDb.autoSync(() => FluentSyncSetup(groups: [both()], routes: [route<PackNote>('app')])));
    await running.single.syncNow();
    await until(() => sent.isNotEmpty);
    expect(sent, ['app:waits']);
    expect(issues.where((i) => i.type == FluentIssueType.error), isEmpty);
    await sub.cancel();
  });

  test('accounts of one id sync apart', () async {
    final FluentSpace pack = FluentSpace('pack');
    FluentSyncSetup accounts<T extends PackNote>(String who, FluentProviderFactory p) => FluentSyncSetup(
      groups: [
        FluentGroup.account(name: 'user', providers: [p]),
      ],
      routes: const [],
      accountRoutes: (account) => [route<T>('$who/${account.id}')],
    );
    running.add(await FluentDb.autoSync(() => accounts<AppTodo>('app', AppTodoProvider.new)));
    running.add(await pack.autoSync(() => accounts<PackNote>('pack', PackNoteProvider.new)));
    await FluentDb.signIn('u');
    await pack.signIn('u');
    await AppTodo(text: '1').save();
    await PackNote(text: '1').save();
    await until(() => sent.length == 2);
    expect(sent.toSet(), {'app/u:1', 'pack/u:1'});
    await FluentDb.signOut();
    await PackNote(text: '2').save();
    await until(() => sent.contains('pack/u:2'));
    expect(FluentDb.account, isNull);
  });
}
