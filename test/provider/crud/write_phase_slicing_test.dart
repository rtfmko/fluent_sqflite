// The parts of a long save around its batches give the event loop a turn too: the match keys of every row, the result
// of the key lookup and the keys handed back to the models were single blocks (140 to 210 ms for 100 000 rows on a phone).
@Timeout(Duration(seconds: 40))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  tearDown(() => db.close());

  // A frame budget no work ever fits: every unit of work of a sliced loop pauses, so the pauses count the ticks.
  const FluentConfig tiny = FluentConfig(frameBudget: Duration.zero);

  Future<(DynamicProvider, int)> saveRows(String name, int rows, {int? from}) async {
    db = FluentTestDb(name: name);
    final DynamicProvider p = DynamicProvider(name, () => [FluentDbColumn.primary(), FluentDbColumn.text('code', isUnique: true)]);
    await db.open([p], fluentConfig: tiny);
    await db.settle();
    final int before = FluentProviderInternals.slicerPauses;
    await p.saveAll([for (int i = 0; i < rows; i++) p.row({'id': (from ?? 0) + i + 1, 'code': 'c$i'})]);
    return (p, FluentProviderInternals.slicerPauses - before);
  }

  test('a save of 1 000 keyed rows pauses in the key loop, the lookup and the key hand-back, not only in the preparation', () async {
    final (DynamicProvider p, int pauses) = await saveRows('phase_pauses', 1000);
    // Preparation 1 000 ticks; match keys 1 000; lookup result 0 (nothing exists); outcomes 1 000; hand-back 1 000. A pause per tick.
    expect(pauses, greaterThanOrEqualTo(2800), reason: '$pauses pauses (the preparation alone is about 1 000)');
    expect(await p.count(), 1000);
  });

  test('299 rows are not sliced (no pause at all), 300 rows are', () async {
    final (_, int few) = await saveRows('phase_299', 299);
    expect(few, 0);
    await db.close();
    final (_, int enough) = await saveRows('phase_300', 300);
    expect(enough, greaterThan(300));
  });

  test('the lookup result of existing keys is sliced too: updating 1 000 rows pauses in it', () async {
    final (DynamicProvider p, int _) = await saveRows('phase_update', 1000);
    final int before = FluentProviderInternals.slicerPauses;
    await p.saveAll([for (int i = 0; i < 1000; i++) p.row({'id': i + 1, 'code': 'c$i'})]);
    expect(FluentProviderInternals.slicerPauses - before, greaterThanOrEqualTo(3700), reason: 'preparation, keys, 1 000 lookup rows, outcomes and hand-back');
    expect(await p.count(), 1000);
  });

  test('sliceAfterRows 0 turns every pause off', () async {
    db = FluentTestDb(name: 'phase_off');
    final DynamicProvider p = DynamicProvider('phase_off', () => [FluentDbColumn.primary()]);
    await db.open([p], fluentConfig: const FluentConfig(frameBudget: Duration.zero, sliceAfterRows: 0));
    final int before = FluentProviderInternals.slicerPauses;
    await p.saveAll([for (int i = 0; i < 1000; i++) p.row({'id': i + 1})]);
    expect(FluentProviderInternals.slicerPauses - before, 0);
  });

  test('phaseBudgetFactor 0 turns the pauses of the plain loops off; the factor stretches their budget', () async {
    addTearDown(() => FluentProviderInternals.phaseBudgetFactor = 3);
    FluentProviderInternals.phaseBudgetFactor = 0;
    final (DynamicProvider p, int off) = await saveRows('phase_factor_off', 1000);
    expect(off, lessThan(1500), reason: 'only the preparation pauses: $off');
    expect(await p.count(), 1000);
    await db.close();
    FluentProviderInternals.phaseBudgetFactor = 3;
    final (_, int on) = await saveRows('phase_factor_on', 1000);
    expect(on, greaterThan(off + 1500), reason: 'on $on, off $off');
  });

  test('the paused time is counted (what the pauses cost)', () async {
    final int before = FluentProviderInternals.slicerPausedMicros;
    final (_, int pauses) = await saveRows('phase_paused_time', 1000);
    expect(pauses, greaterThan(0));
    expect(FluentProviderInternals.slicerPausedMicros, greaterThan(before));
  });

  test('a clash after the pauses rolls everything back and the models keep no injected key', () async {
    db = FluentTestDb(name: 'phase_rollback');
    final DynamicProvider p = DynamicProvider('phase_rb', () => [FluentDbColumn.primary(), FluentDbColumn.text('code', isUnique: true)]);
    await db.open([p], fluentConfig: tiny);
    final List<DynamicModel> rows = [for (int i = 0; i < 600; i++) p.row({'code': 'c$i'})];
    rows.add(p.row({'code': 'c0'}));
    await expectLater(p.saveAll(rows), throwsA(isA<FluentException>()));
    expect(await p.count(), 0);
  });
}
