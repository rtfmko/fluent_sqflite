// Temporary device probe (dev.8): what merging the attempt updates of a state push into one UPDATE per chunk saves.
// Lines start with `fluent_push:`. attemptsPerUpdate 1 = one UPDATE per record (the old form), 0 = merged.
//   fvm flutter test integration_test/push_attempts_probe_test.dart -d <device> --dart-define=FLUENT_TEST_PLATFORM=true [--dart-define=SIZES=1000,10000]
// ignore_for_file: invalid_use_of_internal_member, avoid_print
import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const String sizes = String.fromEnvironment('SIZES', defaultValue: '1000,10000');

class Item extends FluentStorable {
  Item({this.id, required this.status});
  final int? id;
  final String status;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'status': status};
}

class ItemProvider extends FluentProvider<Item> with FluentSyncable<Item> {
  @override
  String get tableName => 'push_items';
  @override
  Item get modelSample => Item(status: '');
  @override
  Item fromJson(Map<String, dynamic> json) => Item(id: json['id'] as int?, status: json['status'] as String);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpFluentTests();
  test('push attempts', () async {
    for (final String s in sizes.split(',')) {
      final int n = int.parse(s);
      for (final (String label, int per) in [('per-row', 1), ('merged', 0), ('per-row', 1), ('merged', 0)]) {
        final FluentTestDb db = FluentTestDb(name: 'push_attempts', persistent: true);
        final ItemProvider p = ItemProvider();
        await db.open([p]);
        FluentProviderInternals.attemptsPerUpdate = per;
        await p.saveAll([for (int i = 1; i <= n; i++) Item(id: i, status: 'a')]);
        await db.settle();
        final Stopwatch sw = Stopwatch()..start();
        final FluentSyncResult<Item> r = await p.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult.accepted());
        sw.stop();
        print('fluent_push: n=$n $label | push ${sw.elapsedMilliseconds} ms | pushed ${r.pushed}');
        FluentProviderInternals.attemptsPerUpdate = 0;
        await db.close();
      }
    }
  });
}
