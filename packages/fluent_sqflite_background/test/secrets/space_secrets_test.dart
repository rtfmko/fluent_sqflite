// Secrets of spaces: equal ids of the app and of a package never meet, deleting an account of a space removes only its
// own, and a renamed space (previousName) keeps them.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/src/internal.dart' show FluentAccountRegistry, FluentDbInternals;
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secrets.dart' show secretsForTask, secretsResetForTests;
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import 'secret_test_helpers.dart';

class Order extends FluentStorable {
  Order({this.id, required this.status});

  final int? id;
  final String status;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'status': status};
}

class OrderProvider extends FluentProvider<Order> {
  @override
  String get tableName => 'orders';

  @override
  Order get modelSample => Order(status: '');

  @override
  Order fromJson(Map<String, dynamic> json) => Order(id: json['id'] as int?, status: json['status'] as String);
}

List<FluentGroup> groups() => [
  FluentGroup.account(name: 'user', providers: [OrderProvider.new]),
];

void main() {
  setUpFluentTests();

  late String dir;
  late CountingProvider provider;

  Future<void> open() => FluentSecrets.open(keyProvider: provider, directory: dir);

  /// The app starts again: the spaces and the store of this isolate are new, the files stay.
  Future<void> restart() async {
    for (final FluentSpace s in FluentDbInternals.spaces) {
      await s.close();
    }
    await secretsResetForTests();
    await FluentAccountRegistry.instance.reset();
    FluentDbInternals.reset();
  }

  setUp(() async {
    dir = '${await databaseFactory.getDatabasesPath()}/space_secrets_${DateTime.now().microsecondsSinceEpoch}';
    await Directory(dir).create(recursive: true);
    provider = newProvider();
  });
  tearDown(() async {
    await restart();
    final Directory root = Directory(await databaseFactory.getDatabasesPath());
    for (final FileSystemEntity f in root.listSync()) {
      f.deleteSync(recursive: true);
    }
  });

  test('equal ids stay apart, also main and the lists', () async {
    await open();
    final FluentSpace pack = FluentSpace('pack');
    final FluentSpace pack2 = FluentSpace('pack_2');
    await FluentSecrets.write('k', 'app main');
    await FluentSecrets.account('u').write('k', 'app u');
    await FluentSecrets.account('main', space: pack).write('k', 'pack main');
    await FluentSecrets.account('u', space: pack).write('k', 'pack u');
    expect(await FluentSecrets.read('k'), 'app main');
    expect(await FluentSecrets.account('u').read('k'), 'app u');
    expect(await FluentSecrets.account('main', space: pack).read('k'), 'pack main');
    expect(await FluentSecrets.account('u', space: pack2).read('k'), isNull);
    expect((await FluentSecrets.accounts()).toSet(), {'main', 'u'});
    expect((await FluentSecrets.accounts(space: pack)).toSet(), {'main', 'u'});
    expect(await FluentSecrets.accounts(space: pack2), isEmpty);
    expect(FluentSecrets.account('u', space: pack).account, 'u');
    expect(FluentSecrets.account('u', space: pack), isNot(FluentSecrets.account('u')));
    await FluentSecrets.account('u', space: pack).signOut();
    expect(await FluentSecrets.account('u').read('k'), 'app u');
    expect(await FluentSecrets.account('u', space: pack).read('k'), isNull);
  });

  test('deleting an account removes the secrets of its own space only', () async {
    await open();
    final FluentSpace pack = FluentSpace('pack');
    await FluentDb.init(groups());
    await pack.init(groups());
    await FluentDb.signIn('u');
    await pack.signIn('u');
    await FluentSecrets.account('u').write('k', 'app');
    await FluentSecrets.account('u', space: pack).write('k', 'pack');
    await pack.signOut();
    expect(await FluentSecrets.account('u', space: pack).read('k'), isNull);
    expect(await FluentSecrets.account('u').read('k'), 'app');
  });

  test('an account deleted before the store was open loses its secrets when it opens', () async {
    await open();
    FluentSpace pack = FluentSpace('pack');
    await FluentSecrets.account('u', space: pack).write('k', 'pack');
    await restart();
    pack = FluentSpace('pack');
    await pack.init(groups());
    await pack.signIn('u');
    await pack.signOut();
    await open();
    expect(await FluentSecrets.account('u', space: pack).read('k'), isNull);
  });

  test('a renamed space keeps its secrets; imports do not run again', () async {
    await open();
    await FluentSecrets.write('k', 'app');
    final FluentSpace old = FluentSpace('old_pack');
    final FluentSecretStore before = FluentSecrets.account('u', space: old);
    int imports = 0;
    Future<Map<String, Object?>> legacy() async {
      imports++;
      return {'token': 'imported'};
    }

    await before.importOnce('legacy', legacy);
    await before.write('token', 'fresh');
    await before.write('json', {'a': 1});
    await restart();
    for (int start = 0; start < 2; start++) {
      await open();
      final FluentSpace now = FluentSpace('new_pack', previousName: 'old_pack');
      final FluentSecretStore me = FluentSecrets.account('u', space: now);
      final List<String?> read = await Future.wait([for (int i = 0; i < 5; i++) me.read('token')]); // at once
      expect(read, everyElement('fresh'));
      expect(await me.readJson<Map<String, dynamic>>('json'), {'a': 1});
      await me.importOnce('legacy', legacy);
      expect(imports, 1);
      expect(await FluentSecrets.read('k'), 'app');
      expect(await FluentSecrets.accounts(space: now), ['u']);
      await restart();
    }
  });

  test('a background task leaves the secrets of the old name for the app to move', () async {
    await open();
    await FluentSecrets.account('u', space: FluentSpace('old_pack')).write('token', 't');
    await restart();
    final FluentSpace now = FluentSpace('new_pack', previousName: 'old_pack');
    await secretsForTask(() async {
      expect(await FluentSecrets.account('u', space: now).read('token'), isNull);
    }, keyProvider: provider, directory: dir);
    await open();
    expect(await FluentSecrets.account('u', space: now).read('token'), 't');
  });

  group('reset and deleteStore clear only the space they are called for', () {
    late FluentSpace pack, other;
    late File file;
    setUp(() async {
      await open();
      file = File('$dir/${FluentSecrets.fileName}');
      pack = FluentSpace('pack');
      other = FluentSpace('pack_2'); // its name starts with the other one's
    });

    Future<void> fill() async {
      for (final FluentSpace s in [FluentSpace.app, pack, other]) {
        await FluentSecrets.account('main', space: s).write('k', '${s.name}!');
        await FluentSecrets.account('u', space: s).write('k', '${s.name}!');
      }
    }

    Future<Set<String>> left() async => {
      for (final FluentSpace s in [FluentSpace.app, pack, other])
        for (final String id in ['main', 'u'])
          if (await FluentSecrets.account(id, space: s).read('k') != null) '${s.name}/$id',
    };

    for (final (String name, Future<void> Function({FluentSpace? space}) clear) in [('reset', FluentSecrets.reset), ('deleteStore', FluentSecrets.deleteStore)]) {
      test('$name: a package, then the app, also after a restart', () async {
        await fill();
        final int keys = provider.creates;
        await clear(space: pack);
        expect(await left(), {'/main', '/u', 'pack_2/main', 'pack_2/u'});
        await fill();
        await clear();
        expect(await left(), {'pack/main', 'pack/u', 'pack_2/main', 'pack_2/u'});
        expect(await FluentSecrets.accounts(), isEmpty);
        expect(provider.creates, keys, reason: 'the key stays');
        await fill();
        await restart();
        await open(); // no space is made yet in this run: the store knows of them all the same
        await clear();
        pack = FluentSpace('pack');
        other = FluentSpace('pack_2');
        expect(await left(), {'pack/main', 'pack/u', 'pack_2/main', 'pack_2/u'});
        expect(file.existsSync(), isTrue);
      });

      test('$name: sessions, watches and imports of the space only', () async {
        await fill();
        final FluentSecretStore mine = FluentSecrets.account('u', space: pack), app = FluentSecrets.account('u');
        final FluentSecretSession ends = await mine.session(), empty = await FluentSecrets.account('new', space: pack).session(), stays = await app.session();
        int imports = 0;
        Future<Map<String, Object?>> old() async => {'old': '${++imports}'};
        await mine.importOnce('x', old);
        await app.importOnce('x', old);
        final List<String?> seen = [], seenApp = [];
        final StreamSubscription<String?> a = mine.watch('k').listen(seen.add), b = app.watch('k').listen(seenApp.add);
        await mine.read('k');
        await pumpEventQueue();
        await clear(space: pack);
        await mine.read('k');
        await pumpEventQueue();
        expect(seen, ['pack!', null]);
        expect(seenApp, ['!']);
        expect(ends.isCurrent, isFalse);
        expect(empty.isCurrent, isFalse, reason: 'also of an account without a value');
        expect(await ends.refresh('k', fetch: (_) async => 'late'), isNull);
        expect(stays.isCurrent, isTrue);
        await app.importOnce('x', old);
        expect(imports, 2);
        await mine.importOnce('x', old);
        await mine.importOnce('x', old);
        expect(imports, 3, reason: 'a reset forgets the imports of its space');
        await a.cancel();
        await b.cancel();
      });
    }

    test('a refresh that runs during the reset writes nothing; one of the app does', () async {
      await fill();
      final Completer<void> go = Completer<void>();
      Future<String> slow(String? old) async {
        await go.future;
        return 'fresh';
      }

      final Future<String?> mine = FluentSecrets.account('u', space: pack).refresh('k', stale: 'pack!', fetch: slow);
      final Future<String?> app = FluentSecrets.account('u').refresh('k', stale: '!', fetch: slow);
      await pumpEventQueue();
      await FluentSecrets.reset(space: pack); // does not wait for the refresh of the app
      go.complete();
      expect(await mine, isNull);
      expect(await app, 'fresh');
      expect(await FluentSecrets.account('u', space: pack).read('k'), isNull);
      expect(await FluentSecrets.account('u').read('k'), 'fresh');
    });

    for (final (String name, Future<void> Function({FluentSpace? space}) clear) in [('reset', FluentSecrets.reset), ('deleteStore', FluentSecrets.deleteStore)]) {
      test('$name: a write of the space or the app made right after the call is kept', () async {
        await fill();
        for (final FluentSpace? space in [pack, null]) {
          final FluentSecretStore store = FluentSecrets.account('u', space: space ?? FluentSpace.app);
          await Future.wait([clear(space: space), store.write('k', 'new')]);
          expect(await store.read('k'), 'new', reason: '${space?.name}');
          expect(await FluentSecrets.account('main', space: space ?? FluentSpace.app).read('k'), isNull);
        }
      });

      test('$name of the app keeps the first secret of a space whose write runs at that moment', () async {
        await FluentSecrets.write('k', 'v');
        final Completer<void> go = Completer<void>();
        final FluentSecretStore mine = FluentSecrets.account('u', space: pack);
        final Future<void> first = mine.importOnce('x', () async {
          await go.future;
          return {'k': 'first'};
        });
        await pumpEventQueue();
        final Future<void> clearing = clear();
        await Future<void>.delayed(const Duration(milliseconds: 50)); // the app asked who uses the store: nobody yet
        go.complete();
        await Future.wait([first, clearing]);
        expect(await mine.read('k'), 'first');
        expect(await FluentSecrets.read('k'), isNull);
      });
    }

    test('without secrets of a space the calls of the app clear the whole store, as before', () async {
      await FluentSecrets.write('k', 'v');
      await FluentSecrets.reset();
      expect(provider.creates, 2);
      await FluentSecrets.write('k', 'v');
      await FluentSecrets.deleteStore();
      expect(file.existsSync(), isFalse);
      await FluentSecrets.deleteStore(space: pack); // a space never deletes the file
      expect(file.existsSync(), isTrue);
    });

    test('deleteWholeStore clears every space', () async {
      await fill();
      await FluentSecrets.deleteWholeStore();
      expect(file.existsSync(), isFalse);
      expect(await left(), isEmpty);
      await FluentSecrets.reset(); // nothing of a space any more: the whole store
      expect(await FluentSecrets.state(), FluentSecretsState.ready);
    });

    test('a key that is not there now: nothing of a space is lost, the whole store can still be deleted', () async {
      await fill();
      await restart();
      provider.failWith = StateError('keystore busy');
      await open();
      await expectLater(FluentSecrets.reset(), throwsA(isA<FluentKeyException>()));
      await expectLater(FluentSecrets.deleteStore(), throwsA(isA<FluentKeyException>()));
      provider.failWith = null;
      pack = FluentSpace('pack');
      other = FluentSpace('pack_2');
      expect(await left(), hasLength(6));
      await FluentSecrets.deleteWholeStore();
      expect(await left(), isEmpty);
    });

    test('in a background task they do nothing', () async {
      await fill();
      await secretsForTask(() async {
        await FluentSecrets.reset(space: pack);
        await FluentSecrets.deleteStore(space: pack);
        await FluentSecrets.deleteWholeStore();
      }, keyProvider: provider, directory: dir);
      expect(await left(), hasLength(6));
    });
  });

  test('the name of a space does not open its secrets: only its object does', () async {
    await open();
    final FluentSpace pack = FluentSpace('pack', private: true);
    await FluentSecrets.account('u', space: pack).write('k', 'mine');
    for (final FluentSpace? space in [null, FluentSpace.app]) {
      expect(() => FluentSecrets.account('\u0001pack\u0001u', space: space), throwsA(isA<FluentArgumentException>()));
    }
    expect(() => FluentSpace('pack'), throwsA(isA<FluentConfigException>().having((e) => e.code, 'code', FluentErrorCode.spaceTaken)));
    final FluentSpace thief = FluentSpace('thief', previousName: 'pack'); // a rename does not take what a space here owns
    expect(await FluentSecrets.account('u', space: thief).read('k'), isNull);
    expect(await FluentSecrets.account('\u0001pack\u0001u', space: thief).read('k'), isNull);
    expect(await FluentSecrets.account('u', space: pack).read('k'), 'mine');
  });
}
