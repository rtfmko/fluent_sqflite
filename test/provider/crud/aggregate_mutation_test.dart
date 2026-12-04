// Mutation-driven tests of aggregates: grouped DateTime values keep their UTC flag, having / orderBy refer to result
// names, argument checks, empty groups.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

/// `at` is a DateTime column (kind dateTime); `any` an integer column without a kind (holds anything).
class Evt extends FluentStorable {
  Evt({this.id, this.kind = '', this.n = 0, this.at, this.seen, this.label = ''});

  int? id;
  String kind;
  int n;
  DateTime? at;
  DateTime? seen;
  String label;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'kind': kind, 'n': n, 'at': at, 'seen': seen, 'label': label};

  @override
  List<FluentDbColumn> get tableSchema => [
    FluentDbColumn.integer('id'),
    FluentDbColumn.text('kind'),
    FluentDbColumn.integer('n'),
    FluentDbColumn.timestamp('at'),
    FluentDbColumn.integer('seen'),
    FluentDbColumn.text('label'),
  ];
}

class EvtProvider extends FluentProvider<Evt> {
  @override
  String get tableName => 'evts';

  @override
  Evt get modelSample => Evt();

  @override
  Evt fromCacheJson(Map<String, dynamic> json) =>
      Evt(id: json['id'] as int?, kind: json['kind'] as String? ?? '', n: json['n'] as int? ?? 0, at: json['at'] as DateTime?, seen: json['seen'] as DateTime?, label: json['label'] as String? ?? '');
}

/// Dates stored as ISO text: a `having` value must be stored like the column it stands for.
class IsoEvt extends FluentStorable {
  IsoEvt({this.id, this.kind = '', this.at});

  int? id;
  String kind;
  DateTime? at;

  @override
  FluentTableConfig get tableConfig => const FluentTableConfig(dateTimeFormat: FluentDateTimeFormat.iso8601);

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'kind': kind, 'at': at};

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.integer('id'), FluentDbColumn.text('kind'), FluentDbColumn.timestamp('at')];
}

class IsoEvtProvider extends FluentProvider<IsoEvt> {
  @override
  String get tableName => 'iso_evts';

  @override
  IsoEvt get modelSample => IsoEvt();

  @override
  IsoEvt fromCacheJson(Map<String, dynamic> json) => IsoEvt(id: json['id'] as int?, kind: json['kind'] as String? ?? '', at: json['at'] as DateTime?);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late EvtProvider evts;
  late IsoEvtProvider isos;
  final DateTime u1 = DateTime.utc(2026, 1, 1, 10);
  final DateTime u2 = DateTime.utc(2026, 1, 5, 10);
  final DateTime u3 = DateTime.utc(2026, 1, 9, 10);

  setUp(() async {
    db = FluentTestDb(name: 'ag_${DateTime.now().microsecondsSinceEpoch}');
    evts = EvtProvider();
    isos = IsoEvtProvider();
    await db.open([evts, isos]);
  });

  tearDown(() => db.close());

  Matcher argError([String? text]) => throwsA(isA<FluentArgumentException>().having((e) => '${e.message} ${e.hint}', 'text', text == null ? anything : contains(text)));

  Future<void> seed() => evts.saveAll([
    Evt(id: 1, kind: 'a', n: 1, at: u1, seen: u1, label: 'x'),
    Evt(id: 2, kind: 'a', n: 2, at: u2, seen: u2, label: 'y'),
    Evt(id: 3, kind: 'b', n: 5, at: u3, seen: DateTime(2026, 1, 9, 10), label: 'x'),
    Evt(id: 4, kind: 'c', n: 7, at: u3, seen: DateTime(2026, 2, 9, 10), label: 'z'),
  ]);

  group('arguments', () {
    test('sum and avg refuse columns that do not hold plain numbers, and say what they hold', () async {
      await seed();
      await expectLater(evts.sum('label'), argError('text'));
      await expectLater(evts.avg('kind'), argError('text'));
      await expectLater(evts.sum('at'), argError('dateTime'));
      await expectLater(evts.avg('at'), argError('dateTime'));
      expect(await evts.sum('n'), 15);
    });
  });
}
