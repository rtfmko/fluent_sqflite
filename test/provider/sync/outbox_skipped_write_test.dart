// Event routes: a row a save skips is still there, so it makes no entry (an insertOnly of an existing row once sent a
// deletion of it to the server).
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/relation_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late ProfileProvider profiles;
  late FluentAutoSync sync;

  setUp(() async {
    db = FluentTestDb();
    profiles = ProfileProvider();
    await db.open([profiles]);
    sync = await FluentDb.autoSync(
      () => FluentSyncSetup(
        groups: const [],
        stableFor: Duration.zero,
        routes: [FluentRoute.event<Profile>('p', when: (o, n) => true, window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1)), send: FluentSend.one((e) async => const FluentSendResult.sent()))],
      ),
    );
  });
  tearDown(() async {
    await sync.stop();
    await db.close();
  });

  Future<List<(Object, String?)>> entries() async => [for (final FluentOutboxEntry<Object?> e in (await sync.entries()).reversed) (e.rowKey, e.change)];

  test('insertOnly of existing rows makes entries for the new ones only', () async {
    await profiles.save(Profile(id: 1, bio: 'a'));
    await profiles.save(Profile(id: 1, bio: 'b'), strategy: FluentSaveStrategy.insertOnly);
    expect(await entries(), [(1, 'insert')]);
    await profiles.saveAll([Profile(id: 1, bio: 'b'), Profile(id: 2, bio: 'c')], strategy: FluentSaveStrategy.insertOnly);
    expect(await entries(), [(1, 'insert'), (2, 'insert')]);
    expect((await profiles.findById(1))!.bio, 'a');
  });
}
