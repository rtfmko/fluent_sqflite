// dev.8 audit, relation writer: the stored children of the owners of a graph save are read with one query per chunk
// of owners, also when an owner is listed twice in one call (that used to switch every owner to a query of its own).
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/query_counter.dart';
import '_helpers.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late QueryCounter counter;
  late GAProvider owners;
  late GBProvider children;

  setUp(() async {
    counter = await QueryCounter.install();
    GBase.declared[GA] = () => [FluentRelation.many<GA, GB>('bs', (GA a) => a.bs)];
    owners = GAProvider();
    children = GBProvider();
    db = await openG([owners, children]);
  });

  tearDown(() async {
    resetG();
    await db.close();
    counter.uninstall();
  });

  /// The reads of stored children by owner reference (the removal check of a full list).
  int childReads() => counter.statements.where((s) => s.startsWith('query:') && s.contains('FROM "g_b"') && s.contains('"ga_id"')).length;

  GA owner(int id, List<String> names) => GA(id: id, name: 'o$id')..bs = [for (final String n in names) GB(name: n)];

  for (final int n in [1, 2, 50]) {
    test('$n distinct owner(s): the stored children are one read', () async {
      await owners.saveAll([for (int i = 1; i <= n; i++) owner(i, ['c$i'])]);
      counter.reset();
      await owners.saveAll([for (int i = 1; i <= n; i++) owner(i, ['d$i'])]);
      expect(childReads(), 1);
      expect(await children.count(), n, reason: 'the old child of every owner was replaced');
    });
  }

  test('an owner listed twice keeps one read for all owners, and the result of one call per owner', () async {
    await owners.saveAll([owner(1, ['a', 'b']), owner(2, ['x'])]);
    final List<GB> stored = await children.find(orderBy: 'id');
    final GB a = stored.firstWhere((c) => c.name == 'a');
    final GB b = stored.firstWhere((c) => c.name == 'b');
    counter.reset();
    // Owner 1 twice: the first list keeps a, the second keeps b (and both lose what the other dropped), owner 2 once.
    final GA first = GA(id: 1, name: 'o1')..bs = [a];
    final GA second = GA(id: 1, name: 'o1')..bs = [b];
    await owners.saveAll([first, owner(2, ['y']), second]);
    expect(childReads(), 1, reason: 'one query for every owner, the repeated one included');
    final List<String> left = [for (final GB c in await children.find(orderBy: 'name')) c.name];
    // One call per owner: the first removes b, the second removes a -> owner 1 has none of a / b left; owner 2 has y.
    expect(left, ['y']);
  });

  test('an owner listed twice with the same list removes nothing twice and keeps its children', () async {
    await owners.save(owner(1, ['a']));
    final GB a = (await children.findAll()).single;
    await owners.saveAll([GA(id: 1, name: 'o1')..bs = [a], GA(id: 1, name: 'o1')..bs = [a]]);
    expect([for (final GB c in await children.findAll()) c.name], ['a']);
  });
}
