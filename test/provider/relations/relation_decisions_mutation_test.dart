// What the graph decides on its own and how it states it (mutation round 2): the declarations of the autoRelations
// hint reproduce each decision exactly, and the shared delete rule is stated explicitly.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '_helpers.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  tearDown(() async {
    resetG();
    await db.close();
  });

  Future<FluentIssue> hintOf(List<FluentProvider> providers) async {
    db = await openG(providers);
    return issuesOf(db, FluentIssueKind.autoRelations).single;
  }

  group('the autoRelations hint states every decision as a declaration', () {
    test('many-to-many sides list their link table and both link columns, no foreign key', () async {
      GBase.extras[GA] = (GBase m) => {'cs': m.cs, 'bs': m.bs};
      GBase.extras[GC] = (GBase m) => {'as': m.as};
      final FluentIssue hint = await hintOf([GAProvider(), GBProvider(), GCProvider()]);
      expect(hint.title, '3 relation(s) of "${db.name}" were decided automatically.', reason: 'nothing is shared, nothing kept as stored');
      expect(hint.fix, contains('search off with autoRelations: false.'));
      expect(hint.fix, isNot(contains('shared reference column')));
      final String code = hint.code!;
      expect(code, isNot(contains('add: with FluentRelations')), reason: 'the models have the mixin');
      expect(code, isNot(contains('stated explicitly')));
      expect(code, contains("FluentRelation.manyToMany<GA, GC>('cs', (m) => m.cs, linkTable: 'g_a_g_c', linkParentKey: 'ga_id', linkChildKey: 'gc_id'),"));
      expect(code, contains("FluentRelation.manyToMany<GA, GB>('bs', (m) => m.bs, linkTable: 'g_a_g_b', linkParentKey: 'ga_id', linkChildKey: 'gb_id'),"));
      expect(code, contains("FluentRelation.manyToMany<GC, GA>('as', (m) => m.as, linkTable: 'g_a_g_c', linkParentKey: 'gc_id', linkChildKey: 'ga_id'),"));
      expect(code, isNot(contains('foreignKey')));
      expect(code, isNot(contains('onDelete')), reason: 'a link table has no delete rule to state');
      expect(hint.details, contains('GA.cs ↔ g_c via g_a_g_c(ga_id, gc_id)'));
    });

    test('a reference and an owned list that share a column: the reference keeps its foreign key, the default rule is not repeated', () async {
      GBase.extras[GA] = (GBase m) => {'bs': m.bs, 'c': GC()};
      GBase.extras[GB] = (GBase m) => {'a': GA()};
      final FluentIssue hint = await hintOf([GAProvider(), GBProvider(), GCProvider()]);
      final String code = hint.code!;
      expect(code, contains("FluentRelation.many<GA, GB>('bs', (m) => m.bs, foreignKey: 'a_id', onDelete: FluentOnDelete.setNull),"), reason: 'an owned list that follows the reference states the changed rule');
      expect(code, contains("FluentRelation.one<GA, GC>('c', (m) => m.c, foreignKey: 'c_id'),"), reason: 'setNull is the default of a reference: not repeated');
      expect(code, contains("FluentRelation.one<GB, GA>('a', (m) => m.a, foreignKey: 'a_id'),"));
      expect(
        code,
        [
          '// GA',
          '@override',
          'List<FluentRelation> get relations => [',
          "  FluentRelation.many<GA, GB>('bs', (m) => m.bs, foreignKey: 'a_id', onDelete: FluentOnDelete.setNull),",
          "  FluentRelation.one<GA, GC>('c', (m) => m.c, foreignKey: 'c_id'),",
          '];',
          '// GB',
          '@override',
          'List<FluentRelation> get relations => [',
          "  FluentRelation.one<GB, GA>('a', (m) => m.a, foreignKey: 'a_id'),",
          '];',
        ].join('\n'),
        reason: 'one block per model that has decided relations, nothing for GC, no extra statement of the shared rule',
      );
      expect(hint.fix, contains('A shared reference column has one delete rule'));
      expect(hint.title, contains('3 relation(s)'));
      expect(hint.title, contains('1 reference column(s) shared'));
    });
  });

  group('a column shared by two declared relations', () {
    test('two relations with the default rules: the reference rule wins and the owned side is stated explicitly', () async {
      GBase.declared[GA] = () => [FluentRelation.many<GA, GB>('bs', (GA a) => a.bs)];
      GBase.declared[GB] = () => [FluentRelation.one<GB, GA>('a', (GB b) => b.a)];
      db = await openG([GAProvider(), GBProvider(), GCProvider()]);
      final FluentIssue hint = issuesOf(db, FluentIssueKind.autoRelations).single;
      expect(hint.title, '1 reference column(s) shared by two relations use one delete rule in "${db.name}".');
      expect(hint.fix, startsWith('Declare onDelete on one of the two relations'));
      expect(hint.code, contains("FluentRelation.many<GA, GB>('bs', (m) => m.bs, foreignKey: 'a_id', onDelete: FluentOnDelete.setNull), // in GA.relations"));
      expect(hint.code, isNot(contains('// GA\n')), reason: 'nothing was decided automatically: only the shared rule is stated');
    });

    test('a declared onDelete on one side wins for both and the other side is stated', () async {
      GBase.declared[GA] = () => [FluentRelation.many<GA, GB>('bs', (GA a) => a.bs, onDelete: FluentOnDelete.restrict)];
      GBase.declared[GB] = () => [FluentRelation.one<GB, GA>('a', (GB b) => b.a)];
      db = await openG([GAProvider(), GBProvider(), GCProvider()]);
      final FluentIssue hint = issuesOf(db, FluentIssueKind.autoRelations).single;
      expect(hint.details, contains('on delete restrict applies to both (declared by GA.bs)'));
      expect(hint.code, contains("FluentRelation.one<GB, GA>('a', (m) => m.a, foreignKey: 'a_id', onDelete: FluentOnDelete.restrict), // in GB.relations"));
    });
  });
}
