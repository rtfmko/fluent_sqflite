// dev.8.2 audit M5: an account group with a relative `directory` (under the databases path, as sqflite resolves it) is
// handled with dart:io relative to the process folder, so `signIn(fresh: true)` sets nothing aside.
@Timeout(Duration(seconds: 30))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'sign_out_drain_test.dart' show Api, Order, OrderProvider, TodoProvider;

void main() {
  setUpFluentTests();

  for (final (String label, bool relative) in [('the default directory (control)', false), ('a relative directory', true)]) {
    test('signIn(fresh: true) starts empty with $label', () async {
      final Api api = Api();
      final String? directory = relative ? 'rel_accounts_${DateTime.now().microsecondsSinceEpoch}' : null;
      await FluentAccountRegistry.instance.reset();
      FluentAutoSync? sync;
      addTearDown(() async {
        await sync?.stop();
        await FluentDb.close();
        FluentDbInternals.reset();
        await FluentAccountRegistry.instance.reset();
        final Directory dir = Directory('${await getDatabasesPath()}${directory == null ? '' : '/$directory'}');
        if (dir.existsSync()) {
          for (final FileSystemEntity f in dir.listSync()) {
            if (f is File) f.deleteSync();
          }
        }
      });
      await FluentDb.init(
        [FluentGroup.account(name: 'user', providers: [OrderProvider.new, TodoProvider.new], directory: directory)],
        accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none),
      );
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          routes: const [],
          accountRoutes: (a) => [
            FluentRoute.event<Order>('status', when: (o, n) => n != null && o?.status != n.status, send: api.sender('status'), window: FluentWindow.immediate),
          ],
          stableFor: Duration.zero,
        ),
      );
      await FluentDb.signIn('a');
      api.down = true;
      await Order(id: 1, status: 'new').save();
      await sync.syncNow();
      await FluentDb.signOut(); // 'a' has an unsent change: retired
      await FluentDb.signIn('a', fresh: true);
      final int visible = await FluentDb.count<Order>();
      expect(visible, 0, reason: 'a fresh sign-in must not open the old data');

      // The other places that look at the files of a closed account: its unsent count, and the deletion of side files.
      await Order(id: 2, status: 'new').save();
      await sync.syncNow();
      await FluentDb.signOut(data: FluentAccountData.keep);
      expect((await FluentDb.accountStatus('a')).unsent, 2, reason: 'one of the set-aside database, one counted in the closed file');
      final String folder = '${await getDatabasesPath()}${directory == null ? '' : '/$directory'}';
      final String name = FluentAccountIds.fileName('user', 'a');
      File('$folder/$name-shm').writeAsStringSync('left by the platform');
      await FluentDb.removeAccount('a');
      expect([for (final FileSystemEntity f in Directory(folder).listSync()) if (f.path.contains(name)) f.path], isEmpty);
    });
  }
}
